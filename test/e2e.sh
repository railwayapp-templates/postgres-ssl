#!/usr/bin/env bash
# test/e2e.sh — end-to-end test harness for the pgBackRest archive + PITR flow.
#
# Spins up a local MinIO bucket, builds the postgres-ssl-pitr image for a
# single PG version (default 17, override with PG_VERSION=18 etc.), and
# walks every assertion in the PR test plan in sequence. Each assertion is
# a `t_*` function; failure aborts the run and dumps the relevant container
# logs. Final exit code is the count of failed tests.
#
# Run: ./test/e2e.sh
# Or:  PG_VERSION=18 ./test/e2e.sh
# Or:  ./test/e2e.sh t_vanilla_boot t_pitr_happy_path   # subset
#
# Designed for a single-host docker daemon. Tests share a docker network
# (pgssl-test-net) and a MinIO instance; volumes are scoped per test. The
# bucket is wiped between tests that need a clean archive state.

set -uo pipefail

PG_VERSION="${PG_VERSION:-17}"
IMAGE="postgres-ssl-pitr:${PG_VERSION}"
NET="pgssl-test-net"
MINIO="minio-test"
MINIO_IMAGE="postgres-ssl-test-minio:local"
MINIO_USER="minioadmin"
MINIO_PASS="minioadmin123"
BUCKET="pgbackrest"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DOCKERFILE="${REPO_ROOT}/Dockerfile.${PG_VERSION}"

# Major-upgrade re-anchor tests: $PG_VERSION is the TARGET major (so they use
# the suite's own $IMAGE for the upgraded side) and one major below is the
# source. Those tests use the Railway data layout — PGDATA a subdirectory of
# the volume — because upgrade-job.sh refuses a PGDATA that IS the volume root
# (--link needs a sibling directory on the same filesystem). Every other test
# in this file leaves PGDATA at the image default, which is the volume root.
UPG_FROM_VERSION="${UPG_FROM_VERSION:-$((PG_VERSION - 1))}"
UPG_FROM_IMAGE="postgres-ssl-pitr:${UPG_FROM_VERSION}"
UPG_JOB_IMAGE="postgres-upgrade-e2e:${UPG_FROM_VERSION}-${PG_VERSION}"
PGDATA_IN_VOLUME="/var/lib/postgresql/data/pgdata"
UPGRADE_MARKER_IN_VOLUME="/var/lib/postgresql/data/.railway-major-upgrade.json"

PASS=0
FAIL=0
FAILED_TESTS=()

# ----- color / log helpers ---------------------------------------------------
if [ -t 1 ]; then
  R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; B=$'\033[36m'; N=$'\033[0m'
else
  R=""; G=""; Y=""; B=""; N=""
fi
log()  { echo "${B}==>${N} $*"; }
ok()   { echo "${G}PASS${N} $*"; PASS=$((PASS+1)); }
ko()   { echo "${R}FAIL${N} $*"; FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); }
note() { echo "  ${Y}note:${N} $*"; }

# Capture failure detail; called from `assert_*` helpers.
fail_dump() {
  local label="$1"; shift
  echo "${R}--- failure detail (${label}) ---${N}" >&2
  for c in "$@"; do
    if docker ps -a --format '{{.Names}}' | grep "^${c}$" >/dev/null; then
      local cstate
      cstate=$(docker inspect -f 'status={{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}}' "$c" 2>/dev/null)
      echo "${R}--- docker logs ${c} ($cstate) (last 60) ---${N}" >&2
      docker logs --tail 60 "$c" 2>&1 | sed 's/^/    /' >&2
    else
      echo "${R}--- container ${c} not found in 'docker ps -a' (already removed?) ---${N}" >&2
    fi
  done
}

# ----- assertion helpers -----------------------------------------------------
assert_eq() {
  local actual="$1" expected="$2" msg="$3"
  if [ "$actual" = "$expected" ]; then return 0; fi
  echo "  expected: $expected"
  echo "  actual:   $actual"
  echo "  msg:      $msg"
  return 1
}

assert_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if echo "$haystack" | grep -F -- "$needle" >/dev/null; then return 0; fi
  echo "  expected to contain: $needle"
  echo "  actual:              $haystack"
  echo "  msg:                 $msg"
  return 1
}

assert_file_absent() {
  local container="$1" path="$2" msg="$3"
  if docker exec "$container" test ! -e "$path"; then return 0; fi
  echo "  expected absent: $path"
  echo "  msg:             $msg"
  return 1
}

assert_file_present() {
  local container="$1" path="$2" msg="$3"
  if docker exec "$container" test -e "$path"; then return 0; fi
  echo "  expected present: $path"
  echo "  msg:              $msg"
  return 1
}

# Every container gets PGDATA at the volume root unless the test says
# otherwise (a later -e PGDATA=... wins). That is what the tests that leave
# PGDATA alone have always meant, and what the PostgreSQL 17 and older base
# images default to. PostgreSQL 18's base image moved its default to
# /var/lib/postgresql/18/docker, outside the volume, where wrapper.sh refuses
# to boot: without this, no test that leaves PGDATA alone can run on 18.
docker() {
  if [ "${1:-}" = run ]; then
    shift
    command docker run -e "PGDATA=/var/lib/postgresql/data" "$@"
  else
    command docker "$@"
  fi
}

# ----- environment management ------------------------------------------------
ensure_image() {
  if docker image inspect "$IMAGE" >/dev/null 2>&1; then
    log "image $IMAGE already built"
    return
  fi
  log "building $IMAGE from $DOCKERFILE"
  docker build -q -f "$DOCKERFILE" -t "$IMAGE" "$REPO_ROOT" >/dev/null
}

# Rebuild $IMAGE unconditionally. ensure_image above skips the build when the
# tag already exists, which silently tests a stale copy of wrapper.sh /
# pgbackrest-init.sh / the watcher — those are COPY'd in, so the tag says
# nothing about which version of them the image holds. Tests that assert on
# entrypoint behavior call this instead. Docker's layer cache keeps the repeat
# cheap: only the COPY layers re-run.
rebuild_image() {
  log "rebuilding $IMAGE from $DOCKERFILE"
  docker build -q -f "$DOCKERFILE" -t "$IMAGE" "$REPO_ROOT" >/dev/null
}

# Images for the major-upgrade re-anchor tests: the source major's runtime image
# and the dual-binary job image, plus the rebuild above. Always builds, for the
# same reason — upgrade-job.sh is COPY'd into the job image.
ensure_upgrade_images() {
  rebuild_image || return 1
  log "building $UPG_FROM_IMAGE (upgrade source major)"
  docker build -q -f "${REPO_ROOT}/Dockerfile.${UPG_FROM_VERSION}" \
    -t "$UPG_FROM_IMAGE" "$REPO_ROOT" >/dev/null || return 1
  log "building $UPG_JOB_IMAGE"
  docker build -q -f "${REPO_ROOT}/Dockerfile.upgrade" \
    --build-arg "FROM_VERSION=${UPG_FROM_VERSION}" \
    --build-arg "TO_VERSION=${PG_VERSION}" \
    -t "$UPG_JOB_IMAGE" "$REPO_ROOT" >/dev/null || return 1
}

ensure_network() {
  docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null
}

ensure_minio() {
  log "building test MinIO server and client"
  docker build -q -f "$REPO_ROOT/test/Dockerfile.minio" \
    -t "$MINIO_IMAGE" "$REPO_ROOT/test" >/dev/null || exit 1
  if docker ps --format '{{.Names}}' | grep "^${MINIO}$" >/dev/null; then
    return
  fi
  log "starting MinIO"
  docker rm -f "$MINIO" >/dev/null 2>&1 || true
  docker volume rm minio-test-data >/dev/null 2>&1 || true
  docker volume create minio-test-data >/dev/null
  docker run -d --name "$MINIO" --network "$NET" \
    -e "MINIO_ROOT_USER=$MINIO_USER" \
    -e "MINIO_ROOT_PASSWORD=$MINIO_PASS" \
    -v minio-test-data:/data \
    "$MINIO_IMAGE" server /data >/dev/null || exit 1
  # wait for ready
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if docker run --rm --network "$NET" --entrypoint /bin/sh "$MINIO_IMAGE" -c \
       "mc alias set local http://${MINIO}:9000 ${MINIO_USER} ${MINIO_PASS}" >/dev/null 2>&1; then
      return
    fi
    sleep 1
  done
  echo "MinIO failed to come up" >&2
  exit 1
}

mc() {
  docker run --rm --network "$NET" --entrypoint /bin/sh "$MINIO_IMAGE" -c "
    mc alias set local http://${MINIO}:9000 ${MINIO_USER} ${MINIO_PASS} >/dev/null
    $*
  "
}

reset_bucket() {
  mc "mc rm -r --force local/${BUCKET} >/dev/null 2>&1; mc mb -p local/${BUCKET} >/dev/null"
}

# Run a one-off pgbackrest restore into a target volume. Bypasses the
# wrapper, simulating an externally-staged volume that the wrapper later
# boots into. --recovery-option pins the restore_command in postgresql.auto.conf
# to the recovery conf the wrapper re-renders on every boot — without that,
# archive-get during recovery would fall back to env vars that no longer
# exist (the wrapper stopped exporting PGBACKREST_REPO*_*).
#
# Caller's container sets WAL_RECOVER_FROM_* + POSTGRES_RECOVERY_TARGET_TIME,
# and configure_pgbackrest_recovery writes conf.d/pgbackrest-recovery.conf
# with the recovery_target params plus its own restore_command. Postgres
# loads conf.d before auto.conf, so auto.conf's restore_command wins — both
# are equivalent (--config=...recovery-source.conf), so they can coexist
# without conflict.
pgbackrest_restore_into() {
  local vol="$1" path="${2:-/pgbackrest}"
  docker run --rm --network "$NET" \
    -e "PGBACKREST_REPO1_S3_BUCKET=$BUCKET" \
    -e "PGBACKREST_REPO1_S3_ENDPOINT=http://${MINIO}:9000" \
    -e "PGBACKREST_REPO1_S3_REGION=us-east-1" \
    -e "PGBACKREST_REPO1_S3_KEY=$MINIO_USER" \
    -e "PGBACKREST_REPO1_S3_KEY_SECRET=$MINIO_PASS" \
    -e "PGBACKREST_REPO1_S3_URI_STYLE=path" \
    -e "PGBACKREST_REPO1_PATH=$path" \
    -e "PGBACKREST_REPO1_TYPE=s3" \
    -v "$vol:/var/lib/postgresql/data" \
    --entrypoint /bin/bash \
    "$IMAGE" \
    -c 'set -e
chown -R postgres:postgres /var/lib/postgresql/data
chmod 0700 /var/lib/postgresql/data
gosu postgres pgbackrest --stanza=main --pg1-path=/var/lib/postgresql/data \
  --recovery-option=restore_command="pgbackrest --config=/etc/pgbackrest/pgbackrest-recovery-source.conf --stanza=main archive-get %f %p" \
  restore' \
    >/dev/null 2>&1
}

# Use fast checkpoints in timing-sensitive tests; the config-default and
# override precedence are checked in t_watcher_initial_full.
# Common runner for an archiving service. All test containers carry the
# postgres-ssl-e2e=1 label so the trap can find and clean them up.
#
# Defaults to the suite's own $IMAGE. Prefix a call with
# `ARCHIVING_PG_IMAGE=<image>` to boot a different major against the same
# bucket — the major-upgrade re-anchor tests need both sides of a version pair.
# A prefix assignment on a bash function call is scoped to that call, so the
# override cannot leak into later ones.
run_archiving_pg() {
  local name="$1" vol="$2"; shift 2
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e "POSTGRES_PASSWORD=test" \
    -e "WAL_ARCHIVE_BUCKET=$BUCKET" \
    -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
    -e "WAL_ARCHIVE_REGION=us-east-1" \
    -e "WAL_ARCHIVE_KEY=$MINIO_USER" \
    -e "WAL_ARCHIVE_SECRET=$MINIO_PASS" \
    -e "WAL_ARCHIVE_PATH=/pgbackrest" \
    -e "PGBACKREST_REPO1_S3_URI_STYLE=path" \
    -e "PGBACKREST_START_FAST=y" \
    "$@" \
    -v "$vol:/var/lib/postgresql/data" \
    "${ARCHIVING_PG_IMAGE:-$IMAGE}" >/dev/null
}

# Wait for the FINAL postgres to accept connections — never the temporary
# postmaster docker-entrypoint starts during initdb. That temp server is
# launched with listen_addresses='' (Unix socket only), so a socket-based
# pg_isready happily matches it and then the next psql lands in the
# shutdown gap ("No such file or directory" / "shutting down"). TCP to
# 127.0.0.1 only answers for the real server the CMD starts with
# listen_addresses=*. Same discriminator as bootstrap_pgbackrest_stanza
# in wrapper.sh and wait_for_pg in e2e-upgrade.sh.
#
# PGHOSTADDR/PGHOST are cleared for the probe: libpq lets PGHOSTADDR
# override even an explicit -h, so a container started with a bogus
# PGHOSTADDR (t_archiving_boot_survives_pghostaddr shape) would otherwise
# make this helper always fail. Clearing them only affects the exec'd
# probe process, not the container's env.
#
# 120 s default — restored clusters need pgbackrest's archive-get to
# fetch + apply each WAL segment during recovery, which adds tens of
# seconds under suite-load. 60 s was the original vanilla-boot ceiling
# and was tight even there; the bump is harmless for fast paths and
# load-bearing for restore + recovery paths.
wait_for_pg() {
  local container="$1" deadline=$(($(date +%s) + 120))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if docker exec -e PGHOSTADDR= -e PGHOST= "$container" \
         pg_isready -q -h 127.0.0.1 -p 5432 -U postgres 2>/dev/null; then
      return 0
    fi
    # Bail early if the container has exited — no point polling a dead
    # postmaster, and we want the test to fail-fast with an actionable
    # log dump rather than burning the whole timeout.
    local status
    status=$(docker inspect -f '{{.State.Status}}' "$container" 2>/dev/null || echo "")
    if [ "$status" = "exited" ]; then
      return 1
    fi
    sleep 1
  done
  return 1
}

# Wait for the cluster to finish recovery and promote (i.e.
# pg_is_in_recovery() returns 'f'). On PITR replay paths the image stages
# hot_standby=off, so pg_isready / wait_for_pg now fails until the promote
# ("the database system is starting up") and implicitly waits it out — but
# keep using this helper after wait_for_pg in tests that depend on the
# cluster being fully promoted (e.g. a second boot must NOT re-stage
# recovery): it asserts the promoted state EXPLICITLY, covers recovery
# paths that don't stage hot_standby=off (crash recovery, standby.signal),
# and doesn't depend on the staging being in place.
wait_for_promoted() {
  local container="$1" deadline=$(($(date +%s) + 120))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local in_rec
    in_rec=$(docker exec "$container" psql -U postgres -At -c "SELECT pg_is_in_recovery()" 2>/dev/null || echo "?")
    [ "$in_rec" = "f" ] && return 0
    sleep 1
  done
  return 1
}

# Poll `docker logs` for a pattern rather than checking once. Guards against
# a real (if narrow) race: a container can flip to State.Status=exited a
# beat before the docker log driver has drained its last buffered stdout,
# so a single grep taken right after detecting "exited" can miss a line
# that's actually there — a moment later fail_dump's own `docker logs` call
# on the same container sees it fine. Tests that assert on a log message
# following an expected-exit should use this instead of a one-shot grep.
# True when the container's combined log matches. Captures the log first and
# greps the copy: `docker logs | grep -q` under `pipefail` reports 141 when
# grep exits on an early match and SIGPIPEs docker, so a line near the top of
# a long log reads as missing (see logs_on_stream). grep options pass through.
# Usage: logs_have <container> [grep options] <pattern>
logs_have() {
  local logs
  logs=$(docker logs "$1" 2>&1)
  shift
  grep -q "$@" <<<"$logs"
}

wait_for_log_line() {
  local container="$1" pattern="$2" timeout="${3:-10}"
  local deadline=$(($(date +%s) + timeout))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    logs_have "$container" -- "$pattern" && return 0
    sleep 0.5
  done
  return 1
}

# `docker logs` is the only place the container's stdout/stderr split
# survives outside a log pipeline: it writes the container's stdout to its
# own stdout and the container's stderr to its own stderr. The two helpers
# below let a test assert WHICH stream a line arrived on — the property a
# pipeline turns into that line's severity. Both avoid `docker logs | grep`:
# under `pipefail` a `grep -q` that exits on its first match SIGPIPEs the
# producer and the pipeline reports 141, so a real match reads as a miss.
logs_on_stream() {
  local container="$1" stream="$2"
  local prefix="/tmp/pgssl-logstream-${container}"
  docker logs "$container" >"${prefix}.out" 2>"${prefix}.err"
  if [ "$stream" = "stdout" ]; then cat "${prefix}.out"; else cat "${prefix}.err"; fi
  rm -f "${prefix}.out" "${prefix}.err"
}

# Stream-scoped wait_for_log_line — same log-driver drain race, so poll
# rather than checking once.
wait_for_log_line_on_stream() {
  local container="$1" pattern="$2" stream="$3" timeout="${4:-30}"
  local deadline=$(($(date +%s) + timeout))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if grep -qF -- "$pattern" <<<"$(logs_on_stream "$container" "$stream")"; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

cleanup_test_resources() {
  [ "${E2E_KEEP_CONTAINERS:-0}" = "1" ] && return 0
  docker rm -f $(docker ps -aq --filter "label=postgres-ssl-e2e=1") 2>/dev/null >/dev/null || true
  for v in $(docker volume ls -q --filter "label=postgres-ssl-e2e=1" 2>/dev/null); do
    docker volume rm "$v" >/dev/null 2>&1 || true
  done
}

# Spawn a per-test container with a tag so cleanup can find it.
spawn() {
  local name="$1" vol="$2"; shift 2
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" "$@" "$IMAGE" >/dev/null
}

new_volume() {
  local name="$1"
  # Stop anything holding the volume, then remove + recreate so the test
  # gets a guaranteed empty mount (a previous failed run could have left a
  # populated volume of the same name, and `docker volume create` is a
  # no-op on an existing volume).
  for c in $(docker ps -aq --filter "volume=$name" 2>/dev/null); do
    docker rm -f "$c" >/dev/null 2>&1 || true
  done
  docker volume rm "$name" >/dev/null 2>&1 || true
  docker volume create --label postgres-ssl-e2e=1 "$name" >/dev/null
  # Sanity check: the freshly-minted volume must be empty. If something
  # races, fail loudly rather than silently testing on populated state.
  local contents
  contents=$(docker run --rm -v "$name:/v" alpine sh -c 'ls -A /v' 2>/dev/null)
  if [ -n "$contents" ]; then
    echo "${R}new_volume: $name is not empty after recreate (contents: $contents)${N}" >&2
    exit 1
  fi
}

# ----- tests -----------------------------------------------------------------

t_vanilla_boot() {
  local name=t-vanilla-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_vanilla_boot "postgres did not start"; fail_dump t_vanilla_boot "$name"; return; }

  local archive_mode
  archive_mode=$(docker exec "$name" psql -U postgres -At -c "SHOW archive_mode")
  assert_eq "$archive_mode" "off" "archive_mode should be off when WAL_ARCHIVE_BUCKET unset" || { ko t_vanilla_boot ""; fail_dump t_vanilla_boot "$name"; return; }

  if docker exec "$name" test -d /var/lib/postgresql/data/conf.d; then
    ko t_vanilla_boot "conf.d/ should not exist"; return
  fi
  if docker exec "$name" test -d /var/lib/postgresql/data/pgbackrest-spool; then
    ko t_vanilla_boot "pgbackrest-spool/ should not exist"; return
  fi
  ok t_vanilla_boot
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# ----- certificates ----------------------------------------------------------
#
# The TCP proxy forwards bytes, so a client on the public internet ends its
# TLS session at postgres and verifies the certificate init-ssl.sh issued.
# These tests dial the server by the names Railway hands out (docker network
# aliases stand in for the private domain and the proxy domain) from a second
# container that holds nothing but a copy of root.crt.

SSL_CERTS_DIR=/var/lib/postgresql/data/certs
# The layout Railway's template runs: the data directory one level below the
# volume root, beside certs/.
SSL_PGDATA=/var/lib/postgresql/data/pgdata
SSL_PRIVATE_NAME=postgres.railway.internal
SSL_PROXY_NAME=hopper.proxy.rlwy.net

# ssl_boot <name> <vol> [docker run args...]: (re)create the server container
# on <vol>, answering to every name the tests dial.
ssl_boot() {
  local name="$1" vol="$2"; shift 2
  # Every server here answers to the same names, so a server left behind by
  # a failed test would share them with this one and take half the dials.
  docker rm -f $(docker ps -aq --filter "label=postgres-ssl-e2e-ssl=1") >/dev/null 2>&1 || true
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --label postgres-ssl-e2e-ssl=1 --network "$NET" \
    --network-alias "$SSL_PRIVATE_NAME" --network-alias "$SSL_PROXY_NAME" \
    --network-alias other.proxy.rlwy.net \
    -e POSTGRES_PASSWORD=test -e "PGDATA=$SSL_PGDATA" \
    -v "$vol:/var/lib/postgresql/data" \
    "$@" "$IMAGE" >/dev/null
  wait_for_pg "$name"
}

ssl_ca_pem() { docker exec "$1" cat "$SSL_CERTS_DIR/root.crt"; }
ssl_ca_fingerprint() {
  docker exec "$1" openssl x509 -noout -fingerprint -sha256 -in "$SSL_CERTS_DIR/root.crt" | cut -d= -f2
}
ssl_server_sans() {
  docker exec "$1" openssl x509 -noout -ext subjectAltName -in "$SSL_CERTS_DIR/server.crt" \
    | tail -n +2 | tr -d ' \n'
}

# ssl_key_sig <container> <file>: "<curve or rsa> <signature algorithm>".
ssl_key_sig() {
  docker exec "$1" openssl x509 -noout -text -in "$2" | awk '
    /Public Key Algorithm: rsaEncryption/ { k = "rsa" }
    /ASN1 OID:/ { k = $3 }
    /Signature Algorithm:/ && !s { s = $3 }
    END { print k, s }'
}

# ssl_verify_full <host> <ca pem>: a client with only the CA, verifying both
# the chain and the hostname it dialed. Prints psql's output.
ssl_verify_full() {
  local host="$1" ca="$2"
  docker run --rm --label postgres-ssl-e2e=1 --network "$NET" \
    -e "CA_PEM=$ca" -e PGPASSWORD=test -e PGCONNECT_TIMEOUT=10 \
    --entrypoint bash "$IMAGE" -c \
    'printf "%s\n" "$CA_PEM" > /tmp/root.crt && psql "host='"$host"' user=postgres dbname=postgres sslmode=verify-full sslrootcert=/tmp/root.crt" -At -c "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()"' 2>&1
}

# Run a command in a throwaway root shell over a stopped server's volume.
ssl_in_volume() {
  local vol="$1"; shift
  docker run --rm --label postgres-ssl-e2e=1 -u root -v "$vol:/var/lib/postgresql/data" \
    --entrypoint bash "$IMAGE" -c "$*"
}

t_ssl_public_proxy_verify_full() {
  local t="${FUNCNAME[0]}" name=t-sslproxy-${PG_VERSION}; local vol=${name}-vol
  new_volume "$vol"
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }

  local ca out host
  ca=$(ssl_ca_pem "$name")
  for host in "$SSL_PRIVATE_NAME" "$SSL_PROXY_NAME"; do
    out=$(ssl_verify_full "$host" "$ca")
    assert_eq "$out" "t" "sslmode=verify-full must connect when dialing $host" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  done
  # The hostname check is real: a name the certificate does not carry is refused.
  out=$(ssl_verify_full other.proxy.rlwy.net "$ca")
  assert_contains "$out" "does not match host name" "a hostname outside the certificate must be refused" || { ko "$t" ""; return; }

  # A server certificate marked as a CA is refused by strict verifiers (rustls).
  out=$(docker exec "$name" openssl x509 -noout -ext basicConstraints,extendedKeyUsage -in "$SSL_CERTS_DIR/server.crt")
  assert_contains "$out" "CA:FALSE" "the server certificate must not be a CA" || { ko "$t" ""; return; }
  assert_contains "$out" "TLS Web Server Authentication" "the server certificate must be for server authentication" || { ko "$t" ""; return; }
  out=$(docker exec "$name" openssl verify -x509_strict -purpose sslserver -CAfile "$SSL_CERTS_DIR/root.crt" "$SSL_CERTS_DIR/server.crt" 2>&1)
  assert_contains "$out" ": OK" "the chain must pass openssl's strict server verification" || { ko "$t" ""; return; }

  # CNSA 1.0: P-384 keys, SHA-384 signatures, for the CA and the server.
  assert_eq "$(ssl_key_sig "$name" "$SSL_CERTS_DIR/root.crt")" "secp384r1 ecdsa-with-SHA384" "a new CA must be P-384 / SHA-384" || { ko "$t" ""; return; }
  assert_eq "$(ssl_key_sig "$name" "$SSL_CERTS_DIR/server.crt")" "secp384r1 ecdsa-with-SHA384" "a new server certificate must be P-384 / SHA-384" || { ko "$t" ""; return; }
  out=$(docker exec "$name" bash -c 'openssl s_client -starttls postgres -connect 127.0.0.1:5432 </dev/null 2>&1' || true)
  assert_contains "$out" "Peer signature type: ecdsa_secp384r1_sha384" "the server must authenticate the handshake with its P-384 key" || { ko "$t" ""; return; }

  # The CA reaches the client two ways, and they must agree: the fingerprint
  # in the deploy logs, and the CA the server sends in the TLS handshake.
  local fp wire_fp
  fp=$(ssl_ca_fingerprint "$name")
  logs_have "$name" "sha256 fingerprint $fp" || { ko "$t" "boot log does not carry the CA fingerprint $fp"; fail_dump "$t" "$name"; return; }
  wire_fp=$(docker run --rm --label postgres-ssl-e2e=1 --network "$NET" --entrypoint bash "$IMAGE" -c \
    'openssl s_client -starttls postgres -connect '"$SSL_PROXY_NAME"':5432 -showcerts </dev/null 2>/dev/null \
       | awk "/BEGIN CERTIFICATE/{c=\"\"} {c=c \$0 \"\n\"} /END CERTIFICATE/{last=c} END{printf \"%s\", last}" \
       | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2')
  assert_eq "$wire_fp" "$fp" "the CA sent in the handshake must be the one named in the logs" || { ko "$t" ""; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null; docker volume rm "$vol" >/dev/null
}

t_ssl_proxy_attached_later_keeps_ca() {
  local t="${FUNCNAME[0]}" name=t-ssllater-${PG_VERSION}; local vol=${name}-vol
  new_volume "$vol"
  # Day one: private networking only, the way every database starts.
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" \
    || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  local ca fp out
  ca=$(ssl_ca_pem "$name"); fp=$(ssl_ca_fingerprint "$name")
  out=$(ssl_verify_full "$SSL_PROXY_NAME" "$ca")
  assert_contains "$out" "does not match host name" "before a proxy exists the proxy name is not in the certificate" || { ko "$t" ""; return; }

  # A TCP proxy is attached: the service redeploys with the proxy variables.
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "postgres did not start with a proxy attached"; fail_dump "$t" "$name"; return; }
  assert_eq "$(ssl_ca_fingerprint "$name")" "$fp" "attaching a proxy must not replace the CA clients pinned" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  # The client still holds the CA it copied on day one.
  out=$(ssl_verify_full "$SSL_PROXY_NAME" "$ca")
  assert_eq "$out" "t" "verify-full through the proxy name with the CA pinned before the proxy existed" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ssl_verify_full "$SSL_PRIVATE_NAME" "$ca")
  assert_eq "$out" "t" "the private name must keep verifying" || { ko "$t" ""; return; }

  # The proxy is replaced by one on another hostname.
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e RAILWAY_TCP_PROXY_DOMAIN=other.proxy.rlwy.net \
    || { ko "$t" "postgres did not start with the new proxy"; fail_dump "$t" "$name"; return; }
  assert_eq "$(ssl_ca_fingerprint "$name")" "$fp" "changing the proxy must not replace the CA" || { ko "$t" ""; return; }
  out=$(ssl_verify_full other.proxy.rlwy.net "$ca")
  assert_eq "$out" "t" "verify-full through the new proxy name" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ssl_verify_full "$SSL_PROXY_NAME" "$ca")
  assert_contains "$out" "does not match host name" "the old proxy name must be gone from the certificate" || { ko "$t" ""; return; }

  # Nothing changed: nothing is issued.
  local before after
  before=$(docker exec "$name" openssl x509 -noout -serial -in "$SSL_CERTS_DIR/server.crt")
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e RAILWAY_TCP_PROXY_DOMAIN=other.proxy.rlwy.net \
    || { ko "$t" "postgres did not restart"; fail_dump "$t" "$name"; return; }
  after=$(docker exec "$name" openssl x509 -noout -serial -in "$SSL_CERTS_DIR/server.crt")
  assert_eq "$after" "$before" "an unchanged service must keep its server certificate" || { ko "$t" ""; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null; docker volume rm "$vol" >/dev/null
}

# Volumes created before this change hold a server certificate that names
# localhost (plus the private domain) and is marked CA:TRUE. The next boot
# must fix the certificate and leave the CA alone.
t_ssl_legacy_certificate_resigned_under_same_ca() {
  local t="${FUNCNAME[0]}" name=t-ssllegacy-${PG_VERSION}; local vol=${name}-vol
  new_volume "$vol"
  ssl_boot "$name" "$vol" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  docker rm -f "$name" >/dev/null
  # Exactly what the previous init-ssl.sh ran, as root, the way wrapper.sh's
  # renewal ran it (root-owned root.key).
  ssl_in_volume "$vol" '
    set -e; cd '"$SSL_CERTS_DIR"'; rm -f ./*
    openssl req -new -x509 -days 820 -nodes -text -out root.crt -keyout root.key -subj "/CN=root-ca" 2>/dev/null
    chmod 600 root.key
    openssl req -new -nodes -text -out server.csr -keyout server.key -subj "/CN=localhost" 2>/dev/null
    chown postgres:postgres server.key; chmod 600 server.key
    printf "[v3_req]\nauthorityKeyIdentifier = keyid, issuer\nbasicConstraints = critical, CA:TRUE\nkeyUsage = digitalSignature, nonRepudiation, keyEncipherment, dataEncipherment\nsubjectAltName = DNS:localhost\n" > v3.ext
    openssl x509 -req -in server.csr -extfile v3.ext -extensions v3_req -text -days 820 -CA root.crt -CAkey root.key -CAcreateserial -out server.crt 2>/dev/null
    chown postgres:postgres server.crt' || { ko "$t" "could not write the legacy certificates"; return; }
  local ca fp out
  ca=$(ssl_in_volume "$vol" "cat $SSL_CERTS_DIR/root.crt")
  fp=$(ssl_in_volume "$vol" "openssl x509 -noout -fingerprint -sha256 -in $SSL_CERTS_DIR/root.crt | cut -d= -f2")

  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "postgres did not start on the legacy certificates"; fail_dump "$t" "$name"; return; }
  assert_eq "$(ssl_ca_fingerprint "$name")" "$fp" "the legacy CA must be kept" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(docker exec "$name" openssl x509 -noout -ext basicConstraints -in "$SSL_CERTS_DIR/server.crt")
  assert_contains "$out" "CA:FALSE" "the legacy CA:TRUE server certificate must be re-issued" || { ko "$t" ""; return; }
  # The legacy CA is RSA and stays; the server key it now signs is P-384.
  assert_eq "$(ssl_key_sig "$name" "$SSL_CERTS_DIR/server.crt")" "secp384r1 sha384WithRSAEncryption" "the re-issued server key must be P-384, signed SHA-384 by the RSA CA" || { ko "$t" ""; return; }
  out=$(ssl_verify_full "$SSL_PROXY_NAME" "$ca")
  assert_eq "$out" "t" "verify-full through the proxy with the legacy CA a client already holds" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null; docker volume rm "$vol" >/dev/null
}

t_ssl_renewal_keeps_ca_until_ca_expires() {
  local t="${FUNCNAME[0]}" name=t-sslrenew-${PG_VERSION}; local vol=${name}-vol
  new_volume "$vol"
  # A server certificate already inside the 30-day renewal window, under a
  # CA with years left: every boot renews the certificate, never the CA.
  ssl_boot "$name" "$vol" -e SSL_CERT_DAYS=20 -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  local ca fp serial out
  ca=$(ssl_ca_pem "$name"); fp=$(ssl_ca_fingerprint "$name")
  serial=$(docker exec "$name" openssl x509 -noout -serial -in "$SSL_CERTS_DIR/server.crt")
  docker exec "$name" openssl x509 -noout -checkend $((3000 * 86400)) -in "$SSL_CERTS_DIR/root.crt" >/dev/null \
    || { ko "$t" "the CA must outlive the server certificate by years (SSL_CA_DAYS default)"; return; }

  ssl_boot "$name" "$vol" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "postgres did not start for the renewal"; fail_dump "$t" "$name"; return; }
  [ "$(docker exec "$name" openssl x509 -noout -serial -in "$SSL_CERTS_DIR/server.crt")" != "$serial" ] \
    || { ko "$t" "the expiring server certificate was not renewed"; fail_dump "$t" "$name"; return; }
  docker exec "$name" openssl x509 -noout -checkend $((800 * 86400)) -in "$SSL_CERTS_DIR/server.crt" >/dev/null \
    || { ko "$t" "the renewed server certificate must run the default 820 days"; return; }
  assert_eq "$(ssl_ca_fingerprint "$name")" "$fp" "renewing the server certificate must not replace the CA" || { ko "$t" ""; return; }
  out=$(ssl_verify_full "$SSL_PROXY_NAME" "$ca")
  assert_eq "$out" "t" "the CA pinned before the renewal must still verify the server" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  # A CA that is itself about to expire cannot be saved: a new one is issued,
  # and the log says clients must fetch it.
  docker rm -f "$name" >/dev/null
  ssl_in_volume "$vol" "rm -f $SSL_CERTS_DIR/*"
  ssl_boot "$name" "$vol" -e SSL_CA_DAYS=20 -e SSL_CERT_DAYS=10 -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "postgres did not start with the short CA"; fail_dump "$t" "$name"; return; }
  fp=$(ssl_ca_fingerprint "$name")
  ssl_boot "$name" "$vol" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "postgres did not start when the CA was expiring"; fail_dump "$t" "$name"; return; }
  [ "$(ssl_ca_fingerprint "$name")" != "$fp" ] || { ko "$t" "a CA within 30 days of expiry must be replaced"; return; }
  logs_have "$name" "generating a NEW CA" || { ko "$t" "replacing the CA must be announced in the log"; fail_dump "$t" "$name"; return; }
  out=$(ssl_verify_full "$SSL_PROXY_NAME" "$(ssl_ca_pem "$name")")
  assert_eq "$out" "t" "verify-full with the new CA" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null; docker volume rm "$vol" >/dev/null
}

# A bad name in a variable costs that name, never the boot.
t_ssl_bad_extra_sans_never_stop_boot() {
  local t="${FUNCNAME[0]}" name=t-sslextra-${PG_VERSION}; local vol=${name}-vol
  new_volume "$vol"
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" \
    -e 'SSL_CERT_EXTRA_SANS=other.proxy.rlwy.net, bad/name,*.db.example.com 10.0.0.7,999.1.1.1,DB.Example.COM' \
    || { ko "$t" "postgres did not start with invalid names in SSL_CERT_EXTRA_SANS"; fail_dump "$t" "$name"; return; }
  assert_eq "$(ssl_server_sans "$name")" \
    "DNS:*.db.example.com,DNS:db.example.com,DNS:localhost,DNS:other.proxy.rlwy.net,DNS:$SSL_PRIVATE_NAME,IPAddress:10.0.0.7" \
    "valid extra names are issued, invalid ones dropped" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  logs_have "$name" "ignoring 'bad/name'" || { ko "$t" "the dropped name must be reported"; fail_dump "$t" "$name"; return; }
  logs_have "$name" "ignoring '999.1.1.1'" || { ko "$t" "the dropped address must be reported"; fail_dump "$t" "$name"; return; }
  local out
  out=$(ssl_verify_full other.proxy.rlwy.net "$(ssl_ca_pem "$name")")
  assert_eq "$out" "t" "verify-full through an extra name" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  # A value that looks like an address and that openssl refuses: the
  # certificate is issued for the platform names alone and postgres starts.
  local fp; fp=$(ssl_ca_fingerprint "$name")
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e 'SSL_CERT_EXTRA_SANS=:::::' \
    || { ko "$t" "postgres did not start when openssl refused SSL_CERT_EXTRA_SANS"; fail_dump "$t" "$name"; return; }
  assert_eq "$(ssl_server_sans "$name")" "DNS:localhost,DNS:$SSL_PRIVATE_NAME" "fallback to the platform names" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  logs_have "$name" "openssl refused SSL_CERT_EXTRA_SANS" || { ko "$t" "the refusal must be reported"; fail_dump "$t" "$name"; return; }
  assert_eq "$(ssl_ca_fingerprint "$name")" "$fp" "a refused extra name must not replace the CA" || { ko "$t" ""; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null; docker volume rm "$vol" >/dev/null
}

# The data directory is emptied and initdb runs again on a volume that kept
# its certs/ (the CA was created by root, so its key is not readable by the
# postgres user initdb's scripts run as). The CA must survive, and the
# certificate pass that wrapper.sh runs before initdb must not leave anything
# in the data directory: initdb refuses a non-empty one.
t_ssl_reinit_keeps_ca() {
  local t="${FUNCNAME[0]}" name=t-sslreinit-${PG_VERSION}; local vol=${name}-vol
  new_volume "$vol"
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" \
    || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  local ca fp out
  ca=$(ssl_ca_pem "$name"); fp=$(ssl_ca_fingerprint "$name")
  docker rm -f "$name" >/dev/null

  # Server certificate kept: wrapper.sh's pass runs with an empty PGDATA.
  ssl_in_volume "$vol" "rm -rf $SSL_PGDATA && chown root:root $SSL_CERTS_DIR/root.key"
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "initdb did not run on a volume that kept its certificates"; fail_dump "$t" "$name"; return; }
  assert_eq "$(ssl_ca_fingerprint "$name")" "$fp" "re-initializing the data directory must keep the CA" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ssl_verify_full "$SSL_PROXY_NAME" "$ca")
  assert_eq "$out" "t" "verify-full with the CA pinned before the re-init" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  docker rm -f "$name" >/dev/null

  # Server certificate gone: initdb's own run (postgres user) signs with the
  # root-owned CA key.
  ssl_in_volume "$vol" "rm -rf $SSL_PGDATA $SSL_CERTS_DIR/server.crt $SSL_CERTS_DIR/server.key && chown root:root $SSL_CERTS_DIR/root.key"
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "initdb did not run with a CA key owned by root"; fail_dump "$t" "$name"; return; }
  assert_eq "$(ssl_ca_fingerprint "$name")" "$fp" "initdb must sign with the CA on the volume, not replace it" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ssl_verify_full "$SSL_PROXY_NAME" "$ca")
  assert_eq "$out" "t" "verify-full after initdb signed with the existing CA" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null; docker volume rm "$vol" >/dev/null
}

# pgBackRest does not carry certs/ (it backs up PGDATA only), so a restored
# database issues certificates on its first boot. They must name the same
# hostnames as any other database's.
t_ssl_restored_database_names_public_proxy() {
  local t="${FUNCNAME[0]}"
  setup_pitr_source >&2 || { ko "$t" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-sslrest-${PG_VERSION}; local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"
  docker rm -f "$src_name" >/dev/null 2>&1 || true

  ssl_boot "$rest_name" "$rest_vol" \
    -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    || { ko "$t" "restored pg did not start"; fail_dump "$t" "$rest_name"; return; }
  wait_for_promoted "$rest_name" || { ko "$t" "restored pg did not promote"; fail_dump "$t" "$rest_name"; return; }
  logs_have "$rest_name" "Generating SSL certs after restore" \
    || { ko "$t" "the boot did not take the post-restore certificate path"; fail_dump "$t" "$rest_name"; return; }

  local out host
  for host in "$SSL_PRIVATE_NAME" "$SSL_PROXY_NAME"; do
    out=$(ssl_verify_full "$host" "$(ssl_ca_pem "$rest_name")")
    assert_eq "$out" "t" "verify-full against the restored database when dialing $host" || { ko "$t" ""; fail_dump "$t" "$rest_name"; return; }
  done

  ok "$t"
  docker rm -f "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null 2>&1 || true
}

# ssl_group <container> [s_client args...]: the key exchange a client gets
# from the server, dialed from inside the server's own container (its openssl
# is the one that knows the hybrid group). Prints the group, or "refused".
ssl_group() {
  local name="$1" out; shift
  out=$(docker exec "$name" bash -c 'openssl s_client -starttls postgres -connect 127.0.0.1:5432 "$@" </dev/null 2>&1' _ "$@" || true)
  if grep -F "Negotiated TLS1.3 group: " <<<"$out" >/dev/null; then
    out=$(sed -n 's/^Negotiated TLS1.3 group: //p' <<<"$out" | head -1)
    if [ "$out" = "<NULL>" ]; then echo refused; else echo "$out"; fi
  elif grep -E "(Peer|Server) Temp Key: " <<<"$out" >/dev/null; then
    sed -n -E 's/^(Peer|Server) Temp Key: (ECDH, )?([A-Za-z0-9]+),.*/\3/p' <<<"$out" | head -1
  else
    echo refused
  fi
}
ssl_groups_lines() { ssl_in_volume "$1" "grep -ci '^[[:space:]]*ssl_groups' $SSL_PGDATA/postgresql.conf || true"; }

# PostgreSQL 18+ offers the hybrid post-quantum key exchange first and keeps
# the classical groups for every client that lacks it; older majors, which
# cannot take a list, are left exactly as they were.
# Volumes from the previous release hold an RSA-2048 CA and an RSA-2048
# server certificate that is otherwise current (CA:FALSE, every name). The
# next boot must re-issue only the server certificate, with a P-384 key, and
# keep the CA every client pinned.
t_ssl_rsa_server_key_reissued_as_p384() {
  local t="${FUNCNAME[0]}" name=t-sslp384-${PG_VERSION}; local vol=${name}-vol
  new_volume "$vol"
  ssl_boot "$name" "$vol" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  docker rm -f "$name" >/dev/null
  # What the previous init-ssl.sh issued for this service.
  ssl_in_volume "$vol" '
    set -e; cd '"$SSL_CERTS_DIR"'; rm -f ./*
    openssl req -new -x509 -days 3650 -nodes -text -out root.crt -keyout root.key -subj "/CN=root-ca" -addext "keyUsage = critical, keyCertSign, cRLSign" 2>/dev/null
    chmod 600 root.key
    openssl req -new -nodes -text -out server.csr -keyout server.key -subj "/CN=localhost" 2>/dev/null
    chown postgres:postgres server.key; chmod 600 server.key
    printf "[v3_req]\nauthorityKeyIdentifier = keyid, issuer\nbasicConstraints = critical, CA:FALSE\nkeyUsage = critical, digitalSignature, keyEncipherment\nextendedKeyUsage = serverAuth\nsubjectAltName = DNS:localhost,DNS:'"$SSL_PRIVATE_NAME"',DNS:'"$SSL_PROXY_NAME"'\n" > v3.ext
    openssl x509 -req -in server.csr -extfile v3.ext -extensions v3_req -text -days 820 -CA root.crt -CAkey root.key -CAcreateserial -out server.crt 2>/dev/null
    chown postgres:postgres server.crt' || { ko "$t" "could not write the RSA certificates"; return; }
  local ca fp out
  ca=$(ssl_in_volume "$vol" "cat $SSL_CERTS_DIR/root.crt")
  fp=$(ssl_in_volume "$vol" "openssl x509 -noout -fingerprint -sha256 -in $SSL_CERTS_DIR/root.crt | cut -d= -f2")

  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "postgres did not start on the RSA certificates"; fail_dump "$t" "$name"; return; }
  logs_have "$name" "its key is not ECDSA P-384" || { ko "$t" "the boot did not say why it re-issued"; fail_dump "$t" "$name"; return; }
  assert_eq "$(ssl_ca_fingerprint "$name")" "$fp" "the RSA CA clients pinned must be kept" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  assert_eq "$(ssl_key_sig "$name" "$SSL_CERTS_DIR/server.crt")" "secp384r1 sha384WithRSAEncryption" "the server key must now be P-384, signed SHA-384 by the RSA CA" || { ko "$t" ""; return; }
  out=$(ssl_verify_full "$SSL_PROXY_NAME" "$ca")
  assert_eq "$out" "t" "verify-full with the RSA CA a client already holds" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  # Once P-384, the next boot keeps it.
  local before after
  before=$(docker exec "$name" openssl x509 -noout -serial -in "$SSL_CERTS_DIR/server.crt")
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "postgres did not restart"; fail_dump "$t" "$name"; return; }
  after=$(docker exec "$name" openssl x509 -noout -serial -in "$SSL_CERTS_DIR/server.crt")
  assert_eq "$after" "$before" "a P-384 server certificate must be kept on the next boot" || { ko "$t" ""; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null; docker volume rm "$vol" >/dev/null
}

# An operator's own chain: root.crt, server.crt and server.key from a CA whose
# private key is not on the server. The image cannot sign under that CA, so it
# leaves the chain alone while it works and takes over once it does not.
t_ssl_operator_chain_without_ca_key_is_kept() {
  local t="${FUNCNAME[0]}" name=t-sslownca-${PG_VERSION}; local vol=${name}-vol
  new_volume "$vol"
  ssl_boot "$name" "$vol" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  docker rm -f "$name" >/dev/null
  # Three files copied over the image's own; its root.key is still there.
  # A second server certificate from the same CA, 20 days from its end, waits
  # outside the certs directory.
  ssl_in_volume "$vol" '
    set -e; cd '"$SSL_CERTS_DIR"'; d=$(mktemp -d)
    openssl req -new -x509 -days 3650 -nodes -newkey rsa:2048 -keyout $d/ca.key -out root.crt -subj "/O=Corp/CN=Corp Root CA" 2>/dev/null
    openssl req -new -nodes -newkey rsa:2048 -keyout server.key -out $d/server.csr -subj "/O=Corp/CN=db.corp.example" 2>/dev/null
    printf "basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:'"$SSL_PROXY_NAME"'\n" > $d/ext
    openssl x509 -req -in $d/server.csr -CA root.crt -CAkey $d/ca.key -CAcreateserial -days 365 -extfile $d/ext -out server.crt 2>/dev/null
    openssl x509 -req -in $d/server.csr -CA root.crt -CAkey $d/ca.key -CAcreateserial -days 20 -extfile $d/ext -out ../own-ca-short.crt 2>/dev/null
    chown postgres:postgres root.crt server.crt server.key; chmod 600 server.key; rm -rf $d root.srl' \
    || { ko "$t" "could not write the operator's certificates"; return; }
  local ca fp sums out
  ca=$(ssl_in_volume "$vol" "cat $SSL_CERTS_DIR/root.crt")
  fp=$(ssl_in_volume "$vol" "openssl x509 -noout -fingerprint -sha256 -in $SSL_CERTS_DIR/root.crt | cut -d= -f2")
  sums=$(ssl_in_volume "$vol" "cd $SSL_CERTS_DIR && sha256sum root.crt server.crt server.key")

  local leftover
  for leftover in "the image's root.key still beside it" "no root.key"; do
    [ "$leftover" = "no root.key" ] && ssl_in_volume "$vol" "rm -f $SSL_CERTS_DIR/root.key"
    ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
      || { ko "$t" "postgres did not start on the operator's certificates ($leftover)"; fail_dump "$t" "$name"; return; }
    logs_have "$name" "a CA this image did not create" || { ko "$t" "the boot did not say it kept the operator's chain ($leftover)"; fail_dump "$t" "$name"; return; }
    assert_eq "$(docker exec "$name" bash -c "cd $SSL_CERTS_DIR && sha256sum root.crt server.crt server.key")" "$sums" "the operator's three files must be untouched ($leftover)" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
    out=$(ssl_verify_full "$SSL_PROXY_NAME" "$ca")
    assert_eq "$out" "t" "verify-full with the operator's CA ($leftover)" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
    docker rm -f "$name" >/dev/null
  done

  # 20 days from its end the image takes over, as it does for its own.
  ssl_in_volume "$vol" "cd $SSL_CERTS_DIR && cp ../own-ca-short.crt server.crt && chown postgres:postgres server.crt" \
    || { ko "$t" "could not install the expiring certificate"; return; }
  ssl_boot "$name" "$vol" -e "RAILWAY_PRIVATE_DOMAIN=$SSL_PRIVATE_NAME" -e "RAILWAY_TCP_PROXY_DOMAIN=$SSL_PROXY_NAME" \
    || { ko "$t" "postgres did not start on the expiring certificate"; fail_dump "$t" "$name"; return; }
  logs_have "$name" "generating a NEW CA" || { ko "$t" "the boot did not replace a chain 20 days from its end"; fail_dump "$t" "$name"; return; }
  [ "$(ssl_ca_fingerprint "$name")" != "$fp" ] || { ko "$t" "the CA is still the operator's"; return; }
  out=$(ssl_verify_full "$SSL_PROXY_NAME" "$(ssl_ca_pem "$name")")
  assert_eq "$out" "t" "verify-full with the image's new CA" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null; docker volume rm "$vol" >/dev/null
}

t_ssl_hybrid_key_exchange() {
  local t="${FUNCNAME[0]}" name=t-sslpq-${PG_VERSION}; local vol=${name}-vol
  local hybrid=X25519MLKEM768 default="X25519MLKEM768:SecP384r1MLKEM1024/X25519:secp384r1:prime256v1" out
  new_volume "$vol"
  ssl_boot "$name" "$vol" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }

  if [ "$PG_VERSION" -lt 18 ]; then
    # ssl_ecdh_curve takes one elliptic curve: nothing to configure, and a
    # stray SSL_GROUPS must not reach a server that would refuse to start.
    out=$(ssl_groups_lines "$vol")
    assert_eq "$out" "0" "PostgreSQL $PG_VERSION has no ssl_groups; postgresql.conf must not carry one" || { ko "$t" ""; return; }
    ssl_boot "$name" "$vol" -e "SSL_GROUPS=$default" || { ko "$t" "postgres did not start with SSL_GROUPS set"; fail_dump "$t" "$name"; return; }
    out=$(ssl_groups_lines "$vol")
    assert_eq "$out" "0" "SSL_GROUPS must be ignored on PostgreSQL $PG_VERSION" || { ko "$t" ""; return; }
    out=$(ssl_group "$name")
    assert_eq "$out" "prime256v1" "PostgreSQL $PG_VERSION keeps its classical key exchange" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

    # One curve is opt-in: SSL_GROUPS=secp384r1 (CNSA 1.0) becomes
    # ssl_ecdh_curve, and a client without P-384 is then refused.
    ssl_boot "$name" "$vol" -e "SSL_GROUPS=secp384r1" || { ko "$t" "postgres did not start with SSL_GROUPS=secp384r1"; fail_dump "$t" "$name"; return; }
    out=$(docker exec "$name" psql -U postgres -At -c "SHOW ssl_ecdh_curve")
    assert_eq "$out" "secp384r1" "SSL_GROUPS with one curve must set ssl_ecdh_curve" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
    out=$(ssl_group "$name")
    assert_eq "$out" "secp384r1" "a default client must get P-384" || { ko "$t" ""; return; }
    out=$(ssl_group "$name" -groups X25519:prime256v1)
    assert_eq "$out" "refused" "a client without P-384 is refused, which is why this is opt-in" || { ko "$t" ""; return; }
    # Unset again: the line goes and P-256 is back.
    ssl_boot "$name" "$vol" || { ko "$t" "postgres did not restart without SSL_GROUPS"; fail_dump "$t" "$name"; return; }
    out=$(docker exec "$name" psql -U postgres -At -c "SHOW ssl_ecdh_curve")
    assert_eq "$out" "prime256v1" "without SSL_GROUPS the image's ssl_ecdh_curve line must go" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

    # ssl_ecdh_curve takes an elliptic curve by its OpenSSL short name, and
    # Postgres refuses to start on anything else. A TLS group that is not
    # one, or another spelling of one, is dropped with a warning.
    local bad
    for bad in X25519 X25519MLKEM768 P-384; do
      ssl_boot "$name" "$vol" -e "SSL_GROUPS=$bad" || { ko "$t" "SSL_GROUPS=$bad stopped PostgreSQL $PG_VERSION"; fail_dump "$t" "$name"; return; }
      logs_have "$name" -F "ignoring SSL_GROUPS='$bad'" || { ko "$t" "no warning for SSL_GROUPS=$bad"; fail_dump "$t" "$name"; return; }
      out=$(docker exec "$name" psql -U postgres -At -c "SHOW ssl_ecdh_curve")
      assert_eq "$out" "prime256v1" "SSL_GROUPS=$bad must leave ssl_ecdh_curve alone" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
    done
    ok "$t"
    docker rm -f "$name" >/dev/null; docker volume rm "$vol" >/dev/null
    return
  fi

  # A new database: the hybrid group for a client that knows it, including
  # one whose first key share is classical; the old groups for the rest.
  out=$(docker exec "$name" psql -U postgres -At -c "SHOW ssl_groups")
  assert_eq "$out" "$default" "a new database must offer the hybrid group first" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ssl_group "$name" -groups "$hybrid")
  assert_eq "$out" "$hybrid" "a client offering only the hybrid group must connect" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ssl_group "$name" -groups "*X25519:$hybrid")
  assert_eq "$out" "$hybrid" "a client that supports the hybrid group must get it even when its key share is X25519" || { ko "$t" ""; return; }
  # CNSA: the P-384 / ML-KEM-1024 hybrid, and P-384 for a classical client.
  out=$(ssl_group "$name" -groups SecP384r1MLKEM1024)
  assert_eq "$out" "SecP384r1MLKEM1024" "a CNSA 2.0 client must get P-384 + ML-KEM-1024" || { ko "$t" ""; return; }
  out=$(ssl_group "$name" -groups secp384r1)
  assert_eq "$out" "secp384r1" "a CNSA 1.0 client must get P-384" || { ko "$t" ""; return; }
  out=$(ssl_group "$name" -groups X25519)
  assert_eq "$out" "X25519" "a client without the hybrid group must keep X25519" || { ko "$t" ""; return; }
  out=$(ssl_group "$name" -groups prime256v1)
  assert_eq "$out" "prime256v1" "a client with only P-256 must still connect" || { ko "$t" ""; return; }
  out=$(ssl_group "$name" -tls1_2)
  assert_eq "$out" "X25519" "a TLS 1.2 client must still connect" || { ko "$t" ""; return; }

  # A restart writes nothing twice.
  ssl_boot "$name" "$vol" || { ko "$t" "postgres did not restart"; fail_dump "$t" "$name"; return; }
  out=$(ssl_groups_lines "$vol")
  assert_eq "$out" "1" "a restart must not add a second ssl_groups line" || { ko "$t" ""; return; }

  # A database created before this image has no such line: it gets one on
  # its next boot.
  docker rm -f "$name" >/dev/null
  ssl_in_volume "$vol" "sed -i '/ssl_groups/d' $SSL_PGDATA/postgresql.conf && chown postgres:postgres $SSL_PGDATA/postgresql.conf"
  ssl_boot "$name" "$vol" || { ko "$t" "postgres did not start on the older volume"; fail_dump "$t" "$name"; return; }
  out=$(ssl_group "$name" -groups "$hybrid")
  assert_eq "$out" "$hybrid" "an existing database must offer the hybrid group after one boot" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(docker exec "$name" stat -c %U "$SSL_PGDATA/postgresql.conf")
  assert_eq "$out" "postgres" "postgresql.conf must stay owned by postgres" || { ko "$t" ""; return; }

  # SSL_GROUPS replaces the list, here back to the classical groups.
  ssl_boot "$name" "$vol" -e "SSL_GROUPS=X25519:prime256v1" || { ko "$t" "postgres did not start with SSL_GROUPS"; fail_dump "$t" "$name"; return; }
  out=$(docker exec "$name" psql -U postgres -At -c "SHOW ssl_groups")
  assert_eq "$out" "X25519:prime256v1" "SSL_GROUPS must replace the list" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ssl_group "$name" -groups "$hybrid")
  assert_eq "$out" "refused" "with the hybrid group removed, a hybrid-only client must be refused" || { ko "$t" ""; return; }
  out=$(ssl_groups_lines "$vol")
  assert_eq "$out" "1" "replacing the list must not leave the old line behind" || { ko "$t" ""; return; }
  out=$(docker exec "$name" stat -c %U "$SSL_PGDATA/postgresql.conf")
  assert_eq "$out" "postgres" "postgresql.conf must stay owned by postgres after a rewrite" || { ko "$t" ""; return; }

  # Postgres refuses to start on a list its OpenSSL rejects, so a bad value
  # is dropped with a warning and the default takes its place.
  ssl_boot "$name" "$vol" -e "SSL_GROUPS=NOPE768:X25519" || { ko "$t" "a bad SSL_GROUPS stopped the boot"; fail_dump "$t" "$name"; return; }
  logs_have "$name" -F "ignoring SSL_GROUPS='NOPE768:X25519'" || { ko "$t" "no warning for the bad SSL_GROUPS"; fail_dump "$t" "$name"; return; }
  out=$(docker exec "$name" psql -U postgres -At -c "SHOW ssl_groups")
  assert_eq "$out" "$default" "a bad SSL_GROUPS must fall back to the default" || { ko "$t" ""; return; }

  # OpenSSL takes "?name" (skip if unknown) and "-name" (remove), and either
  # can leave no group: Postgres would start and fail every handshake. Both
  # are dropped like a bad value.
  local bad
  for bad in "?NOPE768" "X25519:-X25519"; do
    ssl_boot "$name" "$vol" -e "SSL_GROUPS=$bad" || { ko "$t" "SSL_GROUPS=$bad stopped the boot"; fail_dump "$t" "$name"; return; }
    logs_have "$name" -F "ignoring SSL_GROUPS='$bad'" || { ko "$t" "no warning for SSL_GROUPS=$bad"; fail_dump "$t" "$name"; return; }
    out=$(docker exec "$name" psql -U postgres -At -c "SHOW ssl_groups")
    assert_eq "$out" "$default" "SSL_GROUPS=$bad must fall back to the default" || { ko "$t" ""; return; }
    out=$(ssl_group "$name")
    assert_eq "$out" "$hybrid" "with SSL_GROUPS=$bad a client must still connect" || { ko "$t" ""; return; }
  done

  # An ssl_groups line of the operator's own is theirs: ours goes away.
  # Postgres reads the "=" as optional and the name in any case, so every
  # spelling counts. Each round replaces the previous operator line (the
  # first round also finds the image's line, which must go).
  local line
  for line in "ssl_groups 'prime256v1'" "SSL_Groups='prime256v1'" "ssl_groups = 'prime256v1'"; do
    docker rm -f "$name" >/dev/null
    ssl_in_volume "$vol" "sed -i '/set by init-ssl.sh/!{/^[[:space:]]*ssl_groups/Id;}' $SSL_PGDATA/postgresql.conf && echo \"$line\" >> $SSL_PGDATA/postgresql.conf && chown postgres:postgres $SSL_PGDATA/postgresql.conf"
    ssl_boot "$name" "$vol" || { ko "$t" "postgres did not start with the operator's line [$line]"; fail_dump "$t" "$name"; return; }
    out=$(docker exec "$name" psql -U postgres -At -c "SHOW ssl_groups")
    assert_eq "$out" "prime256v1" "the operator's line [$line] must win" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
    out=$(ssl_groups_lines "$vol")
    assert_eq "$out" "1" "the image's line must be removed beside the operator's [$line]" || { ko "$t" ""; return; }
  done

  # ssl_ecdh_curve is the same setting under its older name (PostgreSQL 18
  # keeps it as an alias), so a line under that name is the operator's too.
  docker rm -f "$name" >/dev/null
  ssl_in_volume "$vol" "sed -i '/^[[:space:]]*ssl_groups/Id' $SSL_PGDATA/postgresql.conf && echo \"ssl_ecdh_curve = 'prime256v1'\" >> $SSL_PGDATA/postgresql.conf && chown postgres:postgres $SSL_PGDATA/postgresql.conf"
  ssl_boot "$name" "$vol" || { ko "$t" "postgres did not start with the operator's ssl_ecdh_curve line"; fail_dump "$t" "$name"; return; }
  out=$(docker exec "$name" psql -U postgres -At -c "SHOW ssl_groups")
  assert_eq "$out" "prime256v1" "the operator's ssl_ecdh_curve line must win" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ssl_groups_lines "$vol")
  assert_eq "$out" "0" "the image must not add its line beside the operator's ssl_ecdh_curve" || { ko "$t" ""; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null; docker volume rm "$vol" >/dev/null
}

t_runtime_lock_blocks_overlapping_boot() {
  # Two containers on the same volume: the second must not touch the data
  # directory or start postgres until every process of the first is gone.
  # This is the redeploy-overlap shape: a new container booting while the
  # old postmaster is still shutting down ends with the old postmaster's
  # exit unlinking the NEW postmaster.pid, and postgres kills itself on its
  # next once-per-minute lock-file recheck.
  local name=t-rtlock-${PG_VERSION}
  local vol=${name}-vol
  # Asserts on wrapper.sh behavior — never trust a pre-existing tag.
  if ! rebuild_image; then
    ko "${FUNCNAME[0]}" "could not rebuild $IMAGE"
    return
  fi
  new_volume "$vol"
  docker rm -f "$name" "${name}-b" >/dev/null 2>&1 || true
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e PGDATA=/var/lib/postgresql/data/pgdata \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  # See t_requested_stop_still_exits_zero: outwait the initdb temp server.
  wait_for_log_line "$name" "init process complete" 120 \
    || { ko t_runtime_lock_blocks_overlapping_boot "initdb did not complete"; fail_dump t_runtime_lock_blocks_overlapping_boot "$name"; return; }
  wait_for_pg "$name" || { ko t_runtime_lock_blocks_overlapping_boot "first container did not start"; fail_dump t_runtime_lock_blocks_overlapping_boot "$name"; return; }

  # Overlapping boot on the same volume must park on the runtime lock.
  docker run -d --name "${name}-b" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e PGDATA=/var/lib/postgresql/data/pgdata \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_log_line "${name}-b" "another postgres container still holds this volume" 30 \
    || { ko t_runtime_lock_blocks_overlapping_boot "second container did not report waiting on the runtime lock"; fail_dump t_runtime_lock_blocks_overlapping_boot "${name}-b"; return; }
  if logs_have "${name}-b" "starting PostgreSQL"; then
    ko t_runtime_lock_blocks_overlapping_boot "second container started postgres while the first still held the volume"
    fail_dump t_runtime_lock_blocks_overlapping_boot "${name}-b"
    return
  fi
  # Pin the ordering, not just the park: the "released the volume" line is
  # printed only when the flock -w wait returns, so seeing it BEFORE the
  # first container dies means a broken wait that returned immediately —
  # which the "starting PostgreSQL" grep alone could miss (postgres takes
  # longer than the grep to log its first line).
  if logs_have "${name}-b" "previous container released the volume"; then
    ko t_runtime_lock_blocks_overlapping_boot "second container exited the lock wait while the first still held the volume"
    fail_dump t_runtime_lock_blocks_overlapping_boot "${name}-b"
    return
  fi

  # Kill the first container outright — SIGKILL included, the kernel must
  # release the flock — and the second boot should proceed to a healthy
  # postgres.
  docker rm -f "$name" >/dev/null
  wait_for_log_line "${name}-b" "previous container released the volume" 60 \
    || { ko t_runtime_lock_blocks_overlapping_boot "second container never logged the lock release after the first died"; fail_dump t_runtime_lock_blocks_overlapping_boot "${name}-b"; return; }
  wait_for_pg "${name}-b" || { ko t_runtime_lock_blocks_overlapping_boot "second container did not start after the first released the volume"; fail_dump t_runtime_lock_blocks_overlapping_boot "${name}-b"; return; }

  ok t_runtime_lock_blocks_overlapping_boot
  docker rm -f "${name}-b" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_unasked_clean_exit_is_nonzero() {
  # A postgres that shuts down CLEANLY without anyone asking (here: its
  # postmaster.pid is unlinked and its once-per-minute lock-file recheck
  # fires an immediate shutdown) must not leave the container exit 0 — an
  # ON_FAILURE restart policy treats 0 as success and the database stays
  # down until a human redeploys.
  local name=t-unasked-exit-${PG_VERSION}
  local vol=${name}-vol
  # Asserts on wrapper.sh behavior — never trust a pre-existing tag.
  if ! rebuild_image; then
    ko "${FUNCNAME[0]}" "could not rebuild $IMAGE"
    return
  fi
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e PGDATA=/var/lib/postgresql/data/pgdata \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  # See t_requested_stop_still_exits_zero: outwait the initdb temp server.
  wait_for_log_line "$name" "init process complete" 120 \
    || { ko t_unasked_clean_exit_is_nonzero "initdb did not complete"; fail_dump t_unasked_clean_exit_is_nonzero "$name"; return; }
  wait_for_pg "$name" || { ko t_unasked_clean_exit_is_nonzero "postgres did not start"; fail_dump t_unasked_clean_exit_is_nonzero "$name"; return; }

  docker exec "$name" bash -c 'rm -f "$PGDATA/postmaster.pid"'

  # The recheck runs once per minute; give it that plus shutdown slack.
  local deadline=$(($(date +%s) + 100)) status=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    status=$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || echo "")
    [ "$status" = "exited" ] && break
    sleep 2
  done
  if [ "$status" != "exited" ]; then
    ko t_unasked_clean_exit_is_nonzero "container did not exit after postgres self-shutdown"
    fail_dump t_unasked_clean_exit_is_nonzero "$name"
    return
  fi

  local exit_code
  exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$name")
  assert_eq "$exit_code" "1" "container exit code after unasked clean postgres exit" \
    || { ko t_unasked_clean_exit_is_nonzero ""; fail_dump t_unasked_clean_exit_is_nonzero "$name"; return; }
  wait_for_log_line "$name" "no stop was requested" 10 \
    || { ko t_unasked_clean_exit_is_nonzero "missing unasked-exit log line"; fail_dump t_unasked_clean_exit_is_nonzero "$name"; return; }

  ok t_unasked_clean_exit_is_nonzero
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_requested_stop_still_exits_zero() {
  # The counterpart to t_unasked_clean_exit_is_nonzero: when the runtime
  # DID ask us to stop (Railway's VM runtime delivers SIGTERM to every
  # process in the container, wrapper included), a clean postgres exit must
  # keep the container's exit 0 — a stop must never look like a crash.
  local name=t-asked-exit-${PG_VERSION}
  local vol=${name}-vol
  # Asserts on wrapper.sh behavior — never trust a pre-existing tag.
  if ! rebuild_image; then
    ko "${FUNCNAME[0]}" "could not rebuild $IMAGE"
    return
  fi
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e PGDATA=/var/lib/postgresql/data/pgdata \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  # wait_for_pg already discriminates the final server via TCP, but this
  # test signals TERM immediately after ready — keep the init-complete
  # log gate so we never race a still-finishing entrypoint handoff.
  wait_for_log_line "$name" "init process complete" 120 \
    || { ko t_requested_stop_still_exits_zero "initdb did not complete"; fail_dump t_requested_stop_still_exits_zero "$name"; return; }
  wait_for_pg "$name" || { ko t_requested_stop_still_exits_zero "postgres did not start"; fail_dump t_requested_stop_still_exits_zero "$name"; return; }

  # Simulate the runtime's stop: TERM to PID 1 (tini, which forwards it to
  # the wrapper's process group), then a clean postgres shutdown. The
  # wrapper's trap only records the request; the shutdown itself is
  # postgres's own — pg_ctl below is a no-op if the forwarded TERM already
  # finished it. The real stop path (SIGINT, fast shutdown, timing) is
  # pinned by t_stop_is_clean_and_restart_keeps_watcher.
  docker exec "$name" kill -TERM 1
  docker exec -u postgres "$name" bash -c 'pg_ctl stop -D "$PGDATA" -m fast -w'

  local deadline=$(($(date +%s) + 30)) status=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    status=$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || echo "")
    [ "$status" = "exited" ] && break
    sleep 1
  done
  if [ "$status" != "exited" ]; then
    ko t_requested_stop_still_exits_zero "container did not exit after requested stop"
    fail_dump t_requested_stop_still_exits_zero "$name"
    return
  fi

  local exit_code
  exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$name")
  assert_eq "$exit_code" "0" "container exit code after requested stop" \
    || { ko t_requested_stop_still_exits_zero ""; fail_dump t_requested_stop_still_exits_zero "$name"; return; }
  if logs_have "$name" "no stop was requested"; then
    ko t_requested_stop_still_exits_zero "requested stop was misclassified as unasked"
    fail_dump t_requested_stop_still_exits_zero "$name"
    return
  fi

  ok t_requested_stop_still_exits_zero
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_stop_is_clean_and_restart_keeps_watcher() {
  # The runtime stops a container by signaling PID 1 only. With a shell as
  # PID 1 and no handler that signal was dropped, so every stop ran out the
  # grace period, ended in SIGKILL, and the next boot did WAL crash recovery.
  # tini is PID 1 now and hands SIGINT to the wrapper's process group, so a
  # stop must be a fast shutdown: well inside the grace period, exit 0, the
  # shutdown logged. The background helpers must stay out of the postmaster's
  # process tree (no SIGCHLD PANIC / exit 103 — the reason `exec` was never
  # an option here) and come back on start/restart, and ALTER SYSTEM must
  # survive `docker restart` (the failure mode of the bash-forwarding shape).
  local name=t-clean-stop-${PG_VERSION}
  local vol=${name}-vol
  local t=t_stop_is_clean_and_restart_keeps_watcher
  # Asserts on wrapper.sh + Dockerfile behavior — never trust a pre-existing tag.
  if ! rebuild_image; then
    ko "$t" "could not rebuild $IMAGE"
    return
  fi
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  # Archiving on so the watcher is forked: the helper whose re-parenting
  # sank the exec approach, and the one that must survive the stop signal.
  run_archiving_pg "$name" "$vol" -e PGDATA=/var/lib/postgresql/data/pgdata
  wait_for_log_line "$name" "init process complete" 120 \
    || { ko "$t" "initdb did not complete"; fail_dump "$t" "$name"; return; }
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }

  local pid1
  pid1=$(docker exec "$name" cat /proc/1/comm 2>/dev/null)
  assert_eq "$pid1" "tini" "PID 1 inside the container" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  if ! docker exec "$name" pgrep -f pgbackrest-backup-watcher.sh >/dev/null; then
    ko "$t" "backup watcher not running before the stop"; fail_dump "$t" "$name"; return
  fi
  # Let archiving settle before stopping: a fast shutdown waits for the
  # archiver's in-flight archive_command, and right after boot that command
  # can be mid-retry while stanza-create is still running — seconds that are
  # postgres's own, not the signal path's. Stanza present + one segment
  # pushed = steady state, which is what the stop timing below measures.
  local deadline=$(($(date +%s) + 60)) settled=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if grep -qF "stanza-create completed" <<<"$(docker logs "$name" 2>&1)"; then settled=1; break; fi
    sleep 1
  done
  [ "$settled" = "1" ] || { ko "$t" "stanza-create did not complete"; fail_dump "$t" "$name"; return; }
  # A write that needs a checkpoint on shutdown, so "shut down" below is a
  # real fast shutdown and not an idle no-op; the WAL switch archives it now
  # rather than at shutdown.
  docker exec "$name" psql -U postgres -c "CREATE TABLE stop_probe(id int); INSERT INTO stop_probe SELECT generate_series(1, 1000); SELECT pg_switch_wal();" >/dev/null
  deadline=$(($(date +%s) + 60)); settled=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if grep -qF "pushed WAL file" <<<"$(docker logs "$name" 2>&1)"; then settled=1; break; fi
    sleep 1
  done
  [ "$settled" = "1" ] || { ko "$t" "first WAL segment was never archived"; fail_dump "$t" "$name"; return; }

  # The platform's stop: STOPSIGNAL (SIGINT) to PID 1, 15 s grace, then
  # SIGKILL. A dropped signal shows up as ~15 s and exit 137; a delivered
  # one as a sub-second fast shutdown at steady state (measured ~0.5 s).
  # The bound below leaves room for a shutdown checkpoint or one archive
  # push on a loaded host while staying well clear of the grace period.
  local started stopped dur exit_code
  started=$(date +%s)
  docker stop -t 15 "$name" >/dev/null
  stopped=$(date +%s)
  dur=$((stopped - started))
  exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$name")
  assert_eq "$exit_code" "0" "container exit code after docker stop" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  if [ "$dur" -ge 12 ]; then
    ko "$t" "docker stop took ${dur}s — a delivered SIGINT finishes in about a second; this ran out the grace period"
    fail_dump "$t" "$name"; return
  fi
  # Capture the log once and grep the variable: `docker logs | grep -q` is
  # the pipefail/SIGPIPE trap logs_on_stream describes, and here the match
  # is the LAST line of a long log, so a 141 would read as "not shut down".
  local logs="" deadline=$(($(date +%s) + 10))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    logs=$(docker logs "$name" 2>&1)
    grep -qF "database system is shut down" <<<"$logs" && break
    sleep 0.5
  done
  grep -qF "database system is shut down" <<<"$logs" \
    || { ko "$t" "postgres did not log a clean shutdown"; fail_dump "$t" "$name"; return; }
  grep -qF "received fast shutdown request" <<<"$logs" \
    || { ko "$t" "postgres did not receive the fast-shutdown signal (SIGINT never reached it)"; fail_dump "$t" "$name"; return; }
  if grep -qE "exit_code=103|PANIC" <<<"$logs"; then
    ko "$t" "postmaster panicked during the stop (a helper re-parented onto it?)"; fail_dump "$t" "$name"; return
  fi
  if grep -qF "no stop was requested" <<<"$logs"; then
    ko "$t" "requested stop was misclassified as unasked"; fail_dump "$t" "$name"; return
  fi
  note "docker stop -t 15: ${dur}s, exit ${exit_code}"

  # Back up: no crash recovery (the shutdown was clean), watcher forked again.
  docker start "$name" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not come back after docker start"; fail_dump "$t" "$name"; return; }
  logs=$(docker logs "$name" 2>&1)
  if grep -qF "database system was interrupted" <<<"$logs"; then
    ko "$t" "the restarted postgres ran crash recovery — the stop was not clean"; fail_dump "$t" "$name"; return
  fi
  local deadline=$(($(date +%s) + 30)) watcher_back=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if docker exec "$name" pgrep -f pgbackrest-backup-watcher.sh >/dev/null 2>&1; then watcher_back=1; break; fi
    sleep 1
  done
  [ "$watcher_back" = "1" ] || { ko "$t" "backup watcher did not come back after docker start"; fail_dump "$t" "$name"; return; }

  # docker restart = the shape that lost auto.conf under the bash-forwarding
  # attempt: an ALTER SYSTEM must survive it, and the watcher must be alive
  # afterwards.
  docker exec "$name" psql -U postgres -c "ALTER SYSTEM SET work_mem = '48MB';" >/dev/null
  docker restart -t 15 "$name" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not come back after docker restart"; fail_dump "$t" "$name"; return; }
  local work_mem rows
  work_mem=$(docker exec "$name" psql -U postgres -At -c "SHOW work_mem")
  assert_eq "$work_mem" "48MB" "work_mem from auto.conf after docker restart" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  rows=$(docker exec "$name" psql -U postgres -At -c "SELECT count(*) FROM stop_probe")
  assert_eq "$rows" "1000" "rows written before the stop" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  deadline=$(($(date +%s) + 30)); watcher_back=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if docker exec "$name" pgrep -f pgbackrest-backup-watcher.sh >/dev/null 2>&1; then watcher_back=1; break; fi
    sleep 1
  done
  [ "$watcher_back" = "1" ] || { ko "$t" "backup watcher did not come back after docker restart"; fail_dump "$t" "$name"; return; }
  pid1=$(docker exec "$name" cat /proc/1/comm 2>/dev/null)
  assert_eq "$pid1" "tini" "PID 1 after docker restart" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_collation_refresh_no_permission_error() {
  # Regression: fork_collation_refresh's mktemp ran as root (mode 0600,
  # root-owned) while the gosu postgres psql call read it as the postgres
  # user — a deterministic "Permission denied" on every PG15+ boot. Central
  # Station thread production-postgres-crash-looping-after-b350b460
  # (2026-08-04) reported a crash loop on a service that hit this.
  local name=t-collation-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_collation_refresh_no_permission_error "postgres did not start"; fail_dump t_collation_refresh_no_permission_error "$name"; return; }

  # fork_collation_refresh's pg_isready poll succeeds on its first 2s tick
  # since postgres is already up; give psql a few seconds to run and its
  # output to flush before reading logs.
  sleep 5
  local logs
  logs=$(docker logs "$name" 2>&1)
  if echo "$logs" | grep "collation-refresh:.*Permission denied" >/dev/null; then
    ko t_collation_refresh_no_permission_error "collation-refresh temp file was not readable by postgres"
    fail_dump t_collation_refresh_no_permission_error "$name"
    return
  fi
  ok t_collation_refresh_no_permission_error
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}


# psql helpers for the collation-drift tests below: run SQL in a container as
# the postgres superuser, either for its scalar result or as a must-succeed
# statement (failure prints psql's own error).
cd_psql_in() { docker exec "$1" psql -U postgres -At -c "$2" 2>/dev/null; }
cd_psql_must() {
  local out
  if ! out=$(docker exec "$1" psql -U postgres -v ON_ERROR_STOP=1 -c "$2" 2>&1); then
    echo "  psql failed: $2"
    echo "$out" | sed 's/^/    /'
    return 1
  fi
}

t_collation_drift_reindexes_before_refresh() {
  # The same-major rebuild class of collation drift (incident of 2026-08-29:
  # :16 moved from bookworm glibc 2.36 to trixie glibc 2.41 under a live
  # volume, and the wrapper refreshed the collation version WITHOUT
  # reindexing — rows became unfindable through their indexes). No marker is
  # involved; the stale stamps are the only evidence. A faked datcollversion
  # plus a faked named-collation version forces the shape deterministically:
  # the fork must log the mismatch, rebuild the dependent indexes
  # (CONCURRENTLY; non-concurrently for the exclusion index), and only then
  # refresh the stamps. Second act: only a PREDEFINED libc collation row is
  # stale while the default stamp reads current — the shape the pre-fix
  # blind refresh left behind on every affected volume — and the default-
  # collation index must still be rebuilt (provider inference). Third act:
  # a clean restart does zero work.
  local t=t_collation_drift_reindexes_before_refresh
  local name=t-colldrift-${PG_VERSION}
  local vol=${name}-vol
  if ! rebuild_image; then ko "$t" "could not rebuild $IMAGE"; return; fi
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  # Fresh volume, same library as the image: the boot-time check must find
  # nothing to do and must not touch a single index.
  wait_for_log_line "$name" "collation-refresh: collation versions current in every database; nothing to do" 60 \
    || { ko "$t" "first boot did not report current collation versions"; fail_dump "$t" "$name"; return; }

  cd_psql_must "$name" "CREATE TABLE ct(a text); INSERT INTO ct SELECT g::text FROM generate_series(1,500) g; CREATE INDEX ct_a_idx ON ct(a)" || { ko "$t" "seed failed"; return; }
  # Exclusion-constraint index on a collatable column: REINDEX CONCURRENTLY
  # refuses these, so the fork must take the plain REINDEX path for it.
  cd_psql_must "$name" "CREATE EXTENSION btree_gist; CREATE TABLE ex(r text, EXCLUDE USING gist (r WITH =)); INSERT INTO ex VALUES ('ea'), ('eb')" || { ko "$t" "seed failed"; return; }
  # A user-created libc collation with quote-needing names, and an index on
  # a uuid column — never collatable, must never be touched.
  cd_psql_must "$name" "CREATE SCHEMA \"Weird Schema\"; CREATE COLLATION \"Weird Schema\".\"my coll\" (provider = libc, locale = 'en_US.utf8'); CREATE TABLE \"Weird Schema\".\"w t\"(a text COLLATE \"Weird Schema\".\"my coll\", u uuid); INSERT INTO \"Weird Schema\".\"w t\" VALUES ('x1', gen_random_uuid()), ('x2', gen_random_uuid()); CREATE INDEX \"w idx\" ON \"Weird Schema\".\"w t\"(a); CREATE INDEX w_u_idx ON \"Weird Schema\".\"w t\"(u)" || { ko "$t" "seed failed"; return; }

  cd_psql_must "$name" "CREATE INDEX ct_default_partial ON ct ((length(a))) WHERE a > 'm'; CREATE INDEX ct_default_expression ON ct ((a > 'm'))" || { ko "$t" "implicit default seed failed"; return; }

  # Act 1: fake the recorded default-collation version AND the named
  # collation's version, restart.
  cd_psql_must "$name" "SET allow_system_table_mods = on; UPDATE pg_database SET datcollversion = '0.fake' WHERE datname = current_database()" || { ko "$t" "could not fake datcollversion"; return; }
  cd_psql_must "$name" "SET allow_system_table_mods = on; UPDATE pg_collation SET collversion = '0.fake' WHERE collname = 'my coll'" || { ko "$t" "could not fake collversion"; return; }
  docker restart "$name" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not restart"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "collation-refresh: rebuilt " 180 \
    || { ko "$t" "the collation-drift rebuild did not complete after the forced mismatch"; fail_dump "$t" "$name"; return; }
  local logs
  logs=$(docker logs "$name" 2>&1)
  assert_contains "$logs" "collation-refresh: postgres: collation version mismatch — default collation recorded 0.fake" "mismatch logged with recorded vs. provided version" || { ko "$t" "mismatch not logged"; fail_dump "$t" "$name"; return; }
  assert_contains "$logs" "collation-refresh: reindexing postgres.public.ct_a_idx (collation version changed)" "default-collation index rebuilt concurrently" || { ko "$t" "ct_a_idx not rebuilt"; fail_dump "$t" "$name"; return; }
  for idx in ct_default_partial ct_default_expression; do
    assert_contains "$logs" "collation-refresh: reindexing postgres.public.$idx (collation version changed)" "implicit default dependency rebuilt" || { ko "$t" "$idx not rebuilt"; fail_dump "$t" "$name"; return; }
  done
  assert_contains "$logs" "non-concurrently (exclusion constraint" "exclusion index took the non-concurrent path" || { ko "$t" "exclusion index path"; fail_dump "$t" "$name"; return; }
  assert_contains "$logs" 'collation-refresh: reindexing postgres."Weird Schema"."w idx" (collation version changed)' "quote-needing index rebuilt" || { ko "$t" "w idx not rebuilt"; fail_dump "$t" "$name"; return; }
  if echo "$logs" | grep "w_u_idx" >/dev/null; then
    ko "$t" "uuid index was rebuilt although uuid is not collatable"
    fail_dump "$t" "$name"; return
  fi
  # Order of operations is the whole point: every "reindexing" line must
  # precede the line that announces refreshed stamps.
  local last_reindex first_refresh
  last_reindex=$(echo "$logs" | grep -n "collation-refresh: reindexing " | tail -1 | cut -d: -f1)
  first_refresh=$(echo "$logs" | grep -n "collation-refresh: rebuilt .*collation version stamps refreshed" | head -1 | cut -d: -f1)
  if [ -z "$last_reindex" ] || [ -z "$first_refresh" ] || [ "$last_reindex" -ge "$first_refresh" ]; then
    ko "$t" "stamps were refreshed (line ${first_refresh:-?}) before the last rebuild (line ${last_reindex:-?})"
    fail_dump "$t" "$name"; return
  fi
  assert_eq "$(cd_psql_in "$name" 'SELECT (datcollversion IS NOT DISTINCT FROM pg_database_collation_actual_version(oid))::int FROM pg_database WHERE datname = current_database()')" "1" "default version stamp refreshed after the rebuild" || { ko "$t" "default stamp not refreshed"; fail_dump "$t" "$name"; return; }
  assert_eq "$(cd_psql_in "$name" "SELECT (collversion IS NOT DISTINCT FROM pg_collation_actual_version(oid))::int FROM pg_collation WHERE collname = 'my coll'")" "1" "named collation stamp refreshed" || { ko "$t" "named stamp not refreshed"; fail_dump "$t" "$name"; return; }
  assert_eq "$(cd_psql_in "$name" "SELECT count(*) FROM pg_index WHERE NOT indisvalid")" "0" "no invalid indexes left behind" || { ko "$t" "invalid index left"; fail_dump "$t" "$name"; return; }
  assert_eq "$(cd_psql_in "$name" "SELECT count(*) FROM ct WHERE a = '250'")" "1" "rebuilt index answers queries" || { ko "$t" "index lookup"; fail_dump "$t" "$name"; return; }

  # Act 2: the shape the pre-fix wrapper left on every affected volume —
  # the default stamp already refreshed (reads current), but the predefined
  # libc rows the blind refresh never touched still carry the old glibc.
  # The default-collation index must be rebuilt from that evidence alone.
  cd_psql_must "$name" "SET allow_system_table_mods = on; UPDATE pg_collation SET collversion = '0.fake' WHERE collname = 'en_US.utf8' AND collprovider = 'c'" || { ko "$t" "could not fake predefined collversion"; return; }
  assert_eq "$(cd_psql_in "$name" "SELECT count(*) FROM pg_collation WHERE collversion = '0.fake'")" "1" "predefined en_US.utf8 row exists to fake" || { ko "$t" "no en_US.utf8 row"; fail_dump "$t" "$name"; return; }
  docker restart "$name" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not restart (act 2)"; fail_dump "$t" "$name"; return; }
  local before_count
  before_count=$(echo "$logs" | grep -c "collation-refresh: rebuilt ")
  local deadline=$(($(date +%s) + 180))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(docker logs "$name" 2>&1 | grep -c "collation-refresh: rebuilt ")" -gt "$before_count" ] && break
    sleep 2
  done
  logs=$(docker logs "$name" 2>&1)
  [ "$(echo "$logs" | grep -c "collation-refresh: rebuilt ")" -gt "$before_count" ] \
    || { ko "$t" "act 2: rebuild did not complete with only a predefined libc row stale"; fail_dump "$t" "$name"; return; }
  assert_contains "$logs" "collation-refresh: postgres: collation version mismatch — 1 named collation(s) recorded under a different library version" "act 2: named-only mismatch logged" || { ko "$t" "act 2 mismatch log"; fail_dump "$t" "$name"; return; }
  [ "$(echo "$logs" | grep -c "collation-refresh: reindexing postgres.public.ct_a_idx ")" -eq 2 ] \
    || { ko "$t" "act 2: default-collation index not rebuilt from a stale predefined libc row (provider inference)"; fail_dump "$t" "$name"; return; }
  assert_eq "$(cd_psql_in "$name" "SELECT count(*) FROM pg_collation WHERE collversion IS NOT NULL AND collversion IS DISTINCT FROM pg_collation_actual_version(oid)")" "0" "act 2: every named stamp refreshed" || { ko "$t" "act 2 stamps"; fail_dump "$t" "$name"; return; }

  # Act 3: clean restart, zero work.
  docker restart "$name" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not restart (act 3)"; fail_dump "$t" "$name"; return; }
  deadline=$(($(date +%s) + 60))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(docker logs "$name" 2>&1 | grep -c "collation versions current in every database; nothing to do")" -ge 2 ] && break
    sleep 2
  done
  logs=$(docker logs "$name" 2>&1)
  [ "$(echo "$logs" | grep -c "collation versions current in every database; nothing to do")" -ge 2 ] \
    || { ko "$t" "act 3: clean restart did not report current versions"; fail_dump "$t" "$name"; return; }
  [ "$(echo "$logs" | grep -c "collation-refresh: rebuilt ")" -eq 2 ] \
    || { ko "$t" "act 3: a clean restart rebuilt indexes again"; fail_dump "$t" "$name"; return; }

  ok "$t"
  note "mismatch -> REINDEX (concurrent; plain for the exclusion index) -> refresh; stale predefined libc row alone triggers the default-collation rebuild; clean restart is a no-op"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_collation_drift_failed_reindex_keeps_stamps_stale() {
  # If a rebuild fails the stamps must stay stale — refreshing them would
  # silence PostgreSQL's warning over an index that is still invalid, which
  # is the exact failure mode of the pre-fix wrapper. An expression index
  # whose function raises under a database-level GUC makes REINDEX fail
  # deterministically; clearing the GUC and restarting must then heal.
  local t=t_collation_drift_failed_reindex_keeps_stamps_stale
  local name=t-colldrift-fail-${PG_VERSION}
  local vol=${name}-vol
  if ! rebuild_image; then ko "$t" "could not rebuild $IMAGE"; return; fi
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "collation-refresh: collation versions current in every database; nothing to do" 60 \
    || { ko "$t" "first boot did not report current collation versions"; fail_dump "$t" "$name"; return; }

  cd_psql_must "$name" "CREATE FUNCTION boom(t text) RETURNS text IMMUTABLE LANGUAGE plpgsql AS \$f\$ BEGIN IF current_setting('e2e.boom', true) = 'on' THEN RAISE EXCEPTION 'boom'; END IF; RETURN t; END \$f\$" || { ko "$t" "seed failed"; return; }
  cd_psql_must "$name" "CREATE TABLE bt(a text); INSERT INTO bt SELECT g::text FROM generate_series(1,100) g; CREATE INDEX bt_boom_idx ON bt (boom(a)); CREATE INDEX bt_a_idx ON bt (a)" || { ko "$t" "seed failed"; return; }
  cd_psql_must "$name" "ALTER DATABASE postgres SET e2e.boom = 'on'" || { ko "$t" "could not arm the failing index"; return; }
  cd_psql_must "$name" "SET allow_system_table_mods = on; UPDATE pg_database SET datcollversion = '0.fake' WHERE datname = current_database()" || { ko "$t" "could not fake datcollversion"; return; }
  docker restart "$name" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not restart"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "collation-refresh: WARNING: 1 database(s) still have collation-dependent indexes that could not be rebuilt" 180 \
    || { ko "$t" "failed rebuild was not reported loudly"; fail_dump "$t" "$name"; return; }
  local logs
  logs=$(docker logs "$name" 2>&1)
  assert_contains "$logs" "postgres.public.bt_boom_idx: reindex failed; will retry on next boot" "failing index named in the log" || { ko "$t" "failure line"; fail_dump "$t" "$name"; return; }
  assert_contains "$logs" "collation-refresh: reindexing postgres.public.bt_a_idx (collation version changed)" "the healthy index in the same database was still rebuilt" || { ko "$t" "bt_a_idx"; fail_dump "$t" "$name"; return; }
  if echo "$logs" | grep "collation version stamps refreshed" >/dev/null; then
    ko "$t" "stamps were reported refreshed despite a failed rebuild"
    fail_dump "$t" "$name"; return
  fi
  assert_eq "$(cd_psql_in "$name" "SELECT datcollversion FROM pg_database WHERE datname = current_database()")" "0.fake" "default stamp left stale after the failed rebuild" || { ko "$t" "stamp was refreshed"; fail_dump "$t" "$name"; return; }
  # The leftover of the failed CONCURRENTLY attempt must not accumulate:
  # the next boot drops *_ccnew before retrying.
  cd_psql_must "$name" "ALTER DATABASE postgres RESET e2e.boom" || { ko "$t" "could not disarm"; return; }
  docker restart "$name" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not restart (heal)"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "collation-refresh: rebuilt " 180 \
    || { ko "$t" "retry on the next boot did not heal"; fail_dump "$t" "$name"; return; }
  assert_eq "$(cd_psql_in "$name" 'SELECT (datcollversion IS NOT DISTINCT FROM pg_database_collation_actual_version(oid))::int FROM pg_database WHERE datname = current_database()')" "1" "default stamp refreshed once every rebuild succeeded" || { ko "$t" "stamp not refreshed after heal"; fail_dump "$t" "$name"; return; }
  assert_eq "$(cd_psql_in "$name" "SELECT count(*) FROM pg_index WHERE NOT indisvalid")" "0" "no invalid *_ccnew leftovers" || { ko "$t" "invalid leftovers"; fail_dump "$t" "$name"; return; }

  ok "$t"
  note "failed rebuild -> stamps stay stale + WARNING; disarmed retry on next boot heals and refreshes"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_invalid_bucket_skips_archive() {
  # Sets WAL_ARCHIVE_BUCKET to junk shapes the upstream resolver might leak
  # (unresolved Railway template ref + bucket-id UUID). The image guard must
  # refuse to enable archiving rather than writing the junk into
  # pgbackrest.conf and letting pgbackrest hard-fail every archive_command
  # until pgbackrest-archive-push-wrapper.sh's WAL_DROP_THRESHOLD_MB drops WAL.
  for bad in '${{121ccc45-0912-457e-8dc0-76625fe644bb.BUCKET}}' '121ccc45-0912-457e-8dc0-76625fe644bb'; do
    local name=t-badbucket-${PG_VERSION}
    local vol=${name}-vol
    new_volume "$vol"
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
      -e POSTGRES_PASSWORD=test \
      -e "WAL_ARCHIVE_BUCKET=${bad}" \
      -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
      -e "WAL_ARCHIVE_REGION=us-east-1" \
      -e "WAL_ARCHIVE_KEY=$MINIO_USER" \
      -e "WAL_ARCHIVE_SECRET=$MINIO_PASS" \
      -v "$vol:/var/lib/postgresql/data" \
      "$IMAGE" >/dev/null
    wait_for_pg "$name" || { ko t_invalid_bucket_skips_archive "postgres did not start with bucket=${bad}"; fail_dump t_invalid_bucket_skips_archive "$name"; return; }

    local archive_mode
    archive_mode=$(docker exec "$name" psql -U postgres -At -c "SHOW archive_mode")
    assert_eq "$archive_mode" "off" "archive_mode should be off for invalid bucket (${bad})" || { ko t_invalid_bucket_skips_archive ""; fail_dump t_invalid_bucket_skips_archive "$name"; return; }

    # The junk must NOT have landed in pgbackrest.conf — that's the whole
    # point. clear_pgbackrest_state_if_disabled treats the unset vars as
    # "archiving off" and tears down any stale config.
    if docker exec "$name" test -f /etc/pgbackrest/pgbackrest.conf; then
      ko t_invalid_bucket_skips_archive "pgbackrest.conf should not exist when bucket is invalid"; fail_dump t_invalid_bucket_skips_archive "$name"; return
    fi
    if docker exec "$name" test -f /var/lib/postgresql/data/conf.d/pgbackrest.conf; then
      ko t_invalid_bucket_skips_archive "conf.d/pgbackrest.conf should not exist when bucket is invalid"; fail_dump t_invalid_bucket_skips_archive "$name"; return
    fi

    # Sentinel must be present so the dashboard can distinguish "PITR never
    # enabled" from "PITR enabled but wired to junk." PGDATA in this image is
    # /var/lib/postgresql/data directly (no pgdata sub-path).
    if ! docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_invalid_bucket; then
      ko t_invalid_bucket_skips_archive "sentinel .pgbackrest_invalid_bucket missing under PGDATA"; fail_dump t_invalid_bucket_skips_archive "$name"; return
    fi

    # Poll for the validator's guard log line. wait_for_pg returning is
    # sufficient evidence that postgres + the wrapper-side init script
    # have both run (validator fires very early, well before postgres
    # accepts connections), but docker's json-file log driver has been
    # observed to lag the line a few seconds beyond wait_for_pg under
    # suite-load. Without this polling loop, the test is a flake.
    local log_deadline=$(($(date +%s) + 30)) log_hit=0
    while [ "$(date +%s)" -lt "$log_deadline" ]; do
      if logs_have "$name" "WAL_ARCHIVE_BUCKET.*doesn't resolve to a bucket name"; then
        log_hit=1; break
      fi
      sleep 1
    done
    if [ "$log_hit" != "1" ]; then
      ko t_invalid_bucket_skips_archive "expected guard log line missing for bucket=${bad}"; fail_dump t_invalid_bucket_skips_archive "$name"; return
    fi

    docker rm -f "$name" >/dev/null
    docker volume rm "$vol" >/dev/null
  done
  ok t_invalid_bucket_skips_archive
}

t_archiving_boot() {
  local name=t-arch-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg "$name" "$vol"
  docker container update --label-add postgres-ssl-e2e=1 "$name" >/dev/null 2>&1 || true
  wait_for_pg "$name" || { ko t_archiving_boot "postgres did not start"; fail_dump t_archiving_boot "$name"; return; }

  # Wait up to 15s for stanza-create to complete (it runs in background).
  local deadline=$(($(date +%s) + 15)) found=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if logs_have "$name" "stanza-create completed"; then found=1; break; fi
    sleep 1
  done
  [ "$found" = "1" ] || { ko t_archiving_boot "stanza-create did not complete"; fail_dump t_archiving_boot "$name"; return; }

  local archive_mode archive_command
  archive_mode=$(docker exec "$name" psql -U postgres -At -c "SHOW archive_mode")
  archive_command=$(docker exec "$name" psql -U postgres -At -c "SHOW archive_command")
  assert_eq "$archive_mode" "on" "archive_mode" || { ko t_archiving_boot ""; return; }
  assert_contains "$archive_command" "pgbackrest-archive-push-wrapper.sh" "archive_command points at wrapper" || { ko t_archiving_boot ""; return; }

  # include_dir line must be in postgresql.conf
  if ! docker exec "$name" grep -qE "^include_dir = 'conf.d'" /var/lib/postgresql/data/postgresql.conf; then
    ko t_archiving_boot "include_dir = 'conf.d' missing from postgresql.conf"; return
  fi

  # Force a WAL switch and verify a segment landed in MinIO.
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int); INSERT INTO t VALUES (1); SELECT pg_switch_wal();" >/dev/null
  sleep 4
  local wal_count
  # WAL lands under <repo1-path>/archive/main, where repo1-path is now per-
  # cluster (`pgbackrest/cluster-<sysid>/...`). Walking the whole bucket-
  # prefix tree counts segments under any cluster sub-path.
  wal_count=$(mc "mc find local/${BUCKET}/pgbackrest --name '*.zst' 2>/dev/null | wc -l")
  if [ "${wal_count:-0}" -lt 1 ]; then
    ko t_archiving_boot "expected at least 1 WAL segment in bucket, got $wal_count"
    fail_dump t_archiving_boot "$name"
    return
  fi
  ok t_archiving_boot
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# A service that sets PGHOSTADDR (an app-side pattern equivalent to the
# PGHOST=${{ Postgres.RAILWAY_PRIVATE_DOMAIN }} case above) must not break
# stanza bootstrap: libpq honors PGHOSTADDR even over an explicit -h to the
# local socket, so pgbackrest's stanza-create subshell would otherwise try
# to reach itself over the (bogus, non-local) address instead of falling
# back to the socket. wrapper.sh clears it alongside PGHOST/PGPORT before
# forking those subshells.
t_archiving_boot_survives_pghostaddr() {
  local name=t-arch-pghostaddr-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg "$name" "$vol" -e "PGHOSTADDR=10.255.255.1"
  docker container update --label-add postgres-ssl-e2e=1 "$name" >/dev/null 2>&1 || true
  # wait_for_pg clears PGHOSTADDR for its own probe (libpq lets it override
  # any -h), so a container started with a bogus address still answers.
  # The product assertion below is that stanza-create itself survives —
  # wrapper.sh unsets PGHOSTADDR before forking those subshells.
  wait_for_pg "$name" || { ko t_archiving_boot_survives_pghostaddr "postgres did not start"; fail_dump t_archiving_boot_survives_pghostaddr "$name"; return; }

  # A wider deadline than t_archiving_boot's 15s: stanza-create can hit a
  # transient lock-contention retry (30s backoff, unrelated to PGHOSTADDR —
  # reproduced with the same shape and timing on a plain manual boot) before
  # succeeding.
  local sc_deadline=$(($(date +%s) + 60)) found=0
  while [ "$(date +%s)" -lt "$sc_deadline" ]; do
    if logs_have "$name" "stanza-create completed"; then found=1; break; fi
    sleep 1
  done
  [ "$found" = "1" ] || { ko t_archiving_boot_survives_pghostaddr "stanza-create did not complete despite PGHOSTADDR"; fail_dump t_archiving_boot_survives_pghostaddr "$name"; return; }

  ok t_archiving_boot_survives_pghostaddr
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_alter_system_survives_restart() {
  local name=t-altersys-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg "$name" "$vol"
  wait_for_pg "$name" || { ko t_alter_system_survives_restart "no startup"; return; }

  docker exec "$name" psql -U postgres -c "ALTER SYSTEM SET work_mem = '64MB';" >/dev/null
  docker restart "$name" >/dev/null
  wait_for_pg "$name" || { ko t_alter_system_survives_restart "no restart"; return; }

  local work_mem archive_mode
  work_mem=$(docker exec "$name" psql -U postgres -At -c "SHOW work_mem")
  archive_mode=$(docker exec "$name" psql -U postgres -At -c "SHOW archive_mode")
  assert_eq "$work_mem" "64MB" "work_mem from auto.conf" || { ko t_alter_system_survives_restart ""; return; }
  assert_eq "$archive_mode" "on" "archive_mode preserved across ALTER SYSTEM" || { ko t_alter_system_survives_restart ""; return; }

  ok t_alter_system_survives_restart
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# pgaudit is image-managed like pg_stat_statements: preloaded on every
# volume by init-ssl.sh at initdb and by the wrapper on every boot, because
# it refuses to load any other way (so CREATE EXTENSION — the dashboard's
# Install button — must find it already there) and is inert until
# pgaudit.log is set. Three volume shapes: fresh, one initialized before the
# image preloaded pgaudit (its postgresql.conf names pg_stat_statements
# alone), and an operator ALTER SYSTEM list that overrides postgresql.conf
# without the image's libraries — with a pgaudit.* GUC on another line of
# auto.conf, so the check must match the list, not the file.
t_pgaudit_preloaded_by_image() {
  local t=t_pgaudit_preloaded_by_image
  local name=t-pgaudit-${PG_VERSION}
  local vol=${name}-vol
  rebuild_image  # asserts on init-ssl.sh / wrapper.sh behavior, which the tag alone does not pin
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }

  local libs
  libs=$(docker exec "$name" psql -U postgres -At -c "SHOW shared_preload_libraries")
  assert_eq "$libs" "pg_stat_statements,pgaudit,pg_cron" "fresh volume preloads every image library" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  # One session: the SET scopes pgaudit.log to it, and the CREATE TABLE is the
  # DDL it must log (pgaudit's SESSION line goes to the server log stream).
  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 \
    -c "CREATE EXTENSION pgaudit" \
    -c "SET pgaudit.log = 'ddl'; CREATE TABLE pgaudit_canary (id int)" >/dev/null \
    || { ko "$t" "CREATE EXTENSION pgaudit / audited DDL failed"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "AUDIT: SESSION,.*,DDL,CREATE TABLE,TABLE,public.pgaudit_canary" 10 \
    || { ko "$t" "no pgaudit SESSION line for the CREATE TABLE in the server log"; fail_dump "$t" "$name"; return; }

  # A volume from before the image preloaded pgaudit.
  docker exec "$name" sed -i "s/^shared_preload_libraries = 'pg_stat_statements,pgaudit,pg_cron'$/shared_preload_libraries = 'pg_stat_statements'/" /var/lib/postgresql/data/postgresql.conf
  docker restart "$name" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not come back (legacy postgresql.conf)"; fail_dump "$t" "$name"; return; }
  libs=$(docker exec "$name" psql -U postgres -At -c "SHOW shared_preload_libraries")
  assert_eq "$libs" "pg_stat_statements,pgaudit,pg_cron" "wrapper re-adds pgaudit to a legacy postgresql.conf" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "adding pgaudit to shared_preload_libraries in postgresql.conf" 5 \
    || { ko "$t" "wrapper did not report the postgresql.conf repair"; fail_dump "$t" "$name"; return; }

  # An operator list in auto.conf that drops the image's libraries, with a
  # pgaudit GUC on a neighbouring line.
  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 \
    -c "ALTER SYSTEM SET pgaudit.log = 'ddl'" \
    -c "ALTER SYSTEM SET shared_preload_libraries = pg_stat_statements" >/dev/null \
    || { ko "$t" "ALTER SYSTEM failed"; fail_dump "$t" "$name"; return; }
  docker restart "$name" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not come back (auto.conf override)"; fail_dump "$t" "$name"; return; }
  libs=$(docker exec "$name" psql -U postgres -At -c "SHOW shared_preload_libraries")
  assert_eq "$libs" "pg_stat_statements,pgaudit,pg_cron" "wrapper re-adds pgaudit to an operator auto.conf list" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "adding pgaudit to shared_preload_libraries in postgresql.auto.conf" 5 \
    || { ko "$t" "wrapper did not report the auto.conf repair"; fail_dump "$t" "$name"; return; }
  # The system-wide pgaudit.log now audits every session's DDL.
  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 -c "CREATE TABLE pgaudit_canary_2 (id int)" >/dev/null \
    || { ko "$t" "DDL failed after the auto.conf repair"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "AUDIT: SESSION,.*,DDL,CREATE TABLE,TABLE,public.pgaudit_canary_2" 10 \
    || { ko "$t" "no pgaudit SESSION line under the system-wide pgaudit.log"; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# pg_cron is image-managed like pgaudit: preloaded on every volume, because
# its scheduler only starts from shared_preload_libraries. It lives in
# pg_cron's default database, postgres, not in POSTGRES_DB: the launcher
# holds a session in its database from boot, extension created or not, and
# that session blocks DROP DATABASE / CREATE DATABASE ... TEMPLATE there.
# Run with the template's POSTGRES_DB=railway: the template's database stays
# free of that session, a job scheduled from postgres runs in railway (pg_cron
# connects back over loopback, so this also proves pg_hba lets it in), and a
# volume from before the image preloaded pg_cron gets it on the next boot.
t_pg_cron_preloaded_by_image() {
  local t=t_pg_cron_preloaded_by_image
  local name=t-pgcron-${PG_VERSION}
  local vol=${name}-vol
  rebuild_image  # asserts on init-ssl.sh / wrapper.sh behavior, which the tag alone does not pin
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e POSTGRES_DB=railway -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "pg_cron scheduler started" 10 || { ko "$t" "no pg_cron launcher"; fail_dump "$t" "$name"; return; }

  assert_eq "$(docker exec "$name" psql -U postgres -At -c "SELECT datname FROM pg_stat_activity WHERE backend_type = 'pg_cron launcher'")" "postgres" "the idle launcher sits in the postgres database" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
    -c "CREATE DATABASE railway_copy TEMPLATE railway" \
    -c "DROP DATABASE railway_copy" >/dev/null \
    || { ko "$t" "the template's database cannot be used as a template with pg_cron preloaded"; fail_dump "$t" "$name"; return; }

  docker exec "$name" psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
    -c "CREATE EXTENSION pg_cron" >/dev/null \
    || { ko "$t" "CREATE EXTENSION pg_cron failed in the postgres database"; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U postgres -d railway -v ON_ERROR_STOP=1 \
    -c "CREATE TABLE cron_ticks (at timestamptz)" >/dev/null \
    || { ko "$t" "could not create the job's table"; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
    -c "SELECT cron.schedule_in_database('tick', '1 seconds', 'INSERT INTO cron_ticks VALUES (now())', 'railway')" >/dev/null \
    || { ko "$t" "cron.schedule_in_database failed"; fail_dump "$t" "$name"; return; }
  local deadline=$(($(date +%s) + 20)) ticks=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    ticks=$(docker exec "$name" psql -U postgres -d railway -At -c "SELECT count(*) FROM cron_ticks")
    [ "${ticks:-0}" -ge 2 ] && break
    sleep 1
  done
  [ "${ticks:-0}" -ge 2 ] || { ko "$t" "the scheduled job did not run (ticks=$ticks): $(docker exec "$name" psql -U postgres -d postgres -At -c "SELECT status, return_message FROM cron.job_run_details ORDER BY runid DESC LIMIT 1")"; fail_dump "$t" "$name"; return; }

  # A volume from before the image preloaded pg_cron.
  docker exec "$name" sed -i "s/^shared_preload_libraries = 'pg_stat_statements,pgaudit,pg_cron'$/shared_preload_libraries = 'pg_stat_statements,pgaudit'/" /var/lib/postgresql/data/postgresql.conf
  docker restart "$name" >/dev/null
  wait_for_pg "$name" || { ko "$t" "postgres did not come back (legacy postgresql.conf)"; fail_dump "$t" "$name"; return; }
  assert_eq "$(docker exec "$name" psql -U postgres -At -c "SHOW shared_preload_libraries")" "pg_stat_statements,pgaudit,pg_cron" "wrapper adds pg_cron to a legacy postgresql.conf" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  local before after=0
  before=$(docker exec "$name" psql -U postgres -d railway -At -c "SELECT count(*) FROM cron_ticks")
  deadline=$(($(date +%s) + 20))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    after=$(docker exec "$name" psql -U postgres -d railway -At -c "SELECT count(*) FROM cron_ticks")
    [ "${after:-0}" -gt "$before" ] && break
    sleep 1
  done
  [ "${after:-0}" -gt "$before" ] || { ko "$t" "the job did not run again after the restart ($before -> $after)"; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# PostGIS ships in the image like pgvector: no preload, a CREATE EXTENSION
# away on a fresh volume. ST_Transform needs PROJ's data files, which only a
# full dependency install brings, so it proves more than the .so resolving.
t_postgis_create_extension() {
  local t=t_postgis_create_extension
  local name=t-postgis-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }

  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 \
    -c "CREATE EXTENSION postgis" \
    -c "CREATE TABLE places (id int, geom geometry(Point, 4326))" \
    -c "INSERT INTO places VALUES (1, ST_SetSRID(ST_MakePoint(-46.63, -23.55), 4326))" \
    -c "CREATE INDEX places_geom_idx ON places USING gist (geom)" >/dev/null \
    || { ko "$t" "CREATE EXTENSION postgis / geometry table failed"; fail_dump "$t" "$name"; return; }

  local hit x
  hit=$(docker exec "$name" psql -U postgres -Atq -c "SET enable_seqscan = off" -c "SELECT id FROM places WHERE ST_DWithin(geom, ST_SetSRID(ST_MakePoint(-46.63, -23.55), 4326), 0.01)")
  assert_eq "$hit" "1" "GiST-indexed ST_DWithin finds the point" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  x=$(docker exec "$name" psql -U postgres -At -c "SELECT round(ST_X(ST_Transform(geom, 3857))) FROM places")
  assert_eq "$x" "-5190828" "ST_Transform reaches PROJ's data" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# pgmq ships as files only (no shared library, nothing preloaded): a
# CREATE EXTENSION away on a fresh volume, for the database owner as well as
# the superuser (its control file sets superuser = false). One message goes
# through the whole cycle: send, read (hidden from a second read by the
# visibility timeout), archive. Upstream supports Postgres 15 and newer, so
# the older majors do not carry it.
t_pgmq_create_extension() {
  local t=t_pgmq_create_extension
  local name=t-pgmq-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }

  local available
  available=$(docker exec "$name" psql -U postgres -At -c "SELECT count(*) FROM pg_available_extensions WHERE name = 'pgmq'")
  if [ "$PG_VERSION" -lt 15 ]; then
    assert_eq "$available" "0" "pgmq is not offered below Postgres 15" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
    ok "$t"
    docker rm -f "$name" >/dev/null
    docker volume rm "$vol" >/dev/null
    return
  fi
  assert_eq "$available" "1" "pgmq is an available extension" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 \
    -c "CREATE ROLE app LOGIN" \
    -c "CREATE DATABASE appdb OWNER app" >/dev/null \
    || { ko "$t" "could not create the non-superuser owner"; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U app -d appdb -v ON_ERROR_STOP=1 \
    -c "CREATE EXTENSION pgmq" \
    -c "SELECT pgmq.create('jobs')" \
    -c "SELECT pgmq.send('jobs', '{\"n\": 1}')" >/dev/null \
    || { ko "$t" "CREATE EXTENSION pgmq / create / send failed as the database owner"; fail_dump "$t" "$name"; return; }

  local first second archived left
  first=$(docker exec "$name" psql -U app -d appdb -At -c "SELECT message->>'n' FROM pgmq.read('jobs', 30, 1)")
  assert_eq "$first" "1" "read returns the message" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  second=$(docker exec "$name" psql -U app -d appdb -At -c "SELECT count(*) FROM pgmq.read('jobs', 30, 1)")
  assert_eq "$second" "0" "the visibility timeout hides it from a second read" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  archived=$(docker exec "$name" psql -U app -d appdb -At -c "SELECT pgmq.archive('jobs', 1::bigint)")
  assert_eq "$archived" "t" "archive removes it from the queue" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  left=$(docker exec "$name" psql -U app -d appdb -At -c "SELECT queue_length FROM pgmq.metrics('jobs')")
  assert_eq "$left" "0" "the queue is empty after the archive" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_s3_unreachable_pg_stays_up() {
  local name=t-s3down-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg "$name" "$vol" -e "WAL_DROP_THRESHOLD_MB=999999" -e "PGBACKREST_WATCHER_DEBUG=1"
  wait_for_pg "$name" || { ko t_s3_unreachable_pg_stays_up "no startup"; return; }
  # wait for stanza-create
  sleep 4

  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int); INSERT INTO t SELECT g FROM generate_series(1,1000) g; SELECT pg_switch_wal();" >/dev/null
  sleep 3

  # The watcher runs stanza-create on its first iteration on a fresh volume and
  # records it; its next run regardless of the bucket's state is an hour away.
  local stamp_deadline=$(($(date +%s) + 60)) stamped=0
  while [ "$(date +%s)" -lt "$stamp_deadline" ]; do
    if docker exec "$name" grep -q '^last_stanza_create_at=[1-9]' /var/lib/postgresql/data/.pgbackrest_backup_state 2>/dev/null; then
      stamped=1; break
    fi
    sleep 1
  done
  if [ "$stamped" != 1 ]; then
    ko t_s3_unreachable_pg_stays_up "watcher did not record its first stanza-create"
    fail_dump t_s3_unreachable_pg_stays_up "$name"
    return
  fi
  local stanza_create_failures_before
  stanza_create_failures_before=$(docker logs "$name" 2>&1 | grep -c "pgbackrest-watcher: stanza-create: exited")

  log "stopping MinIO to simulate S3 outage"
  docker stop "$MINIO" >/dev/null
  for i in 1 2 3 4; do
    docker exec "$name" psql -U postgres -c "INSERT INTO t SELECT g FROM generate_series(1,100000) g; SELECT pg_switch_wal();" >/dev/null 2>&1
  done

  local alive
  alive=$(docker exec "$name" psql -U postgres -At -c "SELECT 1" 2>/dev/null || echo "DEAD")
  assert_eq "$alive" "1" "postgres alive after S3 outage" || { ko t_s3_unreachable_pg_stays_up ""; docker start "$MINIO" >/dev/null; return; }

  # failed_count only climbs when a FOREGROUND archive-push observes the
  # async worker's .error status file — and that file only exists after the
  # async upload attempt burned its own network timeouts against the dead
  # endpoint (60s+ when docker stop leaves the address blackholed instead of
  # refusing — which of the two you get is not deterministic). Two
  # consequences the old 30s single-shot poll raced (and lost on main twice
  # in 8 days): the chain needs MORE TIME than any polite window, and it
  # needs FRESH archive_command invocations after the error lands — the
  # switches above all fire before the async attempt has failed. So keep
  # switching WAL inside the poll and size the deadline for pgbackrest's own
  # timeouts, not for the fastest runner.
  local failed_count=0
  local deadline=$(($(date +%s) + 180))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    docker exec "$name" psql -U postgres -c "INSERT INTO t SELECT g FROM generate_series(1,1000) g; SELECT pg_switch_wal();" >/dev/null 2>&1
    failed_count=$(docker exec "$name" psql -U postgres -At -c "SELECT failed_count FROM pg_stat_archiver" 2>/dev/null || echo 0)
    [ "$failed_count" -ge 1 ] && break
    sleep 3
  done
  if [ "$failed_count" -lt 1 ]; then
    ko t_s3_unreachable_pg_stays_up "pg_stat_archiver.failed_count should grow under S3 outage; got $failed_count"
    docker start "$MINIO" >/dev/null
    return
  fi

  # stanza-create holds the archive lock archive-push needs, for as long as the
  # bucket keeps it waiting. With the bucket down `pgbackrest info` gives the
  # watcher no answer, and the watcher leaves stanza-create alone: an iteration
  # reaches that decision during the outage, and none logs a stanza-create
  # failure.
  local waiting_deadline=$(($(date +%s) + 150)) waited=0
  while [ "$(date +%s)" -lt "$waiting_deadline" ]; do
    if logs_have "$name" "pgbackrest-watcher: stanza-create: waiting — pgbackrest info gave no answer"; then
      waited=1; break
    fi
    sleep 3
  done
  local stanza_create_failures
  stanza_create_failures=$(docker logs "$name" 2>&1 | grep -c "pgbackrest-watcher: stanza-create: exited")
  if [ "$waited" != 1 ] || [ "$stanza_create_failures" != "$stanza_create_failures_before" ]; then
    ko t_s3_unreachable_pg_stays_up "watcher should hold stanza-create back while the bucket is unreachable; held back=${waited}, stanza-create failure lines ${stanza_create_failures_before} before the outage and ${stanza_create_failures} after"
    fail_dump t_s3_unreachable_pg_stays_up "$name"
    docker start "$MINIO" >/dev/null
    return
  fi

  log "restarting MinIO; archiver should catch up"
  docker start "$MINIO" >/dev/null

  # Same async shape on the way back: the spool's queued segments retry when
  # archive_command next fires, so keep switching WAL here too instead of
  # waiting for a tick that may not come inside the window.
  local archived_count=0
  deadline=$(($(date +%s) + 90))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1
    archived_count=$(docker exec "$name" psql -U postgres -At -c "SELECT archived_count FROM pg_stat_archiver" 2>/dev/null || echo 0)
    [ "$archived_count" -ge 1 ] && break
    sleep 3
  done
  if [ "$archived_count" -lt 1 ]; then
    ko t_s3_unreachable_pg_stays_up "archived_count did not climb after S3 came back; got $archived_count"
    return
  fi

  ok t_s3_unreachable_pg_stays_up
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_queue_max_5gib_trips() {
  local name=t-qmax-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"

  # Create a read-only MinIO user so PUTs fail but GETs succeed (info-check
  # passes, async PUTs fail → pg_wal grows, eventually pgBackRest's own
  # archive-push-queue-max=5GiB drops segments).
  mc 'mc admin user add local readonly readonlypass123 >/dev/null 2>&1 || true
      cat > /tmp/p.json <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket","s3:GetBucketLocation"],"Resource":["arn:aws:s3:::*"]}]}
EOF
      mc admin policy create local readonly /tmp/p.json >/dev/null 2>&1 || true
      mc admin policy attach local readonly --user readonly >/dev/null 2>&1 || true' >/dev/null

  # Boot once with valid creds so the bucket has archive.info + a baseline
  # `t` table to insert into, then restart with the read-only creds.
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg "$name" "$vol"
  wait_for_pg "$name" || { ko t_queue_max_5gib_trips "initial boot"; return; }
  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int);" >/dev/null
  docker rm -f "$name" >/dev/null

  # Restart with the read-only creds + a high WAL_DROP_THRESHOLD_MB so only
  # pgBackRest's queue-max can trip. Override archive-push-queue-max via env
  # to a small value so the trip fires deterministically with a few hundred
  # MiB of WAL — pumping 5+ GiB to hit the production default is too long
  # under suite load and tail-of-distribution makes the test flaky.
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_ARCHIVE_BUCKET=$BUCKET" \
    -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_ARCHIVE_REGION=us-east-1 \
    -e WAL_ARCHIVE_KEY=readonly \
    -e WAL_ARCHIVE_SECRET=readonlypass123 \
    -e WAL_ARCHIVE_PATH=/pgbackrest \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e PGBACKREST_ARCHIVE_PUSH_QUEUE_MAX=128MiB \
    -e WAL_DROP_THRESHOLD_MB=999999 \
    -e WAL_LAG_GAP_THRESHOLD_SEGMENTS=1000000 \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_queue_max_5gib_trips "ro boot"; return; }

  log "pumping WAL with read-only creds; queue-max=128MiB so trip is fast"
  docker exec "$name" psql -U postgres -c "ALTER TABLE t ADD COLUMN IF NOT EXISTS payload text;" >/dev/null 2>&1
  # ~80 MiB of WAL per iteration. Pump 12 iterations (~960 MiB) to give the
  # async worker plenty of room to fail PUTs and the spool to overflow the
  # 128 MiB cap.
  for i in $(seq 1 12); do
    docker exec "$name" psql -U postgres -c "INSERT INTO t SELECT g, repeat('x', 1000) FROM generate_series($((i*80000)), $(((i+1)*80000))) g; SELECT pg_switch_wal();" >/dev/null 2>&1
  done

  # Wait up to 30s for the trip line to appear — async worker retry/backoff
  # can lag the foreground archive-push, and queue-max is checked by the
  # async worker, not the foreground.
  local deadline=$(($(date +%s) + 30)) dropped=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    dropped=$(docker logs "$name" 2>&1 | grep -cE "dropped WAL file.*archive queue exceeded" || true)
    [ "$dropped" -ge 1 ] && break
    sleep 2
  done
  if [ "$dropped" -lt 1 ]; then
    ko t_queue_max_5gib_trips "expected 'dropped WAL file ... archive queue exceeded' log lines; got $dropped"
    fail_dump t_queue_max_5gib_trips "$name"
    return
  fi

  local alive
  alive=$(docker exec "$name" psql -U postgres -At -c "SELECT 1" 2>/dev/null || echo DEAD)
  assert_eq "$alive" "1" "postgres alive after queue-max trip" || { ko t_queue_max_5gib_trips ""; return; }

  # The drop returns success to Postgres, so the wrapper's own drop paths
  # never run; with the lag threshold out of reach, the marker can only come
  # from the wrapper reading pgBackRest's drop warning.
  if ! docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_gap_pending; then
    ko t_queue_max_5gib_trips ".pgbackrest_gap_pending not written after pgBackRest dropped its queue"
    fail_dump t_queue_max_5gib_trips "$name"
    return
  fi

  ok t_queue_max_5gib_trips
  note "$dropped 'archive queue exceeded' WAL drops logged at queue-max=128MiB"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_wrapper_drop_on_bad_creds() {
  local name=t-wrap-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"

  # Boot with valid creds to set up a clean stanza, then restart with bad
  # secret + low WAL_DROP_THRESHOLD_MB to make the wrapper-side drop
  # observable in a small WAL window.
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg "$name" "$vol"
  wait_for_pg "$name" || { ko t_wrapper_drop_on_bad_creds "init boot"; return; }
  sleep 6
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int);" >/dev/null
  docker rm -f "$name" >/dev/null

  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_ARCHIVE_BUCKET=$BUCKET" \
    -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_ARCHIVE_REGION=us-east-1 \
    -e WAL_ARCHIVE_KEY=$MINIO_USER \
    -e "WAL_ARCHIVE_SECRET=DELIBERATELY_BAD_CREDS" \
    -e WAL_ARCHIVE_PATH=/pgbackrest \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e WAL_DROP_THRESHOLD_MB=50 \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_wrapper_drop_on_bad_creds "bad-creds boot"; return; }

  for i in 1 2 3 4 5 6; do
    docker exec "$name" psql -U postgres -c "INSERT INTO t SELECT g FROM generate_series($((i*100000)), $(((i+1)*100000))) g; SELECT pg_switch_wal();" >/dev/null 2>&1
  done
  sleep 3

  local wrap_drops
  wrap_drops=$(docker logs "$name" 2>&1 | grep -c "pgbackrest-wrapper:.*dropping" || true)
  if [ "$wrap_drops" -lt 1 ]; then
    ko t_wrapper_drop_on_bad_creds "expected wrapper drop messages; got $wrap_drops"
    fail_dump t_wrapper_drop_on_bad_creds "$name"
    return
  fi

  # No "invalid option" warnings — that was the rename point.
  local invopt
  invopt=$(docker logs "$name" 2>&1 | grep -c "invalid option 'drop-threshold-mb'" || true)
  if [ "$invopt" -gt 0 ]; then
    ko t_wrapper_drop_on_bad_creds "PGBACKREST_DROP_THRESHOLD_MB still pollutes pgbackrest config (rename not applied)"
    return
  fi

  local alive
  alive=$(docker exec "$name" psql -U postgres -At -c "SELECT 1" 2>/dev/null || echo DEAD)
  assert_eq "$alive" "1" "postgres alive" || { ko t_wrapper_drop_on_bad_creds ""; return; }

  ok t_wrapper_drop_on_bad_creds
  note "$wrap_drops wrapper-side drops; 0 'invalid option' warnings"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# Helpers used by the PITR happy/sentinel/quoting tests. Leaves a source DB
# running with a backup taken and a captured target time. Caller reads the
# names back from /tmp/pitr-source-${PG_VERSION}.
setup_pitr_source() {
  local name=t-src-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  # WAL_HEARTBEAT_DISABLED=1: the source cluster doesn't need to keep
  # emitting heartbeat WAL after the initial setup completes. Without
  # this, the source's watcher emits pg_logical_emit_message every
  # poll-interval, archive_timeout=60 forces a segment switch every
  # minute, and any downstream test that exceeds ~60s between
  # source_count_before/source_count_after captures sees a false
  # "leaked write" because the source cluster's own background
  # archiving advanced the count.
  run_archiving_pg "$name" "$vol" -e "WAL_HEARTBEAT_DISABLED=1"
  wait_for_pg "$name" >&2 || return 1
  # wait for stanza-create
  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  # Wait for the watcher's NEEDS_INITIAL_BACKUP to land BEFORE the manual
  # backup + test inserts. Without this guard, the watcher's full and
  # the manual full race; whichever runs LATER becomes the latest base
  # for pgbackrest restore. If the watcher wins, its backup_end_lsn is
  # AFTER the test's target_time, and recovery FATALs with "requested
  # recovery stop point is before consistent recovery point".
  wait_for_watcher_backup "$name" full 60 >&2 || {
    echo "setup_pitr_source: watcher initial full did not land within 60s" >&2
    return 1
  }
  docker exec "$name" psql -U postgres -c "CREATE TABLE pitrtest(id int, marker text, ts timestamptz default now());" >/dev/null
  # Per-cluster path: read the marker so the manual full goes to the same
  # sub-prefix archive_command is pushing to. Restore-side tests read
  # /tmp/pitr-source-path-${PG_VERSION} to point WAL_RECOVER_FROM_PATH at
  # the source's per-cluster sub-prefix.
  docker exec -u postgres "$name" bash -c '
    if [ -f /var/lib/postgresql/data/.pgbackrest_repo_path ]; then
      export PGBACKREST_REPO1_PATH="$(cat /var/lib/postgresql/data/.pgbackrest_repo_path)"
    else
      export PGBACKREST_REPO1_PATH="$WAL_ARCHIVE_PATH"
    fi
    export PGBACKREST_REPO1_S3_BUCKET="$WAL_ARCHIVE_BUCKET"
    export PGBACKREST_REPO1_S3_KEY="$WAL_ARCHIVE_KEY"
    export PGBACKREST_REPO1_S3_KEY_SECRET="$WAL_ARCHIVE_SECRET"
    export PGBACKREST_REPO1_S3_REGION="$WAL_ARCHIVE_REGION"
    export PGBACKREST_REPO1_S3_ENDPOINT="$WAL_ARCHIVE_ENDPOINT"
    pgbackrest --stanza=main backup --type=full
  ' >/dev/null 2>&1
  local source_path
  source_path=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null \
    || echo "/pgbackrest")

  # Insert id=1 (before-target), capture target, insert id=2 (post-target),
  # capture the segment id=2's commit lives in, then insert id=3 + force
  # switches.
  #
  # Sleeps are wider than they look: target_time gets `timestamptz(0)`-rounded
  # to the second, and a target captured too close to the manual backup's
  # stop_time can land < backup_stop_lsn's mapped time once postgres rounds.
  # That trips "requested recovery stop point is before consistent recovery
  # point" on restore. 4 s pre-target + 4 s post-target keeps target safely
  # inside the post-backup WAL window even with sub-second jitter.
  docker exec "$name" psql -U postgres -c "INSERT INTO pitrtest(id,marker) VALUES (1,'before');" >/dev/null
  sleep 4
  local target
  target=$(docker exec "$name" psql -U postgres -At -c "SELECT now()::timestamptz(0)")
  sleep 4
  docker exec "$name" psql -U postgres -c "INSERT INTO pitrtest(id,marker) VALUES (2,'after');" >/dev/null

  # Capture the WAL segment id=2's commit lives in BEFORE issuing any
  # switch. Recovery to `target` STOPS when it sees a record dated > target;
  # id=2's commit is the first such record, and its segment must have
  # shipped to the bucket by the time the restore boots. Probing
  # pg_stat_archiver.last_archived_time (wall-clock) is unsound here —
  # an unrelated earlier segment finishing right then advances the wall-
  # clock without proving the target-spanning segment has shipped.
  local id2_segment
  id2_segment=$(docker exec "$name" psql -U postgres -At -c \
    "SELECT pg_walfile_name(pg_current_wal_lsn())")

  docker exec "$name" psql -U postgres -c "INSERT INTO pitrtest(id,marker) VALUES (3,'much-after'); SELECT pg_switch_wal(); SELECT pg_switch_wal();" >/dev/null

  # Wait for last_archived_wal to reach (>=) id2_segment. Segment names
  # are zero-padded hex on a single timeline, so bash string-compare is
  # the right ordering.
  local archive_deadline=$(($(date +%s) + 90)) shipped_id2=0
  while [ "$(date +%s)" -lt "$archive_deadline" ]; do
    local last_archived_wal
    last_archived_wal=$(docker exec "$name" psql -U postgres -At -c \
      "SELECT last_archived_wal FROM pg_stat_archiver" 2>/dev/null || echo "")
    if [ -n "$last_archived_wal" ]; then
      if [ "$last_archived_wal" = "$id2_segment" ] \
         || [ "$last_archived_wal" \> "$id2_segment" ]; then
        shipped_id2=1; break
      fi
    fi
    docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1 || true
    sleep 2
  done
  if [ "$shipped_id2" != 1 ]; then
    echo "setup_pitr_source: WARN — segment $id2_segment (id=2 post-target commit) did not ship within 90 s; restore-side tests may FATAL with 'recovery ended before configured recovery target was reached'" >&2
  fi

  echo "$target" > "/tmp/pitr-target-${PG_VERSION}"
  echo "$name $vol" > "/tmp/pitr-source-${PG_VERSION}"
  echo "$source_path" > "/tmp/pitr-source-path-${PG_VERSION}"
}

# Read the source service's per-cluster repo path captured by setup_pitr_source.
# Falls back to /pgbackrest for the legacy single-cluster layout.
pitr_source_path() {
  cat "/tmp/pitr-source-path-${PG_VERSION}" 2>/dev/null || echo "/pgbackrest"
}

t_pitr_happy_path() {
  setup_pitr_source >&2 || { ko "${FUNCNAME[0]}" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-rest-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"

  if ! pgbackrest_restore_into "$rest_vol" "$src_path"; then
    ko t_pitr_happy_path "pgbackrest restore failed"; return
  fi
  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_pitr_happy_path "restored pg did not start"; fail_dump t_pitr_happy_path "$rest_name"; return; }

  local rows
  rows=$(docker exec "$rest_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id IN (2,3)")
  if [ "$rows" -ne 0 ]; then
    ko t_pitr_happy_path "rows after target time should be excluded; got $rows"
    return
  fi
  local before
  before=$(docker exec "$rest_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id=1")
  if [ "$before" -ne 1 ]; then
    ko t_pitr_happy_path "id=1 (before target) should be present; got $before"
    return
  fi

  ok t_pitr_happy_path
  docker rm -f "$src_name" "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null
}

t_pitr_sentinel_blocks_retrigger() {
  # Self-contained: own source, own first-restore, own restart-with-different-
  # target. Previous version inherited /tmp/pitr-restored-${PG_VERSION} from
  # t_pitr_happy_path and silently no-op'd if the file was missing — that
  # phantom-pass is no longer possible (and the runner now ko's anything that
  # exits without recording PASS/FAIL anyway), but rebuilding state in-test
  # also makes this runnable in isolation, in any order.
  setup_pitr_source >&2 \
    || { ko t_pitr_sentinel_blocks_retrigger "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-sentinel-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"

  if ! pgbackrest_restore_into "$rest_vol" "$src_path"; then
    ko t_pitr_sentinel_blocks_retrigger "pgbackrest restore failed"; return
  fi
  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  # Boot 1: original target, recover + promote, insert a post-promote row.
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" \
    || { ko t_pitr_sentinel_blocks_retrigger "boot 1: restored pg did not start"; fail_dump t_pitr_sentinel_blocks_retrigger "$rest_name"; return; }
  wait_for_promoted "$rest_name" \
    || { ko t_pitr_sentinel_blocks_retrigger "boot 1: did not promote"; fail_dump t_pitr_sentinel_blocks_retrigger "$rest_name"; return; }
  docker exec "$rest_name" psql -U postgres -c "INSERT INTO pitrtest(id,marker) VALUES (100,'post-promote');" >/dev/null \
    || { ko t_pitr_sentinel_blocks_retrigger "post-promote insert failed"; return; }
  docker rm -f "$rest_name" >/dev/null

  # Boot 2: change target to a far-past time. The .pitr_configured /
  # .pgbackrest_restored markers must keep the wrapper from re-staging
  # recovery — replaying again on a promoted timeline would corrupt the
  # cluster. Verify by asserting the post-promote row survives.
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=2020-01-01 00:00:00+00" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" \
    || { ko t_pitr_sentinel_blocks_retrigger "boot 2: pg did not start"; fail_dump t_pitr_sentinel_blocks_retrigger "$rest_name"; return; }

  # The sentinel marker is written by configure_pgbackrest_recovery's
  # "previous PITR replay completed" branch. Either marker (.pitr_configured
  # or .pgbackrest_restored) is enough to gate retrigger; the older
  # configure_pgbackrest_recovery path uses .pitr_configured.
  if ! docker exec "$rest_name" bash -c 'test -f /var/lib/postgresql/data/.pitr_configured || test -f /var/lib/postgresql/data/.pgbackrest_restored'; then
    ko t_pitr_sentinel_blocks_retrigger "neither .pitr_configured nor .pgbackrest_restored marker present after boot 2"
    fail_dump t_pitr_sentinel_blocks_retrigger "$rest_name"
    return
  fi
  local rows
  rows=$(docker exec "$rest_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id=100")
  if [ "$rows" != "1" ]; then
    ko t_pitr_sentinel_blocks_retrigger "post-promote row should be preserved on restart with different target; got $rows"
    fail_dump t_pitr_sentinel_blocks_retrigger "$rest_name"
    return
  fi

  ok t_pitr_sentinel_blocks_retrigger
  docker rm -f "$rest_name" "$src_name" >/dev/null
  docker volume rm "$rest_vol" "$src_vol" >/dev/null
}

t_empty_volume_restore_refuses_when_no_backup() {
  local name=t-norestore-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  # Empty volume + WAL_RECOVER_FROM_* + recovery target against an empty bucket.
  # Under the v2 image-owned-restore design, restore_from_pgbackrest_if_empty_volume
  # is the only path that populates PGDATA — when it can't find a backup, the
  # wrapper must `exit 1` rather than silently degrading to a vanilla initdb,
  # which would mask data loss for an operator who set the wrong recover-from
  # env vars. Pins the loud-refuse guarantee.
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e WAL_RECOVER_FROM_PATH=/pgbackrest \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=2026-01-01 00:00:00+00" \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null

  # Wait for the container to exit (max 30s — pgbackrest fails fast on
  # missing backup set).
  local deadline=$(($(date +%s) + 30)) status="running"
  while [ "$(date +%s)" -lt "$deadline" ]; do
    status=$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || echo "missing")
    [ "$status" = "exited" ] && break
    sleep 1
  done
  if [ "$status" != "exited" ]; then
    ko t_empty_volume_restore_refuses_when_no_backup "wrapper should have exited; status=$status"
    fail_dump t_empty_volume_restore_refuses_when_no_backup "$name"
    return
  fi

  local exit_code; exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$name")
  if [ "$exit_code" = "0" ]; then
    ko t_empty_volume_restore_refuses_when_no_backup "wrapper exited 0; expected non-zero refusal"
    return
  fi

  if ! wait_for_log_line "$name" "The point-in-time restore couldn't read the archive"; then
    ko t_empty_volume_restore_refuses_when_no_backup "expected the restore refusal in logs"
    fail_dump t_empty_volume_restore_refuses_when_no_backup "$name"
    return
  fi

  # Wrapper must have refused before initdb / configure_pgbackrest_recovery
  # ran — none of these files should exist.
  if docker run --rm -v "$vol:/data" alpine test -f /data/PG_VERSION; then
    ko t_empty_volume_restore_refuses_when_no_backup "PG_VERSION should not exist; initdb must not have run"
    return
  fi
  if docker run --rm -v "$vol:/data" alpine test -f /data/.pitr_staging; then
    ko t_empty_volume_restore_refuses_when_no_backup ".pitr_staging should not exist (recovery never staged)"
    return
  fi
  if docker run --rm -v "$vol:/data" alpine test -f /data/conf.d/pgbackrest-recovery.conf; then
    ko t_empty_volume_restore_refuses_when_no_backup "conf.d/pgbackrest-recovery.conf should not exist"
    return
  fi
  ok t_empty_volume_restore_refuses_when_no_backup
  note "wrapper exit=$exit_code; PGDATA untouched"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_recovery_target_apostrophe_escaped() {
  setup_pitr_source >&2 || { ko "${FUNCNAME[0]}" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-apos-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"
  pgbackrest_restore_into "$rest_vol" "$src_path"

  # An apostrophe in the target value would, without escaping, terminate
  # the recovery_target_time = '...' string in pgbackrest-recovery.conf
  # and let the rest of the value smuggle a setting. With escaping,
  # postgres simply parses the string and rejects the (now-invalid)
  # timestamp value cleanly.
  local malicious="2099-01-01 00:00:00+00'; archive_command = 'rm -rf /'"
  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$malicious" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  sleep 6

  # The conf file should:
  #   1. Have the apostrophe doubled ('' inside the value) so the entire
  #      malicious string lives INSIDE the recovery_target_time = '...'
  #      assignment.
  #   2. Never have an archive_command directive at the start of a line —
  #      that would mean the injection escaped the value and registered as
  #      its own setting.
  local recovery_conf
  recovery_conf=$(docker run --rm -v "$rest_vol:/data" alpine cat /data/conf.d/pgbackrest-recovery.conf 2>/dev/null)
  if echo "$recovery_conf" | grep -E "^archive_command" >/dev/null; then
    ko t_recovery_target_apostrophe_escaped "apostrophe injection produced a top-level archive_command directive"
    echo "  conf: $recovery_conf"
    return
  fi
  if ! echo "$recovery_conf" | grep "''; archive_command = ''rm" >/dev/null; then
    ko t_recovery_target_apostrophe_escaped "apostrophe was not doubled (expected ' → '')"
    echo "  conf: $recovery_conf"
    return
  fi
  ok t_recovery_target_apostrophe_escaped
  docker rm -f "$rest_name" "$src_name" >/dev/null
  docker volume rm "$rest_vol" "$src_vol" >/dev/null
}

t_pitr_retry_after_failed_staging() {
  setup_pitr_source >&2 || { ko "${FUNCNAME[0]}" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-retry-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"
  pgbackrest_restore_into "$rest_vol" "$src_path"

  # First attempt: target unreachable (in the future).
  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=2099-01-01 00:00:00+00" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  sleep 8

  # Container should be exited with .pitr_staging present, no .pitr_configured.
  local status
  status=$(docker inspect -f '{{.State.Status}}' "$rest_name")
  assert_eq "$status" "exited" "first attempt should fail" || { ko t_pitr_retry_after_failed_staging "first attempt didn't fail as expected"; return; }

  # Second attempt: corrected target.
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  docker rm -f "$rest_name" >/dev/null
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null

  # Poll for the staging log instead of `sleep 6 + single grep`. The fixed
  # sleep was racy on slow CI runners — `docker run -d` returns when the
  # container is created, not when it starts, and wrapper.sh runs cert
  # checks + conf rendering + state-dir wiring before reaching
  # configure_pgbackrest_recovery. On busy hosts the staging log can land
  # 8+ seconds after `docker run` returns, past the old fixed sleep.
  local deadline=$(($(date +%s) + 30)) found=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if logs_have "$rest_name" "PITR replay staged (target=$target)"; then
      found=1; break
    fi
    sleep 2
  done
  if [ "$found" != "1" ]; then
    ko t_pitr_retry_after_failed_staging "second attempt did not re-stage with new target within 30s"
    fail_dump t_pitr_retry_after_failed_staging "$rest_name"
    return
  fi
  ok t_pitr_retry_after_failed_staging
  docker rm -f "$rest_name" "$src_name" >/dev/null
  docker volume rm "$rest_vol" "$src_vol" >/dev/null
}

t_disable_cleanup() {
  local name=t-disable-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg "$name" "$vol"
  wait_for_pg "$name" || { ko t_disable_cleanup "init"; return; }
  sleep 6

  # Drop a user file in conf.d/ to verify it's preserved.
  docker exec -u postgres "$name" bash -c "echo '# user' > /var/lib/postgresql/data/conf.d/user.conf"
  docker rm -f "$name" >/dev/null

  # Restart with NO WAL_ARCHIVE_*.
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_disable_cleanup "restart"; return; }
  sleep 2

  if docker exec "$name" test -f /var/lib/postgresql/data/conf.d/pgbackrest.conf; then
    ko t_disable_cleanup "conf.d/pgbackrest.conf should be removed"; return
  fi
  if ! docker exec "$name" test -f /var/lib/postgresql/data/conf.d/user.conf; then
    ko t_disable_cleanup "user file removed (should be preserved)"; return
  fi
  if docker exec "$name" test -d /var/lib/postgresql/data/pgbackrest-spool; then
    ko t_disable_cleanup "pgbackrest-spool/ should be removed"; return
  fi
  if docker exec "$name" test -f /etc/pgbackrest/pgbackrest.conf; then
    ko t_disable_cleanup "/etc/pgbackrest/pgbackrest.conf should be removed"; return
  fi
  # Watcher state files are scoped to a particular archive bucket — disabling
  # archiving must clear them so a future re-enable starts from
  # NEEDS_INITIAL_BACKUP and not a stale "last full was X" cache.
  if docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_backup_state; then
    ko t_disable_cleanup ".pgbackrest_backup_state should be removed when archiving is disabled"; return
  fi
  if docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_gap_pending; then
    ko t_disable_cleanup ".pgbackrest_gap_pending should be removed when archiving is disabled"; return
  fi
  local mode
  mode=$(docker exec "$name" psql -U postgres -At -c "SHOW archive_mode")
  assert_eq "$mode" "off" "archive_mode should revert to off" || { ko t_disable_cleanup ""; return; }
  ok t_disable_cleanup
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# ----- watcher / image-owned base backup tests -------------------------------
#
# These cover the watcher daemon (pgbackrest-backup-watcher.sh) added in the
# image-owned-base-backups change set: NEEDS_INITIAL_BACKUP, gap-recovery
# triggered by .pgbackrest_gap_pending, periodic full + diff cadence,
# empty-volume restore from S3, retention-driven expire, and the dual-repo
# guard. Tests pass WAL_BACKUP_POLL_INTERVAL_SECONDS=5 and
# WAL_BACKUP_GAP_RECOVERY_BACKOFF_SECONDS=10 so the watcher's decision loop
# turns over fast enough for second-scale assertions.
#
# Standby-branch coverage (HA replica exits early via pg_is_in_recovery) is
# intentionally out of scope: this single-host harness has no replication
# topology. The is_standby() function is small + black-box-tested via the
# postgres-ha repo's e2e once HA backups land.

# Count backups by type using `pgbackrest info` text output. The text format
# emits one indented `<type> backup: ...` line per backup, where <type> is
# full|diff|incr — easy to grep without pulling in jq or python (neither is in
# the postgres-ssl image).
count_backups_of_type() {
  local container="$1" want_type="$2"
  docker exec -u postgres "$container" bash -c "
    export PGBACKREST_REPO1_S3_BUCKET=\"\$WAL_ARCHIVE_BUCKET\"
    export PGBACKREST_REPO1_S3_KEY=\"\$WAL_ARCHIVE_KEY\"
    export PGBACKREST_REPO1_S3_KEY_SECRET=\"\$WAL_ARCHIVE_SECRET\"
    export PGBACKREST_REPO1_S3_REGION=\"\$WAL_ARCHIVE_REGION\"
    export PGBACKREST_REPO1_S3_ENDPOINT=\"\$WAL_ARCHIVE_ENDPOINT\"
    if [ -f /var/lib/postgresql/data/.pgbackrest_repo_path ]; then
      export PGBACKREST_REPO1_PATH=\"\$(cat /var/lib/postgresql/data/.pgbackrest_repo_path)\"
    else
      export PGBACKREST_REPO1_PATH=\"\${WAL_ARCHIVE_PATH:-/pgbackrest}\"
    fi
    pgbackrest --stanza=main info 2>/dev/null | grep -cE '^[[:space:]]+${want_type} backup: ' || true
  " 2>/dev/null | tail -1
}

# Boot an archiving service tuned for fast watcher iteration.
run_archiving_pg_fast_watcher() {
  local name="$1" vol="$2"; shift 2
  run_archiving_pg "$name" "$vol" \
    -e "WAL_BACKUP_POLL_INTERVAL_SECONDS=5" \
    -e "WAL_BACKUP_GAP_RECOVERY_BACKOFF_SECONDS=10" \
    "$@"
}

# Wait for the watcher to log a successful backup of the given type, with a
# deadline (default 60s). Returns 0 on hit, 1 on timeout.
wait_for_watcher_backup() {
  local container="$1" want_type="$2" deadline_secs="${3:-60}"
  local deadline=$(($(date +%s) + deadline_secs))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if logs_have "$container" "pgbackrest-watcher: backup --type=${want_type} completed"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# Count backups of a type in an EXPLICIT repo path, rather than in whatever the
# container's marker currently points at (count_backups_of_type). Two things
# need this: asserting a previous cluster's prefix still holds its backups after
# archiving moved off it, and probing at all from a container whose PGDATA is
# not the volume root. This is the same per-call PGBACKREST_REPO1_PATH override
# mono's usePitrHistories uses to enumerate a bucket's histories.
count_backups_at_path() {
  local container="$1" want_type="$2" path="$3"
  docker exec -u postgres "$container" bash -c "
    export PGBACKREST_REPO1_S3_BUCKET=\"\$WAL_ARCHIVE_BUCKET\"
    export PGBACKREST_REPO1_S3_KEY=\"\$WAL_ARCHIVE_KEY\"
    export PGBACKREST_REPO1_S3_KEY_SECRET=\"\$WAL_ARCHIVE_SECRET\"
    export PGBACKREST_REPO1_S3_REGION=\"\$WAL_ARCHIVE_REGION\"
    export PGBACKREST_REPO1_S3_ENDPOINT=\"\$WAL_ARCHIVE_ENDPOINT\"
    export PGBACKREST_REPO1_PATH=\"$path\"
    pgbackrest --stanza=main info 2>/dev/null | grep -cE '^[[:space:]]+${want_type} backup: ' || true
  " 2>/dev/null | tail -1
}

# Objects under a repo path (a leading-slash path concatenates onto the bucket).
# Used as the "the previous cluster's prefix was not touched" measurement.
bucket_objects_under() {
  mc "mc ls --recursive local/${BUCKET}${1} 2>/dev/null | wc -l" | tail -1 | tr -d ' '
}

# The cluster's live system_identifier, read from pg_control rather than from
# the repo-path marker — the assertions have to compare the marker against an
# independently-derived identity, not against itself.
cluster_sysid() {
  local container="$1" pgdata="${2:-/var/lib/postgresql/data}"
  docker exec "$container" pg_controldata "$pgdata" 2>/dev/null \
    | awk -F: '/Database system identifier/ { gsub(/[ \t]/,"",$2); print $2 }'
}

# Shut postgres down through pg_ctl so pg_control records "shut down", then drop
# the container. `docker rm -f` alone is not clean on this image — bash as PID 1
# never forwards the signal, so postgres is SIGKILLed and the cluster is left
# "in production" (upgrade-job.sh recovers from that, but a test asserting the
# archive path should not also be exercising crash recovery).
stop_pg_clean() {
  local name="$1" pgdata="${2:-/var/lib/postgresql/data}"
  docker exec "$name" gosu postgres pg_ctl -D "$pgdata" -w -t 60 -m fast stop >/dev/null 2>&1 || true
  docker rm -f "$name" >/dev/null 2>&1 || true
}

# Run the one-shot upgrade job against a volume. No network: the job never
# touches S3. Sets JOB_OUT / JOB_RC like test/e2e-upgrade.sh's run_job.
run_upgrade_job() {
  local vol="$1" mode="${2:-upgrade}"
  JOB_OUT=$(docker run --rm --label postgres-ssl-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" \
    "$UPG_JOB_IMAGE" "$mode" 2>&1)
  JOB_RC=$?
}

# Run a shell snippet against a stopped volume (planting or reading state
# between two containers' lifetimes). Uses the job image because it is the one
# image guaranteed to exist for both majors in the pair.
in_stopped_volume() {
  local vol="$1" snippet="$2"
  docker run --rm --label postgres-ssl-e2e=1 \
    -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$UPG_JOB_IMAGE" -c "$snippet"
}

t_watcher_initial_full() {
  local name=t-init-full-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  # Render the template overrides, then keep them out of pgBackRest's JSON.
  # PGBACKREST_START_FAST=n cancels the harness-wide =y (docker keeps the last
  # -e), so this full runs with the image default; the assertions below check
  # the config/env precedence, not checkpoint timing: on this empty cluster a
  # spread checkpoint completes in well under a second.
  run_archiving_pg_fast_watcher "$name" "$vol" \
    -e PGBACKREST_START_FAST=n \
    -e PGBACKREST_BACKUP_PROCESS_MAX=4 \
    -e PGBACKREST_ARCHIVE_PUSH_PROCESS_MAX=3 \
    -e PGBACKREST_ARCHIVE_GET_PROCESS_MAX=3 \
    -e PGBACKREST_RESTORE_PROCESS_MAX=24
  wait_for_pg "$name" || { ko t_watcher_initial_full "no startup"; fail_dump t_watcher_initial_full "$name"; return; }

  # Force a WAL switch so the watcher sees ARCHIVED_COUNT > 0 and trips
  # NEEDS_INITIAL_BACKUP. Without traffic it could sit idle indefinitely.
  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null

  if ! wait_for_watcher_backup "$name" full 60; then
    ko t_watcher_initial_full "watcher did not take an initial full within 60s"
    fail_dump t_watcher_initial_full "$name"
    return
  fi

  # State file should have last_full_at populated.
  if ! docker exec "$name" grep -q "^last_full_at=" /var/lib/postgresql/data/.pgbackrest_backup_state; then
    ko t_watcher_initial_full ".pgbackrest_backup_state missing last_full_at"
    fail_dump t_watcher_initial_full "$name"
    return
  fi

  # `pgbackrest info` should show exactly one full.
  local fulls
  fulls=$(count_backups_of_type "$name" full)
  if [ "$fulls" != "1" ]; then
    ko t_watcher_initial_full "expected 1 full in repo, got $fulls"
    return
  fi
  if ! docker exec -u postgres "$name" bash -e -o pipefail -c '
    pgbackrest --stanza=main info --output=json | jq empty
    env PGBACKREST_START_FAST=y pgbackrest help backup start-fast | grep -Fx "current: true"
    env -u PGBACKREST_START_FAST pgbackrest help backup start-fast | grep -Fx "current: false"
    for setting in backup:4 archive-push:3 archive-get:3 restore:24; do
      output=$(pgbackrest help "${setting%:*}" process-max)
      grep -Fx "current: ${setting#*:}" <<<"$output"
    done
  '; then
    ko t_watcher_initial_full "template overrides corrupted JSON or command-specific worker counts"
    fail_dump t_watcher_initial_full "$name"
    return
  fi
  ok t_watcher_initial_full
  note "initial full landed; .pgbackrest_backup_state populated"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# The watcher adds --start-fast when a spread backup-start checkpoint could
# reach pgBackRest's db-timeout (2 x completion_target x checkpoint_timeout,
# see decide_backup_start_fast), and leaves the decision to the operator when
# PGBACKREST_START_FAST is set. A bare `-e PGBACKREST_START_FAST` keeps the
# first container free of any harness-wide value (docker drops a variable
# named without a value that the harness shell does not export).
t_backup_start_fast_when_checkpoint_outlasts_db_timeout() {
  local t=t_backup_start_fast_when_checkpoint_outlasts_db_timeout
  local name=t-start-fast-${PG_VERSION}
  local vol=${name}-vol
  local line="backup start: a spread checkpoint could wait up to 2160s"
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg_fast_watcher "$name" "$vol" -e PGBACKREST_START_FAST
  wait_for_pg "$name" || { ko "$t" "no startup"; fail_dump "$t" "$name"; return; }
  # 20min x 0.9 x 2 = 2160s > 1800s db-timeout. Reloadable, so no restart.
  docker exec "$name" psql -U postgres \
    -c "ALTER SYSTEM SET checkpoint_timeout = '20min';" \
    -c "SELECT pg_reload_conf();" >/dev/null
  for _ in $(seq 1 15); do
    grep -q "stanza-create completed" <<<"$(docker logs "$name" 2>&1)" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null
  if ! wait_for_watcher_backup "$name" full 60; then
    ko "$t" "watcher did not take an initial full within 60s"
    fail_dump "$t" "$name"
    return
  fi
  if ! grep -qF "$line" <<<"$(docker logs "$name" 2>&1)"; then
    ko "$t" "watcher did not switch to --start-fast for checkpoint_timeout=20min"
    fail_dump "$t" "$name"
    return
  fi
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null

  # Operator's explicit choice: same server settings, no heuristic.
  reset_bucket
  new_volume "$vol"
  run_archiving_pg_fast_watcher "$name" "$vol" -e PGBACKREST_START_FAST=n
  wait_for_pg "$name" || { ko "$t" "no startup (explicit)"; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U postgres \
    -c "ALTER SYSTEM SET checkpoint_timeout = '20min';" \
    -c "SELECT pg_reload_conf();" >/dev/null
  for _ in $(seq 1 15); do
    grep -q "stanza-create completed" <<<"$(docker logs "$name" 2>&1)" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null
  if ! wait_for_watcher_backup "$name" full 60; then
    ko "$t" "explicit PGBACKREST_START_FAST=n: no initial full within 60s"
    fail_dump "$t" "$name"
    return
  fi
  if grep -qF "backup start: a spread checkpoint" <<<"$(docker logs "$name" 2>&1)"; then
    ko "$t" "watcher overrode an explicit PGBACKREST_START_FAST"
    fail_dump "$t" "$name"
    return
  fi
  ok "$t"
  note "--start-fast chosen for checkpoint_timeout=20min; explicit PGBACKREST_START_FAST left alone"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_watcher_periodic_full() {
  local name=t-period-full-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg_fast_watcher "$name" "$vol"
  wait_for_pg "$name" || { ko t_watcher_periodic_full "no startup"; return; }

  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 || { ko t_watcher_periodic_full "no initial full"; return; }

  # Backdate last_full_at to epoch 0 so the periodic check fires on the next
  # poll. Surgical state-file edit (key=value lines, write-replace), no env
  # override needed.
  docker exec -u postgres "$name" bash -c '
    f=/var/lib/postgresql/data/.pgbackrest_backup_state
    grep -v "^last_full_at=" "$f" > "$f.tmp" 2>/dev/null || true
    echo "last_full_at=0" >> "$f.tmp"
    mv "$f.tmp" "$f"
  '

  # Write a sentinel into the log so we can scope grep to the SECOND backup.
  local before_count
  before_count=$(docker logs "$name" 2>&1 | grep -c "backup --type=full completed" || true)

  # Watcher polls every 5s; give it three cycles.
  local deadline=$(($(date +%s) + 30)) hit=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local now_count
    now_count=$(docker logs "$name" 2>&1 | grep -c "backup --type=full completed" || true)
    if [ "$now_count" -gt "$before_count" ]; then hit=1; break; fi
    sleep 2
  done
  if [ "$hit" != "1" ]; then
    ko t_watcher_periodic_full "watcher did not take periodic full after backdating last_full_at"
    fail_dump t_watcher_periodic_full "$name"
    return
  fi

  local fulls
  fulls=$(count_backups_of_type "$name" full)
  if [ "$fulls" != "2" ]; then
    ko t_watcher_periodic_full "expected 2 fulls in repo after periodic, got $fulls"
    return
  fi
  ok t_watcher_periodic_full
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_watcher_periodic_diff() {
  local name=t-period-diff-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  # Diffs are off by default (WAL_BACKUP_DIFF_INTERVAL_HOURS=0) — block-
  # incremental fulls + daily-full cadence already cover the window. Opt in
  # for the test so we can exercise the diff branch of decide_action().
  run_archiving_pg_fast_watcher "$name" "$vol" -e "WAL_BACKUP_DIFF_INTERVAL_HOURS=24"
  wait_for_pg "$name" || { ko t_watcher_periodic_diff "no startup"; return; }

  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 || { ko t_watcher_periodic_diff "no initial full"; return; }

  # Keep last_full_at fresh, backdate last_diff_at. Watcher should pick
  # `diff` (full not due, diff anchor stale).
  docker exec -u postgres "$name" bash -c '
    f=/var/lib/postgresql/data/.pgbackrest_backup_state
    awk -v now=$(date +%s) "
      BEGIN { seen_full=0; seen_diff=0 }
      /^last_full_at=/ { print \"last_full_at=\" now; seen_full=1; next }
      /^last_diff_at=/ { print \"last_diff_at=0\"; seen_diff=1; next }
      { print }
      END {
        if (!seen_full) print \"last_full_at=\" now
        if (!seen_diff) print \"last_diff_at=0\"
      }
    " "$f" > "$f.tmp"
    mv "$f.tmp" "$f"
  '

  if ! wait_for_watcher_backup "$name" diff 30; then
    ko t_watcher_periodic_diff "watcher did not take diff within 30s"
    fail_dump t_watcher_periodic_diff "$name"
    return
  fi

  local diffs
  diffs=$(count_backups_of_type "$name" diff)
  if [ "$diffs" -lt 1 ]; then
    ko t_watcher_periodic_diff "expected ≥1 diff in repo, got $diffs"
    return
  fi
  # Full count must still be 1 — diff branch must not have promoted to full.
  local fulls
  fulls=$(count_backups_of_type "$name" full)
  if [ "$fulls" != "1" ]; then
    ko t_watcher_periodic_diff "diff branch promoted to full unexpectedly (full count=$fulls)"
    return
  fi
  ok t_watcher_periodic_diff
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_watcher_gap_recovery_full() {
  local name=t-gap-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg_fast_watcher "$name" "$vol"
  wait_for_pg "$name" || { ko t_watcher_gap_recovery_full "no startup"; return; }

  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 || { ko t_watcher_gap_recovery_full "no initial full"; return; }

  local before_diff_count
  before_diff_count=$(docker logs "$name" 2>&1 | grep -c "backup --type=diff completed" || true)

  # Drop the gap marker by hand (simulates a wrapper-touched failure where
  # we want recovery without orchestrating a real archive-push outage).
  # On the next iteration, gap_recovery_step sees the marker, back-fills
  # state with current catalog max, and waits for the catalog to advance.
  docker exec -u postgres "$name" touch /var/lib/postgresql/data/.pgbackrest_gap_pending

  # Force WAL to keep flowing so archive-push runs and the catalog advances
  # past the back-filled detection point. Once advance is observed, the
  # state machine fires a diff backup to anchor a fresh restore point.
  # Loop because a single switch may race the watcher's next iteration —
  # the diff fires the iteration AFTER catalog advance is observed.
  local deadline=$(($(date +%s) + 60)) hit=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1
    local logs now_diff_count
    logs=$(docker logs "$name" 2>&1)
    now_diff_count=$(echo "$logs" | grep -c "backup --type=diff completed" || true)
    if [ "$now_diff_count" -gt "$before_diff_count" ] \
       && echo "$logs" | grep "cleared by gap-recovery diff" >/dev/null; then
      hit=1; break
    fi
    sleep 3
  done
  if [ "$hit" != "1" ]; then
    ko t_watcher_gap_recovery_full "watcher did not take gap-recovery diff or did not log 'cleared by gap-recovery diff'"
    fail_dump t_watcher_gap_recovery_full "$name"
    return
  fi

  # Marker should be cleared by clear_gap_recovery_state() after the diff.
  if docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_gap_pending; then
    ko t_watcher_gap_recovery_full ".pgbackrest_gap_pending was not cleared after gap-recovery diff"
    return
  fi

  ok t_watcher_gap_recovery_full
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_dual_repo_archives_to_own_bucket() {
  # End-to-end: a restored fork archives WAL to its OWN bucket post-promote
  # while source's bucket rejects any leaked writes. Pins the dual-repo
  # design (REPO1 = own writable bucket, REPO2 = source read-only) where
  # archive-push in pgBackRest 2.58 fans out to all configured repos — both
  # the read-only creds at the boundary AND wrapper.sh's post-promote
  # repo2-drop have to be in place for the fork to archive cleanly.
  setup_pitr_source >&2 || { ko "${FUNCNAME[0]}" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)

  # Read-only creds for the fork's WAL_RECOVER_FROM_* — production parallel
  # where the source service hands the fork narrow read-only credentials.
  mc 'mc admin user add local rofork rofork123pass >/dev/null 2>&1 || true
      cat > /tmp/p-rofork.json <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket","s3:GetBucketLocation"],"Resource":["arn:aws:s3:::*"]}]}
EOF
      mc admin policy create local rofork /tmp/p-rofork.json >/dev/null 2>&1 || true
      mc admin policy attach local rofork --user rofork >/dev/null 2>&1 || true' >/dev/null

  local fork_bucket=pgbackrest-fork
  mc "mc rm -r --force local/${fork_bucket} >/dev/null 2>&1; mc mb -p local/${fork_bucket} >/dev/null"

  local source_count_before
  source_count_before=$(mc "mc ls --recursive local/${BUCKET} | wc -l" | tail -1 | tr -d ' ')

  local fork_name=t-fork-archive-${PG_VERSION}
  local fork_vol=${fork_name}-vol
  new_volume "$fork_vol"
  docker rm -f "$fork_name" >/dev/null 2>&1 || true
  docker run -d --name "$fork_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_ARCHIVE_BUCKET=$fork_bucket" \
    -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_ARCHIVE_REGION=us-east-1 \
    -e WAL_ARCHIVE_KEY=$MINIO_USER \
    -e WAL_ARCHIVE_SECRET=$MINIO_PASS \
    -e WAL_ARCHIVE_PATH=/pgbackrest \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=rofork \
    -e WAL_RECOVER_FROM_SECRET=rofork123pass \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -e WAL_BACKUP_POLL_INTERVAL_SECONDS=5 \
    -v "$fork_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null

  wait_for_pg "$fork_name" || { ko t_dual_repo_archives_to_own_bucket "fork pg did not start"; fail_dump t_dual_repo_archives_to_own_bucket "$fork_name"; return; }
  wait_for_promoted "$fork_name" || { ko t_dual_repo_archives_to_own_bucket "fork did not promote"; fail_dump t_dual_repo_archives_to_own_bucket "$fork_name"; return; }

  # Generate WAL post-promote so the watcher has something to back up.
  docker exec "$fork_name" psql -U postgres -c "CREATE TABLE forkprobe(id int); INSERT INTO forkprobe VALUES (1); SELECT pg_switch_wal();" >/dev/null

  # Wait up to 180 s for the watcher's first full to land. Under suite load
  # the fork's bootstrap_pgbackrest_stanza fork can race the watcher poll —
  # the watcher's first few backup attempts return "has a stanza-create
  # been performed?" until stanza-create catches up. Each retry is on a 5 s
  # poll, so even with 5–10 retries the second-or-third try succeeds well
  # within the bumped window. 90 s was tight enough that a slow stanza-
  # create + a couple of retry windows tipped past it.
  if ! wait_for_watcher_backup "$fork_name" full 180; then
    ko t_dual_repo_archives_to_own_bucket "watcher did not take initial full into fork bucket"
    fail_dump t_dual_repo_archives_to_own_bucket "$fork_name"
    return
  fi

  # Fork bucket must have a backup + WAL.
  local fork_count
  fork_count=$(mc "mc ls --recursive local/${fork_bucket} | wc -l" | tail -1 | tr -d ' ')
  if [ "$fork_count" -lt 5 ]; then
    ko t_dual_repo_archives_to_own_bucket "fork bucket should have backup files; got $fork_count"
    fail_dump t_dual_repo_archives_to_own_bucket "$fork_name"
    return
  fi

  # Source bucket must be unchanged — no fork writes accepted (read-only
  # creds reject any archive-push that fanned out to repo2 on Boot 1).
  local source_count_after
  source_count_after=$(mc "mc ls --recursive local/${BUCKET} | wc -l" | tail -1 | tr -d ' ')
  if [ "$source_count_after" -ne "$source_count_before" ]; then
    ko t_dual_repo_archives_to_own_bucket "source bucket leaked writes from fork; before=$source_count_before after=$source_count_after"
    return
  fi

  ok t_dual_repo_archives_to_own_bucket
  note "fork wrote $fork_count objects to own bucket; source untouched ($source_count_before objects)"
  mc "mc rm -r --force local/${fork_bucket}" >/dev/null 2>&1 || true
  docker rm -f "$src_name" "$fork_name" >/dev/null
  docker volume rm "$src_vol" "$fork_vol" >/dev/null
}

t_empty_volume_restore_from_s3() {
  # Source: standalone archiving service with a base backup + a "before-target"
  # row, captured target time, and "after-target" rows.
  setup_pitr_source >&2 || { ko "${FUNCNAME[0]}" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-empty-restore-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"

  # KEY DIFFERENCE vs. t_pitr_happy_path: no manual `pgbackrest_restore_into`.
  # The empty volume + WAL_RECOVER_FROM_* + POSTGRES_RECOVERY_TARGET_TIME must
  # cause wrapper.sh to run `pgbackrest restore` itself before docker-entrypoint
  # touches anything. This is the v2 "restore from S3 directly" path.
  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_empty_volume_restore_from_s3 "restored pg did not start"; fail_dump t_empty_volume_restore_from_s3 "$rest_name"; return; }

  # The recovery-only restartpoint knobs must reach the postgres process on
  # the replay boot. They are best-effort triggers (restartpoints still require
  # a source checkpoint record), but inheriting an arbitrarily loose local
  # checkpoint policy would defeat the mitigation entirely.
  if ! docker exec "$rest_name" sh -c \
    "ps aux | grep '[p]ostgres.*checkpoint_timeout=30s.*max_wal_size=512MB'" >/dev/null; then
    ko t_empty_volume_restore_from_s3 "replay boot did not receive recovery-only restartpoint args"
    fail_dump t_empty_volume_restore_from_s3 "$rest_name"
    return
  fi

  # The .pgbackrest_restored marker must exist (set by
  # restore_from_pgbackrest_if_empty_volume after a successful restore).
  if ! docker exec "$rest_name" test -f /var/lib/postgresql/data/.pgbackrest_restored; then
    ko t_empty_volume_restore_from_s3 ".pgbackrest_restored marker missing — wrapper did not run pgbackrest restore"
    fail_dump t_empty_volume_restore_from_s3 "$rest_name"
    return
  fi

  # configure_pgbackrest_recovery must have stayed out of the way (its conf.d
  # include would duplicate what `pgbackrest restore` already wrote).
  if docker exec "$rest_name" test -f /var/lib/postgresql/data/conf.d/pgbackrest-recovery.conf; then
    ko t_empty_volume_restore_from_s3 "conf.d/pgbackrest-recovery.conf must not be written when .pgbackrest_restored is set"
    return
  fi
  if docker exec "$rest_name" test -f /var/lib/postgresql/data/.pitr_staging; then
    ko t_empty_volume_restore_from_s3 ".pitr_staging must not be written on the empty-volume restore path"
    return
  fi

  # The replay-window guard must have been staged: `pgbackrest restore`
  # leaves hot_standby at its default (on), which would let clients read
  # the base-backup state mid-replay. The wrapper stages hot_standby=off in
  # its own conf.d file; it survives until the next boot's
  # configure_pgbackrest_recovery sees recovery genuinely done (removal is
  # covered by t_restored_marker_persists_across_restarts).
  if ! docker exec "$rest_name" test -f /var/lib/postgresql/data/conf.d/pgbackrest-restore-hot-standby.conf; then
    ko t_empty_volume_restore_from_s3 "conf.d/pgbackrest-restore-hot-standby.conf missing — replaying fork would be readable at the base-backup state"
    fail_dump t_empty_volume_restore_from_s3 "$rest_name"
    return
  fi

  # Time travel verified: id=1 (before target) present, id=2,3 (after) absent.
  local rows_before rows_after
  rows_before=$(docker exec "$rest_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id=1")
  rows_after=$(docker exec "$rest_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id IN (2,3)")
  if [ "$rows_before" != "1" ]; then
    ko t_empty_volume_restore_from_s3 "id=1 (before target) should be present; got $rows_before"
    return
  fi
  if [ "$rows_after" != "0" ]; then
    ko t_empty_volume_restore_from_s3 "id=2,3 (after target) should be absent; got $rows_after"
    return
  fi

  # recovery.signal is consumed on promote. A subsequent boot must therefore
  # use the ordinary postgres arguments; otherwise the aggressive recovery
  # tuning silently leaks into production traffic.
  docker restart "$rest_name" >/dev/null
  wait_for_pg "$rest_name" || { ko t_empty_volume_restore_from_s3 "post-promote restart did not start"; fail_dump t_empty_volume_restore_from_s3 "$rest_name"; return; }
  if docker exec "$rest_name" sh -c \
    "ps aux | grep '[p]ostgres.*checkpoint_timeout=30s.*max_wal_size=512MB'" >/dev/null; then
    ko t_empty_volume_restore_from_s3 "recovery-only restartpoint args leaked into post-promote boot"
    fail_dump t_empty_volume_restore_from_s3 "$rest_name"
    return
  fi

  ok t_empty_volume_restore_from_s3
  docker rm -f "$rest_name" "$src_name" >/dev/null
  docker volume rm "$rest_vol" "$src_vol" >/dev/null
}

# Whether <container> authenticates <role> with <password>. Connects to the
# container's own non-loopback address: pg_hba trusts the socket and
# loopback, so this is the route that asks for the password.
accepts_password() {
  local container="$1" password="$2" role="${3:-postgres}"
  local out
  out=$(docker exec -e PGHOSTADDR= -e PGHOST= -e PGCONNECT_TIMEOUT=5 \
    -e "PGPASSWORD=$password" -e "PGUSER=$role" "$container" \
    sh -c 'psql -h "$(hostname -i | cut -d" " -f1)" -d postgres -Atc "SELECT 1"' 2>/dev/null) || return 1
  [ "$out" = "1" ]
}

# Poll accepts_password: the password is set by a background helper a moment
# after the promote.
wait_for_accepted_password() {
  local container="$1" password="$2" timeout="${3:-60}"
  local deadline=$(($(date +%s) + timeout))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    accepts_password "$container" "$password" && return 0
    sleep 1
  done
  return 1
}

# ----- read-only credential --------------------------------------------------

# psql as <role> with <password> over the container's non-loopback address
# (the route that asks for a password, see accepts_password). Prints psql's
# stdout and stderr; the exit status is psql's.
ro_psql() {
  local container="$1" role="$2" password="$3"; shift 3
  docker exec -e PGHOSTADDR= -e PGHOST= -e PGCONNECT_TIMEOUT=5 \
    -e "PGPASSWORD=$password" -e "PGUSER=$role" "$container" \
    sh -c 'psql -h "$(hostname -i | cut -d" " -f1)" -v ON_ERROR_STOP=1 -At "$@" 2>&1' psql "$@"
}

# Poll accepts_password for <role>: the role is set up by a background helper
# a moment after postgres accepts connections.
wait_for_role_password() {
  local container="$1" password="$2" role="$3" timeout="${4:-60}"
  local deadline=$(($(date +%s) + timeout))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    accepts_password "$container" "$password" "$role" && return 0
    sleep 1
  done
  return 1
}

# A fresh volume started with READONLY_POSTGRES_PASSWORD has the role from its first
# boot: it logs in over the network, reads what the superuser wrote (in a
# database created afterwards too) and is refused every write, also after the
# session turns default_transaction_read_only off.
t_read_only_credential_on_a_fresh_volume() {
  local t=t_read_only_credential_on_a_fresh_volume
  local name=t-ro-fresh-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READONLY_POSTGRES_PASSWORD=ro-one -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  wait_for_role_password "$name" ro-one railway_readonly \
    || { ko "$t" "railway_readonly was not accepted with READONLY_POSTGRES_PASSWORD"; fail_dump "$t" "$name"; return; }

  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 -q \
    -c "CREATE TABLE notes (id int primary key, body text)" \
    -c "INSERT INTO notes VALUES (1, 'kept')" \
    -c "CREATE DATABASE later" >/dev/null \
    || { ko "$t" "superuser setup failed"; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U postgres -d later -v ON_ERROR_STOP=1 -q \
    -c "CREATE SCHEMA app" -c "CREATE TABLE app.items (id int)" -c "INSERT INTO app.items VALUES (7)" >/dev/null \
    || { ko "$t" "superuser setup in the second database failed"; fail_dump "$t" "$name"; return; }

  local out
  out=$(ro_psql "$name" railway_readonly ro-one -d postgres -c "SELECT body FROM notes")
  assert_eq "$out" "kept" "reads a table the superuser created after the role" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ro_psql "$name" railway_readonly ro-one -d later -c "SELECT id FROM app.items")
  assert_eq "$out" "7" "reads a schema of a database created after the role" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  out=$(ro_psql "$name" railway_readonly ro-one -d postgres -c "INSERT INTO notes VALUES (2, 'x')")
  assert_contains "$out" "read-only transaction" "an INSERT is refused" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ro_psql "$name" railway_readonly ro-one -d postgres -c "SET default_transaction_read_only = off" -c "INSERT INTO notes VALUES (2, 'x')")
  assert_contains "$out" "permission denied" "an INSERT is refused with the session setting turned off" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ro_psql "$name" railway_readonly ro-one -d postgres -c "SET default_transaction_read_only = off" -c "DELETE FROM notes")
  assert_contains "$out" "permission denied" "a DELETE is refused with the session setting turned off" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(ro_psql "$name" railway_readonly ro-one -d postgres -c "SET default_transaction_read_only = off" -c "DROP TABLE notes")
  assert_contains "$out" "must be owner" "a DROP is refused with the session setting turned off" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  out=$(docker exec "$name" psql -U postgres -At -c "SELECT rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolbypassrls FROM pg_roles WHERE rolname = 'railway_readonly'")
  assert_eq "$out" "f|f|f|f|f" "the role holds no attribute beyond LOGIN" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(docker exec "$name" psql -U postgres -At -c "SELECT body FROM notes ORDER BY id")
  assert_eq "$out" "kept" "the table is as the superuser left it" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# The role follows the variables on every start of a volume that already has
# data: added on a redeploy, its password replaced on the next, moved to
# another name when READONLY_POSTGRES_USER changes, and no longer a way in once
# READONLY_POSTGRES_PASSWORD is gone. The password never reaches the server log, with
# log_statement at its most verbose.
t_read_only_credential_follows_the_variables() {
  local t=t_read_only_credential_follows_the_variables
  local name=t-ro-follow-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 -q \
    -c "CREATE TABLE notes (id int primary key, body text)" \
    -c "INSERT INTO notes VALUES (1, 'kept')" \
    -c "ALTER SYSTEM SET log_statement = 'all'" >/dev/null \
    || { ko "$t" "superuser setup failed"; fail_dump "$t" "$name"; return; }
  local out
  out=$(docker exec "$name" psql -U postgres -At -c "SELECT count(*) FROM pg_roles WHERE rolname = 'railway_readonly'")
  assert_eq "$out" "0" "no role without READONLY_POSTGRES_PASSWORD" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  # Added on a redeploy of the existing volume.
  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READONLY_POSTGRES_PASSWORD=ro-first-secret -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start with READONLY_POSTGRES_PASSWORD"; fail_dump "$t" "$name"; return; }
  wait_for_role_password "$name" ro-first-secret railway_readonly \
    || { ko "$t" "railway_readonly was not accepted on the existing volume"; fail_dump "$t" "$name"; return; }
  out=$(ro_psql "$name" railway_readonly ro-first-secret -d postgres -c "SELECT body FROM notes")
  assert_eq "$out" "kept" "reads the data that was there before the role" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  if docker logs "$name" 2>&1 | grep -F "ro-first-secret" >/dev/null; then
    ko "$t" "READONLY_POSTGRES_PASSWORD reached the server log"; return
  fi

  # A new password on the next redeploy.
  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READONLY_POSTGRES_PASSWORD=ro-second-secret -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start with the new password"; fail_dump "$t" "$name"; return; }
  wait_for_role_password "$name" ro-second-secret railway_readonly \
    || { ko "$t" "the new READONLY_POSTGRES_PASSWORD was not accepted"; fail_dump "$t" "$name"; return; }
  if accepts_password "$name" ro-first-secret railway_readonly; then
    ko "$t" "the previous READONLY_POSTGRES_PASSWORD is still accepted"; fail_dump "$t" "$name"; return
  fi
  if docker logs "$name" 2>&1 | grep -F "ro-second-secret" >/dev/null; then
    ko "$t" "the new READONLY_POSTGRES_PASSWORD reached the server log"; return
  fi

  # Another name: the new role works, the old one is no longer a way in.
  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READONLY_POSTGRES_USER=reporting -e READONLY_POSTGRES_PASSWORD=ro-second-secret -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start with READONLY_POSTGRES_USER"; fail_dump "$t" "$name"; return; }
  wait_for_role_password "$name" ro-second-secret reporting \
    || { ko "$t" "the role named by READONLY_POSTGRES_USER was not accepted"; fail_dump "$t" "$name"; return; }
  if accepts_password "$name" ro-second-secret railway_readonly; then
    ko "$t" "the role under the previous name is still accepted"; fail_dump "$t" "$name"; return
  fi

  # Variables removed: no role this image created logs in any more.
  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start without the variables"; fail_dump "$t" "$name"; return; }
  local deadline=$(($(date +%s) + 60)) logins=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    logins=$(docker exec "$name" psql -U postgres -At -c "SELECT count(*) FROM pg_roles WHERE rolcanlogin AND rolname IN ('railway_readonly', 'reporting')" 2>/dev/null)
    [ "$logins" = "0" ] && break
    sleep 1
  done
  assert_eq "$logins" "0" "neither role can log in once READONLY_POSTGRES_PASSWORD is gone" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  if accepts_password "$name" ro-second-secret reporting; then
    ko "$t" "the role is still accepted after READONLY_POSTGRES_PASSWORD was removed"; fail_dump "$t" "$name"; return
  fi
  out=$(docker exec "$name" psql -U postgres -At -c "SELECT body FROM notes")
  assert_eq "$out" "kept" "the data is untouched" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# The two variables were first named READ_ONLY_PASSWORD and READ_ONLY_USER. A
# database set up under those names keeps its role on this image, and where
# both names are set the new one decides.
t_read_only_credential_reads_the_earlier_variable_names() {
  local t=t_read_only_credential_reads_the_earlier_variable_names
  local name=t-ro-earlier-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READ_ONLY_USER=reporting -e READ_ONLY_PASSWORD=ro-earlier -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  wait_for_role_password "$name" ro-earlier reporting \
    || { ko "$t" "the role was not accepted under the earlier variable names"; fail_dump "$t" "$name"; return; }

  # Both names on the next redeploy: the new ones decide.
  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READ_ONLY_USER=reporting -e READ_ONLY_PASSWORD=ro-earlier \
    -e READONLY_POSTGRES_USER=railway_readonly -e READONLY_POSTGRES_PASSWORD=ro-new -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start with both names"; fail_dump "$t" "$name"; return; }
  wait_for_role_password "$name" ro-new railway_readonly \
    || { ko "$t" "the role named by READONLY_POSTGRES_USER was not accepted"; fail_dump "$t" "$name"; return; }
  if accepts_password "$name" ro-earlier reporting; then
    ko "$t" "the role under the earlier names is still accepted"; fail_dump "$t" "$name"; return
  fi

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# A role of the same name that this image did not create belongs to the
# database's owner: its password, its settings and what it can write stay as
# they were, the log says why nothing was set up, and READONLY_POSTGRES_USER is the
# way out.
t_read_only_credential_leaves_a_foreign_role() {
  local t=t_read_only_credential_leaves_a_foreign_role
  local name=t-ro-foreign-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 -q \
    -c "CREATE ROLE railway_readonly LOGIN PASSWORD 'their-own'" \
    -c "CREATE TABLE jobs (id int)" \
    -c "GRANT INSERT, SELECT ON jobs TO railway_readonly" >/dev/null \
    || { ko "$t" "superuser setup failed"; fail_dump "$t" "$name"; return; }

  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READONLY_POSTGRES_PASSWORD=ro-one -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start with READONLY_POSTGRES_PASSWORD"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "this image did not create it" 60 \
    || { ko "$t" "the log does not say the existing role was left alone"; fail_dump "$t" "$name"; return; }
  accepts_password "$name" their-own railway_readonly \
    || { ko "$t" "the existing role lost its own password"; fail_dump "$t" "$name"; return; }
  if accepts_password "$name" ro-one railway_readonly; then
    ko "$t" "the existing role was given READONLY_POSTGRES_PASSWORD"; fail_dump "$t" "$name"; return
  fi
  local out
  out=$(ro_psql "$name" railway_readonly their-own -d postgres -c "INSERT INTO jobs VALUES (1) RETURNING id")
  assert_contains "$out" "1" "the existing role still writes where it was granted" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READONLY_POSTGRES_USER=reader -e READONLY_POSTGRES_PASSWORD=ro-one -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start with READONLY_POSTGRES_USER"; fail_dump "$t" "$name"; return; }
  wait_for_role_password "$name" ro-one reader \
    || { ko "$t" "the role named by READONLY_POSTGRES_USER was not accepted"; fail_dump "$t" "$name"; return; }
  accepts_password "$name" their-own railway_readonly \
    || { ko "$t" "the existing role lost its password when another name was used"; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# pg_read_all_data reads pg_authid, and an MD5 verifier is enough to log in
# as its role where pg_hba.conf accepts md5. While a role that can log in has
# one, the credential is not set up and the log says what to do; once that
# password is stored as SCRAM the next start sets it up.
t_read_only_credential_waits_for_scram_passwords() {
  local t=t_read_only_credential_waits_for_scram_passwords
  local name=t-ro-md5-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 -q \
    -c "SET password_encryption = 'md5'" \
    -c "CREATE ROLE legacy LOGIN PASSWORD 'legacy-pass'" >/dev/null 2>&1 \
    || { ko "$t" "could not create a role with an MD5 password"; fail_dump "$t" "$name"; return; }

  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READONLY_POSTGRES_PASSWORD=ro-one -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start with READONLY_POSTGRES_PASSWORD"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "still has an MD5 password" 60 \
    || { ko "$t" "the log does not say why the credential was not set up"; fail_dump "$t" "$name"; return; }
  local out
  out=$(docker exec "$name" psql -U postgres -At -c "SELECT count(*) FROM pg_roles WHERE rolname = 'railway_readonly'")
  assert_eq "$out" "0" "no read-only role while an MD5 password exists" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 -q \
    -c "SET password_encryption = 'scram-sha-256'" \
    -c "ALTER ROLE legacy PASSWORD 'legacy-pass'" >/dev/null \
    || { ko "$t" "could not store the password as SCRAM"; fail_dump "$t" "$name"; return; }
  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READONLY_POSTGRES_PASSWORD=ro-one -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start after the password change"; fail_dump "$t" "$name"; return; }
  wait_for_role_password "$name" ro-one railway_readonly \
    || { ko "$t" "the credential was not set up once every password was SCRAM"; fail_dump "$t" "$name"; return; }
  out=$(ro_psql "$name" railway_readonly ro-one -d postgres -c "SELECT count(*) FROM pg_authid WHERE rolpassword LIKE 'md5%'")
  assert_eq "$out" "0" "no MD5 verifier is readable" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# The superuser's own MD5 password is the one case this image can settle: it
# was given that password. The same password is stored again as SCRAM and the
# credential is set up on that start. A superuser password this service was
# not given is left exactly as it is.
t_read_only_credential_stores_superuser_md5_password_as_scram() {
  local t=t_read_only_credential_stores_superuser_md5_password_as_scram
  local name=t-ro-su-md5-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start"; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 -q \
    -c "SET password_encryption = 'md5'" \
    -c "ALTER ROLE postgres PASSWORD 'test'" >/dev/null 2>&1 \
    || { ko "$t" "could not store the superuser password as MD5"; fail_dump "$t" "$name"; return; }
  local out
  out=$(docker exec "$name" psql -U postgres -At -c "SELECT left(rolpassword, 3) FROM pg_authid WHERE rolname = 'postgres'")
  assert_eq "$out" "md5" "the superuser starts with an MD5 password" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READONLY_POSTGRES_PASSWORD=ro-one -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start with READONLY_POSTGRES_PASSWORD"; fail_dump "$t" "$name"; return; }
  wait_for_role_password "$name" ro-one railway_readonly \
    || { ko "$t" "the credential was not set up on the start that stored the password again"; fail_dump "$t" "$name"; return; }
  out=$(docker exec "$name" psql -U postgres -At -c "SELECT left(rolpassword, 13) FROM pg_authid WHERE rolname = 'postgres'")
  assert_eq "$out" "SCRAM-SHA-256" "the superuser password is stored as SCRAM" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  accepts_password "$name" test postgres \
    || { ko "$t" "the superuser's password is no longer accepted"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "the same password is stored as SCRAM now" 30 \
    || { ko "$t" "the log does not say the password was stored again"; fail_dump "$t" "$name"; return; }
  if docker logs "$name" 2>&1 | grep -F "ro-one" >/dev/null; then
    ko "$t" "READONLY_POSTGRES_PASSWORD reached the server log"; return
  fi

  # A password this service was not given: nothing to store again.
  docker exec "$name" psql -U postgres -v ON_ERROR_STOP=1 -q \
    -c "SET password_encryption = 'md5'" \
    -c "ALTER ROLE postgres PASSWORD 'set-by-hand'" >/dev/null 2>&1 \
    || { ko "$t" "could not store another superuser password as MD5"; fail_dump "$t" "$name"; return; }
  docker rm -f "$name" >/dev/null
  spawn "$name" "$vol" -e POSTGRES_PASSWORD=test -e READONLY_POSTGRES_PASSWORD=ro-one -v "$vol:/var/lib/postgresql/data"
  wait_for_pg "$name" || { ko "$t" "postgres did not start with a superuser password set by hand"; fail_dump "$t" "$name"; return; }
  wait_for_log_line "$name" "still has an MD5 password" 60 \
    || { ko "$t" "the log does not say why the credential was not set up"; fail_dump "$t" "$name"; return; }
  out=$(docker exec "$name" psql -U postgres -At -c "SELECT rolpassword = 'md5' || md5('set-by-hand' || rolname) FROM pg_authid WHERE rolname = 'postgres'")
  assert_eq "$out" "t" "a superuser password set by hand is left as it is" || { ko "$t" ""; fail_dump "$t" "$name"; return; }
  out=$(docker exec "$name" psql -U postgres -At -c "SELECT rolcanlogin FROM pg_roles WHERE rolname = 'railway_readonly'")
  assert_eq "$out" "f" "the read-only role cannot log in while an MD5 password exists" || { ko "$t" ""; fail_dump "$t" "$name"; return; }

  ok "$t"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_restored_fork_superuser_password_is_its_own() {
  # The source runs with one password and the fork is created with another:
  # the shape of a source whose password changed between the recovery target
  # and the restore. The restored pg_authid carries the source's password,
  # and the only credential the fork's clients have is the fork's own
  # POSTGRES_PASSWORD.
  local t="${FUNCNAME[0]}"
  if ! rebuild_image; then ko "$t" "could not rebuild $IMAGE"; return; fi
  setup_pitr_source >&2 || { ko "$t" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local fork_name=t-fork-password-${PG_VERSION}
  local fork_vol=${fork_name}-vol
  # Quotes, a backslash and a dollar sign: the value must reach ALTER ROLE
  # byte for byte.
  local fork_password='fork'"'"'s "own" \secret $1'
  new_volume "$fork_vol"

  # Control: the probe measures password authentication.
  if ! accepts_password "$src_name" test; then
    ko "$t" "control: source should accept its own password over TCP"; fail_dump "$t" "$src_name"; return
  fi
  if accepts_password "$src_name" not-the-password; then
    ko "$t" "control: source accepted a wrong password, so the probe proves nothing"; return
  fi

  docker rm -f "$fork_name" >/dev/null 2>&1 || true
  docker run -d --name "$fork_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e "POSTGRES_PASSWORD=$fork_password" \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -v "$fork_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$fork_name" || { ko "$t" "fork did not start"; fail_dump "$t" "$fork_name"; return; }
  wait_for_promoted "$fork_name" || { ko "$t" "fork did not promote"; fail_dump "$t" "$fork_name"; return; }
  if ! wait_for_accepted_password "$fork_name" "$fork_password" 60; then
    ko "$t" "fork refuses its own POSTGRES_PASSWORD after the restore"; fail_dump "$t" "$fork_name"; return
  fi
  if ! wait_for_log_line "$fork_name" "pitr-restore: superuser password set" 30; then
    ko "$t" "fork did not report setting its superuser password"; fail_dump "$t" "$fork_name"; return
  fi
  if accepts_password "$fork_name" test; then
    ko "$t" "fork still accepts the source's password"; return
  fi
  if docker exec "$fork_name" test -f /var/lib/postgresql/data/.pitr_superuser_password_pending; then
    ko "$t" "pending marker survived a successful password set"; return
  fi
  local rows
  rows=$(docker exec "$fork_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id=1")
  if [ "$rows" != "1" ]; then
    ko "$t" "restored data should hold id=1; got $rows"; return
  fi

  # Once per restore: a password the operator sets afterwards survives a
  # restart with POSTGRES_PASSWORD still holding the creation-time value.
  docker exec "$fork_name" psql -U postgres -c "ALTER ROLE postgres PASSWORD 'operator-set'" >/dev/null
  docker restart "$fork_name" >/dev/null
  wait_for_pg "$fork_name" || { ko "$t" "fork did not come back after restart"; fail_dump "$t" "$fork_name"; return; }
  sleep 8
  if ! accepts_password "$fork_name" operator-set; then
    ko "$t" "a restart reset the password the operator had set"; fail_dump "$t" "$fork_name"; return
  fi
  if accepts_password "$fork_name" "$fork_password"; then
    ko "$t" "a restart reapplied POSTGRES_PASSWORD over the operator's password"; return
  fi
  local logs sets
  logs=$(docker logs "$fork_name" 2>&1)
  sets=$(grep -c "pitr-restore: superuser password set" <<<"$logs" || true)
  if [ "$sets" != "1" ]; then
    ko "$t" "password should be set exactly once per restore; log shows $sets"; return
  fi

  ok "$t"
  docker rm -f "$fork_name" "$src_name" >/dev/null
  docker volume rm "$fork_vol" "$src_vol" >/dev/null
}

t_staged_restore_superuser_password_is_its_own() {
  # Same contract on the other restore path: a volume populated by an
  # external `pgbackrest restore`, where the wrapper stages the replay
  # through conf.d. Statement logging is forced on in the restored cluster
  # so the test can also read what the password change left in the log.
  local t="${FUNCNAME[0]}"
  if ! rebuild_image; then ko "$t" "could not rebuild $IMAGE"; return; fi
  setup_pitr_source >&2 || { ko "$t" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-staged-password-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  local fork_password=staged-fork-secret-7f3a
  new_volume "$rest_vol"

  if ! pgbackrest_restore_into "$rest_vol" "$src_path"; then
    ko "$t" "pgbackrest restore failed"; return
  fi
  docker run --rm -v "$rest_vol:/var/lib/postgresql/data" --entrypoint /bin/bash "$IMAGE" \
    -c "echo \"log_statement = 'all'\" >> /var/lib/postgresql/data/postgresql.auto.conf" >/dev/null

  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e "POSTGRES_PASSWORD=$fork_password" \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko "$t" "restored pg did not start"; fail_dump "$t" "$rest_name"; return; }
  wait_for_promoted "$rest_name" || { ko "$t" "restored pg did not promote"; fail_dump "$t" "$rest_name"; return; }
  if ! wait_for_accepted_password "$rest_name" "$fork_password" 60; then
    ko "$t" "restored service refuses its own POSTGRES_PASSWORD"; fail_dump "$t" "$rest_name"; return
  fi
  if accepts_password "$rest_name" test; then
    ko "$t" "restored service still accepts the source's password"; return
  fi

  local logs
  logs=$(docker logs "$rest_name" 2>&1)
  # Control: statement logging really is on, so an absent password means
  # the session kept it out, not that nothing is logged.
  if [[ "$logs" != *"statement: SELECT pg_is_in_recovery()"* ]]; then
    ko "$t" "control: statement logging is not on, so the log check proves nothing"; fail_dump "$t" "$rest_name"; return
  fi
  if [[ "$logs" == *"$fork_password"* ]]; then
    ko "$t" "the password appears in the container log"; return
  fi

  ok "$t"
  docker rm -f "$rest_name" "$src_name" >/dev/null
  docker volume rm "$rest_vol" "$src_vol" >/dev/null
}

t_retention_expires_old_fulls() {
  local name=t-retain-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  # Retention=2 means at most 2 fulls retained. After the third full, the
  # oldest is expired by `pgbackrest expire` (which runs automatically after
  # every backup) along with any WAL it pinned.
  run_archiving_pg_fast_watcher "$name" "$vol" -e "WAL_BACKUP_RETENTION_FULL=2"
  wait_for_pg "$name" || { ko t_retention_expires_old_fulls "no startup"; return; }

  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 || { ko t_retention_expires_old_fulls "no initial full"; return; }

  # Take two more fulls back-to-back via direct pgbackrest invocation. Each
  # invocation runs `pgbackrest expire` after the backup commits. Use
  # take_pgbackrest_backup so the per-cluster repo path is honored.
  for i in 2 3; do
    take_pgbackrest_backup "$name" full || { ko t_retention_expires_old_fulls "manual full #$i failed"; return; }
  done

  local fulls
  fulls=$(count_backups_of_type "$name" full)
  if [ "$fulls" != "2" ]; then
    ko t_retention_expires_old_fulls "expected 2 fulls retained after expire, got $fulls"
    fail_dump t_retention_expires_old_fulls "$name"
    return
  fi

  # Confirm the rendered conf carries repo1-retention-full=2 (was rendered
  # from WAL_BACKUP_RETENTION_FULL by render_pgbackrest_conf).
  if ! docker exec "$name" grep -q "^repo1-retention-full=2" /etc/pgbackrest/pgbackrest.conf; then
    ko t_retention_expires_old_fulls "WAL_BACKUP_RETENTION_FULL not rendered into pgbackrest.conf"
    return
  fi

  ok t_retention_expires_old_fulls
  note "took 3 fulls; oldest expired; 2 retained"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# ----- defense-in-depth + lifecycle tests ------------------------------------
#
# These cover the customer-perceived PITR window contract end-to-end and the
# volume × bucket lifecycle transitions that surface in real ops. The mono
# mutation pre-validates target ≥ earliestBackupAt, but that check can be
# stale by the time the workflow boots the restored container, and operators
# hitting the image directly bypass the mutation entirely. So the image must
# carry the same loud-refuse guarantee.

# Run a manual `pgbackrest backup --type=<type>` inside the container, with
# all REPO1_S3_* env vars exported from the WAL_ARCHIVE_* set the wrapper
# already populated. Triggers `pgbackrest expire` automatically post-backup.
take_pgbackrest_backup() {
  local container="$1" backup_type="${2:-full}"
  docker exec -u postgres "$container" bash -c "
    export PGBACKREST_REPO1_S3_BUCKET=\"\$WAL_ARCHIVE_BUCKET\"
    export PGBACKREST_REPO1_S3_KEY=\"\$WAL_ARCHIVE_KEY\"
    export PGBACKREST_REPO1_S3_KEY_SECRET=\"\$WAL_ARCHIVE_SECRET\"
    export PGBACKREST_REPO1_S3_REGION=\"\$WAL_ARCHIVE_REGION\"
    export PGBACKREST_REPO1_S3_ENDPOINT=\"\$WAL_ARCHIVE_ENDPOINT\"
    if [ -f /var/lib/postgresql/data/.pgbackrest_repo_path ]; then
      export PGBACKREST_REPO1_PATH=\"\$(cat /var/lib/postgresql/data/.pgbackrest_repo_path)\"
    else
      export PGBACKREST_REPO1_PATH=\"\${WAL_ARCHIVE_PATH:-/pgbackrest}\"
    fi
    pgbackrest --stanza=main backup --type=$backup_type
  " >/dev/null 2>&1
}

# Count zst-compressed WAL segments under any cluster sub-path's archive/main/
# tree. With per-cluster paths, the prefix changed from
# pgbackrest/archive/main to pgbackrest/cluster-<sysid>/archive/main, so walk
# the whole bucket-prefix tree rather than hardcoding either layout.
count_archived_wal_segments() {
  mc "mc find local/${BUCKET}/pgbackrest --name '*.zst' 2>/dev/null | wc -l" \
    | tail -1 | tr -d ' '
}

# G1. An archive_command failure that loses no WAL takes no backup.
# archive-push fails for a while (pg_stat_archiver.failed_count grows) with the
# wrapper's drop threshold out of reach, so Postgres keeps every segment and
# archives them all once pushes work again. The WAL chain in the bucket stays
# whole: the watcher follows the failure, takes no diff, never writes
# .pgbackrest_gap_pending, and folds the failures into its anchor.
t_watcher_archive_failure_without_wal_loss_takes_no_backup() {
  local name=t-arch-fail-${PG_VERSION}
  local vol=${name}-vol
  local user=t-arch-fail-user
  local pass=t-arch-fail-pass-12345
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  # Dedicated MinIO user the test can disable/enable mid-flight without
  # locking out the harness's admin creds. Idempotent — if a prior failed
  # run left the user behind, recreate it cleanly.
  mc "
    mc admin user remove local ${user} >/dev/null 2>&1 || true
    mc admin user add local ${user} ${pass}
    mc admin policy attach local readwrite --user ${user} 2>/dev/null || true
  " >/dev/null

  # Threshold absurdly high so the wrapper NEVER drops on its own: Postgres
  # keeps every segment it could not archive, and the only signal the
  # watcher has is failed_count growing past last_full_failed_count.
  # archive_timeout=5 so failed_count grows in seconds, not minutes.
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_ARCHIVE_BUCKET=$BUCKET" \
    -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_ARCHIVE_REGION=us-east-1 \
    -e "WAL_ARCHIVE_KEY=${user}" \
    -e "WAL_ARCHIVE_SECRET=${pass}" \
    -e WAL_ARCHIVE_PATH=/pgbackrest \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e WAL_DROP_THRESHOLD_MB=999999 \
    -e POSTGRES_ARCHIVE_TIMEOUT=5 \
    -e WAL_BACKUP_POLL_INTERVAL_SECONDS=5 \
    -e WAL_BACKUP_GAP_RECOVERY_BACKOFF_SECONDS=10 \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_watcher_archive_failure_without_wal_loss_takes_no_backup "no startup"; fail_dump t_watcher_archive_failure_without_wal_loss_takes_no_backup "$name"; return; }

  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int); SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 || { ko t_watcher_archive_failure_without_wal_loss_takes_no_backup "no initial full"; fail_dump t_watcher_archive_failure_without_wal_loss_takes_no_backup "$name"; return; }

  local before_diff_count
  before_diff_count=$(docker logs "$name" 2>&1 | grep -c "running pgbackrest backup --type=diff" || true)

  # Switch the user to read-only → PutObject fails with AccessDenied →
  # archive_command returns non-zero (wrapper threshold not met) → Postgres
  # bumps failed_count. Disabling the user entirely would produce
  # InvalidAccessKeyId, which the archive-push wrapper instant-drops (exit 0)
  # to avoid stacking failed_count on a bucket that's been deleted — keeping
  # failed_count=0 and defeating this test's whole premise.
  mc "
    mc admin policy detach local readwrite --user ${user} 2>/dev/null || true
    mc admin policy attach local readonly --user ${user} 2>/dev/null || true
  " >/dev/null
  for i in 1 2 3 4 5; do
    docker exec "$name" psql -U postgres -c "INSERT INTO t SELECT g FROM generate_series(${i}00000, ${i}00100) g; SELECT pg_switch_wal();" >/dev/null 2>&1
    sleep 2
  done

  local failed_count
  failed_count=$(docker exec "$name" psql -U postgres -At -c "SELECT failed_count FROM pg_stat_archiver" 2>/dev/null || echo 0)
  if [ "${failed_count:-0}" -lt 1 ]; then
    ko t_watcher_archive_failure_without_wal_loss_takes_no_backup "expected failed_count to grow under disabled user; got $failed_count"
    fail_dump t_watcher_archive_failure_without_wal_loss_takes_no_backup "$name"
    return
  fi

  # Restore write access → Postgres's retries go through and the catalog
  # reaches the segment that failed.
  mc "
    mc admin policy detach local readonly --user ${user} 2>/dev/null || true
    mc admin policy attach local readwrite --user ${user} 2>/dev/null || true
  " >/dev/null

  local deadline=$(($(date +%s) + 60)) hit=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1
    if logs_have "$name" "archive-failure: over"; then hit=1; break; fi
    sleep 3
  done
  if [ "$hit" != "1" ]; then
    ko t_watcher_archive_failure_without_wal_loss_takes_no_backup "watcher never reported the archive failure as over"
    fail_dump t_watcher_archive_failure_without_wal_loss_takes_no_backup "$name"
    return
  fi

  # Give the watcher two more polls: a backup would have started by now.
  sleep 12
  local after_diff_count
  after_diff_count=$(docker logs "$name" 2>&1 | grep -c "running pgbackrest backup --type=diff" || true)
  if [ "$after_diff_count" -ne "$before_diff_count" ]; then
    ko t_watcher_archive_failure_without_wal_loss_takes_no_backup "watcher ran a diff for an archive failure that lost no WAL (diffs before=${before_diff_count}, after=${after_diff_count})"
    fail_dump t_watcher_archive_failure_without_wal_loss_takes_no_backup "$name"
    return
  fi
  if logs_have "$name" "gap-recovery: entering recovery"; then
    ko t_watcher_archive_failure_without_wal_loss_takes_no_backup "watcher entered gap recovery although no WAL was dropped"
    fail_dump t_watcher_archive_failure_without_wal_loss_takes_no_backup "$name"
    return
  fi
  if docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_gap_pending; then
    ko t_watcher_archive_failure_without_wal_loss_takes_no_backup ".pgbackrest_gap_pending written although no WAL was dropped"
    fail_dump t_watcher_archive_failure_without_wal_loss_takes_no_backup "$name"
    return
  fi

  # The failures are folded into the anchor — otherwise every later poll
  # would follow the same, finished failure again.
  local last_failed_in_state
  last_failed_in_state=$(docker exec "$name" grep -E "^last_full_failed_count=" /var/lib/postgresql/data/.pgbackrest_backup_state 2>/dev/null | tail -1 | cut -d= -f2)
  if [ -z "$last_failed_in_state" ] || [ "$last_failed_in_state" -lt "$failed_count" ]; then
    ko t_watcher_archive_failure_without_wal_loss_takes_no_backup "last_full_failed_count not advanced to the failures seen (got '$last_failed_in_state', failed_count was $failed_count)"
    fail_dump t_watcher_archive_failure_without_wal_loss_takes_no_backup "$name"
    return
  fi

  # Every segment Postgres handed off is in the bucket: the catalog max has
  # reached the last archived WAL.
  local handoff
  handoff=$(docker exec "$name" psql -U postgres -At -c "SELECT last_archived_wal FROM pg_stat_archiver" 2>/dev/null)
  if ! mc "mc find local/${BUCKET}/pgbackrest --name '${handoff}-*' 2>/dev/null" | grep "$handoff" >/dev/null; then
    ko t_watcher_archive_failure_without_wal_loss_takes_no_backup "last archived WAL ${handoff} is not in the bucket"
    fail_dump t_watcher_archive_failure_without_wal_loss_takes_no_backup "$name"
    return
  fi

  ok t_watcher_archive_failure_without_wal_loss_takes_no_backup
  note "failed_count=${failed_count} → Postgres archived on retry → no backup, no gap marker; last_full_failed_count=${last_failed_in_state}"
  mc "mc admin user remove local ${user}" >/dev/null 2>&1 || true
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# LSN-lag detection path — pgBackRest async mode returns archive_command
# success to Postgres the moment the WAL lands in the spool, BEFORE the
# upload to S3 is confirmed. With a small queue-max + a failing async
# worker, segments accumulate in spool, queue-max trips, and pgBackRest's
# foreground drops new segments while returning 0 to Postgres. Some pushes
# still surface as failures (foreground catches a prior async error and
# returns non-zero), so in practice failed_count and archived_count BOTH
# grow under load — but only the LSN-lag comparison catches the silent
# half (the drops, which contribute to handoff WAL advancing without the
# repo catalog moving).
#
# The unique-to-LSN-lag fingerprint is `last_lag_detected_at` in the
# watcher state file — only `gap_recovery_step` writes it. This
# test asserts the probe fired by checking that field, plus the absence
# of wrapper-side drop log lines (which would mean the wrapper, not the
# probe, wrote the marker).
t_watcher_gap_recovery_lsn_lag_path() {
  local name=t-gap-lag-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  # Phase 1: boot with writable creds + standard config to land an initial
  # full backup and seed the S3 catalog. The lag probe needs a real "max"
  # to compare against — without an initial full + WAL push, the probe
  # short-circuits via the "no matching timeline in catalog" branch.
  run_archiving_pg_fast_watcher "$name" "$vol"
  wait_for_pg "$name" || { ko t_watcher_gap_recovery_lsn_lag_path "init boot"; return; }
  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int); SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 || { ko t_watcher_gap_recovery_lsn_lag_path "no initial full"; fail_dump t_watcher_gap_recovery_lsn_lag_path "$name"; return; }
  docker rm -f "$name" >/dev/null

  # Phase 2: restart with read-only creds, small queue-max, high
  # wrapper-drop threshold, and aggressively-shortened watcher cadences so
  # the lag probe trips within the test window.
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_ARCHIVE_BUCKET=$BUCKET" \
    -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_ARCHIVE_REGION=us-east-1 \
    -e WAL_ARCHIVE_KEY=readonly \
    -e WAL_ARCHIVE_SECRET=readonlypass123 \
    -e WAL_ARCHIVE_PATH=/pgbackrest \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e PGBACKREST_ARCHIVE_PUSH_QUEUE_MAX=128MiB \
    -e WAL_DROP_THRESHOLD_MB=999999 \
    -e WAL_BACKUP_POLL_INTERVAL_SECONDS=5 \
    -e WAL_BACKUP_GAP_RECOVERY_BACKOFF_SECONDS=10 \
    -e WAL_LAG_GAP_THRESHOLD_SEGMENTS=4 \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_watcher_gap_recovery_lsn_lag_path "ro boot"; fail_dump t_watcher_gap_recovery_lsn_lag_path "$name"; return; }

  # Pump ~960 MiB of WAL with read-only creds → spool overflows the 128 MiB
  # queue-max → pgBackRest's foreground starts dropping new segments.
  docker exec "$name" psql -U postgres -c "ALTER TABLE t ADD COLUMN IF NOT EXISTS payload text;" >/dev/null 2>&1
  for i in $(seq 1 12); do
    docker exec "$name" psql -U postgres -c "INSERT INTO t SELECT g, repeat('x', 1000) FROM generate_series($((i*80000)), $(((i+1)*80000))) g; SELECT pg_switch_wal();" >/dev/null 2>&1
  done

  # Wait for the probe to write the gap marker. Detection runs every
  # iteration (POLL_INTERVAL_SECONDS=5) → marker should land within
  # ~10-15s of the first drop. Poll on the marker FILE rather than a
  # specific log line because docker log timing through high-volume
  # pgbackrest output can race a one-shot "gap detected" line; the marker
  # + state file are durable evidence.
  local deadline=$(($(date +%s) + 90)) hit=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_gap_pending 2>/dev/null; then
      hit=1; break
    fi
    sleep 2
  done
  if [ "$hit" != "1" ]; then
    ko t_watcher_gap_recovery_lsn_lag_path "gap marker not written within deadline"
    fail_dump t_watcher_gap_recovery_lsn_lag_path "$name"
    return
  fi

  # Wait one more poll for write_state_field to land last_lag_detected_at
  # (touch happens immediately before the state write — usually same shell
  # tick, but tolerate a few seconds of fs flush lag).
  sleep 3

  # Assert: last_lag_detected_at recorded in the watcher state file. This
  # is the durable fingerprint of the LSN-lag detection branch — only
  # gap_recovery_step writes this field on new detection (the
  # wrapper-touched path back-fills it on the same iteration). Tested via
  # the state file rather than a log line because docker's json-file log
  # driver under high-volume pgbackrest error output (each failed PUT is
  # ~3-4 KiB of XML) intermittently fails to surface specific log lines
  # to `docker logs | grep` in this CI's harness — the state file is
  # robust to that timing.
  local last_lag_at
  last_lag_at=$(docker exec "$name" grep -E "^last_lag_detected_at=" /var/lib/postgresql/data/.pgbackrest_backup_state 2>/dev/null | cut -d= -f2)
  if [ -z "$last_lag_at" ] || [ "$last_lag_at" = "0" ]; then
    ko t_watcher_gap_recovery_lsn_lag_path "last_lag_detected_at not written to state (got '$last_lag_at') — LSN-lag detection did not fire"
    fail_dump t_watcher_gap_recovery_lsn_lag_path "$name"
    return
  fi

  ok t_watcher_gap_recovery_lsn_lag_path
  note "LSN-lag detection wrote marker + last_lag_detected_at=${last_lag_at}"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# WAL_REGRESSION self-heal via async-spool probe. Simulates the post-volume-
# rollback failure mode by planting a synthetic ArchiveDuplicateError in the
# async spool's .error directory — the same shape pgBackRest writes when it
# tries to push a segment whose name already exists in S3 with different
# content. The probe path runs before any of the foreground-signal branches,
# so we don't need to coordinate with pg_stat_archiver or wait through a
# pkill backoff: a single planted .error file is enough to fire migrate.
#
# Engineering a "real" rollback would require stopping postgres, snapshotting
# PGDATA, advancing the LSN with extra archive-pushes, then restoring the
# snapshot — doable but heavy. The probe is also the only detection path
# that fires when the foreground archive_command hasn't been re-invoked yet
# (last_failed_wal still NULL on a quiet DB), so it's the most defensive of
# the three branches to pin down with automation.
t_watcher_wal_regression_async_spool_probe() {
  local name=t-walreg-spool-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  run_archiving_pg_fast_watcher "$name" "$vol"
  wait_for_pg "$name" || { ko t_watcher_wal_regression_async_spool_probe "no startup"; fail_dump t_watcher_wal_regression_async_spool_probe "$name"; return; }
  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int); SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 || { ko t_watcher_wal_regression_async_spool_probe "no initial full"; fail_dump t_watcher_wal_regression_async_spool_probe "$name"; return; }

  # Snapshot the original marker + last_archived_wal so we can assert the
  # migration target and that the old path's full survives.
  local orig_path orig_full_count last_archived
  orig_path=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path)
  orig_full_count=$(count_backups_of_type "$name" full)

  # After a full backup pgBackRest archives a backup history file
  # (e.g. 000000010000000000000003.00000028.backup) via archive_command, and
  # pg_stat_archiver reflects it as last_archived_wal. That name is not a
  # plain 24-char WAL segment, so segment_to_number rejects it and the
  # probe_async_duplicate_error boundary check fails silently. Force a WAL
  # switch here so the next archived file is a real segment, then poll until
  # last_archived_wal is exactly 24 hex chars before planting the .error.
  docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null
  local seg_deadline=$(($(date +%s) + 20))
  last_archived=""
  while [ "$(date +%s)" -lt "$seg_deadline" ]; do
    local candidate
    candidate=$(docker exec "$name" psql -U postgres -At \
      -c "SELECT last_archived_wal FROM pg_stat_archiver" 2>/dev/null)
    if [ "${#candidate}" -eq 24 ]; then
      last_archived="$candidate"
      break
    fi
    sleep 1
  done
  if [ -z "$last_archived" ]; then
    ko t_watcher_wal_regression_async_spool_probe "no 24-char WAL segment in last_archived_wal after pg_switch_wal"
    fail_dump t_watcher_wal_regression_async_spool_probe "$name"
    return
  fi

  # Pre-kill the async daemon so the synthetic .error file isn't auto-
  # cleaned by the daemon's inotify-driven re-queue: the planted WAL
  # segment IS in S3 with the same checksum, so the daemon would exit 0
  # and remove the file in sub-second time, before the first watcher
  # poll. The "kicking async daemon" log-line assertion below covers the
  # production behavior (daemon alive when migrate fires).
  docker exec "$name" pkill -f "archive-push:async" 2>/dev/null || true

  # Plant synthetic async status files matching pgBackRest's real on-disk
  # format (see src/command/archive/common.c — archiveAsyncStatus writes
  # `<exit_code>\n<message>\n`). First line is the integer exit code
  # (45 == ArchiveDuplicateError), which is what probe_async_duplicate_error
  # matches against — version-stable across 2.x phrasing changes. File name =
  # last_archived_wal → predicate's "same timeline, segment ≤ catalog_max"
  # reduces to equality, the boundary case the migration's `-le` (not `-lt`)
  # was widened to catch. Also plant an alphabetically-earlier stale exit-45
  # on another timeline so the probe must continue scanning until it finds
  # the catalog-valid candidate, and plant a stale .ok to prove migration
  # clears all old-path async statuses, not just .error files.
  docker exec "$name" sh -c "
    mkdir -p /var/lib/postgresql/data/pgbackrest-spool/archive/main/out
    cat > /var/lib/postgresql/data/pgbackrest-spool/archive/main/out/000000000000000000000001.error <<EOF
45
stale duplicate error from another timeline
EOF
    cat > /var/lib/postgresql/data/pgbackrest-spool/archive/main/out/${last_archived}.error <<EOF
45
WAL segment ${last_archived} already exists in the archive with a different checksum
EOF
    cat > /var/lib/postgresql/data/pgbackrest-spool/archive/main/out/${last_archived}.ok <<EOF
0
stale ok from old archive path
EOF
    chown postgres:postgres /var/lib/postgresql/data/pgbackrest-spool/archive/main/out/000000000000000000000001.error \
      /var/lib/postgresql/data/pgbackrest-spool/archive/main/out/${last_archived}.error \
      /var/lib/postgresql/data/pgbackrest-spool/archive/main/out/${last_archived}.ok
  " || { ko t_watcher_wal_regression_async_spool_probe "could not plant async status files"; fail_dump t_watcher_wal_regression_async_spool_probe "$name"; return; }

  # Wait for the watcher to log the migration. Poll = 5s; 60s allows two
  # iterations + state writes + the next iteration's post-migrate full to
  # start landing in the log buffer.
  local deadline=$(($(date +%s) + 60)) hit_migrate=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if logs_have "$name" "wal-regression: migrating archive path"; then
      hit_migrate=1; break
    fi
    sleep 2
  done
  if [ "$hit_migrate" != "1" ]; then
    ko t_watcher_wal_regression_async_spool_probe "watcher did not log wal-regression migration within deadline"
    fail_dump t_watcher_wal_regression_async_spool_probe "$name"
    return
  fi

  # Migrate must explicitly kick the async daemon so the post-migrate
  # closing WAL reaches the NEW path on the next archive_command (~60s),
  # not after a 10-min gap-recovery loop pkill. Without this, the daemon
  # holds the OLD repo1-path for its lifetime and self-heal stalls.
  # Poll briefly: between "migrating" and "kicking" the watcher runs a
  # psql round-trip + several state writes, so the kick log can lag the
  # migration log by a few seconds on a loaded CI runner.
  local kick_deadline=$(($(date +%s) + 15)) hit_kick=0
  while [ "$(date +%s)" -lt "$kick_deadline" ]; do
    if logs_have "$name" "archive-migration: kicking async daemon"; then
      hit_kick=1; break
    fi
    sleep 1
  done
  if [ "$hit_kick" != "1" ]; then
    ko t_watcher_wal_regression_async_spool_probe "migrate did not kick the async daemon (kick log line missing)"
    fail_dump t_watcher_wal_regression_async_spool_probe "$name"
    return
  fi

  # Marker must now point at `<orig_path>-<digits>` (epoch suffix). Epoch
  # is wall-clock seconds, so >=1 decimal digit; we don't pin a specific
  # value because clock skew under CI load can shift it.
  local new_path
  new_path=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path)
  case "$new_path" in
    "${orig_path}-"[0-9]*) ;;
    *)
      ko t_watcher_wal_regression_async_spool_probe "marker did not get an epoch suffix; orig=${orig_path}, new=${new_path}"
      fail_dump t_watcher_wal_regression_async_spool_probe "$name"
      return ;;
  esac

  # State file must record the pre-migration path so successive migrations
  # land at cluster-X-<e2> rather than chaining suffixes (cluster-X-<e1>-<e2>).
  local orig_in_state
  orig_in_state=$(docker exec "$name" grep -E "^archive_migration_orig_path=" \
    /var/lib/postgresql/data/.pgbackrest_backup_state 2>/dev/null | cut -d= -f2-)
  if [ "$orig_in_state" != "$orig_path" ]; then
    ko t_watcher_wal_regression_async_spool_probe "archive_migration_orig_path expected '${orig_path}', got '${orig_in_state}'"
    fail_dump t_watcher_wal_regression_async_spool_probe "$name"
    return
  fi

  # Pending target must only clear after marker flip + async spool cleanup
  # finalize successfully. If this sticks, a later iteration is expected to
  # retry finalization rather than trusting stale old-path .ok/.error files.
  local pending_in_state
  pending_in_state=$(docker exec "$name" grep -E "^archive_migration_pending_new_path=" \
    /var/lib/postgresql/data/.pgbackrest_backup_state 2>/dev/null | cut -d= -f2-)
  if [ -n "$pending_in_state" ]; then
    ko t_watcher_wal_regression_async_spool_probe "archive_migration_pending_new_path should be clear after finalize, got '${pending_in_state}'"
    fail_dump t_watcher_wal_regression_async_spool_probe "$name"
    return
  fi

  # The rendered pgbackrest.conf must have repo1-path rewritten too —
  # defense for bare-shell diagnostics that don't go through the
  # PGBACKREST_REPO1_PATH env override that mono's picker uses.
  local conf_path
  conf_path=$(docker exec "$name" grep -E "^repo1-path=" \
    /etc/pgbackrest/pgbackrest.conf 2>/dev/null | cut -d= -f2-)
  if [ "$conf_path" != "$new_path" ]; then
    ko t_watcher_wal_regression_async_spool_probe "pgbackrest.conf repo1-path expected '${new_path}', got '${conf_path}'"
    fail_dump t_watcher_wal_regression_async_spool_probe "$name"
    return
  fi

  # migrate cleans planted async status files so the next iteration's probe
  # doesn't re-fire on a leftover .error, and future archive-push calls can't
  # treat stale old-path .ok files as proof a segment reached the NEW path.
  if docker exec "$name" sh -c "
    test -e /var/lib/postgresql/data/pgbackrest-spool/archive/main/out/000000000000000000000001.error || \
    test -e /var/lib/postgresql/data/pgbackrest-spool/archive/main/out/${last_archived}.error || \
    test -e /var/lib/postgresql/data/pgbackrest-spool/archive/main/out/${last_archived}.ok
  "; then
    ko t_watcher_wal_regression_async_spool_probe "migrate did not clean planted async status files"
    fail_dump t_watcher_wal_regression_async_spool_probe "$name"
    return
  fi

  # Wait for the post-migrate NEEDS_INITIAL_BACKUP full to land at the new
  # path. last_full_at="" was written before the marker flip, so the next
  # iteration's decide_action takes a full unconditionally. Drive WAL
  # switches to keep the archive-push warm; the stanza-create on the new
  # path needs at least one segment to anchor against.
  local full_deadline=$(($(date +%s) + 120)) full_hit=0
  while [ "$(date +%s)" -lt "$full_deadline" ]; do
    local now_count
    now_count=$(docker logs "$name" 2>&1 | grep -c "backup --type=full completed" || true)
    if [ "$now_count" -gt 1 ]; then full_hit=1; break; fi   # initial + post-migrate
    docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1
    sleep 3
  done
  if [ "$full_hit" != "1" ]; then
    ko t_watcher_wal_regression_async_spool_probe "post-migrate full did not land within deadline"
    fail_dump t_watcher_wal_regression_async_spool_probe "$name"
    return
  fi

  # Old path's full survives — the migration is non-destructive. Probe
  # the old path directly with a per-call PGBACKREST_REPO1_PATH override.
  # This is the exact mechanism mono's usePitrHistories uses to enumerate
  # orphaned histories in the restore UI, so this assertion also confirms
  # the UI's discovery path works end-to-end after self-heal.
  local old_fulls_after
  old_fulls_after=$(docker exec -u postgres "$name" bash -c "
    export PGBACKREST_REPO1_S3_BUCKET=\"\$WAL_ARCHIVE_BUCKET\"
    export PGBACKREST_REPO1_S3_KEY=\"\$WAL_ARCHIVE_KEY\"
    export PGBACKREST_REPO1_S3_KEY_SECRET=\"\$WAL_ARCHIVE_SECRET\"
    export PGBACKREST_REPO1_S3_REGION=\"\$WAL_ARCHIVE_REGION\"
    export PGBACKREST_REPO1_S3_ENDPOINT=\"\$WAL_ARCHIVE_ENDPOINT\"
    export PGBACKREST_REPO1_PATH=\"$orig_path\"
    pgbackrest --stanza=main info 2>/dev/null | grep -cE '^[[:space:]]+full backup: ' || true
  " 2>/dev/null | tail -1)
  if [ "${old_fulls_after:-0}" -lt "$orig_full_count" ]; then
    ko t_watcher_wal_regression_async_spool_probe "old path full count regressed: was ${orig_full_count}, now ${old_fulls_after}"
    fail_dump t_watcher_wal_regression_async_spool_probe "$name"
    return
  fi

  ok t_watcher_wal_regression_async_spool_probe
  note "migrated ${orig_path} → ${new_path}; old full preserved (${old_fulls_after} visible at ${orig_path})"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# G2. PITR target older than oldest-retained full → wrapper exits 1 with a
# clear "no matching backup set" error. Image-level defense-in-depth for the
# mono mutation's pre-validation, which can be stale by the time the
# restored container actually boots.
t_pitr_target_before_retention_window_refuses() {
  local src_name=t-rwsrc-${PG_VERSION}
  local src_vol=${src_name}-vol
  local rest_name=t-rwrest-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  reset_bucket
  new_volume "$src_vol"

  # Retention=2 + 3 fulls → oldest expired. Take the fulls back-to-back
  # to keep the test fast. setup_pitr_source isn't reusable here because
  # we need explicit timing control + an early target capture.
  docker rm -f "$src_name" >/dev/null 2>&1 || true
  run_archiving_pg_fast_watcher "$src_name" "$src_vol" -e "WAL_BACKUP_RETENTION_FULL=2"
  wait_for_pg "$src_name" || { ko t_pitr_target_before_retention_window_refuses "src no startup"; return; }

  for _ in $(seq 1 15); do
    logs_have "$src_name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$src_name" psql -U postgres -c "CREATE TABLE t(id int); SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$src_name" full 60 || { ko t_pitr_target_before_retention_window_refuses "no initial full"; return; }

  # T_TARGET captured during the original full's window. Once retention
  # culls that backup, T_TARGET points into a hole — pgbackrest restore
  # must error with code 075.
  local target
  target=$(docker exec "$src_name" psql -U postgres -At -c "SELECT now()::timestamptz(0)")
  sleep 2

  # Insert + WAL switch between fulls so each backup has distinct WAL
  # ranges; pgbackrest expire then has clear segments to remove with the
  # oldest full.
  docker exec "$src_name" psql -U postgres -c "INSERT INTO t VALUES (2); SELECT pg_switch_wal();" >/dev/null
  sleep 2
  take_pgbackrest_backup "$src_name" full || { ko t_pitr_target_before_retention_window_refuses "manual full #2 failed"; return; }
  docker exec "$src_name" psql -U postgres -c "INSERT INTO t VALUES (3); SELECT pg_switch_wal();" >/dev/null
  sleep 2
  take_pgbackrest_backup "$src_name" full || { ko t_pitr_target_before_retention_window_refuses "manual full #3 failed"; return; }

  local fulls
  fulls=$(count_backups_of_type "$src_name" full)
  if [ "$fulls" != "2" ]; then
    ko t_pitr_target_before_retention_window_refuses "expected 2 fulls after expire, got $fulls"
    fail_dump t_pitr_target_before_retention_window_refuses "$src_name"
    return
  fi

  # Now attempt restore to T_TARGET on a fresh empty volume. The mono path
  # uses WAL_RECOVER_FROM_* against the source bucket; the image must
  # refuse loudly because no retained backup has stop_time ≤ T_TARGET.
  # Read the source's per-cluster path so WAL_RECOVER_FROM_PATH targets
  # the correct sub-prefix.
  local src_path
  src_path=$(docker exec "$src_name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null \
    || echo "/pgbackrest")
  new_volume "$rest_vol"
  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null

  local deadline=$(($(date +%s) + 30)) status="running"
  while [ "$(date +%s)" -lt "$deadline" ]; do
    status=$(docker inspect -f '{{.State.Status}}' "$rest_name" 2>/dev/null || echo missing)
    [ "$status" = "exited" ] && break
    sleep 1
  done
  if [ "$status" != "exited" ]; then
    ko t_pitr_target_before_retention_window_refuses "wrapper should have exited; status=$status"
    fail_dump t_pitr_target_before_retention_window_refuses "$rest_name"
    return
  fi
  local exit_code; exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$rest_name")
  if [ "$exit_code" = "0" ]; then
    ko t_pitr_target_before_retention_window_refuses "wrapper exited 0; expected non-zero refusal"
    return
  fi
  if ! wait_for_log_line "$rest_name" "unable to find backup set"; then
    ko t_pitr_target_before_retention_window_refuses "expected 'unable to find backup set' from pgbackrest; logs:"
    fail_dump t_pitr_target_before_retention_window_refuses "$rest_name"
    return
  fi
  if docker run --rm -v "$rest_vol:/data" alpine test -f /data/PG_VERSION; then
    ko t_pitr_target_before_retention_window_refuses "PG_VERSION exists; initdb should not have run"
    return
  fi

  ok t_pitr_target_before_retention_window_refuses
  note "target=${target}; oldest full expired; wrapper exit=${exit_code}; PGDATA untouched"
  docker rm -f "$src_name" "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null
}

# G3. WAL retention cascades on expire — when a full is expired, the WAL
# pinned by its manifest is removed too. Pins the README's "expire is the
# source of truth for WAL retention" claim and validates the 2× bucket-TTL
# safety-net guidance (TTL only matters if expire is actually working).
t_retention_expire_cascades_to_wal() {
  local name=t-walret-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg_fast_watcher "$name" "$vol" -e "WAL_BACKUP_RETENTION_FULL=2"
  wait_for_pg "$name" || { ko t_retention_expire_cascades_to_wal "no startup"; return; }

  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int);" >/dev/null
  # Force several WAL switches so the bucket has more than one segment per
  # full's pinned range — a single-segment bucket would make the cascade
  # un-observable.
  for i in 1 2 3 4 5; do
    docker exec "$name" psql -U postgres -c "INSERT INTO t VALUES ($i); SELECT pg_switch_wal();" >/dev/null
    sleep 1
  done
  wait_for_watcher_backup "$name" full 60 || { ko t_retention_expire_cascades_to_wal "no initial full"; return; }

  # Take a second full so retention=2 is at the boundary; capture WAL count
  # *before* the third full (which is what triggers expire of the first).
  for i in 6 7 8; do
    docker exec "$name" psql -U postgres -c "INSERT INTO t VALUES ($i); SELECT pg_switch_wal();" >/dev/null
    sleep 1
  done
  take_pgbackrest_backup "$name" full || { ko t_retention_expire_cascades_to_wal "manual #2 failed"; return; }
  for i in 9 10 11; do
    docker exec "$name" psql -U postgres -c "INSERT INTO t VALUES ($i); SELECT pg_switch_wal();" >/dev/null
    sleep 1
  done

  local wal_before; wal_before=$(count_archived_wal_segments)

  take_pgbackrest_backup "$name" full || { ko t_retention_expire_cascades_to_wal "manual #3 failed (expire trigger)"; return; }
  sleep 3  # let pgbackrest expire's S3 deletes settle

  local wal_after; wal_after=$(count_archived_wal_segments)

  if [ "${wal_after:-0}" -ge "${wal_before:-0}" ]; then
    ko t_retention_expire_cascades_to_wal "expected WAL count to drop after expire; before=$wal_before after=$wal_after"
    fail_dump t_retention_expire_cascades_to_wal "$name"
    return
  fi

  local fulls; fulls=$(count_backups_of_type "$name" full)
  if [ "$fulls" != "2" ]; then
    ko t_retention_expire_cascades_to_wal "expected 2 fulls retained, got $fulls"
    return
  fi

  ok t_retention_expire_cascades_to_wal
  note "WAL segments before expire=${wal_before}, after=${wal_after} (cascaded with expired full)"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# G4. Empty-volume restore with bad creds → loud refuse. The wrapper exits
# non-zero, PGDATA stays empty, no half-init. Operator with a typo in
# WAL_RECOVER_FROM_KEY must NOT silently get a vanilla initdb.
t_empty_volume_restore_refuses_on_bad_creds() {
  setup_pitr_source >&2 || { ko "${FUNCNAME[0]}" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-badcreds-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"
  docker rm -f "$rest_name" >/dev/null 2>&1 || true

  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=DELIBERATELY_BAD_KEY \
    -e WAL_RECOVER_FROM_SECRET=DELIBERATELY_BAD_SECRET \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null

  local deadline=$(($(date +%s) + 30)) status="running"
  while [ "$(date +%s)" -lt "$deadline" ]; do
    status=$(docker inspect -f '{{.State.Status}}' "$rest_name" 2>/dev/null || echo missing)
    [ "$status" = "exited" ] && break
    sleep 1
  done
  if [ "$status" != "exited" ]; then
    ko t_empty_volume_restore_refuses_on_bad_creds "wrapper should have exited; status=$status"
    fail_dump t_empty_volume_restore_refuses_on_bad_creds "$rest_name"
    return
  fi
  local exit_code; exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$rest_name")
  if [ "$exit_code" = "0" ]; then
    ko t_empty_volume_restore_refuses_on_bad_creds "wrapper exited 0; expected non-zero refusal"
    return
  fi
  if ! wait_for_log_line "$rest_name" "The point-in-time restore couldn't read the archive"; then
    ko t_empty_volume_restore_refuses_on_bad_creds "expected the restore refusal in logs"
    fail_dump t_empty_volume_restore_refuses_on_bad_creds "$rest_name"
    return
  fi
  if docker run --rm -v "$rest_vol:/data" alpine test -f /data/PG_VERSION; then
    ko t_empty_volume_restore_refuses_on_bad_creds "PG_VERSION exists; initdb should not have run"
    return
  fi

  ok t_empty_volume_restore_refuses_on_bad_creds
  note "wrapper exit=${exit_code}; PGDATA untouched"
  docker rm -f "$src_name" "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null
}

# E1. Wipe volume + reuse same bucket → both clusters' archives preserved
# side-by-side via per-cluster repo paths. The new cluster's initdb produces
# a different system_identifier; pgbackrest-init.sh writes a marker file
# pointing at `${WAL_ARCHIVE_PATH}/cluster-<new_sysid>`, and stanza-create
# runs cleanly there. The previous cluster's data at `cluster-<old_sysid>`
# is untouched. Mono UI can list all `cluster-*` sub-paths and surface
# them as separate restorable histories.
t_volume_wipe_same_bucket_preserves_both() {
  local name=t-wipebucket-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"

  # Cluster A: archive + take initial full at its per-cluster path.
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg_fast_watcher "$name" "$vol"
  wait_for_pg "$name" || { ko t_volume_wipe_same_bucket_preserves_both "A no startup"; return; }
  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int); INSERT INTO t VALUES (1); SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 || { ko t_volume_wipe_same_bucket_preserves_both "A no initial full"; return; }

  local sysid_a path_a
  sysid_a=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null | sed 's|.*/cluster-||')
  path_a=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null)
  if [ -z "$sysid_a" ]; then
    ko t_volume_wipe_same_bucket_preserves_both "cluster A didn't write per-cluster marker"
    fail_dump t_volume_wipe_same_bucket_preserves_both "$name"
    return
  fi

  # Wipe: stop container, recreate volume, redeploy with identical env. New
  # initdb runs on the empty volume → new system_identifier → new marker
  # path → new stanza, no collision.
  docker rm -f "$name" >/dev/null
  new_volume "$vol"
  run_archiving_pg_fast_watcher "$name" "$vol"
  wait_for_pg "$name" || { ko t_volume_wipe_same_bucket_preserves_both "C no startup"; fail_dump t_volume_wipe_same_bucket_preserves_both "$name"; return; }
  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "CREATE TABLE u(id int); INSERT INTO u VALUES (1); SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 || { ko t_volume_wipe_same_bucket_preserves_both "C no initial full"; fail_dump t_volume_wipe_same_bucket_preserves_both "$name"; return; }

  local sysid_c path_c
  sysid_c=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null | sed 's|.*/cluster-||')
  path_c=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null)
  if [ -z "$sysid_c" ]; then
    ko t_volume_wipe_same_bucket_preserves_both "cluster C didn't write per-cluster marker"
    return
  fi
  if [ "$sysid_a" = "$sysid_c" ]; then
    ko t_volume_wipe_same_bucket_preserves_both "cluster A and C share a system_identifier — initdb didn't generate a new one"
    return
  fi

  # Cluster C's stanza must be at its own path; cluster A's at the original.
  # `mc find` lists archive.info files; one per per-cluster sub-path.
  local cluster_dirs
  cluster_dirs=$(mc "mc find local/${BUCKET} --name archive.info 2>/dev/null" \
    | grep -oE 'cluster-[0-9]+' | sort -u)
  if [ "$(echo "$cluster_dirs" | grep -c .)" -lt 2 ]; then
    ko t_volume_wipe_same_bucket_preserves_both "expected 2 cluster-* sub-paths in bucket; got: $cluster_dirs"
    fail_dump t_volume_wipe_same_bucket_preserves_both "$name"
    return
  fi

  # Cluster A's full is still browsable at its old path. (Probing from
  # within the running C container, but pointing pgbackrest at A's path.)
  local a_fulls
  a_fulls=$(docker exec -u postgres "$name" bash -c "
    export PGBACKREST_REPO1_S3_BUCKET=\"\$WAL_ARCHIVE_BUCKET\"
    export PGBACKREST_REPO1_S3_KEY=\"\$WAL_ARCHIVE_KEY\"
    export PGBACKREST_REPO1_S3_KEY_SECRET=\"\$WAL_ARCHIVE_SECRET\"
    export PGBACKREST_REPO1_S3_REGION=\"\$WAL_ARCHIVE_REGION\"
    export PGBACKREST_REPO1_S3_ENDPOINT=\"\$WAL_ARCHIVE_ENDPOINT\"
    export PGBACKREST_REPO1_PATH=\"$path_a\"
    pgbackrest --stanza=main info 2>/dev/null | grep -cE '^[[:space:]]+full backup: ' || true
  " 2>/dev/null | tail -1)
  if [ "${a_fulls:-0}" -lt 1 ]; then
    ko t_volume_wipe_same_bucket_preserves_both "cluster A's full not visible at $path_a; got $a_fulls"
    fail_dump t_volume_wipe_same_bucket_preserves_both "$name"
    return
  fi

  # Cluster C's full is at its own path.
  local c_fulls
  c_fulls=$(count_backups_of_type "$name" full)
  if [ "${c_fulls:-0}" -lt 1 ]; then
    ko t_volume_wipe_same_bucket_preserves_both "cluster C's full not visible; got $c_fulls"
    return
  fi

  # No archive-push errors on cluster C — its archive_command pushes to
  # the new per-cluster path, no system-id collision.
  local failed_count
  failed_count=$(docker exec "$name" psql -U postgres -At -c "SELECT failed_count FROM pg_stat_archiver" 2>/dev/null || echo 0)
  if [ "${failed_count:-0}" -gt 0 ]; then
    ko t_volume_wipe_same_bucket_preserves_both "cluster C had archive failures (expected zero); got $failed_count"
    fail_dump t_volume_wipe_same_bucket_preserves_both "$name"
    return
  fi

  ok t_volume_wipe_same_bucket_preserves_both
  note "A=cluster-${sysid_a} (${a_fulls} full), C=cluster-${sysid_c} (${c_fulls} full); both in bucket"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# Bring an archiving cluster on the source major up to "has a full backup at
# cluster-<sysid>", then shut it down cleanly and upgrade the volume in place.
# Shared by the two re-anchor tests below; exports SYSID_A / PATH_A /
# OLD_OBJECTS_BEFORE for their assertions. Returns non-zero after recording its
# own ko(), so callers just `return`.
seed_upgraded_volume() {
  local test_name="$1" name="$2" vol="$3"
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  ARCHIVING_PG_IMAGE="$UPG_FROM_IMAGE" run_archiving_pg_fast_watcher "$name" "$vol" \
    -e "PGDATA=$PGDATA_IN_VOLUME"
  if ! wait_for_pg "$name"; then
    ko "$test_name" "source major (${UPG_FROM_VERSION}) did not start"
    fail_dump "$test_name" "$name"
    return 1
  fi
  # Wait for the stanza before generating WAL: archive-push against a repo with
  # no stanza fails, and this test has no business exercising that race.
  for _ in $(seq 1 20); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c \
    "CREATE TABLE upgrade_canary(id int); INSERT INTO upgrade_canary SELECT generate_series(1,1000); SELECT pg_switch_wal();" >/dev/null
  if ! wait_for_watcher_backup "$name" full 90; then
    ko "$test_name" "no initial full on the source major"
    fail_dump "$test_name" "$name"
    return 1
  fi

  SYSID_A=$(cluster_sysid "$name" "$PGDATA_IN_VOLUME")
  PATH_A=$(docker exec "$name" cat "$PGDATA_IN_VOLUME/.pgbackrest_repo_path" 2>/dev/null)
  local anchor_a
  anchor_a=$(docker exec "$name" cat "$PGDATA_IN_VOLUME/.pgbackrest_repo_anchor" 2>/dev/null | tr '\n' ' ')

  if [ -z "$SYSID_A" ] || [ "$PATH_A" != "/pgbackrest/cluster-${SYSID_A}" ]; then
    ko "$test_name" "source cluster's marker is not its own per-cluster path: sysid=${SYSID_A}, marker=${PATH_A}"
    fail_dump "$test_name" "$name"
    return 1
  fi
  # The anchor must be seeded by initdb (pgbackrest-init.sh), not adopted later:
  # a fresh cluster's fingerprint has to be the derived one.
  case "$anchor_a" in
    *"sysid=${SYSID_A}"*"pg_version=${UPG_FROM_VERSION}"*) ;;
    *)
      ko "$test_name" "source anchor should name sysid=${SYSID_A} pg_version=${UPG_FROM_VERSION}, got '${anchor_a}'"
      fail_dump "$test_name" "$name"
      return 1 ;;
  esac

  local src_objects
  src_objects=$(bucket_objects_under "$PATH_A")
  if [ "${src_objects:-0}" -lt 1 ]; then
    ko "$test_name" "source cluster archived nothing under ${PATH_A}"
    fail_dump "$test_name" "$name"
    return 1
  fi

  stop_pg_clean "$name" "$PGDATA_IN_VOLUME"

  run_upgrade_job "$vol" upgrade
  if [ "$JOB_RC" != "0" ]; then
    ko "$test_name" "upgrade job failed (rc=${JOB_RC})"
    echo "$JOB_OUT" | tail -20
    return 1
  fi

  # Baseline for "the upgraded cluster never wrote to the previous cluster's
  # prefix" — taken here, with the source stopped and the upgrade done, not
  # before the shutdown: a clean `pg_ctl stop` switches WAL and archives the
  # shutdown checkpoint's segment, so a pre-shutdown count is one object short
  # of the real starting state through no fault of the upgraded cluster. The
  # upgrade job itself never touches S3.
  OLD_OBJECTS_BEFORE=$(bucket_objects_under "$PATH_A")
  return 0
}

# After the upgraded database boots, wait for a full backup to land and assert
# the whole end state: WAL and a full under the NEW cluster prefix, the previous
# cluster's prefix untouched, marker + anchor naming the new identity, data
# intact. Shared by both re-anchor tests. Returns non-zero after its own ko().
assert_reanchored_end_state() {
  local test_name="$1" name="$2" sysid_b="$3"
  local path_b="/pgbackrest/cluster-${sysid_b}"

  # A successful full is the end-to-end proof that archiving works at the new
  # path: `pgbackrest backup` brackets pg_backup_start/stop and waits for the
  # closing WAL segment to be archived before reporting success, so it cannot
  # succeed while archive-push is failing. Keep switching WAL while we wait —
  # an idle cluster only produces a segment per archive_timeout.
  local deadline=$(($(date +%s) + 150)) got_full=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if logs_have "$name" "pgbackrest-watcher: backup --type=full completed"; then
      got_full=1; break
    fi
    docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1
    sleep 3
  done
  if [ "$got_full" != "1" ]; then
    ko "$test_name" "no full backup landed after the upgrade"
    fail_dump "$test_name" "$name"
    return 1
  fi

  local wal_objects
  wal_objects=$(bucket_objects_under "${path_b}/archive/main")
  if [ "${wal_objects:-0}" -lt 1 ]; then
    ko "$test_name" "no WAL under the new cluster prefix ${path_b}/archive/main"
    fail_dump "$test_name" "$name"
    return 1
  fi

  local new_fulls
  new_fulls=$(count_backups_at_path "$name" full "$path_b")
  if [ "${new_fulls:-0}" -lt 1 ]; then
    ko "$test_name" "no full visible at ${path_b}; got ${new_fulls}"
    fail_dump "$test_name" "$name"
    return 1
  fi

  # The previous cluster's history is untouched — same object count as before
  # the upgrade, and its own full still browsable. This is what keeps the
  # pre-upgrade PITR window restorable from mono's history picker.
  local old_objects_after old_fulls
  old_objects_after=$(bucket_objects_under "$PATH_A")
  if [ "${old_objects_after:-0}" != "${OLD_OBJECTS_BEFORE:-0}" ]; then
    ko "$test_name" "previous cluster's prefix ${PATH_A} changed: ${OLD_OBJECTS_BEFORE} objects before, ${old_objects_after} after"
    fail_dump "$test_name" "$name"
    return 1
  fi
  old_fulls=$(count_backups_at_path "$name" full "$PATH_A")
  if [ "${old_fulls:-0}" -lt 1 ]; then
    ko "$test_name" "previous cluster's full no longer visible at ${PATH_A}; got ${old_fulls}"
    fail_dump "$test_name" "$name"
    return 1
  fi

  local canary
  canary=$(docker exec "$name" psql -U postgres -At -c "SELECT count(*) FROM upgrade_canary" 2>/dev/null)
  if [ "$canary" != "1000" ]; then
    ko "$test_name" "upgraded data missing: expected 1000 canary rows, got '${canary}'"
    fail_dump "$test_name" "$name"
    return 1
  fi
  return 0
}

# A major upgrade REPLACES the cluster: pg_upgrade initdb's the target and the
# job swaps it into place, so the service comes back with a new
# system_identifier and a new PG_VERSION. Archiving has to follow it onto
# `cluster-<new_sysid>` — the previous cluster's repo records the old system id
# in its archive.info, so every archive-push against it fails and stanza-create
# refuses the mismatch outright.
#
# This is the natural path (the job's directory swap promotes a freshly initdb'd
# data dir, so the upgraded PGDATA inherits none of the old cluster's pgbackrest
# files and the path is derived fresh). t_reanchor_stale_marker_after_upgrade
# below covers the same upgrade with the old cluster's marker surviving into it.
t_upgrade_archive_reanchors_to_new_cluster_path() {
  local name=t-upg-reanchor-${PG_VERSION}
  local vol=${name}-vol
  if ! ensure_upgrade_images; then
    ko "${FUNCNAME[0]}" "could not build the upgrade-pair images"
    return
  fi
  seed_upgraded_volume "${FUNCNAME[0]}" "$name" "$vol" || return

  run_archiving_pg_fast_watcher "$name" "$vol" -e "PGDATA=$PGDATA_IN_VOLUME"
  if ! wait_for_pg "$name"; then
    ko "${FUNCNAME[0]}" "upgraded database (${PG_VERSION}) did not start"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  for _ in $(seq 1 20); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done

  local sysid_b path_b anchor_b
  sysid_b=$(cluster_sysid "$name" "$PGDATA_IN_VOLUME")
  path_b=$(docker exec "$name" cat "$PGDATA_IN_VOLUME/.pgbackrest_repo_path" 2>/dev/null)
  anchor_b=$(docker exec "$name" cat "$PGDATA_IN_VOLUME/.pgbackrest_repo_anchor" 2>/dev/null | tr '\n' ' ')

  if [ -z "$sysid_b" ] || [ "$sysid_b" = "$SYSID_A" ]; then
    ko "${FUNCNAME[0]}" "pg_upgrade should have produced a new system_identifier; got '${sysid_b}' (was '${SYSID_A}')"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  if [ "$path_b" != "/pgbackrest/cluster-${sysid_b}" ]; then
    ko "${FUNCNAME[0]}" "marker should be /pgbackrest/cluster-${sysid_b}, got '${path_b}'"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  case "$anchor_b" in
    *"sysid=${sysid_b}"*"pg_version=${PG_VERSION}"*) ;;
    *)
      ko "${FUNCNAME[0]}" "anchor should name sysid=${sysid_b} pg_version=${PG_VERSION}, got '${anchor_b}'"
      fail_dump "${FUNCNAME[0]}" "$name"
      return ;;
  esac

  assert_reanchored_end_state "${FUNCNAME[0]}" "$name" "$sysid_b" || return

  ok "${FUNCNAME[0]}"
  note "upgrade ${UPG_FROM_VERSION}→${PG_VERSION} moved archiving ${PATH_A} → ${path_b}; old prefix untouched (${OLD_OBJECTS_BEFORE} objects)"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# The same upgrade, but with the previous cluster's pgbackrest state surviving
# into the upgraded data directory: a stale repo-path marker, its anchor, a
# backup state claiming a recent full, and a stale async spool status.
#
# Today's job reaches the upgraded state by swapping in a fresh data directory,
# which drops all of that — so this plants it deliberately. That is not a
# hypothetical shape: it is what any upgrade route that carries $PGDATA's
# configuration forward produces, and what the legacy PGDATA-is-the-volume-root
# layout produces by construction (those files live outside the swapped
# directory). With the marker winning verbatim, the upgraded cluster would
# archive into the previous cluster's repo forever.
#
# Everything asserted here is boot-time behavior: the flip happens before
# postgres starts, so no WAL is ever pushed at the stale path.
t_reanchor_stale_marker_after_upgrade() {
  local name=t-upg-stalemarker-${PG_VERSION}
  local vol=${name}-vol
  if ! ensure_upgrade_images; then
    ko "${FUNCNAME[0]}" "could not build the upgrade-pair images"
    return
  fi
  seed_upgraded_volume "${FUNCNAME[0]}" "$name" "$vol" || return

  # Plant the previous cluster's state into the upgraded data directory.
  # last_full_at/last_diff_at are far-future so that a full backup can only
  # come from the re-anchor resetting this file — not from the periodic
  # schedule and not from NEEDS_INITIAL_BACKUP on empty state.
  local stale_ok="000000010000000000000009.ok"
  if ! in_stopped_volume "$vol" "
    set -e
    D=$PGDATA_IN_VOLUME
    echo '${PATH_A}' > \$D/.pgbackrest_repo_path
    printf 'sysid=%s\npg_version=%s\n' '${SYSID_A}' '${UPG_FROM_VERSION}' > \$D/.pgbackrest_repo_anchor
    printf 'last_full_at=%s\nlast_diff_at=%s\n' 9999999999 9999999999 > \$D/.pgbackrest_backup_state
    mkdir -p \$D/pgbackrest-spool/archive/main/out
    printf '0\nstale ok from the previous cluster\n' > \$D/pgbackrest-spool/archive/main/out/${stale_ok}
    chown -R postgres:postgres \$D/.pgbackrest_repo_path \$D/.pgbackrest_repo_anchor \
      \$D/.pgbackrest_backup_state \$D/pgbackrest-spool
  " >/dev/null 2>&1; then
    ko "${FUNCNAME[0]}" "could not plant the previous cluster's pgbackrest state"
    return
  fi

  run_archiving_pg_fast_watcher "$name" "$vol" -e "PGDATA=$PGDATA_IN_VOLUME"
  if ! wait_for_pg "$name"; then
    ko "${FUNCNAME[0]}" "upgraded database (${PG_VERSION}) did not start"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  local sysid_b path_b anchor_b
  sysid_b=$(cluster_sysid "$name" "$PGDATA_IN_VOLUME")
  local expected_path="/pgbackrest/cluster-${sysid_b}"

  # The re-anchor must be reported, and must name both identities — this line is
  # the only signal an operator gets that a service's archive prefix moved.
  if ! wait_for_log_line "$name" "cluster re-identified" 30; then
    ko "${FUNCNAME[0]}" "boot did not detect the re-identified cluster"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  if ! wait_for_log_line "$name" "re-anchored to ${expected_path}" 30; then
    ko "${FUNCNAME[0]}" "boot did not report re-anchoring to ${expected_path}"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  path_b=$(docker exec "$name" cat "$PGDATA_IN_VOLUME/.pgbackrest_repo_path" 2>/dev/null)
  anchor_b=$(docker exec "$name" cat "$PGDATA_IN_VOLUME/.pgbackrest_repo_anchor" 2>/dev/null | tr '\n' ' ')
  if [ "$path_b" != "$expected_path" ]; then
    ko "${FUNCNAME[0]}" "marker should have flipped to ${expected_path}, got '${path_b}'"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  case "$anchor_b" in
    *"sysid=${sysid_b}"*"pg_version=${PG_VERSION}"*) ;;
    *)
      ko "${FUNCNAME[0]}" "anchor should name sysid=${sysid_b} pg_version=${PG_VERSION}, got '${anchor_b}'"
      fail_dump "${FUNCNAME[0]}" "$name"
      return ;;
  esac

  # The rendered conf follows the marker, for `pgbackrest info` callers that
  # don't go through the PGBACKREST_REPO1_PATH override.
  local conf_path
  conf_path=$(docker exec "$name" grep -E "^repo1-path=" /etc/pgbackrest/pgbackrest.conf 2>/dev/null | cut -d= -f2-)
  if [ "$conf_path" != "$expected_path" ]; then
    ko "${FUNCNAME[0]}" "pgbackrest.conf repo1-path should be ${expected_path}, got '${conf_path}'"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  # A stale `.ok` is the dangerous leftover: pgBackRest reads it as proof the
  # segment was already pushed and skips the upload, silently punching a hole in
  # the new path's WAL coverage.
  if docker exec "$name" test -e "$PGDATA_IN_VOLUME/pgbackrest-spool/archive/main/out/${stale_ok}"; then
    ko "${FUNCNAME[0]}" "stale async status ${stale_ok} survived the re-anchor"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  # The migration gate must end up released, or the watcher never backs up again.
  local pending
  pending=$(docker exec "$name" grep -E "^archive_migration_pending_new_path=" \
    "$PGDATA_IN_VOLUME/.pgbackrest_backup_state" 2>/dev/null | cut -d= -f2-)
  if [ -n "$pending" ]; then
    ko "${FUNCNAME[0]}" "archive_migration_pending_new_path should be clear after the re-anchor, got '${pending}'"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  assert_reanchored_end_state "${FUNCNAME[0]}" "$name" "$sysid_b" || return

  ok "${FUNCNAME[0]}"
  note "stale marker at ${PATH_A} re-anchored to ${expected_path} before postgres started; planted state reset, spool cleaned"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# Fleet safety for the rollout itself: a volume that predates the anchor file
# has a marker and no fingerprint. That must ADOPT the live identity for the
# path it already archives to, never re-anchor — "no fingerprint" is not
# evidence of a changed cluster, and treating it as one would move every
# existing PITR-enabled service to a fresh prefix on its next redeploy,
# orphaning its whole restore history.
t_reanchor_backfills_missing_anchor() {
  local name=t-anchor-backfill-${PG_VERSION}
  local vol=${name}-vol
  if ! rebuild_image; then
    ko "${FUNCNAME[0]}" "could not rebuild $IMAGE"
    return
  fi
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  run_archiving_pg_fast_watcher "$name" "$vol"
  if ! wait_for_pg "$name"; then
    ko "${FUNCNAME[0]}" "no startup"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  # Poll rather than single-shot: the marker is written by the init script
  # before the final server binds TCP (so wait_for_pg returning should be
  # enough), but docker's volume mount visibility has been observed to lag
  # a beat under suite load. Bounded window, fail loud if still missing.
  local path_before="" _deadline=$(($(date +%s) + 30))
  while [ "$(date +%s)" -lt "$_deadline" ]; do
    path_before=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null)
    [ -n "$path_before" ] && break
    sleep 1
  done
  if [ -z "$path_before" ]; then
    ko "${FUNCNAME[0]}" "no repo-path marker after first boot"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  # Reproduce a pre-anchor volume: marker present, fingerprint absent.
  docker exec "$name" rm -f /var/lib/postgresql/data/.pgbackrest_repo_anchor
  docker restart "$name" >/dev/null
  if ! wait_for_pg "$name"; then
    ko "${FUNCNAME[0]}" "no startup after removing the anchor"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  if ! wait_for_log_line "$name" "adopted repo-path anchor" 30; then
    ko "${FUNCNAME[0]}" "boot did not adopt an anchor for the existing marker"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  if logs_have "$name" "cluster re-identified"; then
    ko "${FUNCNAME[0]}" "a missing anchor was treated as a re-identified cluster"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  local path_after anchor_after sysid
  path_after=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null)
  anchor_after=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_anchor 2>/dev/null | tr '\n' ' ')
  sysid=$(cluster_sysid "$name")
  if [ "$path_after" != "$path_before" ]; then
    ko "${FUNCNAME[0]}" "archive path moved on a missing anchor: '${path_before}' → '${path_after}'"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  case "$anchor_after" in
    *"sysid=${sysid}"*"pg_version=${PG_VERSION}"*) ;;
    *)
      ko "${FUNCNAME[0]}" "adopted anchor should name sysid=${sysid} pg_version=${PG_VERSION}, got '${anchor_after}'"
      fail_dump "${FUNCNAME[0]}" "$name"
      return ;;
  esac

  ok "${FUNCNAME[0]}"
  note "missing anchor adopted (sysid=${sysid}); archive path stayed at ${path_after}"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# ----- unusable repo-path marker / WAL_ARCHIVE_PATH --------------------------

# Run a shell snippet as root against a stopped volume with the suite's own
# image (PGDATA is the volume root for these tests).
in_stopped_volume_self() {
  local vol="$1" snippet="$2"
  docker run --rm --label postgres-ssl-e2e=1 \
    -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$IMAGE" -c "$snippet"
}

# Poll until the repo-path marker exists and echo it (empty on timeout).
read_repo_marker_when_present() {
  local container="$1" deadline=$(($(date +%s) + 30)) path=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    path=$(docker exec "$container" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null)
    [ -n "$path" ] && break
    sleep 1
  done
  printf '%s' "$path"
}

# Force a WAL switch and wait (default 60s) for at least one archived segment
# under <path>/archive. Returns 0 once one lands.
wait_for_wal_under_path() {
  local container="$1" path="$2" timeout="${3:-60}"
  docker exec "$container" psql -U postgres -c \
    "CREATE TABLE IF NOT EXISTS repo_path_probe(id int); INSERT INTO repo_path_probe VALUES (1); SELECT pg_switch_wal();" >/dev/null 2>&1
  local deadline=$(($(date +%s) + timeout)) n
  while [ "$(date +%s)" -lt "$deadline" ]; do
    n=$(mc "mc find local/${BUCKET}${path}/archive --name '*.zst' 2>/dev/null | wc -l" | tail -1 | tr -d ' ')
    [ "${n:-0}" -ge 1 ] && return 0
    sleep 2
  done
  return 1
}

# The fleet shape: PITR was enabled while WAL_ARCHIVE_PATH held a value an MSYS
# shell mangled (`/pgbackrest-staging` → `C:/Program Files/Git/pgbackrest-staging`),
# so the marker was derived as `C:/Program Files/.../cluster-<sysid>`. pgBackRest
# rejects that during option parsing (`[032] ... must begin with /`), so nothing
# was ever archived. The operator then corrected the variable, but the marker
# outranks it — every boot kept the unusable path. On this image the boot must
# re-derive `${WAL_ARCHIVE_PATH}/cluster-<sysid>` from the CORRECTED variable,
# rewrite marker + anchor + conf, and stanza-create / archive-push / the
# watcher's full must all succeed there.
t_unusable_repo_marker_rederived_from_archive_path() {
  local name=t-bad-marker-${PG_VERSION}
  local vol=${name}-vol
  if ! rebuild_image; then
    ko "${FUNCNAME[0]}" "could not rebuild $IMAGE"
    return
  fi
  reset_bucket
  new_volume "$vol"
  docker rm -f "${name}-a" "${name}-b" >/dev/null 2>&1 || true

  run_archiving_pg "${name}-a" "$vol"
  if ! wait_for_pg "${name}-a"; then
    ko "${FUNCNAME[0]}" "no first startup"
    fail_dump "${FUNCNAME[0]}" "${name}-a"
    return
  fi
  if [ -z "$(read_repo_marker_when_present "${name}-a")" ]; then
    ko "${FUNCNAME[0]}" "no repo-path marker after first boot"
    fail_dump "${FUNCNAME[0]}" "${name}-a"
    return
  fi
  local sysid
  sysid=$(cluster_sysid "${name}-a")
  stop_pg_clean "${name}-a"

  local bad_path="C:/Program Files/Git/pgbackrest-staging/cluster-${sysid}"
  local want_path="/pgbackrest-staging/cluster-${sysid}"
  if ! in_stopped_volume_self "$vol" "
    printf '%s\n' '${bad_path}' > /var/lib/postgresql/data/.pgbackrest_repo_path &&
    chown postgres:postgres /var/lib/postgresql/data/.pgbackrest_repo_path &&
    chmod 0640 /var/lib/postgresql/data/.pgbackrest_repo_path
  "; then
    ko "${FUNCNAME[0]}" "could not plant the unusable marker"
    return
  fi

  # The corrected variable; later -e wins over run_archiving_pg's default.
  run_archiving_pg_fast_watcher "${name}-b" "$vol" -e "WAL_ARCHIVE_PATH=/pgbackrest-staging"
  if ! wait_for_pg "${name}-b"; then
    ko "${FUNCNAME[0]}" "no startup with an unusable marker (the boot must never fail on it)"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  if ! wait_for_log_line "${name}-b" "repo path re-derived to ${want_path}" 30; then
    ko "${FUNCNAME[0]}" "boot did not re-derive the unusable marker onto ${want_path}"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi

  local marker_after anchor_after conf_path
  marker_after=$(docker exec "${name}-b" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null)
  if [ "$marker_after" != "$want_path" ]; then
    ko "${FUNCNAME[0]}" "marker should be '${want_path}', got '${marker_after}'"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  anchor_after=$(docker exec "${name}-b" cat /var/lib/postgresql/data/.pgbackrest_repo_anchor 2>/dev/null | tr '\n' ' ')
  case "$anchor_after" in
    *"sysid=${sysid}"*"pg_version=${PG_VERSION}"*) ;;
    *)
      ko "${FUNCNAME[0]}" "anchor should name sysid=${sysid} pg_version=${PG_VERSION}, got '${anchor_after}'"
      fail_dump "${FUNCNAME[0]}" "${name}-b"
      return ;;
  esac
  if ! wait_for_log_line "${name}-b" "stanza-create completed" 60; then
    ko "${FUNCNAME[0]}" "stanza-create did not complete at the re-derived path"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  conf_path=$(docker exec "${name}-b" grep -E '^repo1-path=' /etc/pgbackrest/pgbackrest.conf 2>/dev/null | cut -d= -f2-)
  if [ "$conf_path" != "$want_path" ]; then
    ko "${FUNCNAME[0]}" "pgbackrest.conf repo1-path should be '${want_path}', got '${conf_path}'"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  if grep -qE "ERROR:.*must begin with /" <<<"$(docker logs "${name}-b" 2>&1)"; then
    ko "${FUNCNAME[0]}" "pgBackRest still rejected a repo1-path after the re-derive"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  if ! wait_for_wal_under_path "${name}-b" "$want_path" 60; then
    ko "${FUNCNAME[0]}" "archive-push landed no WAL under ${want_path}"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  # The watcher's state was replaced by the flip, so it takes a fresh full at
  # the re-derived path rather than trusting the first boot's timestamps.
  if ! wait_for_watcher_backup "${name}-b" full 120; then
    ko "${FUNCNAME[0]}" "watcher took no full at the re-derived path"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  local fulls
  fulls=$(count_backups_at_path "${name}-b" full "$want_path")
  if [ "${fulls:-0}" -lt 1 ]; then
    ko "${FUNCNAME[0]}" "expected a full backup under ${want_path}, got ${fulls:-0}"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi

  ok "${FUNCNAME[0]}"
  note "unusable marker '${bad_path}' re-derived to ${want_path}; stanza, WAL and a full landed there"
  docker rm -f "${name}-b" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# WAL_ARCHIVE_PATH itself unusable on a fresh volume: the image must not derive
# (and persist) a marker pgBackRest will reject. It logs loudly and archives
# under the image default /pgbackrest — safe because the rejected value can
# never have produced an object — and the database starts either way.
t_unusable_wal_archive_path_falls_back_to_default() {
  local name=t-bad-archive-path-${PG_VERSION}
  local vol=${name}-vol
  if ! rebuild_image; then
    ko "${FUNCNAME[0]}" "could not rebuild $IMAGE"
    return
  fi
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  run_archiving_pg "$name" "$vol" -e "WAL_ARCHIVE_PATH=C:/Program Files/Git/pgbackrest-staging"
  if ! wait_for_pg "$name"; then
    ko "${FUNCNAME[0]}" "no startup with an unusable WAL_ARCHIVE_PATH (the boot must never fail on it)"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  if ! wait_for_log_line "$name" "is not an absolute path" 30; then
    ko "${FUNCNAME[0]}" "no loud log for the unusable WAL_ARCHIVE_PATH"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  local marker sysid want_path
  marker=$(read_repo_marker_when_present "$name")
  sysid=$(cluster_sysid "$name")
  want_path="/pgbackrest/cluster-${sysid}"
  if [ "$marker" != "$want_path" ]; then
    ko "${FUNCNAME[0]}" "marker should fall back to '${want_path}', got '${marker}'"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  if ! wait_for_log_line "$name" "stanza-create completed" 60; then
    ko "${FUNCNAME[0]}" "stanza-create did not complete under the default path"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  if grep -qE "ERROR:.*must begin with /" <<<"$(docker logs "$name" 2>&1)"; then
    ko "${FUNCNAME[0]}" "pgBackRest was handed an unusable repo1-path"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  if ! wait_for_wal_under_path "$name" "$want_path" 60; then
    ko "${FUNCNAME[0]}" "archive-push landed no WAL under ${want_path}"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  ok "${FUNCNAME[0]}"
  note "unusable WAL_ARCHIVE_PATH fell back to ${want_path}; stanza and WAL landed there"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# The other side of the re-derive: a USABLE marker still wins verbatim over
# WAL_ARCHIVE_PATH, even when derivation would now produce a different path.
# Planted as a WAL_REGRESSION-shaped path (cluster-<sysid>-<epoch>) because that
# is exactly the marker a watcher migration leaves behind and must keep.
t_usable_repo_marker_still_wins() {
  local name=t-good-marker-${PG_VERSION}
  local vol=${name}-vol
  if ! rebuild_image; then
    ko "${FUNCNAME[0]}" "could not rebuild $IMAGE"
    return
  fi
  reset_bucket
  new_volume "$vol"
  docker rm -f "${name}-a" "${name}-b" >/dev/null 2>&1 || true

  run_archiving_pg "${name}-a" "$vol"
  if ! wait_for_pg "${name}-a"; then
    ko "${FUNCNAME[0]}" "no first startup"
    fail_dump "${FUNCNAME[0]}" "${name}-a"
    return
  fi
  if [ -z "$(read_repo_marker_when_present "${name}-a")" ]; then
    ko "${FUNCNAME[0]}" "no repo-path marker after first boot"
    fail_dump "${FUNCNAME[0]}" "${name}-a"
    return
  fi
  local sysid
  sysid=$(cluster_sysid "${name}-a")
  stop_pg_clean "${name}-a"

  local kept_path="/pgbackrest/cluster-${sysid}-1700000000"
  if ! in_stopped_volume_self "$vol" "
    printf '%s\n' '${kept_path}' > /var/lib/postgresql/data/.pgbackrest_repo_path &&
    chown postgres:postgres /var/lib/postgresql/data/.pgbackrest_repo_path &&
    chmod 0640 /var/lib/postgresql/data/.pgbackrest_repo_path
  "; then
    ko "${FUNCNAME[0]}" "could not plant the marker"
    return
  fi

  run_archiving_pg "${name}-b" "$vol" -e "WAL_ARCHIVE_PATH=/elsewhere"
  if ! wait_for_pg "${name}-b"; then
    ko "${FUNCNAME[0]}" "no second startup"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  if ! wait_for_log_line "${name}-b" "using repo1-path=${kept_path}" 60; then
    ko "${FUNCNAME[0]}" "stanza bootstrap did not use the planted marker ${kept_path}"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  if grep -qE "can never use|re-derived" <<<"$(docker logs "${name}-b" 2>&1)"; then
    ko "${FUNCNAME[0]}" "a usable marker was treated as unusable"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  local marker_after
  marker_after=$(docker exec "${name}-b" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null)
  if [ "$marker_after" != "$kept_path" ]; then
    ko "${FUNCNAME[0]}" "usable marker was rewritten: '${kept_path}' → '${marker_after}'"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  if ! wait_for_log_line "${name}-b" "stanza-create completed" 60; then
    ko "${FUNCNAME[0]}" "stanza-create did not complete at the marker's path"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  if ! wait_for_wal_under_path "${name}-b" "$kept_path" 60; then
    ko "${FUNCNAME[0]}" "archive-push landed no WAL under ${kept_path}"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi
  local elsewhere
  elsewhere=$(bucket_objects_under /elsewhere)
  if [ "${elsewhere:-0}" != "0" ]; then
    ko "${FUNCNAME[0]}" "${elsewhere} object(s) landed under WAL_ARCHIVE_PATH=/elsewhere; the marker must win"
    fail_dump "${FUNCNAME[0]}" "${name}-b"
    return
  fi

  ok "${FUNCNAME[0]}"
  note "usable marker ${kept_path} kept over WAL_ARCHIVE_PATH=/elsewhere"
  docker rm -f "${name}-b" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# The migration machinery's state fields were wal_regression_* before the
# boot-time re-anchor started sharing them. A volume that redeploys onto the
# renaming image carries the old names, and the in-flight case is the one that
# matters: a pending migration recorded under the old name must keep gating
# backups and still finalize, not silently read as "nothing pending" and let the
# watcher back up against stale old-path spool statuses.
#
# Plants a pending migration equal to the live marker — the shape left by an
# attempt that flipped the marker and died before cleanup — so the watcher's
# finalize path has to pick it up through the renamed field.
t_legacy_wal_regression_state_fields_migrate() {
  local name=t-legacy-state-${PG_VERSION}
  local vol=${name}-vol
  if ! rebuild_image; then
    ko "${FUNCNAME[0]}" "could not rebuild $IMAGE"
    return
  fi
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  run_archiving_pg_fast_watcher "$name" "$vol"
  if ! wait_for_pg "$name"; then
    ko "${FUNCNAME[0]}" "no startup"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  for _ in $(seq 1 20); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int); SELECT pg_switch_wal();" >/dev/null
  if ! wait_for_watcher_backup "$name" full 90; then
    ko "${FUNCNAME[0]}" "no initial full"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  local marker_path legacy_orig
  marker_path=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null)
  legacy_orig="/pgbackrest/cluster-legacy-orig"
  if ! docker exec -u postgres "$name" sh -c "
    printf 'wal_regression_orig_path=%s\nwal_regression_pending_new_path=%s\n' \
      '${legacy_orig}' '${marker_path}' >> /var/lib/postgresql/data/.pgbackrest_backup_state
  "; then
    ko "${FUNCNAME[0]}" "could not plant legacy state fields"
    return
  fi

  docker restart "$name" >/dev/null
  if ! wait_for_pg "$name"; then
    ko "${FUNCNAME[0]}" "no startup after planting legacy state fields"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  if ! wait_for_log_line "$name" "state: renamed wal_regression_pending_new_path" 60; then
    ko "${FUNCNAME[0]}" "watcher did not rename the legacy pending field"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  # The renamed field must carry its VALUE, and must be the field the finalize
  # path actually reads — a rename that missed a reader would leave the gate
  # stuck and the watcher permanently silent.
  if ! wait_for_log_line "$name" "archive-migration: finalizing pending archive-path migration at ${marker_path}" 60; then
    ko "${FUNCNAME[0]}" "planted pending migration was not finalized through the renamed field"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  local leftover orig_after pending_after
  leftover=$(docker exec "$name" grep -cE "^wal_regression_" /var/lib/postgresql/data/.pgbackrest_backup_state 2>/dev/null || true)
  if [ "${leftover:-0}" != "0" ]; then
    ko "${FUNCNAME[0]}" "legacy wal_regression_* lines survived the rename (${leftover} left)"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  orig_after=$(docker exec "$name" grep -E "^archive_migration_orig_path=" \
    /var/lib/postgresql/data/.pgbackrest_backup_state 2>/dev/null | cut -d= -f2-)
  if [ "$orig_after" != "$legacy_orig" ]; then
    ko "${FUNCNAME[0]}" "archive_migration_orig_path should carry '${legacy_orig}', got '${orig_after}'"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi
  pending_after=$(docker exec "$name" grep -E "^archive_migration_pending_new_path=" \
    /var/lib/postgresql/data/.pgbackrest_backup_state 2>/dev/null | cut -d= -f2-)
  if [ -n "$pending_after" ]; then
    ko "${FUNCNAME[0]}" "the migration gate should be released after finalize, got '${pending_after}'"
    fail_dump "${FUNCNAME[0]}" "$name"
    return
  fi

  ok "${FUNCNAME[0]}"
  note "legacy wal_regression_* fields renamed in place; pending migration at ${marker_path} finalized through the new name"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# E2. Restore + change recovery target after promote → no-op. Pins the
# README guarantee that a different POSTGRES_RECOVERY_TARGET_TIME on a
# subsequent boot is ignored once .pitr_configured / .pgbackrest_restored
# is set. Replaying again on a promoted timeline would corrupt the cluster.
t_restore_change_target_after_promote_noop() {
  setup_pitr_source >&2 || { ko "${FUNCNAME[0]}" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target_t1; target_t1=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-target-noop-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"

  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target_t1" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_restore_change_target_after_promote_noop "first boot"; fail_dump t_restore_change_target_after_promote_noop "$rest_name"; return; }
  wait_for_promoted "$rest_name" || { ko t_restore_change_target_after_promote_noop "first boot did not promote in time"; fail_dump t_restore_change_target_after_promote_noop "$rest_name"; return; }
  local rows_t1
  rows_t1=$(docker exec "$rest_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id IN (2,3)")
  assert_eq "$rows_t1" "0" "T1 restore: rows after T1 absent" || { ko t_restore_change_target_after_promote_noop ""; return; }

  # Restart with a different (much later) target. The marker(s) must keep
  # recovery from re-running.
  docker rm -f "$rest_name" >/dev/null
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=2099-01-01 00:00:00+00" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_restore_change_target_after_promote_noop "restart"; fail_dump t_restore_change_target_after_promote_noop "$rest_name"; return; }

  # No new restore: PG_VERSION already exists, restore_from_pgbackrest_if_empty_volume
  # bails on the populated-volume check.
  if logs_have "$rest_name" "restoring from source bucket"; then
    ko t_restore_change_target_after_promote_noop "wrapper attempted a second restore on populated volume"
    fail_dump t_restore_change_target_after_promote_noop "$rest_name"
    return
  fi
  # No new conf.d/pgbackrest-recovery.conf written either.
  if docker exec "$rest_name" test -f /var/lib/postgresql/data/conf.d/pgbackrest-recovery.conf; then
    ko t_restore_change_target_after_promote_noop "conf.d/pgbackrest-recovery.conf reappeared after restart"
    return
  fi
  # T1 contents preserved — T2 was ignored, no new replay happened.
  local rows_after
  rows_after=$(docker exec "$rest_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id IN (2,3)")
  assert_eq "$rows_after" "0" "after-T2 rows still absent (T2 ignored)" || { ko t_restore_change_target_after_promote_noop ""; return; }
  local rows_id1
  rows_id1=$(docker exec "$rest_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id=1")
  assert_eq "$rows_id1" "1" "id=1 still present" || { ko t_restore_change_target_after_promote_noop ""; return; }

  ok t_restore_change_target_after_promote_noop
  note "T2 (2099) ignored on second boot; cluster stayed on T1 timeline"
  docker rm -f "$src_name" "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null
}

# E3. Restore → wipe volume → re-restore is idempotent. Wrapper runs
# pgbackrest restore again on the empty volume; same env vars produce the
# same outcome. Documents the "force a re-stage by wiping the volume"
# operator pattern.
t_restore_then_wipe_volume_redoes_restore() {
  setup_pitr_source >&2 || { ko "${FUNCNAME[0]}" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-redo-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"
  docker rm -f "$rest_name" >/dev/null 2>&1 || true

  local restore_env=(
    -e POSTGRES_PASSWORD=test
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET"
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000"
    -e WAL_RECOVER_FROM_REGION=us-east-1
    -e "WAL_RECOVER_FROM_KEY=$MINIO_USER"
    -e "WAL_RECOVER_FROM_SECRET=$MINIO_PASS"
    -e "WAL_RECOVER_FROM_PATH=$src_path"
    -e PGBACKREST_REPO1_S3_URI_STYLE=path
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target"
  )

  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    "${restore_env[@]}" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_restore_then_wipe_volume_redoes_restore "1st boot"; fail_dump t_restore_then_wipe_volume_redoes_restore "$rest_name"; return; }
  wait_for_promoted "$rest_name" || { ko t_restore_then_wipe_volume_redoes_restore "1st boot did not promote"; fail_dump t_restore_then_wipe_volume_redoes_restore "$rest_name"; return; }
  if ! docker exec "$rest_name" test -f /var/lib/postgresql/data/.pgbackrest_restored; then
    ko t_restore_then_wipe_volume_redoes_restore "1st boot didn't write .pgbackrest_restored"
    return
  fi

  # Wipe volume + redeploy with identical env. wrapper must run pgbackrest
  # restore again from scratch. new_volume() handles container-still-holds-
  # volume races that bare `docker volume rm` doesn't — without it, the wipe
  # silently no-ops and the .pgbackrest_restored marker from the first boot
  # short-circuits restore_from_pgbackrest_if_empty_volume.
  docker rm -f "$rest_name" >/dev/null
  new_volume "$rest_vol"

  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    "${restore_env[@]}" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_restore_then_wipe_volume_redoes_restore "2nd boot after wipe"; fail_dump t_restore_then_wipe_volume_redoes_restore "$rest_name"; return; }

  # Poll for the restore log line — wrapper writes it before pgbackrest
  # actually runs, so wait_for_pg returning should be sufficient evidence
  # that the line is in the buffer. Use a generous deadline anyway —
  # docker's json-file log shipping has been observed to lag a few
  # seconds beyond wait_for_pg under suite-load on slow runners.
  local deadline=$(($(date +%s) + 30)) hit=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if logs_have "$rest_name" "restoring from source bucket"; then
      hit=1; break
    fi
    sleep 1
  done
  if [ "$hit" != "1" ]; then
    ko t_restore_then_wipe_volume_redoes_restore "2nd boot did not re-run pgbackrest restore"
    fail_dump t_restore_then_wipe_volume_redoes_restore "$rest_name"
    return
  fi
  if ! docker exec "$rest_name" test -f /var/lib/postgresql/data/.pgbackrest_restored; then
    ko t_restore_then_wipe_volume_redoes_restore "2nd boot didn't re-write .pgbackrest_restored"
    return
  fi
  # Same data outcome as 1st boot: id=1 present, id=2,3 absent.
  local rows_after
  rows_after=$(docker exec "$rest_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id IN (2,3)")
  assert_eq "$rows_after" "0" "id=2,3 absent in re-restored cluster" || { ko t_restore_then_wipe_volume_redoes_restore ""; return; }

  ok t_restore_then_wipe_volume_redoes_restore
  note "wipe + redeploy → wrapper re-restored from source"
  docker rm -f "$src_name" "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null
}

# E4. Restore + add WAL_ARCHIVE_* without clearing recover-from → dual-repo
# A restored service that's already promoted (.pgbackrest_restored marker
# present, recovery.signal consumed by Postgres) must be able to opt into
# archiving by adding WAL_ARCHIVE_* on a subsequent restart, even if the
# recover-from vars are still set. The post-promote repo2-drop in
# render_pgbackrest_conf keeps archive-push pointed at REPO1 only.
t_restored_service_can_enable_archive_after_promote() {
  setup_pitr_source >&2 || { ko "${FUNCNAME[0]}" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-postpromote-archive-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  local new_bucket=pgbackrest-restored
  new_volume "$rest_vol"

  # Read-only creds on the source bucket — production parallel.
  mc 'mc admin user add local roenable roenable123pass >/dev/null 2>&1 || true
      cat > /tmp/p-roenable.json <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket","s3:GetBucketLocation"],"Resource":["arn:aws:s3:::*"]}]}
EOF
      mc admin policy create local roenable /tmp/p-roenable.json >/dev/null 2>&1 || true
      mc admin policy attach local roenable --user roenable >/dev/null 2>&1 || true' >/dev/null

  mc "mc rm -r --force local/${new_bucket} >/dev/null 2>&1; mc mb -p local/${new_bucket} >/dev/null"

  # Phase 1: restore → cluster running, recovery.signal consumed at promote.
  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=roenable \
    -e WAL_RECOVER_FROM_SECRET=roenable123pass \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_restored_service_can_enable_archive_after_promote "phase1 wait_for_pg"; fail_dump t_restored_service_can_enable_archive_after_promote "$rest_name"; return; }
  wait_for_promoted "$rest_name" || { ko t_restored_service_can_enable_archive_after_promote "phase1 promote"; fail_dump t_restored_service_can_enable_archive_after_promote "$rest_name"; return; }

  # Sanity: .pgbackrest_restored marker should be present after promote.
  # configure_pgbackrest_recovery doesn't touch .pitr_configured on this
  # flow — .pgbackrest_restored is the single durable "we did a restore"
  # marker and it's enough for render_pgbackrest_conf to recognise post-
  # promote on subsequent boots.
  if ! docker exec "$rest_name" test -f /var/lib/postgresql/data/.pgbackrest_restored; then
    ko t_restored_service_can_enable_archive_after_promote ".pgbackrest_restored marker missing after restore"
    fail_dump t_restored_service_can_enable_archive_after_promote "$rest_name"
    return
  fi

  # Phase 2: add WAL_ARCHIVE_* with recover-from vars STILL set, on a
  # restart (so render_pgbackrest_conf sees no recovery.signal +
  # .pgbackrest_restored → drops repo2 from rendered config).
  docker rm -f "$rest_name" >/dev/null
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=roenable \
    -e WAL_RECOVER_FROM_SECRET=roenable123pass \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e "WAL_ARCHIVE_BUCKET=$new_bucket" \
    -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_ARCHIVE_REGION=us-east-1 \
    -e WAL_ARCHIVE_KEY=$MINIO_USER \
    -e WAL_ARCHIVE_SECRET=$MINIO_PASS \
    -e WAL_ARCHIVE_PATH=/pgbackrest \
    -e WAL_BACKUP_POLL_INTERVAL_SECONDS=5 \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_restored_service_can_enable_archive_after_promote "phase2 wait_for_pg"; fail_dump t_restored_service_can_enable_archive_after_promote "$rest_name"; return; }

  local source_count_before
  source_count_before=$(mc "mc ls --recursive local/${BUCKET} | wc -l" | tail -1 | tr -d ' ')

  docker exec "$rest_name" psql -U postgres -c "CREATE TABLE postarchive(id int); INSERT INTO postarchive VALUES (1); SELECT pg_switch_wal();" >/dev/null
  if ! wait_for_watcher_backup "$rest_name" full 90; then
    ko t_restored_service_can_enable_archive_after_promote "watcher did not take initial full into new bucket"
    fail_dump t_restored_service_can_enable_archive_after_promote "$rest_name"
    return
  fi

  local new_bucket_objects
  new_bucket_objects=$(mc "mc ls --recursive local/${new_bucket} 2>/dev/null | wc -l" | tail -1 | tr -d ' ')
  if [ "${new_bucket_objects:-0}" -lt 5 ]; then
    ko t_restored_service_can_enable_archive_after_promote "new bucket should have backup files; got $new_bucket_objects"
    return
  fi

  local source_count_after
  source_count_after=$(mc "mc ls --recursive local/${BUCKET} | wc -l" | tail -1 | tr -d ' ')
  if [ "$source_count_after" -ne "$source_count_before" ]; then
    ko t_restored_service_can_enable_archive_after_promote "source bucket leaked writes; before=$source_count_before after=$source_count_after"
    return
  fi

  ok t_restored_service_can_enable_archive_after_promote
  note "post-promote archive-add wrote $new_bucket_objects to new bucket; source untouched"
  mc "mc rm -r --force local/${new_bucket}" >/dev/null 2>&1 || true
  docker rm -f "$src_name" "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null
}

# E5. Restored marker persists across restarts. Once .pgbackrest_restored
# is set, configure_pgbackrest_recovery must early-return on every
# subsequent boot — no duplicate recovery.signal, no duplicate conf.d
# include. Catches a regression where a future change forgets to gate
# on the marker.
t_restored_marker_persists_across_restarts() {
  setup_pitr_source >&2 || { ko "${FUNCNAME[0]}" "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-marker-persist-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"
  docker rm -f "$rest_name" >/dev/null 2>&1 || true

  local restore_env=(
    -e POSTGRES_PASSWORD=test
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET"
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000"
    -e WAL_RECOVER_FROM_REGION=us-east-1
    -e "WAL_RECOVER_FROM_KEY=$MINIO_USER"
    -e "WAL_RECOVER_FROM_SECRET=$MINIO_PASS"
    -e "WAL_RECOVER_FROM_PATH=$src_path"
    -e PGBACKREST_REPO1_S3_URI_STYLE=path
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target"
  )

  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    "${restore_env[@]}" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_restored_marker_persists_across_restarts "1st boot"; return; }
  wait_for_promoted "$rest_name" || { ko t_restored_marker_persists_across_restarts "1st boot did not promote"; fail_dump t_restored_marker_persists_across_restarts "$rest_name"; return; }

  if ! docker exec "$rest_name" test -f /var/lib/postgresql/data/.pgbackrest_restored; then
    ko t_restored_marker_persists_across_restarts "first boot didn't write .pgbackrest_restored"
    return
  fi

  # Restart with same env vars + same volume.
  docker rm -f "$rest_name" >/dev/null
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    "${restore_env[@]}" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_restored_marker_persists_across_restarts "2nd boot"; fail_dump t_restored_marker_persists_across_restarts "$rest_name"; return; }

  if ! docker exec "$rest_name" test -f /var/lib/postgresql/data/.pgbackrest_restored; then
    ko t_restored_marker_persists_across_restarts ".pgbackrest_restored disappeared on restart"
    return
  fi
  # configure_pgbackrest_recovery must NOT have rewritten the include —
  # restore already set its own recovery params; layering ours would be
  # a duplicate (and on a promoted timeline would break future starts).
  if docker exec "$rest_name" test -f /var/lib/postgresql/data/conf.d/pgbackrest-recovery.conf; then
    ko t_restored_marker_persists_across_restarts "conf.d/pgbackrest-recovery.conf reappeared after restart (marker not respected)"
    return
  fi
  # Wrapper logs from second boot must NOT show "PITR replay staged".
  # That message is emitted by configure_pgbackrest_recovery's else-branch.
  local replay_staged_count
  replay_staged_count=$(docker logs "$rest_name" 2>&1 | grep -c "PITR replay staged" || true)
  if [ "${replay_staged_count:-0}" -gt 0 ]; then
    ko t_restored_marker_persists_across_restarts "configure_pgbackrest_recovery re-staged on restart; marker not respected (count=$replay_staged_count)"
    fail_dump t_restored_marker_persists_across_restarts "$rest_name"
    return
  fi
  # /etc/pgbackrest/pgbackrest-recovery-source.conf carries the source
  # bucket's read credentials. Post-promote, archive_command uses the main
  # /etc/pgbackrest/pgbackrest.conf — the recovery-source conf is unused.
  # With .pgbackrest_restored present, configure_pgbackrest_recovery must
  # NOT rewrite it on every boot; otherwise we leak source creds onto
  # disk on every restart for no functional benefit.
  if docker exec "$rest_name" test -f /etc/pgbackrest/pgbackrest-recovery-source.conf; then
    ko t_restored_marker_persists_across_restarts "pgbackrest-recovery-source.conf rewritten post-promote (marker not gating)"
    fail_dump t_restored_marker_persists_across_restarts "$rest_name"
    return
  fi
  # The replay-window hot_standby=off staging must not survive promotion:
  # configure_pgbackrest_recovery removes it on the first boot that finds
  # recovery genuinely done. Leaving it behind is harmless to a promoted
  # primary (hot_standby is only consulted during recovery) but would leak
  # replay-scoped config into the service's steady-state conf.d.
  if docker exec "$rest_name" test -f /var/lib/postgresql/data/conf.d/pgbackrest-restore-hot-standby.conf; then
    ko t_restored_marker_persists_across_restarts "conf.d/pgbackrest-restore-hot-standby.conf survived the post-promote boot"
    fail_dump t_restored_marker_persists_across_restarts "$rest_name"
    return
  fi

  ok t_restored_marker_persists_across_restarts
  note ".pgbackrest_restored survived restart; configure_pgbackrest_recovery deferred"
  docker rm -f "$src_name" "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null
}

# E6. Restarting WHILE still mid-replay (recovery.signal still present) must
# re-render pgbackrest-recovery-source.conf, even though .pgbackrest_restored
# is already set from the first boot's successful `pgbackrest restore` call.
# Production regression: a restore that crashed before promoting (e.g. ran
# out of disk) and got redeployed (fresh container, same volume) came back
# with pgbackrest-recovery-source.conf missing — configure_pgbackrest_recovery
# bailed on the marker alone, without checking whether recovery had actually
# finished. Postgres could then only replay local WAL and FATALed with
# "recovery ended before configured recovery target was reached", unable to
# reach the archive at all. This must NOT regress: the marker alone is not
# sufficient to skip re-rendering; recovery.signal must also be gone.
#
# Doesn't reuse setup_pitr_source: that source's backup-to-target gap is a
# handful of INSERTs, which promotes in well under a second — nowhere near
# enough of a replay window to reliably catch mid-flight. This test builds
# its own source with a bulk insert between the base backup and the target
# so recovery has real, measurable replay work, then force-kills the
# restore as soon as its restore_command starts fetching WAL (archive-get
# traffic in docker logs) rather than racing a fixed sleep — the replaying
# fork stages hot_standby=off, so it accepts no connections until promote
# and readiness probes can't serve as the mid-replay signal.
t_recovery_conf_persists_across_restart_mid_replay() {
  local src_name=t-src-heavy-${PG_VERSION}
  local src_vol=${src_name}-vol
  reset_bucket
  new_volume "$src_vol"
  docker rm -f "$src_name" >/dev/null 2>&1 || true
  run_archiving_pg "$src_name" "$src_vol" -e "WAL_HEARTBEAT_DISABLED=1"
  wait_for_pg "$src_name" || { ko t_recovery_conf_persists_across_restart_mid_replay "source did not start"; return; }
  for _ in $(seq 1 15); do
    logs_have "$src_name" "stanza-create completed" && break
    sleep 1
  done
  wait_for_watcher_backup "$src_name" full 60 || {
    ko t_recovery_conf_persists_across_restart_mid_replay "watcher initial full did not land within 60s"
    docker rm -f "$src_name" >/dev/null; docker volume rm "$src_vol" >/dev/null
    return
  }

  docker exec -u postgres "$src_name" bash -c '
    if [ -f /var/lib/postgresql/data/.pgbackrest_repo_path ]; then
      export PGBACKREST_REPO1_PATH="$(cat /var/lib/postgresql/data/.pgbackrest_repo_path)"
    else
      export PGBACKREST_REPO1_PATH="$WAL_ARCHIVE_PATH"
    fi
    export PGBACKREST_REPO1_S3_BUCKET="$WAL_ARCHIVE_BUCKET"
    export PGBACKREST_REPO1_S3_KEY="$WAL_ARCHIVE_KEY"
    export PGBACKREST_REPO1_S3_KEY_SECRET="$WAL_ARCHIVE_SECRET"
    export PGBACKREST_REPO1_S3_REGION="$WAL_ARCHIVE_REGION"
    export PGBACKREST_REPO1_S3_ENDPOINT="$WAL_ARCHIVE_ENDPOINT"
    pgbackrest --stanza=main backup --type=full
  ' >/dev/null 2>&1
  local src_path
  src_path=$(docker exec "$src_name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null || echo "/pgbackrest")

  # Bulk insert between the base backup and the target — gives the restore
  # real WAL to replay instead of a handful of rows, so recovery takes long
  # enough (seconds, not milliseconds) to reliably catch it mid-flight.
  docker exec "$src_name" psql -U postgres -c "
    CREATE TABLE bigdata (id serial, payload text);
    INSERT INTO bigdata (payload) SELECT repeat('x', 500) FROM generate_series(1, 400000);
  " >/dev/null
  docker exec "$src_name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null
  local target
  target=$(docker exec "$src_name" psql -U postgres -At -c "SELECT now()::timestamptz(0)")
  sleep 4
  docker exec "$src_name" psql -U postgres -c "INSERT INTO bigdata (payload) VALUES ('post-target');" >/dev/null

  # Capture the segment BEFORE switching — pg_current_wal_lsn() points at
  # the post-target commit's LSN, and pg_walfile_name resolves that LSN to
  # the segment presently holding it. Recovery only stops-and-promotes on a
  # record timestamped strictly after target (a commit, not a bare segment
  # switch); without a post-target commit there's nothing to satisfy that,
  # and replay runs out of WAL and FATALs with "recovery ended before
  # configured recovery target was reached" instead of promoting — same
  # pattern every other target-time restore test in this file relies on
  # (see id2_segment / id11_segment above).
  local last_segment
  last_segment=$(docker exec "$src_name" psql -U postgres -At -c "SELECT pg_walfile_name(pg_current_wal_lsn())")
  docker exec "$src_name" psql -U postgres -c "SELECT pg_switch_wal(); SELECT pg_switch_wal();" >/dev/null
  local archive_deadline=$(($(date +%s) + 90)) shipped=0
  while [ "$(date +%s)" -lt "$archive_deadline" ]; do
    local last_archived_wal
    last_archived_wal=$(docker exec "$src_name" psql -U postgres -At -c "SELECT last_archived_wal FROM pg_stat_archiver" 2>/dev/null || echo "")
    if [ -n "$last_archived_wal" ] && { [ "$last_archived_wal" = "$last_segment" ] || [ "$last_archived_wal" \> "$last_segment" ]; }; then
      shipped=1; break
    fi
    docker exec "$src_name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1 || true
    sleep 2
  done
  if [ "$shipped" != 1 ]; then
    ko t_recovery_conf_persists_across_restart_mid_replay "bulk-insert segment did not ship within 90s"
    docker rm -f "$src_name" >/dev/null; docker volume rm "$src_vol" >/dev/null
    return
  fi

  local rest_name=t-midreplay-restart-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  new_volume "$rest_vol"
  docker rm -f "$rest_name" >/dev/null 2>&1 || true

  local restore_env=(
    -e POSTGRES_PASSWORD=test
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET"
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000"
    -e WAL_RECOVER_FROM_REGION=us-east-1
    -e "WAL_RECOVER_FROM_KEY=$MINIO_USER"
    -e "WAL_RECOVER_FROM_SECRET=$MINIO_PASS"
    -e "WAL_RECOVER_FROM_PATH=$src_path"
    -e PGBACKREST_REPO1_S3_URI_STYLE=path
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target"
  )

  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    "${restore_env[@]}" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null

  # Catch the restore genuinely mid-replay via pgbackrest's archive-get
  # traffic: restore_command only starts fetching WAL once the postmaster
  # is up and replaying, and the lines land in docker logs on every major
  # (postgres's own server LOG lines don't, on all of them). This used to
  # tight-poll pg_isready — that only worked because hot_standby defaulted
  # on and postgres accepted read-only connections mid-replay; the image
  # now stages hot_standby=off for the whole replay (clients get "the
  # database system is starting up" until promote), so pg_isready fails by
  # design until recovery finishes, exactly what the mid-replay read-race
  # fix wants. Also a wider catch window: archive-get begins at redo start,
  # not at consistent-state.
  local caught=0 i
  for i in $(seq 1 600); do
    if logs_have "$rest_name" "archive-get command begin"; then
      caught=1
      break
    fi
    local status
    status=$(docker inspect -f '{{.State.Status}}' "$rest_name" 2>/dev/null || echo "")
    if [ "$status" = "exited" ]; then
      ko t_recovery_conf_persists_across_restart_mid_replay "1st boot exited before starting replay"
      fail_dump t_recovery_conf_persists_across_restart_mid_replay "$rest_name"
      docker rm -f "$src_name" "$rest_name" >/dev/null; docker volume rm "$src_vol" "$rest_vol" >/dev/null
      return
    fi
    sleep 0.2
  done
  if [ "$caught" -ne 1 ]; then
    ko t_recovery_conf_persists_across_restart_mid_replay "1st boot never started replaying (no archive-get traffic)"
    fail_dump t_recovery_conf_persists_across_restart_mid_replay "$rest_name"
    docker rm -f "$src_name" "$rest_name" >/dev/null; docker volume rm "$src_vol" "$rest_vol" >/dev/null
    return
  fi

  if ! docker exec "$rest_name" test -f /var/lib/postgresql/data/recovery.signal; then
    ko t_recovery_conf_persists_across_restart_mid_replay "test setup: promoted too fast to catch mid-replay (recovery.signal already gone)"
    docker rm -f "$src_name" "$rest_name" >/dev/null; docker volume rm "$src_vol" "$rest_vol" >/dev/null
    return
  fi
  if ! docker exec "$rest_name" test -f /var/lib/postgresql/data/.pgbackrest_restored; then
    ko t_recovery_conf_persists_across_restart_mid_replay "1st boot didn't write .pgbackrest_restored"
    docker rm -f "$src_name" "$rest_name" >/dev/null; docker volume rm "$src_vol" "$rest_vol" >/dev/null
    return
  fi

  # Simulate a crash + resize + redeploy: forcibly remove the container
  # (same volume, same env) and boot a fresh one — /etc/pgbackrest is on
  # the container's root filesystem, so this wipes the recovery conf that
  # was in place, exactly like a real redeploy would.
  docker kill "$rest_name" >/dev/null 2>&1 || true
  docker rm -f "$rest_name" >/dev/null
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    "${restore_env[@]}" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$rest_name" || { ko t_recovery_conf_persists_across_restart_mid_replay "2nd boot"; fail_dump t_recovery_conf_persists_across_restart_mid_replay "$rest_name"; docker rm -f "$src_name" "$rest_name" >/dev/null; docker volume rm "$src_vol" "$rest_vol" >/dev/null; return; }

  if ! docker exec "$rest_name" test -f /etc/pgbackrest/pgbackrest-recovery-source.conf; then
    ko t_recovery_conf_persists_across_restart_mid_replay "pgbackrest-recovery-source.conf missing on restart mid-replay (marker bailed without checking recovery.signal)"
    fail_dump t_recovery_conf_persists_across_restart_mid_replay "$rest_name"
    docker rm -f "$src_name" "$rest_name" >/dev/null; docker volume rm "$src_vol" "$rest_vol" >/dev/null
    return
  fi

  # The real proof: recovery must be able to actually finish now that it
  # can still reach the archive, not just have the conf file present.
  if ! wait_for_promoted "$rest_name"; then
    ko t_recovery_conf_persists_across_restart_mid_replay "did not promote after restart mid-replay"
    fail_dump t_recovery_conf_persists_across_restart_mid_replay "$rest_name"
    docker rm -f "$src_name" "$rest_name" >/dev/null; docker volume rm "$src_vol" "$rest_vol" >/dev/null
    return
  fi

  local missing_file_count
  missing_file_count=$(docker logs "$rest_name" 2>&1 | grep -c "unable to open missing file.*pgbackrest-recovery-source.conf" || true)
  if [ "${missing_file_count:-0}" -gt 0 ]; then
    ko t_recovery_conf_persists_across_restart_mid_replay "logs show missing-file errors despite eventual promote (count=$missing_file_count)"
    docker rm -f "$src_name" "$rest_name" >/dev/null; docker volume rm "$src_vol" "$rest_vol" >/dev/null
    return
  fi

  ok t_recovery_conf_persists_across_restart_mid_replay
  note "recovery conf re-rendered on mid-replay restart; recovery completed and promoted"
  docker rm -f "$src_name" "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null
}

# ----- learnings from test-postgres-pitr (railway-side e2e harness) ----------
#
# These mirror flows from ../test-postgres-pitr/e2e/run-test.ts at the image
# level. That suite exercises the same contract through the Railway mutation
# pipeline (deploys real projects, drives load via libpq, asserts on the
# restored cluster). The image-level versions below pin the same invariants
# in seconds-not-minutes — same load-bearing assertions, no GraphQL/Temporal
# surface area to flake against.
#
# Coverage map (PITR-harness flow → image-level test):
#   idleRestore         → t_pitr_target_xid_routes_xid_through_stack
#                         (target_time on a quiet source no longer FATALs —
#                          the watcher's emit_pitr_anchor commit gives
#                          recovery a stop record; covered in happy-path)
#   gaps                → t_pitr_missing_wal_segment_fatals
#   lifecycle           → t_lifecycle_enable_disable_reenable
#   restoreThenRestore  → t_chain_restore_r1_to_r2

# I2. POSTGRES_RECOVERY_TARGET_XID drives the full plumbing chain.
# Pins four observable points along the wrapper → pgbackrest → postgres
# pipeline so a regression in any layer trips the suite:
#
#   1. wrapper logs "using recovery_target_xid=<xid>"
#      → bash branch in restore_from_pgbackrest_if_empty_volume fired
#   2. pgbackrest restore line shows "--type=xid"
#      → wrapper threaded $restore_type / $restore_target all the way to
#        the pgbackrest invocation
#   3. postgresql.auto.conf written by pgbackrest carries
#      `recovery_target_xid = '<xid>'`
#      → pgbackrest 2.58 honored --type=xid and emitted the right knob
#        (catches a future pgbackrest version that silently drops the
#        flag, or our pgbackrest config not threading --target-action
#        through alongside)
#   4. postgres logs "starting point-in-time recovery to XID <xid>"
#      → postmaster parsed the recovery target and started archive
#        recovery in xid mode (different log line than the time-mode
#        "starting point-in-time recovery to <ts>")
#
# What this does NOT pin: that recovery actually terminates at target_xid
# and promotes with the row contract honored. The xid → COMMIT-record
# matching itself is postgres's responsibility, and reproducing it
# deterministically against synthetic local WAL is brittle (the segment
# carrying target_xid's COMMIT can lap behind the segment-name probe in
# ways that don't reproduce in production where archive head is hours
# ahead). End-to-end XID success is exercised by test-postgres-pitr's
# `idleRestore` flow on a real Railway deployment — the layer where
# postgres's behavior is what we're really measuring.
t_pitr_target_xid_routes_xid_through_stack() {
  setup_pitr_source >&2 || { ko t_pitr_target_xid_routes_xid_through_stack "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target; target=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)
  local rest_name=t-xid-route-${PG_VERSION}
  local rest_vol=${rest_name}-vol

  local target_xid
  target_xid=$(docker exec "$src_name" psql -U postgres -At -c \
    "SELECT xmin::text::bigint FROM pitrtest WHERE id=1")
  if [ -z "$target_xid" ] || [ "$target_xid" = "0" ]; then
    ko t_pitr_target_xid_routes_xid_through_stack "captured xid empty/zero (got '$target_xid')"
    return
  fi

  new_volume "$rest_vol"
  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -e "POSTGRES_RECOVERY_TARGET_XID=$target_xid" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null

  # Don't wait for promote — recovery's xid-match termination is what
  # idleRestore exercises end-to-end. We only care about the routing
  # observations, all of which land in the first ~10 s of container life.
  local deadline=$(($(date +%s) + 30)) saw_wrapper=0 saw_pgbackrest=0 saw_postgres=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local logs
    logs=$(docker logs "$rest_name" 2>&1)
    echo "$logs" | grep "using recovery_target_xid=${target_xid}" >/dev/null && saw_wrapper=1
    echo "$logs" | grep -E "pgbackrest .*--type=xid" >/dev/null               && saw_pgbackrest=1
    echo "$logs" | grep -E "starting point-in-time recovery to XID ${target_xid}" >/dev/null && saw_postgres=1
    [ "$saw_wrapper" = 1 ] && [ "$saw_pgbackrest" = 1 ] && [ "$saw_postgres" = 1 ] && break
    sleep 2
  done
  if [ "$saw_wrapper" != 1 ]; then
    ko t_pitr_target_xid_routes_xid_through_stack "wrapper did not log 'using recovery_target_xid=${target_xid}'"
    fail_dump t_pitr_target_xid_routes_xid_through_stack "$rest_name"
    return
  fi
  if [ "$saw_pgbackrest" != 1 ]; then
    ko t_pitr_target_xid_routes_xid_through_stack "pgbackrest restore not invoked with --type=xid"
    fail_dump t_pitr_target_xid_routes_xid_through_stack "$rest_name"
    return
  fi
  if [ "$saw_postgres" != 1 ]; then
    ko t_pitr_target_xid_routes_xid_through_stack "postgres did not log XID-mode recovery start"
    fail_dump t_pitr_target_xid_routes_xid_through_stack "$rest_name"
    return
  fi

  # Read postgresql.auto.conf out of the volume — it persists past
  # container exit (recovery may FATAL on synthetic WAL, but the conf
  # was written before that). pgbackrest writes auto.conf during
  # `pgbackrest restore`, well before postgres starts. Catches a
  # pgbackrest regression that drops `recovery_target_xid` while still
  # writing the `recovery_target_action` line.
  local auto_conf
  auto_conf=$(docker run --rm -v "${rest_vol}:/data" alpine cat /data/postgresql.auto.conf 2>/dev/null || echo "")
  if [ -z "$auto_conf" ]; then
    ko t_pitr_target_xid_routes_xid_through_stack "postgresql.auto.conf missing or unreadable"
    return
  fi
  if ! echo "$auto_conf" | grep -E "^recovery_target_xid = '${target_xid}'$" >/dev/null; then
    ko t_pitr_target_xid_routes_xid_through_stack "auto.conf missing 'recovery_target_xid = ${target_xid}'"
    echo "  auto.conf:"
    echo "$auto_conf" | sed 's/^/    /'
    return
  fi
  # The time path's recovery_target_time MUST NOT also be present —
  # both knobs in auto.conf is undefined behavior in postgres and would
  # mean the wrapper failed to suppress _TIME when _XID was set.
  if echo "$auto_conf" | grep -E "^recovery_target_time = " >/dev/null; then
    ko t_pitr_target_xid_routes_xid_through_stack "auto.conf carries both recovery_target_xid AND recovery_target_time — wrapper did not suppress _TIME"
    return
  fi

  ok t_pitr_target_xid_routes_xid_through_stack
  note "wrapper → pgbackrest → auto.conf (recovery_target_xid='${target_xid}') → postgres all routed XID; recovery termination covered upstream"
  docker rm -f "$src_name" "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null
}

# G3. Restore over a WAL gap → loud refuse.
# Mirrors test-postgres-pitr/gaps at the image level. Custom setup (not
# setup_pitr_source) so we have tight control over which segment contains
# the only post-target commit: that's the segment we delete to manufacture
# a gap recovery has to walk through.
#
# Setup invariant: at the moment we delete, the LATEST archived segment is
# the one carrying the post-target INSERT's commit, and it's the only
# archived segment with a record dated > target. Recovery walks all
# pre-target segments, hits the archive-get failure for the missing
# segment (or runs out of WAL trying to find a record > target), and
# FATALs. Either signature counts as loud refuse.
t_pitr_missing_wal_segment_fatals() {
  local src_name=t-walgap-src-${PG_VERSION}
  local src_vol=${src_name}-vol
  local rest_name=t-walgap-rest-${PG_VERSION}
  local rest_vol=${rest_name}-vol
  reset_bucket
  new_volume "$src_vol"
  docker rm -f "$src_name" >/dev/null 2>&1 || true
  run_archiving_pg "$src_name" "$src_vol"
  wait_for_pg "$src_name" || { ko t_pitr_missing_wal_segment_fatals "src no startup"; fail_dump t_pitr_missing_wal_segment_fatals "$src_name"; return; }
  for _ in $(seq 1 15); do
    logs_have "$src_name" "stanza-create completed" && break
    sleep 1
  done

  docker exec "$src_name" psql -U postgres -c "CREATE TABLE pitrtest(id int);" >/dev/null
  if ! take_pgbackrest_backup "$src_name" full; then
    ko t_pitr_missing_wal_segment_fatals "manual full failed"; fail_dump t_pitr_missing_wal_segment_fatals "$src_name"; return
  fi
  local src_path
  src_path=$(docker exec "$src_name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null \
    || echo "/pgbackrest")

  # Pre-target inserts — each one + switch ships a segment with a commit
  # whose time is < target. These segments stay in archive; recovery walks
  # them fine.
  docker exec "$src_name" psql -U postgres -c "INSERT INTO pitrtest VALUES (1); SELECT pg_switch_wal();" >/dev/null
  sleep 2
  docker exec "$src_name" psql -U postgres -c "INSERT INTO pitrtest VALUES (2); SELECT pg_switch_wal();" >/dev/null
  sleep 3

  # Capture target = NOW. Strictly after id=2's commit, strictly before
  # id=3's commit (added next).
  local target
  target=$(docker exec "$src_name" psql -U postgres -At -c "SELECT now()::timestamptz(0)")
  sleep 3

  # Single post-target INSERT. Capture the insert LSN right after the commit
  # so the exact segment carrying that commit is known by name — the probe
  # loop below may pg_switch_wal() extra (empty) segments, so "the LATEST
  # archived segment" is not reliably the one carrying the only commit dated
  # after the target.
  docker exec "$src_name" psql -U postgres -c "INSERT INTO pitrtest VALUES (3);" >/dev/null
  local commit_lsn
  commit_lsn=$(docker exec "$src_name" psql -U postgres -At -c "SELECT pg_current_wal_insert_lsn()")
  docker exec "$src_name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null

  # Wait for archive head to advance past target (the commit's segment
  # shipped). Probing pg_stat_archiver is deterministic; trust the wrapper
  # to keep archive_command running.
  local d=$(($(date +%s) + 60))
  while [ "$(date +%s)" -lt "$d" ]; do
    local last_archived
    last_archived=$(docker exec "$src_name" psql -U postgres -At -c \
      "SELECT last_archived_time::timestamptz(0) FROM pg_stat_archiver" 2>/dev/null || echo "")
    if [ -n "$last_archived" ] && [ "$last_archived" \> "$target" ]; then
      break
    fi
    docker exec "$src_name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1 || true
    sleep 2
  done

  # Delete exactly the segment carrying id=3's commit — the first commit
  # dated after the target. Recovery must read that record to know where to
  # stop, so removing it forces the loud-refuse path deterministically;
  # extra empty segments the probe loop shipped stay behind, harmlessly.
  # Segment size is 16MB → segment number = LSN >> 24 (wal segment naming:
  # timeline + logid + logseg, each %08X).
  local lsn_hi lsn_lo seg_prefix victims n
  lsn_hi=${commit_lsn%%/*}
  lsn_lo=${commit_lsn##*/}
  seg_prefix=$(printf '00000001%08X%08X' "$((16#${lsn_hi}))" "$(( (16#${lsn_lo}) >> 24 ))")
  victims=$(mc "mc find local/${BUCKET}${src_path}/archive --name '${seg_prefix}*.zst' 2>/dev/null | sort")
  n=$(echo "$victims" | grep -c .)
  if [ "$n" -ne 1 ]; then
    ko t_pitr_missing_wal_segment_fatals "expected exactly 1 archived copy of segment ${seg_prefix} (LSN ${commit_lsn}); got $n"
    return
  fi
  mc "mc rm '${victims}'" >/dev/null
  note "deleted segment ${seg_prefix} (carries the only commit dated > target)"

  new_volume "$rest_vol"
  docker rm -f "$rest_name" >/dev/null 2>&1 || true
  docker run -d --name "$rest_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target" \
    -v "$rest_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null

  # Two acceptable failure signatures:
  #   - pgbackrest's archive-get prints "WAL segment ... not found" and
  #     postgres logs the corresponding "could not locate" / archive-get
  #     fatal during recovery
  #   - postgres FATALs "recovery ended before configured recovery target
  #     was reached" if the deleted segment happened to be past the target
  # Either is "loud refuse" — recovery did NOT silently promote on partial
  # WAL. Wait up to 180s; archive-get retries a few times before giving up.
  local deadline=$(($(date +%s) + 180)) found=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if logs_have "$rest_name" -E "(WAL file .* missing|archive-get.*FATAL|recovery ended before configured recovery target was reached|requested WAL segment.*has already been removed)"; then
      found=1; break
    fi
    sleep 5
  done
  if [ "$found" != "1" ]; then
    ko t_pitr_missing_wal_segment_fatals "expected loud-refuse log line for missing WAL segment; none found within 180s"
    fail_dump t_pitr_missing_wal_segment_fatals "$rest_name"
    return
  fi

  # Cluster must NOT be promoted with partial WAL — pg_is_in_recovery should
  # be 't' (still trying) or psql should be unreachable. If it returns 'f',
  # postgres silently promoted on incomplete WAL, which is a data-integrity
  # bug we want to catch.
  local in_rec
  in_rec=$(docker exec "$rest_name" psql -U postgres -At -c "SELECT pg_is_in_recovery()" 2>/dev/null || echo "?")
  if [ "$in_rec" = "f" ]; then
    ko t_pitr_missing_wal_segment_fatals "cluster promoted despite missing WAL segment — silent data-integrity bug"
    fail_dump t_pitr_missing_wal_segment_fatals "$rest_name"
    return
  fi

  ok t_pitr_missing_wal_segment_fatals
  note "missing WAL segment → loud refuse; cluster not promoted (pg_is_in_recovery='${in_rec}')"
  docker rm -f "$src_name" "$rest_name" >/dev/null
  docker volume rm "$src_vol" "$rest_vol" >/dev/null
}

# L1. enable → disable → re-enable lifecycle. Mirrors test-postgres-pitr's
# `lifecycle` flow at the image level. Pins the round-trip property: every
# disable cleans up state cleanly, every re-enable picks up where any other
# fresh service would start (NEEDS_INITIAL_BACKUP, fresh full lands).
# t_disable_cleanup covers half of this in isolation; this test exercises
# the full cycle so a regression in the re-enable branch (e.g. a stale
# .pgbackrest_backup_state surviving disable, suppressing the next full)
# trips the suite.
t_lifecycle_enable_disable_reenable() {
  local name=t-lifecycle-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  # Phase 1: enable + take initial full.
  run_archiving_pg_fast_watcher "$name" "$vol"
  wait_for_pg "$name" || { ko t_lifecycle_enable_disable_reenable "phase1 startup"; return; }
  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int); INSERT INTO t VALUES (1); SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 \
    || { ko t_lifecycle_enable_disable_reenable "phase1 initial full"; fail_dump t_lifecycle_enable_disable_reenable "$name"; return; }

  # Phase 2: disable. Restart with no WAL_ARCHIVE_*. Must come back archive_mode=off
  # and have wiped the watcher state file (covered in detail by t_disable_cleanup).
  docker rm -f "$name" >/dev/null
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_lifecycle_enable_disable_reenable "phase2 startup"; return; }
  local mode
  mode=$(docker exec "$name" psql -U postgres -At -c "SHOW archive_mode")
  assert_eq "$mode" "off" "archive_mode should be off after disable" \
    || { ko t_lifecycle_enable_disable_reenable ""; return; }
  if docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_backup_state; then
    ko t_lifecycle_enable_disable_reenable ".pgbackrest_backup_state must be wiped on disable so re-enable starts clean"
    return
  fi

  # Write data while archiving is OFF — would form a gap if we restored, but
  # here we're confirming the cluster keeps accepting writes.
  docker exec "$name" psql -U postgres -c "INSERT INTO t VALUES (2);" >/dev/null

  # Phase 3: re-enable against a fresh bucket (operator pointing at a new
  # destination, the more common case). Watcher must take a fresh initial
  # full — proving disable-cleanup didn't leave anything stale.
  docker rm -f "$name" >/dev/null
  reset_bucket
  run_archiving_pg_fast_watcher "$name" "$vol"
  wait_for_pg "$name" || { ko t_lifecycle_enable_disable_reenable "phase3 startup"; fail_dump t_lifecycle_enable_disable_reenable "$name"; return; }
  mode=$(docker exec "$name" psql -U postgres -At -c "SHOW archive_mode")
  assert_eq "$mode" "on" "archive_mode should be on after re-enable" \
    || { ko t_lifecycle_enable_disable_reenable ""; return; }

  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "INSERT INTO t VALUES (3); SELECT pg_switch_wal();" >/dev/null
  if ! wait_for_watcher_backup "$name" full 90; then
    ko t_lifecycle_enable_disable_reenable "phase3 watcher did not take fresh initial full after re-enable"
    fail_dump t_lifecycle_enable_disable_reenable "$name"
    return
  fi

  # Pre-disable rows survived (t.id 1+2); fresh bucket has its own full
  # (verifies the cycle is truly fresh, not resuming the old archive).
  local rows fulls
  rows=$(docker exec "$name" psql -U postgres -At -c "SELECT count(*) FROM t")
  assert_eq "$rows" "3" "t should have 3 rows preserved across the cycle" \
    || { ko t_lifecycle_enable_disable_reenable ""; return; }
  fulls=$(count_backups_of_type "$name" full)
  assert_eq "$fulls" "1" "fresh bucket should have exactly 1 full after re-enable" \
    || { ko t_lifecycle_enable_disable_reenable ""; return; }

  ok t_lifecycle_enable_disable_reenable
  note "enable → disable → re-enable round-trip; rows preserved, fresh full landed"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# C1. Chain restore S → R1 → R2. Mirrors test-postgres-pitr's
# restoreThenRestore. R1 is restored from S at T1 and archives to its own
# bucket; R2 is restored from R1's bucket at T2 (T2 > T1) and archives to
# yet another bucket. Pins:
#   - R1's bucket is a complete archive (full + WAL) on its own — no
#     implicit dependency on S.
#   - R2 inherits S→R1's restore window (id=1 'before' from S, id=10 'on-r1'
#     from R1) and applies R2's restore window (id=2,3 excluded by R1's T1,
#     id=11 excluded by R2's T2).
#   - Each restore promotes cleanly; chain invariants hold all the way down.
t_chain_restore_r1_to_r2() {
  setup_pitr_source >&2 || { ko t_chain_restore_r1_to_r2 "setup_pitr_source failed"; return; }
  read -r src_name src_vol < "/tmp/pitr-source-${PG_VERSION}"
  local target_t1; target_t1=$(cat "/tmp/pitr-target-${PG_VERSION}")
  local src_path; src_path=$(pitr_source_path)

  local r1_name=t-chain-r1-${PG_VERSION}
  local r1_vol=${r1_name}-vol
  local r1_bucket=pgbackrest-chain-r1
  local r2_name=t-chain-r2-${PG_VERSION}
  local r2_vol=${r2_name}-vol
  local r2_bucket=pgbackrest-chain-r2

  mc "mc rm -r --force local/${r1_bucket} >/dev/null 2>&1; mc mb -p local/${r1_bucket} >/dev/null"
  mc "mc rm -r --force local/${r2_bucket} >/dev/null 2>&1; mc mb -p local/${r2_bucket} >/dev/null"
  new_volume "$r1_vol"
  docker rm -f "$r1_name" >/dev/null 2>&1 || true

  # R1: restore from S at T1 + archive into its own bucket. Mirrors what the
  # mono createServiceFromPITR mutation patches onto a forked service.
  docker run -d --name "$r1_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$BUCKET" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$src_path" \
    -e "WAL_ARCHIVE_BUCKET=$r1_bucket" \
    -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_ARCHIVE_REGION=us-east-1 \
    -e WAL_ARCHIVE_KEY=$MINIO_USER \
    -e WAL_ARCHIVE_SECRET=$MINIO_PASS \
    -e WAL_ARCHIVE_PATH=/pgbackrest \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target_t1" \
    -e WAL_BACKUP_POLL_INTERVAL_SECONDS=5 \
    -v "$r1_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$r1_name" || { ko t_chain_restore_r1_to_r2 "R1 did not start"; fail_dump t_chain_restore_r1_to_r2 "$r1_name"; return; }
  wait_for_promoted "$r1_name" || { ko t_chain_restore_r1_to_r2 "R1 did not promote"; fail_dump t_chain_restore_r1_to_r2 "$r1_name"; return; }

  # Chain semantics check on R1: should have id=1 (before T1) and NOT id=2,3.
  local r1_pre r1_post
  r1_pre=$(docker exec "$r1_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id=1")
  r1_post=$(docker exec "$r1_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id IN (2,3)")
  assert_eq "$r1_pre" "1" "R1 should have id=1 inherited from S" || { ko t_chain_restore_r1_to_r2 ""; return; }
  assert_eq "$r1_post" "0" "R1 should NOT have id=2,3 (excluded by T1 restore)" || { ko t_chain_restore_r1_to_r2 ""; return; }

  # Order matters: R1's bucket must hold a full whose stop_time ≤ T2, so
  # pgbackrest at R2 can pick it. Take a manual full ourselves rather than
  # racing the watcher's poll loop — under suite load the watcher's
  # NEEDS_INITIAL_BACKUP trip can lag past the 120s window even with the
  # 5s poll interval. take_pgbackrest_backup uses R1's WAL_ARCHIVE_*
  # creds, so the backup goes to r1_bucket exactly like the watcher
  # would have written it.
  #
  # Manual backup with retry. Don't pre-wait on a "stanza-create completed"
  # log line — bootstrap_pgbackrest_stanza races recovery + S3 I/O under
  # suite load and the log line can lag well past 90 s even after stanza
  # is actually ready. Cleaner check: just attempt the backup, and on the
  # "stanza missing data in the repo" error retry with backoff. After
  # ~10 retries (~120 s wall time) bootstrap has either landed or
  # something else is wrong.
  #
  # Stderr is appended to /tmp/pgssl-r1-backup-err.log so the post-mortem
  # has the actual pgbackrest error instead of a generic "manual full
  # failed" — surfaces in the ko message on terminal failure.
  docker exec "$r1_name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null
  : > /tmp/pgssl-r1-backup-err.log
  local backup_attempt backup_ok=0
  for backup_attempt in $(seq 1 10); do
    if docker exec -u postgres "$r1_name" bash -c '
      if [ -f /var/lib/postgresql/data/.pgbackrest_repo_path ]; then
        export PGBACKREST_REPO1_PATH="$(cat /var/lib/postgresql/data/.pgbackrest_repo_path)"
      else
        export PGBACKREST_REPO1_PATH="$WAL_ARCHIVE_PATH"
      fi
      export PGBACKREST_REPO1_S3_BUCKET="$WAL_ARCHIVE_BUCKET"
      export PGBACKREST_REPO1_S3_KEY="$WAL_ARCHIVE_KEY"
      export PGBACKREST_REPO1_S3_KEY_SECRET="$WAL_ARCHIVE_SECRET"
      export PGBACKREST_REPO1_S3_REGION="$WAL_ARCHIVE_REGION"
      export PGBACKREST_REPO1_S3_ENDPOINT="$WAL_ARCHIVE_ENDPOINT"
      pgbackrest --stanza=main backup --type=full
    ' 2>>/tmp/pgssl-r1-backup-err.log >/dev/null; then
      backup_ok=1
      break
    fi
    sleep 12
  done
  if [ "$backup_ok" != 1 ]; then
    ko t_chain_restore_r1_to_r2 "R1 manual full failed after 10 attempts (~2 min); last 30 lines of pgbackrest stderr: $(tail -30 /tmp/pgssl-r1-backup-err.log 2>/dev/null | tr '\n' '|')"
    fail_dump t_chain_restore_r1_to_r2 "$r1_name"
    return
  fi

  # Capture R1's per-cluster repo path for R2's WAL_RECOVER_FROM_PATH.
  local r1_path
  r1_path=$(docker exec "$r1_name" cat /var/lib/postgresql/data/.pgbackrest_repo_path 2>/dev/null \
    || echo "/pgbackrest")

  # Now drive R1 forward post-promote: insert id=10 'on-r1' (pre-T2),
  # capture T2, insert id=11 'post-t2', force WAL switches so the segments
  # spanning T2 ship to archive (recovery needs WAL with a record dated
  # > T2 to declare "target reached" before promoting).
  docker exec "$r1_name" psql -U postgres -c "INSERT INTO pitrtest(id,marker) VALUES (10,'on-r1');" >/dev/null
  sleep 2
  local target_t2
  target_t2=$(docker exec "$r1_name" psql -U postgres -At -c "SELECT now()::timestamptz(0)")
  sleep 2
  docker exec "$r1_name" psql -U postgres -c "INSERT INTO pitrtest(id,marker) VALUES (11,'post-t2');" >/dev/null

  # Capture the WAL segment id=11's commit lives in BEFORE we issue any
  # switch. pg_current_wal_lsn() now points just past id=11's commit; the
  # segment name from pg_walfile_name is the segment carrying that LSN
  # (until the next switch closes it). This is the segment R2 must see
  # in r1_bucket — the previous probe used pg_stat_archiver.last_archived_time
  # (wall-clock) which can advance without shipping the segment whose
  # *content* spans T2, so R2's recovery walked all-but-the-needed WAL
  # and FATALed.
  local id11_segment
  id11_segment=$(docker exec "$r1_name" psql -U postgres -At -c \
    "SELECT pg_walfile_name(pg_current_wal_lsn())")

  # Two switches — first closes id11_segment (ships it), second nudges the
  # archiver if WAL volume alone wouldn't cross the segment boundary.
  docker exec "$r1_name" psql -U postgres -c "SELECT pg_switch_wal(); SELECT pg_switch_wal();" >/dev/null

  # Wait until pg_stat_archiver.last_archived_wal has reached id11_segment.
  # WAL segment names are zero-padded hex sortable as strings, so >=
  # semantics fall out of bash's `\>` (lexicographic = numeric-by-segment).
  local r1_ship_deadline=$(($(date +%s) + 90)) shipped_id11=0
  while [ "$(date +%s)" -lt "$r1_ship_deadline" ]; do
    local last_archived_wal
    last_archived_wal=$(docker exec "$r1_name" psql -U postgres -At -c \
      "SELECT last_archived_wal FROM pg_stat_archiver" 2>/dev/null || echo "")
    if [ -n "$last_archived_wal" ]; then
      if [ "$last_archived_wal" = "$id11_segment" ] \
         || [ "$last_archived_wal" \> "$id11_segment" ]; then
        shipped_id11=1; break
      fi
    fi
    docker exec "$r1_name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1
    sleep 2
  done
  if [ "$shipped_id11" != 1 ]; then
    ko t_chain_restore_r1_to_r2 "R1's archiver did not ship segment ${id11_segment} (with id=11/post-T2 commit) within 90s"
    fail_dump t_chain_restore_r1_to_r2 "$r1_name"
    return
  fi

  # R2: restore from R1's bucket at T2 + archive into its own bucket.
  new_volume "$r2_vol"
  docker rm -f "$r2_name" >/dev/null 2>&1 || true
  docker run -d --name "$r2_name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e "WAL_RECOVER_FROM_BUCKET=$r1_bucket" \
    -e "WAL_RECOVER_FROM_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_RECOVER_FROM_REGION=us-east-1 \
    -e WAL_RECOVER_FROM_KEY=$MINIO_USER \
    -e WAL_RECOVER_FROM_SECRET=$MINIO_PASS \
    -e "WAL_RECOVER_FROM_PATH=$r1_path" \
    -e "WAL_ARCHIVE_BUCKET=$r2_bucket" \
    -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_ARCHIVE_REGION=us-east-1 \
    -e WAL_ARCHIVE_KEY=$MINIO_USER \
    -e WAL_ARCHIVE_SECRET=$MINIO_PASS \
    -e WAL_ARCHIVE_PATH=/pgbackrest \
    -e PGBACKREST_REPO1_S3_URI_STYLE=path \
    -e "POSTGRES_RECOVERY_TARGET_TIME=$target_t2" \
    -v "$r2_vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$r2_name" || { ko t_chain_restore_r1_to_r2 "R2 did not start"; fail_dump t_chain_restore_r1_to_r2 "$r2_name"; return; }
  wait_for_promoted "$r2_name" || { ko t_chain_restore_r1_to_r2 "R2 did not promote"; fail_dump t_chain_restore_r1_to_r2 "$r2_name"; return; }

  # Chain semantics on R2:
  #   id=1   pre-T1 (S)            → present (inherited via R1)
  #   id=2,3 post-T1 (S)           → absent  (excluded by R1's restore)
  #   id=10  on-R1 pre-T2          → present (inherited from R1)
  #   id=11  post-T2 (R1)          → absent  (excluded by R2's restore)
  local pre_t1 post_t1 on_r1 post_t2
  pre_t1=$(docker exec "$r2_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id=1")
  post_t1=$(docker exec "$r2_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id IN (2,3)")
  on_r1=$(docker exec "$r2_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id=10")
  post_t2=$(docker exec "$r2_name" psql -U postgres -At -c "SELECT count(*) FROM pitrtest WHERE id=11")
  assert_eq "$pre_t1"  "1" "R2 pre-T1 (id=1) should be inherited via R1"               || { ko t_chain_restore_r1_to_r2 ""; return; }
  assert_eq "$post_t1" "0" "R2 post-T1 (id=2,3) excluded by R1's restore"              || { ko t_chain_restore_r1_to_r2 ""; return; }
  assert_eq "$on_r1"   "1" "R2 on-R1 (id=10) inherited from R1's pre-T2 timeline"      || { ko t_chain_restore_r1_to_r2 ""; return; }
  assert_eq "$post_t2" "0" "R2 post-T2 (id=11) excluded by R2's restore"               || { ko t_chain_restore_r1_to_r2 ""; return; }

  ok t_chain_restore_r1_to_r2
  note "S→R1@T1, R1→R2@T2; chain semantics intact (pre-T1=1, post-T1=0, on-r1=1, post-T2=0)"
  mc "mc rm -r --force local/${r1_bucket}" >/dev/null 2>&1 || true
  mc "mc rm -r --force local/${r2_bucket}" >/dev/null 2>&1 || true
  docker rm -f "$src_name" "$r1_name" "$r2_name" >/dev/null
  docker volume rm "$src_vol" "$r1_vol" "$r2_vol" >/dev/null
}

# Every object key under a repo path, sorted — the "nothing at the old path was
# deleted" measurement (a before/after subset check, since archive-push may
# still add WAL there before the migration moves it away).
bucket_object_keys_under() {
  mc "mc find local/${BUCKET}${1} 2>/dev/null" | sort
}

# Half-created stanza self-heal. pgBackRest's stanza-create writes archive.info
# first and backup.info second (src/command/stanza/create.c); interrupted in
# between, it leaves archive.info with no backup.info and every later
# stanza-create fails with "[055]: archive.info exists but backup.info is
# missing on repo1". archive-push keeps working but no backup can ever be
# taken. This forges that repo state on a stopped service (plus the symmetric
# "backup.info exists but archive.info is missing"), reboots it on the same
# volume, and asserts the watcher:
#   - logs the ERROR line itself, not just the "command begin" preamble;
#   - waits out the confirm window before acting (persistence gate);
#   - moves archiving to <old path>-<epoch> and lands a full there;
#   - leaves every object at the old path in place.
# The bootstrap stanza-create loop in wrapper.sh follows the marker, so it
# converges at the new path instead of retrying the old one forever.
#
# $1 = which info file the forged repo is missing: "backup.info" or
# "archive.info".
run_half_created_stanza_case() {
  local missing="$1" test_name="$2"
  local name="t-half-stanza-${missing%%.*}-${PG_VERSION}"
  local vol=${name}-vol
  local confirm=15
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  run_archiving_pg_fast_watcher "$name" "$vol"
  wait_for_pg "$name" || { ko "$test_name" "no startup"; fail_dump "$test_name" "$name"; return; }
  wait_for_log_line "$name" "stanza-create completed" 30 \
    || { ko "$test_name" "bootstrap stanza-create did not complete"; fail_dump "$test_name" "$name"; return; }
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int); SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 90 \
    || { ko "$test_name" "no initial full"; fail_dump "$test_name" "$name"; return; }

  local orig_path
  orig_path=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path)
  stop_pg_clean "$name"

  # Forge the half-created stanza. backup.info missing: drop the whole
  # backup/main prefix — the exact production shape (archive.info + WAL, no
  # backup.info, no backups). archive.info missing: drop only the two info
  # files, keeping WAL and the backup set.
  if [ "$missing" = "backup.info" ]; then
    mc "mc rm -r --force local/${BUCKET}${orig_path}/backup/main" >/dev/null 2>&1
  else
    mc "mc rm --force local/${BUCKET}${orig_path}/archive/main/archive.info local/${BUCKET}${orig_path}/archive/main/archive.info.copy" >/dev/null 2>&1
  fi
  local remaining_info
  remaining_info=$(mc "mc find local/${BUCKET}${orig_path} --name '${missing}*' 2>/dev/null" | wc -l | tr -d ' ')
  if [ "$remaining_info" != "0" ]; then
    ko "$test_name" "could not forge the half-created stanza (${remaining_info} ${missing}* objects left)"
    return
  fi
  # Fresh watcher state, as on the affected services (no full ever recorded).
  docker run --rm -v "$vol:/v" alpine rm -f /v/.pgbackrest_backup_state >/dev/null 2>&1

  local keys_before
  keys_before=$(bucket_object_keys_under "$orig_path")

  run_archiving_pg_fast_watcher "$name" "$vol" \
    -e "WAL_BACKUP_HALF_STANZA_CONFIRM_SECONDS=${confirm}"
  wait_for_pg "$name" || { ko "$test_name" "no restart"; fail_dump "$test_name" "$name"; return; }

  # Observability: the stanza-create failure line carries the ERROR text.
  local want_error
  if [ "$missing" = "backup.info" ]; then
    want_error="archive.info exists but backup.info is missing on repo1"
  else
    want_error="backup.info exists but archive.info is missing on repo1"
  fi
  wait_for_log_line "$name" "pgbackrest-watcher: stanza-create: exited rc=55;.*${want_error}" 60 \
    || { ko "$test_name" "watcher's stanza-create log line lacks the ERROR text"; fail_dump "$test_name" "$name"; return; }
  wait_for_log_line "$name" "half-created stanza: ${missing}-missing at ${orig_path}; re-checking" 30 \
    || { ko "$test_name" "first sighting not recorded"; fail_dump "$test_name" "$name"; return; }

  local deadline=$(($(date +%s) + 120)) migrated=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if logs_have "$name" "half-created-stanza: migrating archive path"; then
      migrated=1; break
    fi
    docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1
    sleep 2
  done
  if [ "$migrated" != 1 ]; then
    ko "$test_name" "watcher did not migrate off the half-created stanza"
    fail_dump "$test_name" "$name"
    return
  fi

  # Persistence gate: acted only once the sighting was at least $confirm old.
  local age
  age=$(docker logs "$name" 2>&1 | grep -o "persisted for [0-9]*s" | head -1 | grep -o "[0-9]*")
  if [ -z "$age" ] || [ "$age" -lt "$confirm" ]; then
    ko "$test_name" "migration fired before the confirm window (age='${age}', window=${confirm}s)"
    fail_dump "$test_name" "$name"
    return
  fi

  local new_path
  new_path=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path)
  case "$new_path" in
    "${orig_path}-"[0-9]*) ;;
    *)
      ko "$test_name" "marker did not move to an epoch-suffixed path; orig=${orig_path}, new=${new_path}"
      fail_dump "$test_name" "$name"
      return ;;
  esac

  local full_deadline=$(($(date +%s) + 120)) full_hit=0
  while [ "$(date +%s)" -lt "$full_deadline" ]; do
    if logs_have "$name" "pgbackrest-watcher: backup --type=full completed"; then
      full_hit=1; break
    fi
    docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null 2>&1
    sleep 3
  done
  if [ "$full_hit" != 1 ]; then
    ko "$test_name" "no full at the fresh path after the migration"
    fail_dump "$test_name" "$name"
    return
  fi
  local new_fulls
  new_fulls=$(count_backups_at_path "$name" full "$new_path")
  if [ "${new_fulls:-0}" -lt 1 ]; then
    ko "$test_name" "pgbackrest info at ${new_path} shows no full (got '${new_fulls}')"
    fail_dump "$test_name" "$name"
    return
  fi

  # Non-destructive: every object that was at the old path is still there.
  local keys_after missing_keys
  keys_after=$(bucket_object_keys_under "$orig_path")
  missing_keys=$(comm -23 <(printf '%s\n' "$keys_before") <(printf '%s\n' "$keys_after") | grep -c . || true)
  if [ "$missing_keys" != "0" ]; then
    ko "$test_name" "${missing_keys} object(s) disappeared from the old path ${orig_path}"
    fail_dump "$test_name" "$name"
    return
  fi

  # The boot-time stanza-create loop follows the marker and succeeds at the
  # new path (it retries every 30s).
  wait_for_log_line "$name" "pgbackrest: stanza-create completed" 45 \
    || { ko "$test_name" "bootstrap stanza-create loop never converged after the migration"; fail_dump "$test_name" "$name"; return; }

  ok "$test_name"
  note "${missing} missing at ${orig_path} → migrated after ${age}s to ${new_path}; full landed there; old path untouched"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_watcher_heals_half_created_stanza() {
  run_half_created_stanza_case backup.info t_watcher_heals_half_created_stanza
}

t_watcher_heals_stanza_missing_archive_info() {
  run_half_created_stanza_case archive.info t_watcher_heals_stanza_missing_archive_info
}

# The watcher's periodic stanza-create. On a whole stanza the watcher runs
# stanza-create once per WAL_BACKUP_STANZA_CREATE_INTERVAL_SECONDS, for the one
# repair `pgbackrest info` cannot ask for: a missing .info/.info.copy twin.
# info loads the surviving file and reports the stanza ok. This removes both
# .info.copy files from a stanza with a full on it and asserts info still
# reports ok and the watcher puts both files back.
t_watcher_restores_missing_info_copy() {
  local t=t_watcher_restores_missing_info_copy
  local name=t-info-copy-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  run_archiving_pg_fast_watcher "$name" "$vol" \
    -e "WAL_BACKUP_STANZA_CREATE_INTERVAL_SECONDS=20"
  wait_for_pg "$name" || { ko "$t" "no startup"; fail_dump "$t" "$name"; return; }
  docker exec "$name" psql -U postgres -c "CREATE TABLE t(id int); SELECT pg_switch_wal();" >/dev/null
  # A full on record means the stanza exists, whichever of the boot-time loop
  # and the watcher created it. 150s covers a first full that fails once and
  # is retried.
  wait_for_watcher_backup "$name" full 150 \
    || { ko "$t" "no initial full"; fail_dump "$t" "$name"; return; }

  local repo_path
  repo_path=$(docker exec "$name" cat /var/lib/postgresql/data/.pgbackrest_repo_path)
  mc "mc rm --force local/${BUCKET}${repo_path}/archive/main/archive.info.copy local/${BUCKET}${repo_path}/backup/main/backup.info.copy" >/dev/null 2>&1
  local copies
  copies=$(mc "mc find local/${BUCKET}${repo_path} --name '*.info.copy' 2>/dev/null" | wc -l | tr -d ' ')

  local status_code
  status_code=$(docker exec -u postgres "$name" bash -c "
    export PGBACKREST_REPO1_S3_BUCKET=\"\$WAL_ARCHIVE_BUCKET\"
    export PGBACKREST_REPO1_S3_KEY=\"\$WAL_ARCHIVE_KEY\"
    export PGBACKREST_REPO1_S3_KEY_SECRET=\"\$WAL_ARCHIVE_SECRET\"
    export PGBACKREST_REPO1_S3_REGION=\"\$WAL_ARCHIVE_REGION\"
    export PGBACKREST_REPO1_S3_ENDPOINT=\"\$WAL_ARCHIVE_ENDPOINT\"
    export PGBACKREST_REPO1_PATH=\"$repo_path\"
    pgbackrest --stanza=main --repo=1 info --output=json 2>/dev/null | jq -r '.[0].status.code'
  " 2>/dev/null | tail -1)
  if [ "$status_code" != "0" ]; then
    ko "$t" "pgbackrest info should report the stanza ok with a surviving .info of each pair; got status code '${status_code}' (.info.copy objects right after the removal: ${copies})"
    fail_dump "$t" "$name"
    return
  fi

  local deadline=$(($(date +%s) + 90))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    copies=$(mc "mc find local/${BUCKET}${repo_path} --name '*.info.copy' 2>/dev/null" | wc -l | tr -d ' ')
    [ "$copies" = "2" ] && break
    sleep 3
  done
  if [ "$copies" != "2" ]; then
    ko "$t" "watcher did not restore archive.info.copy and backup.info.copy (${copies} of 2 present)"
    fail_dump "$t" "$name"
    return
  fi

  ok "$t"
  note "both .info.copy removed at ${repo_path}; info still reported ok; the periodic stanza-create restored them"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# M2. Catalog-verify self-heal. local state can carry last_full_at while S3
# has lost the full (catalog wiped, redeploy that dropped the bucket, restore
# from before the full). NEEDS_INITIAL_BACKUP only fires on empty state, so
# without catalog verification the watcher rides a phantom full forever. This
# wipes the catalog out from under the running container (volume keeps
# last_full_at), then asserts the verify repairs the stanza (rc=2 →
# stanza-create) and on the next cycle sees "no full present" (rc=1), clears
# last_full_at, and takes a fresh full.
t_catalog_verify_deadlock_selfheals() {
  local name=t-verify-deadlock-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  # WAL_BACKUP_INITIAL_POLL_SECONDS=20: after the first skipped iteration
  # (pg_isready fails while postgres is still initializing), the watcher sleeps
  # 20s before its next attempt. This gives us a reliable window to inject the
  # deadlock condition after postgres is up without racing the first real
  # watcher iteration.
  run_archiving_pg_fast_watcher "$name" "$vol" \
    -e WAL_BACKUP_CATALOG_VERIFY_INTERVAL_SECONDS=5 \
    -e WAL_BACKUP_INITIAL_POLL_SECONDS=20

  wait_for_pg "$name" || { ko t_catalog_verify_deadlock_selfheals "startup"; return; }

  # Inject the deadlock condition: last_full_at is set but S3 stanza is empty.
  # This mimics what happens when a container is killed mid-first-full and a
  # new one starts on the same volume.
  #
  # Flow on the watcher's next iteration (≤20s away):
  #   1. stanza_create_step → stanza didn't exist → creates it (empty backup.info)
  #   2. decide_action: last_full_at set → skip NEEDS_INITIAL → catalog-verify
  #   3. catalog_check_backup: pgbackrest info exits 0, 0 backups → rc=1
  #   4. "clearing last_full_at to trigger new full" → NEEDS_INITIAL fires → full
  local fake_at; fake_at=$(( $(date +%s) - 60 ))
  docker exec "$name" bash -c \
    "printf 'last_full_at=${fake_at}\n' > /var/lib/postgresql/data/.pgbackrest_backup_state"

  # Wait for the rc=1 self-heal log line (proves the catalog-verify path fired).
  local deadline=$(($(date +%s) + 60)) got_clear=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    logs_have "$name" "clearing last_full_at to trigger new full" \
      && { got_clear=1; break; }
    sleep 2
  done
  if [ "$got_clear" != 1 ]; then
    ko t_catalog_verify_deadlock_selfheals "catalog-verify rc=1 self-heal did not fire"
    fail_dump t_catalog_verify_deadlock_selfheals "$name"
    return
  fi

  wait_for_watcher_backup "$name" full 90 || {
    ko t_catalog_verify_deadlock_selfheals "no fresh full after rc=1 self-heal"
    fail_dump t_catalog_verify_deadlock_selfheals "$name"
    return
  }

  ok t_catalog_verify_deadlock_selfheals
  note "stale last_full_at + empty stanza → catalog-verify rc=1 cleared last_full_at → fresh full taken"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# M1. Gap-recovery in progress must suppress periodic-full AND catalog-
# verify-driven full. Asserts that with the gap marker present, an
# overdue catalog-verify cycle (interval=5s) doesn't fire a full backup
# — gap-recovery owns the marker, decide_action stays silent. Without
# the ordering fix, a verify mid-recovery could see backup.info just
# rotated by retention and force a full through a wedged S3.
t_gap_marker_suppresses_catalog_verify_full() {
  local name=t-gap-verify-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true
  run_archiving_pg_fast_watcher "$name" "$vol" \
    -e WAL_BACKUP_CATALOG_VERIFY_INTERVAL_SECONDS=5
  wait_for_pg "$name" || { ko t_gap_marker_suppresses_catalog_verify_full "startup"; return; }
  for _ in $(seq 1 15); do
    logs_have "$name" "stanza-create completed" && break
    sleep 1
  done
  docker exec "$name" psql -U postgres -c "SELECT pg_switch_wal();" >/dev/null
  wait_for_watcher_backup "$name" full 60 || { ko t_gap_marker_suppresses_catalog_verify_full "no initial full"; fail_dump t_gap_marker_suppresses_catalog_verify_full "$name"; return; }

  # Inject the gap marker, then nuke the catalog metadata (simulating a
  # transient S3 hiccup that reports "no full present" mid-recovery).
  docker exec -u postgres "$name" touch /var/lib/postgresql/data/.pgbackrest_gap_pending
  local before_full_count
  before_full_count=$(docker logs "$name" 2>&1 | grep -c "backup --type=full completed" || true)

  # Wait long enough for several catalog-verify cycles (interval=5s) +
  # several watcher iterations (POLL=5s) to elapse. ~20s is 4 cycles.
  sleep 20

  # Critical assertion: no NEW fulls. The marker must have suppressed
  # both the catalog-verify-clear-state path AND the periodic-full path.
  local after_full_count
  after_full_count=$(docker logs "$name" 2>&1 | grep -c "backup --type=full completed" || true)
  if [ "$after_full_count" -gt "$before_full_count" ]; then
    ko t_gap_marker_suppresses_catalog_verify_full "watcher took an extra full while gap marker present (before=$before_full_count after=$after_full_count)"
    fail_dump t_gap_marker_suppresses_catalog_verify_full "$name"
    return
  fi
  # And the marker is still in place (we never let recovery complete).
  if ! docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_gap_pending; then
    ko t_gap_marker_suppresses_catalog_verify_full "gap marker cleared without recovery; test premise broken"
    return
  fi

  ok t_gap_marker_suppresses_catalog_verify_full
  note "gap marker held for ~20s through catalog-verify cycles; no extra full taken"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# L4. .pgbackrest_stanza_create_timeout sentinel must NOT appear after a
# happy-path boot. The full timeout-then-clear cycle (postgres never
# reaches pg_isready in 600s → sentinel written → restart with healthy
# postgres → sentinel cleared) is hard to drive in CI without a 10-min
# wait, so this test pins the cheap half: a normal boot does not write
# the sentinel. The cleanup branch is exercised inline in
# bootstrap_pgbackrest_stanza right after `stanza-create completed`,
# which has run by the time this test inspects.
t_stanza_create_timeout_sentinel_absent_on_success() {
  local name=t-stanza-sentinel-${PG_VERSION}
  local vol=${name}-vol
  reset_bucket
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  run_archiving_pg_fast_watcher "$name" "$vol"
  wait_for_pg "$name" || { ko t_stanza_create_timeout_sentinel_absent_on_success "startup"; fail_dump t_stanza_create_timeout_sentinel_absent_on_success "$name"; return; }

  # Wait for stanza-create to complete (with a generous deadline because
  # initdb + first-boot SQL can stretch this on a busy host).
  local deadline=$(($(date +%s) + 60)) hit=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if logs_have "$name" "stanza-create completed"; then hit=1; break; fi
    sleep 1
  done
  if [ "$hit" != "1" ]; then
    ko t_stanza_create_timeout_sentinel_absent_on_success "stanza-create did not complete within deadline"
    fail_dump t_stanza_create_timeout_sentinel_absent_on_success "$name"
    return
  fi

  if docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_stanza_create_timeout; then
    ko t_stanza_create_timeout_sentinel_absent_on_success ".pgbackrest_stanza_create_timeout written on happy-path boot"
    fail_dump t_stanza_create_timeout_sentinel_absent_on_success "$name"
    return
  fi

  ok t_stanza_create_timeout_sentinel_absent_on_success
  note "no .pgbackrest_stanza_create_timeout sentinel after happy-path boot"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# L7. .pgbackrest_invalid_bucket sentinel is cleared on disable.
# After a service boots with a junk bucket (sentinel written) and the
# operator clears the env to disable archiving, the sentinel must not
# linger on the volume — otherwise the dashboard surfaces "PITR enabled
# but wired to junk" for a service that's actually in "never enabled"
# state.
t_invalid_bucket_sentinel_cleared_on_disable() {
  local name=t-bad-cleanup-${PG_VERSION}
  local vol=${name}-vol
  new_volume "$vol"
  docker rm -f "$name" >/dev/null 2>&1 || true

  # Phase 1: boot with a UUID-shape bucket (validator rejects it).
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e WAL_ARCHIVE_BUCKET=121ccc45-0912-457e-8dc0-76625fe644bb \
    -e "WAL_ARCHIVE_ENDPOINT=http://${MINIO}:9000" \
    -e WAL_ARCHIVE_REGION=us-east-1 \
    -e "WAL_ARCHIVE_KEY=$MINIO_USER" \
    -e "WAL_ARCHIVE_SECRET=$MINIO_PASS" \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_invalid_bucket_sentinel_cleared_on_disable "phase1 startup"; fail_dump t_invalid_bucket_sentinel_cleared_on_disable "$name"; return; }
  if ! docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_invalid_bucket; then
    ko t_invalid_bucket_sentinel_cleared_on_disable "phase1 did not write invalid-bucket sentinel"
    fail_dump t_invalid_bucket_sentinel_cleared_on_disable "$name"
    return
  fi

  # Phase 2: redeploy with no WAL_ARCHIVE_*. clear_pgbackrest_state_if_disabled
  # must remove the sentinel as part of the WAL_ARCHIVE_BUCKET-unset branch.
  docker rm -f "$name" >/dev/null
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_invalid_bucket_sentinel_cleared_on_disable "phase2 startup"; fail_dump t_invalid_bucket_sentinel_cleared_on_disable "$name"; return; }

  if docker exec "$name" test -f /var/lib/postgresql/data/.pgbackrest_invalid_bucket; then
    ko t_invalid_bucket_sentinel_cleared_on_disable ".pgbackrest_invalid_bucket survived disable; clear function leaks it"
    fail_dump t_invalid_bucket_sentinel_cleared_on_disable "$name"
    return
  fi

  ok t_invalid_bucket_sentinel_cleared_on_disable
  note "invalid-bucket sentinel cleared by clear_pgbackrest_state_if_disabled on disable"
  docker rm -f "$name" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_log_to_stdout_moves_server_stream() {
  # Which stream the server logs on is a user-visible contract, not an
  # internal detail: a log pipeline reads a line's severity from its stream
  # (stdout = info, stderr = error), so LOG_TO_STDOUT is the difference
  # between a Postgres service that files every checkpoint and connection as
  # an error and one that does not. Both directions are pinned here, so the
  # branch can't be read as unreferenced and dropped again (issue #135).
  local name=t-logstream-${PG_VERSION}
  local vol=${name}-vol
  # Marker chosen so it can only come from the REAL postmaster: initdb runs
  # a temporary server whose output docker-entrypoint.sh puts on stdout, and
  # it starts that one with `-c listen_addresses=''` (see the entrypoint's
  # docker_temp_server_start), so "listening on IPv4 address" is never in
  # its log. Asserting on a line the temp server also emits — "database
  # system is ready to accept connections" — would see it on stdout on a
  # first boot no matter what the switch does, and pass for the wrong reason.
  local marker='listening on IPv4 address'
  # Asserts on wrapper.sh behavior — never trust a pre-existing tag.
  if ! rebuild_image; then
    ko "${FUNCNAME[0]}" "could not rebuild $IMAGE"
    return
  fi
  new_volume "$vol"
  docker rm -f "$name" "${name}-b" >/dev/null 2>&1 || true

  # Unset: upstream behavior — the server log stays on stderr.
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "$name" || { ko t_log_to_stdout_moves_server_stream "postgres did not start with LOG_TO_STDOUT unset"; fail_dump t_log_to_stdout_moves_server_stream "$name"; return; }
  wait_for_log_line_on_stream "$name" "$marker" stderr 30 \
    || { ko t_log_to_stdout_moves_server_stream "server log did not reach stderr with LOG_TO_STDOUT unset"; fail_dump t_log_to_stdout_moves_server_stream "$name"; return; }

  local on_stdout
  on_stdout=$(logs_on_stream "$name" stdout)
  # The entrypoint's own initdb progress is on stdout either way, so this
  # anchor proves the stdout capture is real before asserting an absence.
  if ! grep -qF -- "init process complete" <<<"$on_stdout"; then
    ko t_log_to_stdout_moves_server_stream "stdout capture is missing the entrypoint's initdb output — the stream split is not being observed"
    fail_dump t_log_to_stdout_moves_server_stream "$name"
    return
  fi
  if grep -qF -- "$marker" <<<"$on_stdout"; then
    ko t_log_to_stdout_moves_server_stream "server log reached stdout with LOG_TO_STDOUT unset"
    fail_dump t_log_to_stdout_moves_server_stream "$name"
    return
  fi

  # LOG_TO_STDOUT=true on the same (now initialized) volume: the server log
  # follows the switch onto stdout and leaves stderr for real failures.
  docker rm -f "$name" >/dev/null
  docker run -d --name "${name}-b" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e LOG_TO_STDOUT=true \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "${name}-b" || { ko t_log_to_stdout_moves_server_stream "postgres did not start with LOG_TO_STDOUT=true"; fail_dump t_log_to_stdout_moves_server_stream "${name}-b"; return; }
  wait_for_log_line_on_stream "${name}-b" "$marker" stdout 30 \
    || { ko t_log_to_stdout_moves_server_stream "server log did not follow LOG_TO_STDOUT=true onto stdout"; fail_dump t_log_to_stdout_moves_server_stream "${name}-b"; return; }
  if grep -qF -- "$marker" <<<"$(logs_on_stream "${name}-b" stderr)"; then
    ko t_log_to_stdout_moves_server_stream "server log still reached stderr under LOG_TO_STDOUT=true"
    fail_dump t_log_to_stdout_moves_server_stream "${name}-b"
    return
  fi

  ok t_log_to_stdout_moves_server_stream
  note "server log on stderr by default, on stdout under LOG_TO_STDOUT=true"
  docker rm -f "${name}-b" >/dev/null
  docker volume rm "$vol" >/dev/null
}

t_log_to_stdout_json_keeps_severity() {
  # LOG_TO_STDOUT=json: the server log reaches stdout as JSON, each line with
  # its own level. Pinned here: an error stays an error, a routine line does
  # not become one, archive_command's stderr is not lost in the spool, the
  # last lines before a stop are printed, and removing the variable restores
  # the default on the same volume.
  local name=t-logjson-${PG_VERSION}
  local vol=${name}-vol
  local fn=${FUNCNAME[0]}
  local marker='listening on IPv4 address' out rc
  # Asserts on wrapper.sh behavior — never trust a pre-existing tag.
  if ! rebuild_image; then
    ko "$fn" "could not rebuild $IMAGE"
    return
  fi
  new_volume "$vol"
  docker rm -f "$name" "${name}-b" >/dev/null 2>&1 || true

  # An archive_command that only prints, in place of a bucket: what matters
  # is where its stderr goes.
  docker run -d --name "$name" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -e LOG_TO_STDOUT=json \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" postgres -p 5432 -c 'listen_addresses=*' -c archive_mode=on \
    -c "archive_command=echo 'archive-stderr-marker %f' >&2" >/dev/null
  wait_for_pg "$name" || { ko "$fn" "postgres did not start with LOG_TO_STDOUT=json"; fail_dump "$fn" "$name"; return; }
  if [ "$PG_VERSION" -lt 15 ]; then
    # No jsonlog before 15: the value is announced as ignored, nothing moves.
    wait_for_log_line_on_stream "$name" "$marker" stderr 30 \
      || { ko "$fn" "server log left stderr on PostgreSQL $PG_VERSION"; fail_dump "$fn" "$name"; return; }
    ok "$fn"
    docker rm -f "$name" >/dev/null
    docker volume rm "$vol" >/dev/null
    return
  fi
  docker exec -u postgres "$name" psql -qAt -c 'SELECT 1/0' >/dev/null 2>&1
  docker exec -u postgres "$name" psql -qAt -c 'SELECT pg_switch_wal()' >/dev/null 2>&1
  wait_for_log_line_on_stream "$name" "$marker" stdout 30 \
    || { ko "$fn" "server log did not reach stdout"; fail_dump "$fn" "$name"; return; }
  wait_for_log_line_on_stream "$name" "archive-stderr-marker" stdout 30 \
    || { ko "$fn" "archive_command stderr never left the spool"; fail_dump "$fn" "$name"; return; }
  if grep -qF -- "$marker" <<<"$(logs_on_stream "$name" stderr)"; then
    ko "$fn" "server log still reached stderr"
    fail_dump "$fn" "$name"
    return
  fi

  docker stop -t 30 "$name" >/dev/null
  rc=$(docker inspect -f '{{.State.ExitCode}}' "$name")
  [ "$rc" = "0" ] || { ko "$fn" "requested stop exited $rc"; fail_dump "$fn" "$name"; return; }

  # <level> <text>: the line holding <text> carries <level>.
  out=$(logs_on_stream "$name" stdout | jq -rR 'fromjson? | objects | "\(.level) \(.message)"')
  local want
  for want in \
    "info .*${marker}" \
    "error division by zero" \
    "error archive-stderr-marker" \
    "info database system is shut down"; do
    if ! grep -q -- "^${want}" <<<"$out"; then
      ko "$fn" "no line matches '${want}'"
      fail_dump "$fn" "$name"
      return
    fi
  done

  # Same volume, variable removed: nothing was written to the volume.
  docker rm -f "$name" >/dev/null
  docker run -d --name "${name}-b" --label postgres-ssl-e2e=1 --network "$NET" \
    -e POSTGRES_PASSWORD=test \
    -v "$vol:/var/lib/postgresql/data" \
    "$IMAGE" >/dev/null
  wait_for_pg "${name}-b" || { ko "$fn" "postgres did not start after LOG_TO_STDOUT was removed"; fail_dump "$fn" "${name}-b"; return; }
  wait_for_log_line_on_stream "${name}-b" "$marker" stderr 30 \
    || { ko "$fn" "server log did not go back to stderr"; fail_dump "$fn" "${name}-b"; return; }

  ok "$fn"
  note "server log as JSON on stdout, one level per line, archive_command stderr included"
  docker rm -f "${name}-b" >/dev/null
  docker volume rm "$vol" >/dev/null
}

# ----- runner ----------------------------------------------------------------

ALL_TESTS=(
  t_vanilla_boot
  t_ssl_public_proxy_verify_full
  t_ssl_proxy_attached_later_keeps_ca
  t_ssl_legacy_certificate_resigned_under_same_ca
  t_ssl_renewal_keeps_ca_until_ca_expires
  t_ssl_bad_extra_sans_never_stop_boot
  t_ssl_reinit_keeps_ca
  t_ssl_restored_database_names_public_proxy
  t_ssl_rsa_server_key_reissued_as_p384
  t_ssl_operator_chain_without_ca_key_is_kept
  t_ssl_hybrid_key_exchange
  t_log_to_stdout_moves_server_stream
  t_log_to_stdout_json_keeps_severity
  t_runtime_lock_blocks_overlapping_boot
  t_unasked_clean_exit_is_nonzero
  t_requested_stop_still_exits_zero
  t_stop_is_clean_and_restart_keeps_watcher
  t_collation_refresh_no_permission_error
  t_collation_drift_reindexes_before_refresh
  t_collation_drift_failed_reindex_keeps_stamps_stale
  t_invalid_bucket_skips_archive
  t_archiving_boot
  t_archiving_boot_survives_pghostaddr
  t_alter_system_survives_restart
  t_pgaudit_preloaded_by_image
  t_pg_cron_preloaded_by_image
  t_postgis_create_extension
  t_pgmq_create_extension
  t_s3_unreachable_pg_stays_up
  t_queue_max_5gib_trips
  t_wrapper_drop_on_bad_creds
  t_pitr_happy_path
  t_pitr_sentinel_blocks_retrigger
  t_empty_volume_restore_refuses_when_no_backup
  t_recovery_target_apostrophe_escaped
  t_pitr_retry_after_failed_staging
  t_disable_cleanup
  t_watcher_initial_full
  t_backup_start_fast_when_checkpoint_outlasts_db_timeout
  t_watcher_periodic_full
  t_watcher_periodic_diff
  t_watcher_gap_recovery_full
  t_dual_repo_archives_to_own_bucket
  t_empty_volume_restore_from_s3
  t_restored_fork_superuser_password_is_its_own
  t_read_only_credential_on_a_fresh_volume
  t_read_only_credential_follows_the_variables
  t_read_only_credential_reads_the_earlier_variable_names
  t_read_only_credential_leaves_a_foreign_role
  t_read_only_credential_waits_for_scram_passwords
  t_read_only_credential_stores_superuser_md5_password_as_scram
  t_staged_restore_superuser_password_is_its_own
  t_retention_expires_old_fulls
  t_watcher_archive_failure_without_wal_loss_takes_no_backup
  t_watcher_gap_recovery_lsn_lag_path
  t_watcher_wal_regression_async_spool_probe
  t_pitr_target_before_retention_window_refuses
  t_retention_expire_cascades_to_wal
  t_empty_volume_restore_refuses_on_bad_creds
  t_volume_wipe_same_bucket_preserves_both
  # major-upgrade archive re-anchor (these build their own version-pair images)
  t_upgrade_archive_reanchors_to_new_cluster_path
  t_reanchor_stale_marker_after_upgrade
  t_reanchor_backfills_missing_anchor
  t_unusable_repo_marker_rederived_from_archive_path
  t_unusable_wal_archive_path_falls_back_to_default
  t_usable_repo_marker_still_wins
  t_legacy_wal_regression_state_fields_migrate
  t_restore_change_target_after_promote_noop
  t_restore_then_wipe_volume_redoes_restore
  t_restored_service_can_enable_archive_after_promote
  t_restored_marker_persists_across_restarts
  t_recovery_conf_persists_across_restart_mid_replay
  # learnings from test-postgres-pitr (image-level mirrors of the railway
  # mutation-driven e2e flows)
  t_pitr_target_xid_routes_xid_through_stack
  t_pitr_missing_wal_segment_fatals
  t_lifecycle_enable_disable_reenable
  t_chain_restore_r1_to_r2
  # audit follow-ups (M1/L4/L7 — see plan ok-fix-all-of-cheerful-wolf.md)
  t_catalog_verify_deadlock_selfheals
  t_watcher_heals_half_created_stanza
  t_watcher_heals_stanza_missing_archive_info
  t_watcher_restores_missing_info_copy
  t_gap_marker_suppresses_catalog_verify_full
  t_stanza_create_timeout_sentinel_absent_on_success
  t_invalid_bucket_sentinel_cleared_on_disable
)

trap 'cleanup_test_resources' EXIT

ensure_image
ensure_network
ensure_minio

if [ "$#" -gt 0 ]; then
  TESTS=("$@")
else
  TESTS=("${ALL_TESTS[@]}")
fi

for t in "${TESTS[@]}"; do
  log "running $t (PG ${PG_VERSION})"
  if ! declare -f "$t" > /dev/null; then
    ko "$t" "no such test"
    continue
  fi
  before_pass=$PASS
  before_fail=$FAIL
  "$t"
  # Every test must end via ok() or ko(); a return without recording
  # either is a phantom-pass landmine (e.g. silent skip on a missing
  # state-file dependency). Convert to a hard failure so it can't hide.
  if [ "$PASS" -eq "$before_pass" ] && [ "$FAIL" -eq "$before_fail" ]; then
    ko "$t" "test exited without recording PASS or FAIL — likely a silent skip"
  fi
done

echo
log "summary: ${G}${PASS} passed${N}, ${R}${FAIL} failed${N}"
if [ "$FAIL" -gt 0 ]; then
  echo "${R}failed:${N} ${FAILED_TESTS[*]}"
fi
exit "$FAIL"
