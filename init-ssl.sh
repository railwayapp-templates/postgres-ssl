#!/bin/bash

# Certificate management for the image. Runs in three places:
#   - docker-entrypoint-initdb.d, once, as the postgres user, right after
#     initdb (writes the certificates and the ssl block in postgresql.conf);
#   - wrapper.sh, on EVERY boot, as root (keeps or repairs the certificates);
#   - wrapper.sh after a pgBackRest restore, with INIT_SSL_CERTS_ONLY=1
#     (certificates only; the ssl block of the restored postgresql.conf is
#     left alone).
# Every run also keeps the TLS key exchange groups line of postgresql.conf
# current (see apply_ssl_groups).
#
# Two rules shape everything below:
#   1. The CA (root.crt) is what clients pin as sslrootcert. It is replaced
#      ONLY when it is missing, damaged or about to expire. Everything else -
#      a new hostname, a renewal, a damaged server certificate - re-signs the
#      server certificate with the CA already on the volume, so clients that
#      verify the server keep working.
#   2. The server certificate names every hostname the platform hands out
#      for this service. A client that verifies the hostname
#      (sslmode=verify-full) can then dial the private domain or the public
#      TCP proxy domain.
# One exception to both: a chain from a CA this script did not create, with
# no key to sign under it, is left alone while it works (see
# operator_chain_works).
#
# Keys are ECDSA P-384 and signatures SHA-384 (NSA CNSA 1.0; RSA-2048 and
# SHA-256 fall short of it). A CA created by an earlier version of this
# script stays RSA under rule 1; the server certificate it signs is
# re-issued with a P-384 key on the next boot.

# exit as soon as any of these commands fail, this prevents starting a database without certificates
set -e

# Set up needed variables
SSL_DIR="/var/lib/postgresql/data/certs"

SSL_SERVER_CRT="$SSL_DIR/server.crt"
SSL_SERVER_KEY="$SSL_DIR/server.key"
SSL_SERVER_CSR="$SSL_DIR/server.csr"

SSL_ROOT_KEY="$SSL_DIR/root.key"
SSL_ROOT_CRT="$SSL_DIR/root.crt"

SSL_V3_EXT="$SSL_DIR/v3.ext"

# Every key this script creates, and the digest every signature uses.
SSL_NEWKEY=(-newkey ec -pkeyopt ec_paramgen_curve:secp384r1)
SSL_DIGEST=-sha384

POSTGRES_CONF_FILE="$PGDATA/postgresql.conf"

# 2592000 seconds = 30 days. A certificate this close to its end is renewed.
SSL_RENEW_BEFORE_SECONDS=2592000

# A malformed day count must not stop the database: this script runs under
# wrapper.sh's set -e on every boot, so an exit here would crash-loop a
# healthy database. Bash arithmetic would turn a typo into a nonsense value
# and openssl into a cert that expires at birth (and a value of 0 is expired
# the moment it is written) — so WARN loudly and fall back to the default
# instead.
ssl_days() {
  local name="$1" default="$2" value
  value="${!name:-$default}"
  case "$value" in
    ''|0|*[!0-9]*)
      echo "init-ssl: $name='${!name}' is not a positive integer; using $default (a bad value must never stop certificate issuance)" >&2
      value="$default"
      ;;
  esac
  echo "$value"
}

SSL_CERT_DAYS_VALUE=$(ssl_days SSL_CERT_DAYS 820)
# The CA outlives the server certificate on purpose: every server
# certificate renewal inside the CA's lifetime keeps the CA, so a client's
# pinned root.crt stays valid across renewals. It is never shorter than the
# server certificate it signs.
SSL_CA_DAYS_VALUE=$(ssl_days SSL_CA_DAYS 3650)
if [ "$SSL_CA_DAYS_VALUE" -lt "$SSL_CERT_DAYS_VALUE" ]; then
  SSL_CA_DAYS_VALUE="$SSL_CERT_DAYS_VALUE"
fi

# root.key is owned by whoever created the CA: postgres at initdb, root when
# wrapper.sh did it. The initdb run (postgres) must still be able to sign
# with a CA that a previous boot created as root, so reach for sudo exactly
# when the key is not readable (sudoers allows openssl and chown).
ca_openssl() {
  if [ -r "$SSL_ROOT_KEY" ]; then
    openssl "$@"
  else
    sudo openssl "$@"
  fi
}

own_by_postgres() {
  chown postgres:postgres "$@" 2>/dev/null || sudo chown postgres:postgres "$@"
}

# ----- hostnames the server certificate must carry ---------------------------

# One "DNS:name" or "IP:address" entry per valid input, nothing for an
# invalid one. Anything openssl would choke on is dropped here with a
# warning: a bad name in a variable must cost that name, never the boot.
san_entry() {
  local raw="$1" name
  name=$(printf '%s' "$raw" | tr 'A-Z' 'a-z')
  [ -n "$name" ] || return 0
  if printf '%s' "$name" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
    local octet valid=1 IFS=.
    for octet in $name; do
      [ "$octet" -le 255 ] || valid=0
    done
    if [ "$valid" = 1 ]; then echo "IP:$name"; return 0; fi
  elif printf '%s' "$name" | grep -Eq '^[0-9a-f:]*:[0-9a-f:]*$'; then
    echo "IP:$name"; return 0
  elif [ "${#name}" -le 253 ] \
    && printf '%s' "$name" | grep -Eq '^(\*\.)?([a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?\.)*[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?$'; then
    echo "DNS:$name"; return 0
  fi
  echo "init-ssl: ignoring '$raw': not a hostname or IP address a certificate can carry" >&2
}

# The platform names: always present, never optional.
#   localhost                 - connections from inside the container
#   RAILWAY_PRIVATE_DOMAIN    - other services on the private network
#   RAILWAY_TCP_PROXY_DOMAIN  - clients on the public internet. The TCP proxy
#                               forwards bytes untouched, so the client's TLS
#                               session ends HERE and this certificate is the
#                               one it verifies.
ssl_base_sans() {
  echo "DNS:localhost"
  san_entry "${RAILWAY_PRIVATE_DOMAIN:-}"
  san_entry "${RAILWAY_TCP_PROXY_DOMAIN:-}"
}

# SSL_CERT_EXTRA_SANS: comma- or space-separated extra names, for hostnames
# the platform does not inject (a second TCP proxy, a name in front of the
# service).
ssl_extra_sans() {
  local item
  for item in $(printf '%s' "${SSL_CERT_EXTRA_SANS:-}" | tr ',' ' '); do
    san_entry "$item"
  done
}

# Sorted, de-duplicated, comma-joined: the form both the wanted list and the
# list read back from a certificate are compared in.
normalize_sans() {
  LC_ALL=C sort -u | paste -sd, -
}

# The SAN list of a certificate, normalized. openssl prints "IP Address:" and
# expands IPv6; map both back to what san_entry writes.
cert_sans() {
  openssl x509 -noout -ext subjectAltName -in "$1" 2>/dev/null \
    | tail -n +2 | tr ',' '\n' \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^IP Address:/IP:/' \
    | grep -E '^(DNS|IP):' \
    | tr 'A-Z' 'a-z' | sed -e 's/^dns:/DNS:/' -e 's/^ip:/IP:/' \
    | normalize_sans
}

SSL_BASE_SANS=$(ssl_base_sans | normalize_sans)
SSL_WANTED_SANS=$( (ssl_base_sans; ssl_extra_sans) | normalize_sans)

# ----- the CA ----------------------------------------------------------------

ca_is_usable() {
  [ -s "$SSL_ROOT_CRT" ] && [ -s "$SSL_ROOT_KEY" ] || return 1
  openssl x509 -checkend "$SSL_RENEW_BEFORE_SECONDS" -noout -in "$SSL_ROOT_CRT" >/dev/null 2>&1 || return 1
  # A CA whose key does not belong to its certificate (a torn write, a file
  # restored from another copy) signs certificates no client can verify.
  local cert_pub key_pub
  cert_pub=$(openssl x509 -noout -pubkey -in "$SSL_ROOT_CRT" 2>/dev/null) || return 1
  key_pub=$(ca_openssl pkey -pubout -in "$SSL_ROOT_KEY" 2>/dev/null) || return 1
  [ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ]
}

generate_ca() {
  # Generate self-signed 509v3 certificates
  # ref: https://www.postgresql.org/docs/16/ssl-tcp.html#SSL-CERTIFICATE-CREATION
  rm -f "$SSL_ROOT_CRT" "$SSL_ROOT_KEY"
  openssl req -new -x509 "${SSL_NEWKEY[@]}" "$SSL_DIGEST" -days "$SSL_CA_DAYS_VALUE" -nodes -text -out "$SSL_ROOT_CRT" -keyout "$SSL_ROOT_KEY" -subj "/CN=root-ca" \
    -addext "keyUsage = critical, keyCertSign, cRLSign"
  chmod 600 "$SSL_ROOT_KEY"
  chmod 644 "$SSL_ROOT_CRT"
}

# ----- a chain this script did not issue -------------------------------------

# An operator can replace root.crt, server.crt and server.key with a chain
# from their own CA. The private key of that CA is not on the server, and
# should not be, so this script cannot sign anything under it: all it could
# do is replace the three files, and with them what the operator's clients
# verify. Such a chain is left alone for as long as it works.
#
# Whose CA it is shows in its name: every version of this script names its
# own CA exactly CN=root-ca. A CA with that name and no usable key is this
# script's own, damaged, and is replaced as before.
ca_is_ours() {
  [ "$(openssl x509 -noout -subject -nameopt RFC2253 -in "$SSL_ROOT_CRT" 2>/dev/null)" = "subject=CN=root-ca" ]
}

operator_chain_works() {
  [ -s "$SSL_ROOT_CRT" ] && [ -s "$SSL_SERVER_CRT" ] && [ -s "$SSL_SERVER_KEY" ] || return 1
  openssl x509 -noout -in "$SSL_ROOT_CRT" >/dev/null 2>&1 || return 1
  ! ca_is_ours || return 1
  openssl x509 -checkend "$SSL_RENEW_BEFORE_SECONDS" -noout -in "$SSL_SERVER_CRT" >/dev/null 2>&1 || return 1
  # server.crt may carry intermediate certificates after the server's own.
  openssl verify -CAfile "$SSL_ROOT_CRT" -untrusted "$SSL_SERVER_CRT" "$SSL_SERVER_CRT" >/dev/null 2>&1 || return 1
  local cert_pub key_pub
  cert_pub=$(openssl x509 -noout -pubkey -in "$SSL_SERVER_CRT" 2>/dev/null) || return 1
  key_pub=$(openssl pkey -pubout -in "$SSL_SERVER_KEY" 2>/dev/null) || return 1
  [ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ]
}

# ----- the server certificate ------------------------------------------------

# Empty when the certificate on disk is the one this boot would issue;
# otherwise the reason it has to be issued again.
server_cert_problem() {
  if ! [ -s "$SSL_SERVER_CRT" ] || ! [ -s "$SSL_SERVER_KEY" ]; then
    echo "it is absent or incomplete"; return 0
  fi
  if ! openssl x509 -checkend "$SSL_RENEW_BEFORE_SECONDS" -noout -in "$SSL_SERVER_CRT" >/dev/null 2>&1; then
    echo "it is unreadable or expires within 30 days"; return 0
  fi
  if ! openssl verify -CAfile "$SSL_ROOT_CRT" "$SSL_SERVER_CRT" >/dev/null 2>&1; then
    echo "it is not signed by the CA on this volume"; return 0
  fi
  local cert_pub key_pub
  cert_pub=$(openssl x509 -noout -pubkey -in "$SSL_SERVER_CRT" 2>/dev/null) || true
  key_pub=$(openssl pkey -pubout -in "$SSL_SERVER_KEY" 2>/dev/null) || true
  if [ -z "$cert_pub" ] || [ "$cert_pub" != "$key_pub" ]; then
    echo "its private key does not belong to it"; return 0
  fi
  # Certificates issued by earlier versions of this script are marked as a CA
  # themselves. Verifiers that follow RFC 5280 strictly (rustls, used by most
  # Rust clients) refuse a CA certificate presented as a server's own.
  if openssl x509 -noout -ext basicConstraints -in "$SSL_SERVER_CRT" 2>/dev/null | grep -q "CA:TRUE"; then
    echo "it is marked as a CA, which strict clients refuse in a server certificate"; return 0
  fi
  # Certificates issued by earlier versions of this script have an RSA-2048
  # key. Re-issuing under the same CA keeps every client that pins root.crt.
  local text
  text=$(openssl x509 -noout -text -in "$SSL_SERVER_CRT" 2>/dev/null) || true
  case "$text" in
    *"ASN1 OID: secp384r1"*) ;;
    *) echo "its key is not ECDSA P-384"; return 0 ;;
  esac
  local have
  have=$(cert_sans "$SSL_SERVER_CRT")
  if [ "$have" != "$SSL_WANTED_SANS" ]; then
    echo "it names [$have] and this service is reached as [$SSL_WANTED_SANS]"; return 0
  fi
  return 0
}

sign_server_cert() {
  local sans="$1"
  cat >| "$SSL_V3_EXT" <<EOF
[v3_req]
authorityKeyIdentifier = keyid, issuer
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = ${sans}
EOF
  # -CAcreateserial only CREATES the serial file when absent — a present-but-torn
  # root.srl (e.g. a volume restored from a snapshot that caught a cert write
  # before it synced; 2026-08-22: a rehearsal copy crash-looped on
  # "Unable to load number from .../root.srl ... a2i_ASN1_INTEGER:short line")
  # makes openssl fail and, under set -e, kills the whole boot. A fresh random
  # serial is always correct for a certificate that is being re-signed.
  rm -f "$SSL_DIR/root.srl"
  ca_openssl x509 -req "$SSL_DIGEST" -in "$SSL_SERVER_CSR" -extfile "$SSL_V3_EXT" -extensions v3_req -text \
    -days "$SSL_CERT_DAYS_VALUE" -CA "$SSL_ROOT_CRT" -CAkey "$SSL_ROOT_KEY" -CAcreateserial \
    -out "$SSL_SERVER_CRT.new"
}

issue_server_cert() {
  # The key and the request are written beside the live files and moved into
  # place only once the certificate is signed: a boot killed mid-way leaves
  # the previous pair intact, or a pair server_cert_problem rejects.
  rm -f "$SSL_SERVER_KEY.new" "$SSL_SERVER_CRT.new" "$SSL_SERVER_CSR"
  openssl req -new "${SSL_NEWKEY[@]}" "$SSL_DIGEST" -nodes -text -out "$SSL_SERVER_CSR" -keyout "$SSL_SERVER_KEY.new" -subj "/CN=localhost"
  chmod 600 "$SSL_SERVER_KEY.new"

  if ! sign_server_cert "$SSL_WANTED_SANS"; then
    if [ "$SSL_WANTED_SANS" = "$SSL_BASE_SANS" ]; then
      return 1
    fi
    # SSL_CERT_EXTRA_SANS passed the shape check and openssl still refused
    # it. The database must come up: issue for the platform names alone. The
    # next boot tries the full list again and lands here again, until the
    # variable is fixed.
    echo "init-ssl: openssl refused SSL_CERT_EXTRA_SANS='${SSL_CERT_EXTRA_SANS:-}'; issuing the certificate for [$SSL_BASE_SANS] only" >&2
    sign_server_cert "$SSL_BASE_SANS"
  fi

  own_by_postgres "$SSL_SERVER_KEY.new" "$SSL_SERVER_CRT.new"
  mv -f "$SSL_SERVER_KEY.new" "$SSL_SERVER_KEY"
  mv -f "$SSL_SERVER_CRT.new" "$SSL_SERVER_CRT"
}

# ----- main ------------------------------------------------------------------

# Use sudo to create the directory as root
sudo mkdir -p "$SSL_DIR"

# Use sudo to change ownership as root. The directory belongs to postgres, so
# either user this script runs as (postgres at initdb, root from wrapper.sh)
# can replace any file in it, whoever owns the file.
sudo chown postgres:postgres "$SSL_DIR"

SSL_WROTE=0
SSL_OPERATOR_CHAIN=0

if ca_is_usable; then
  :
elif operator_chain_works; then
  SSL_OPERATOR_CHAIN=1
else
  if [ -e "$SSL_ROOT_CRT" ]; then
    echo "init-ssl: the CA in $SSL_DIR is damaged or expires within 30 days; generating a NEW CA. Clients that verify the server (sslmode=verify-ca or verify-full) must replace their copy of root.crt."
  else
    echo "init-ssl: no CA in $SSL_DIR; generating one"
  fi
  generate_ca
  SSL_WROTE=1
fi

if [ "$SSL_OPERATOR_CHAIN" = 1 ]; then
  echo "init-ssl: the certificates in $SSL_DIR come from a CA this image did not create and has no key for; keeping them as they are. The names in the server certificate are not managed here. Once it is within 30 days of its end, or stops verifying against root.crt, all three files are replaced by a CA and a certificate of this image."
else
  SSL_SERVER_PROBLEM=$(server_cert_problem)
  if [ -n "$SSL_SERVER_PROBLEM" ]; then
    echo "init-ssl: issuing the server certificate ($SSL_SERVER_PROBLEM); signing it with the CA already in $SSL_DIR"
    issue_server_cert
    SSL_WROTE=1
  else
    echo "init-ssl: certificates in $SSL_DIR are valid for [$SSL_WANTED_SANS]; keeping them"
  fi
fi

if [ "$SSL_WROTE" = 1 ]; then
  # Flush the freshly written certs to disk: a snapshot taken moments after this
  # boot (upgrade rehearsals snapshot the live volume; users take backups) must
  # capture a complete certs/ dir, not a torn one.
  sync "$SSL_DIR"/* "$SSL_DIR" 2>/dev/null || sync
fi

# The CA is public: it is what a client needs to verify this server. Print
# its fingerprint on every boot so a copy fetched over the network can be
# checked against the deploy logs (see README "Verifying the server").
SSL_CA_FINGERPRINT=$(openssl x509 -noout -fingerprint -sha256 -in "$SSL_ROOT_CRT" 2>/dev/null | cut -d= -f2)
echo "init-ssl: CA certificate $SSL_ROOT_CRT sha256 fingerprint ${SSL_CA_FINGERPRINT:-unknown}; server certificate valid for [$(cert_sans "$SSL_SERVER_CRT")]"

# ----- TLS key exchange groups (PostgreSQL 18 and newer) ---------------------
#
# Traffic recorded today can be decrypted later by whoever breaks the key
# exchange, and a quantum computer breaks every classical one. PostgreSQL 18
# takes a list of groups (ssl_groups) and the image's OpenSSL has the hybrid
# hybrids, so offer them first: a client that knows one gets it (the "/"
# makes the server ask for it even when the client's first key share is a
# classical one), and every other client keeps a classical group.
#   X25519MLKEM768      - what OpenSSL 3.5, Go, Chrome and Firefox offer.
#   SecP384r1MLKEM1024  - P-384 + ML-KEM-1024, the CNSA 2.0 sizes (NSA,
#                         "Immediate Actions to Push Toward Post-Quantum").
#   secp384r1           - CNSA 1.0, for a classical client that offers it.
# X25519 and P-256 stay last: refusing them would refuse clients.
#
# PostgreSQL 17 and older cannot offer a hybrid: ssl_ecdh_curve takes one
# named elliptic curve. They keep P-256 unless SSL_GROUPS names a single
# curve (SSL_GROUPS=secp384r1 for CNSA 1.0), which then becomes
# ssl_ecdh_curve. That is opt-in because one curve refuses every client
# that does not offer it.
#
# SSL_GROUPS replaces the list (SSL_GROUPS=X25519:prime256v1 is the old
# behaviour). The line is rewritten on every boot to match; a line of the
# operator's own for the same setting in postgresql.conf, or ALTER SYSTEM,
# wins.
SSL_GROUPS_DEFAULT="X25519MLKEM768:SecP384r1MLKEM1024/X25519:secp384r1:prime256v1"
SSL_GROUPS_MARK="# set by init-ssl.sh"

# Would this OpenSSL accept the list? Postgres refuses to START on a list its
# OpenSSL rejects, so nothing is written without asking first. s_client hands
# -groups to the same parser Postgres hands ssl_groups to, and reports a bad
# list before it dials anything (the socket path does not exist).
#
# Two forms OpenSSL accepts are refused here: "?name" (skip a group this
# OpenSSL lacks) and "-name" (remove a group). Either can leave the server
# with no group at all, and Postgres then starts and fails every TLS
# handshake.
ssl_groups_accepted() {
  local out
  case "$1" in
    ""|*[!A-Za-z0-9_:/*.-]*) return 1 ;;
  esac
  case ":${1//\*/}" in
    *[:/]-*) return 1 ;;
  esac
  out=$(openssl s_client -groups "$1" -unix /nonexistent </dev/null 2>&1) || true
  case "$out" in
    *SSL_CONF_cmd*|*"nknown option"*|"") return 1 ;;
  esac
  return 0
}

# Is this a curve PostgreSQL 17 and older can take as ssl_ecdh_curve? They
# look the name up as an OpenSSL object short name and build an EC key from
# it, and refuse to START on anything else. A TLS group that is not an
# elliptic curve (X25519, X25519MLKEM768, ffdhe2048) fails there, and so does
# another spelling of one (P-384, SECP384R1), although s_client -groups takes
# them all. "ecparam -list_curves" prints exactly the names that pass.
ssl_curve_accepted() {
  ssl_groups_accepted "$1" || return 1
  openssl ecparam -list_curves 2>/dev/null \
    | awk -F: -v name="$1" '{ gsub(/[[:space:]]/, "", $1); if ($1 == name) found = 1 } END { exit !found }'
}

# "<setting> <value>" for postgresql.conf; empty for "leave it alone".
ssl_groups_wanted() {
  local major
  major=$(cat "$PGDATA/PG_VERSION" 2>/dev/null) || return 0
  case "$major" in
    ""|*[!0-9]*) return 0 ;;
  esac
  if [ "$major" -lt 18 ]; then
    [ -n "${SSL_GROUPS:-}" ] || return 0
    case "$SSL_GROUPS" in
      *[:/,]*)
        echo "init-ssl: ignoring SSL_GROUPS='$SSL_GROUPS': PostgreSQL $major takes one curve (ssl_ecdh_curve)" >&2
        return 0 ;;
    esac
    if ssl_curve_accepted "$SSL_GROUPS"; then
      echo "ssl_ecdh_curve $SSL_GROUPS"
    else
      echo "init-ssl: ignoring SSL_GROUPS='$SSL_GROUPS': not an elliptic curve PostgreSQL $major can take as ssl_ecdh_curve, such as secp384r1 (a bad value must never stop the database)" >&2
    fi
    return 0
  fi
  if [ -n "${SSL_GROUPS:-}" ]; then
    if ssl_groups_accepted "$SSL_GROUPS"; then
      echo "ssl_groups $SSL_GROUPS"
      return 0
    fi
    echo "init-ssl: ignoring SSL_GROUPS='$SSL_GROUPS': not a group list this image can use (unknown to its OpenSSL, or a ?name or -name entry that could leave no group); using the default (a bad value must never stop the database)" >&2
  fi
  if ssl_groups_accepted "$SSL_GROUPS_DEFAULT"; then
    echo "ssl_groups $SSL_GROUPS_DEFAULT"
  fi
  return 0
}

apply_ssl_groups() {
  [ -f "$POSTGRES_CONF_FILE" ] || return 0
  local wanted setting line managed others tmp
  wanted=$(ssl_groups_wanted)
  setting="${wanted%% *}"
  wanted="${wanted#* }"
  managed=$(grep -F "$SSL_GROUPS_MARK" "$POSTGRES_CONF_FILE" 2>/dev/null || true)
  # A line for the same setting that is not ours is the operator's decision.
  # Postgres reads parameter names in any case and the "=" as optional, and
  # PostgreSQL 18 reads ssl_ecdh_curve as another name for ssl_groups.
  # (No pipe into grep -q: see preload_has in wrapper.sh.)
  others=$(grep -vF "$SSL_GROUPS_MARK" "$POSTGRES_CONF_FILE" 2>/dev/null || true)
  local names="$setting"
  if [ "$setting" = ssl_groups ]; then
    names="ssl_groups|ssl_ecdh_curve"
  fi
  if [ -n "$setting" ] && grep -iE "^[[:space:]]*($names)([[:space:]]|=)" <<<"$others" >/dev/null; then
    setting=""
  fi
  line=""
  if [ -n "$setting" ]; then
    line="$setting = '$wanted' $SSL_GROUPS_MARK"
  fi
  [ "$managed" = "$line" ] && return 0

  if [ -z "$managed" ]; then
    # A file that does not end in a newline would glue our line to its last.
    if [ -n "$(tail -c 1 "$POSTGRES_CONF_FILE")" ]; then
      echo >> "$POSTGRES_CONF_FILE"
    fi
    echo "$line" >> "$POSTGRES_CONF_FILE"
  else
    # Replace our line through a rename: an in-place rewrite that is cut
    # short would leave a truncated postgresql.conf.
    tmp="$POSTGRES_CONF_FILE.init-ssl.tmp"
    (umask 077; grep -vF "$SSL_GROUPS_MARK" "$POSTGRES_CONF_FILE" > "$tmp") || true
    if [ -n "$line" ]; then
      echo "$line" >> "$tmp"
    fi
    chown --reference="$POSTGRES_CONF_FILE" "$tmp" 2>/dev/null || true
    chmod --reference="$POSTGRES_CONF_FILE" "$tmp" 2>/dev/null || true
    sync "$tmp"
    mv -f "$tmp" "$POSTGRES_CONF_FILE"
  fi
  # Same torn-tail-on-snapshot hazard as the ssl block below.
  sync "$POSTGRES_CONF_FILE"
  if [ -n "$line" ]; then
    echo "init-ssl: TLS key exchange in postgresql.conf: $setting = '$wanted'"
  else
    echo "init-ssl: removed the image's TLS key exchange line from postgresql.conf"
  fi
}

apply_ssl_groups

if [ "${INIT_SSL_CERTS_ONLY:-}" = "1" ]; then
  exit 0
fi

# PostgreSQL configuration, enable ssl and set paths to certificate files.
# Guarded so a re-execution does not append a second copy of the block, and
# skipped while the data directory has no postgresql.conf yet (wrapper.sh runs
# this before initdb or a restore has filled it: creating the file there would
# make initdb refuse the directory as non-empty).
if [ -f "$POSTGRES_CONF_FILE" ]; then
  if ! grep -q "^ssl_cert_file = '$SSL_SERVER_CRT'" "$POSTGRES_CONF_FILE" 2>/dev/null; then
    cat >> "$POSTGRES_CONF_FILE" <<EOF
ssl = on
ssl_cert_file = '$SSL_SERVER_CRT'
ssl_key_file = '$SSL_SERVER_KEY'
ssl_ca_file = '$SSL_ROOT_CRT'
shared_preload_libraries = 'pg_stat_statements,pgaudit,pg_cron'
EOF
  fi
  # Flush the ssl append to disk. postgresql.conf is parsed at every boot but
  # written only here; nothing else ever fsyncs it. A block-level volume
  # snapshot taken before the page cache flushes the append captures the new
  # file size with zeroed data blocks, and a copy restored from that snapshot
  # fails to boot on the torn file.
  sync "$POSTGRES_CONF_FILE"
fi
