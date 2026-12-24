# SSL-enabled Postgres DB image

This repository contains the logic to build SSL-enabled Postgres images.

By default, when you deploy Postgres from the official Postgres template on
Railway, the image that is used is built from this repository!

[![Deploy on
Railway](https://railway.app/button.svg)](https://railway.app/template/postgres)

### Why though?

The official Postgres image in Docker hub does not come with SSL baked in.

Since this could pose a problem for applications or services attempting to
connect to Postgres services, we decided to roll our own Postgres image with SSL
enabled right out of the box.

### How does it work?

The Dockerfiles contained in this repository start with the official Postgres
image as base. Then the `init-ssl.sh` script is copied into the
`docker-entrypoint-initdb.d/` directory to be executed upon initialization.

### Certificates

On first boot `init-ssl.sh` creates a certificate authority (`root.crt`,
`root.key`) and a server certificate signed by it (`server.crt`,
`server.key`) in `/var/lib/postgresql/data/certs`, and turns `ssl` on.
`wrapper.sh` runs the same script on every boot to keep them right.

The server certificate names every hostname the service is reached by:

| Name | Source |
| --- | --- |
| `localhost` | always |
| the private domain | `RAILWAY_PRIVATE_DOMAIN` |
| the public TCP proxy domain | `RAILWAY_TCP_PROXY_DOMAIN` |
| anything else | `SSL_CERT_EXTRA_SANS`, comma- or space-separated hostnames or IP addresses |

The TCP proxy forwards bytes without touching them, so a client on the public
internet ends its TLS session at Postgres and sees this certificate. With the
proxy domain in it, `sslmode=verify-full` works through the public URL.

An entry in `SSL_CERT_EXTRA_SANS` that is not a hostname or an IP address is
skipped with a warning in the log. It never stops the database.

### Certificate renewal

On every boot the server certificate is issued again when it:

- expires within 30 days,
- does not name the hostnames above (a TCP proxy was attached, removed or
  replaced, or `SSL_CERT_EXTRA_SANS` changed), or
- was issued by an older version of this image, which marked it as a CA.
  Strict verifiers such as rustls refuse that in a server certificate.

Attaching a TCP proxy redeploys the service, so the proxy domain is in the
certificate from the first boot that has a proxy.

**The CA is kept.** A new server certificate is signed by the CA already on
the volume, so a client that holds `root.crt` keeps verifying the server
across renewals and hostname changes. The CA itself is replaced only when it
is missing, damaged, or within 30 days of its own expiry; the log then says
`generating a NEW CA`, and clients need the new `root.crt`.

| Variable | Default | Meaning |
| --- | --- | --- |
| `SSL_CERT_DAYS` | `820` | lifetime of the server certificate |
| `SSL_CA_DAYS` | `3650` | lifetime of a CA created from now on; never shorter than `SSL_CERT_DAYS` |

A CA created by an older version of this image has the lifetime it was
created with (`SSL_CERT_DAYS` at the time). It is replaced when it reaches
its last 30 days.

### Your own certificates

To serve a certificate from your own CA, replace `root.crt`, `server.crt` and
`server.key` in `/var/lib/postgresql/data/certs` (owned by `postgres`,
`server.key` mode `600`) and restart. Leave your CA's private key off the
server. The image did not create that CA and has no key to sign with, so it
keeps the three files as they are; the log says so on every boot. The names
in the certificate are then yours to manage: the table above does not apply.

The image takes over again, with a new CA and certificate of its own, once
your server certificate is within 30 days of its end or no longer verifies
against `root.crt`. Renew before that.

### Verifying the server

`sslmode=require` encrypts the connection and accepts any certificate.
`sslmode=verify-full` also checks that the certificate is signed by a CA the
client trusts and names the host it dialed. For that the client needs this
database's `root.crt`. It is public: it holds no secret.

Get it one of these ways:

- From a shell in the container (`railway ssh`):
  `cat /var/lib/postgresql/data/certs/root.crt`
- Over SQL, as the superuser:
  `SELECT pg_read_file('/var/lib/postgresql/data/certs/root.crt');`
- From the server itself, which sends its CA in the TLS handshake:

  ```
  openssl s_client -starttls postgres -connect <host>:<port> -showcerts </dev/null
  ```

  The last certificate printed is the CA. A copy fetched this way is only as
  trustworthy as the network it crossed, so check it against the deploy logs
  before trusting it. Every boot logs the CA's fingerprint:

  ```
  init-ssl: CA certificate /var/lib/postgresql/data/certs/root.crt sha256 fingerprint 4A:21:...
  ```

  ```
  openssl x509 -noout -fingerprint -sha256 -in root.crt
  ```

Then connect with it:

```
psql "postgresql://postgres:<password>@<proxy domain>:<proxy port>/railway?sslmode=verify-full&sslrootcert=root.crt"
```

A database restored from a pgBackRest backup gets its own CA on first boot:
the backup holds the data directory, not `certs/`.

### Post-quantum key exchange

Traffic recorded today can be decrypted later by whoever breaks its key
exchange, and a quantum computer breaks every classical one. On PostgreSQL 18
and newer the image offers the hybrid groups first:

```
ssl_groups = 'X25519MLKEM768:SecP384r1MLKEM1024/X25519:secp384r1:prime256v1'
```

- A client that supports a hybrid group gets it (libpq and other clients
  built on OpenSSL 3.5 or newer, for instance), also when its first key share
  is a classical one. `SecP384r1MLKEM1024` (P-384 + ML-KEM-1024) is the pair
  NSA's CNSA 2.0 sizes call for.
- A classical client gets `X25519`, `secp384r1` (CNSA 1.0) or `prime256v1`,
  whichever it offers. Nothing a client could use before is removed.
- A database created by an older image gets the line on its next boot.

Check what a connection negotiated, from a machine with OpenSSL 3.5 or newer:

```
openssl s_client -starttls postgres -connect <host>:<port> </dev/null 2>/dev/null | grep 'Negotiated TLS1.3 group'
```

`SSL_GROUPS` replaces the list; `SSL_GROUPS=X25519:prime256v1` is the previous
behaviour. A value the image's OpenSSL does not accept is ignored with a
warning, and so is one with a `?name` or `-name` entry: either can leave the
server with no group, and then every TLS connection fails. An `ssl_groups`
line of your own in `postgresql.conf` (or `ssl_ecdh_curve`, its older name), or
`ALTER SYSTEM SET ssl_groups`, takes precedence.

PostgreSQL 17 and older cannot offer a hybrid: `ssl_ecdh_curve` takes one
elliptic curve. They keep `prime256v1` unless `SSL_GROUPS` names one curve:
`SSL_GROUPS=secp384r1` sets `ssl_ecdh_curve = 'secp384r1'` (CNSA 1.0). It is
not the default because a client that does not offer P-384 is then refused.
A name that is not an elliptic curve under its OpenSSL name (`X25519`, a
hybrid group, `P-384`) is ignored with a warning: Postgres would not start on
it.

### Certificate keys

Keys are ECDSA P-384 and signatures SHA-384, as NSA's CNSA 1.0 asks
(RSA-2048 and SHA-256 fall short of it). A database created by an older
image keeps its RSA CA, so the `root.crt` clients already hold keeps
working; its server certificate is re-issued with a P-384 key, signed by that
CA, on the next boot. A new CA, from a new database or one whose CA expired,
is P-384.

A TLS 1.2 client must offer P-384 among its curves to accept a P-384
certificate. Every common driver does; one limited to P-256 on TLS 1.2 is
refused and needs TLS 1.3 or P-384 enabled.

Post-quantum signatures (ML-DSA) only matter against a quantum computer that
exists while the connection is made, and Postgres clients do not support
them yet.

### Server log stream

Postgres writes every log level it has — `LOG` through `PANIC` — to stderr,
and the stream a line arrives on is what Railway reads its severity from:
stdout is ingested as info, stderr as error. Left alone, a database that
reports each checkpoint, connection and authentication on stderr fills a
severity-filtered log view — including one spanning every service in the
project — with lines that are not errors.

Set `LOG_TO_STDOUT=true` (or `1`) to send the Postgres server log to stdout
instead. Real server errors move with it, since Postgres emits all of its
levels on the one stream, so this trades per-line severity for a log view
where an error is an error.

Set `LOG_TO_STDOUT=json` to keep both (PostgreSQL 15 and newer). Postgres
writes its log as JSON, and each line reaches stdout with a `level` field:

| Postgres severity             | `level` |
| ----------------------------- | ------- |
| `DEBUG1` to `DEBUG5`          | `debug` |
| `LOG`, `INFO`, `NOTICE`       | `info`  |
| `WARNING`                     | `warn`  |
| `ERROR`, `FATAL`, `PANIC`     | `error` |

The other fields Postgres writes (`user`, `dbname`, `state_code`,
`statement`, ...) become attributes you can filter on. pgBackRest lines get
their level the same way; anything else `archive_command` prints stays an
error. This mode sets `log_destination`, `logging_collector`, `log_directory`,
`log_filename` and the `log_rotation_*` settings on the command line, so it
takes precedence over `ALTER SYSTEM` for those. The few lines Postgres prints
before its log collector starts are still plain text on stderr. On PostgreSQL
13 and 14 the value has no effect.

Unset — or any other value — keeps the upstream behavior.

The image's own diagnostics are unaffected either way: certificate and
pgBackRest warnings and every boot refusal from `wrapper.sh` go to stderr,
and notes that the boot continues (a lock file that could not be opened)
go to stdout.

### Available image tags

Images are automatically built weekly and tagged with multiple version levels
for flexibility:

- **Major version tags** (e.g., `:17`, `:16`, `:15`): Always points to the
  latest minor version for that major release
- **Minor version tags** (e.g., `:17.6`, `:16.10`): Pins to specific minor
  version for stability
- **Latest tag** (`:latest`): Currently points to PostgreSQL 16

Example usage:

```bash
# Auto-update to latest minor versions (recommended for development)
docker run ghcr.io/railwayapp-templates/postgres-ssl:17

# Pin to specific minor version (recommended for production)
docker run ghcr.io/railwayapp-templates/postgres-ssl:17.6
```

### Extensions

Besides Postgres's own contrib modules, the image ships
[pgvector](https://github.com/pgvector/pgvector),
[PostGIS](https://postgis.net) and
[pgaudit](https://github.com/pgaudit/pgaudit) (PGDG's
`postgresql-<major>-pgvector`, `postgresql-<major>-postgis-3` and
`postgresql-<major>-pgaudit`). Each is a `CREATE EXTENSION` away (`vector`,
`postgis`, `pgaudit`), from psql or the dashboard's Extensions card.

On Postgres 15 and newer the image also ships
[pgmq](https://github.com/pgmq/pgmq), a message queue built on plain tables
(`CREATE EXTENSION pgmq`, which a database owner can run without superuser).
It has no PGDG package, so the image build takes its files from the upstream
release tarball, pinned by version and checksum (`PGMQ_VERSION` and
`PGMQ_SHA256` in the Dockerfiles, moved together). It is SQL and PL/pgSQL
only: nothing is preloaded and a major version upgrade carries its queues
like any other table. Partitioned queues (`pgmq.create_partitioned`) need
pg_partman, which the image does not ship.

pgvector is pinned at its 0.8 minor and PostGIS at 3.7 (3.6 on Postgres 13,
which PostGIS 3.7 no longer supports); patch releases float. The major
upgrade job carries PostGIS for both majors, so a 13 to 14 upgrade moves a
3.6 catalog under the 3.7 library; run `ALTER EXTENSION postgis UPDATE`
afterwards.

Each image carries the newest build of both packages that its Postgres minor
accepts (`apt-newest-installable.sh`, run by the image build). PGDG makes an
extension build depend on the server minor it was compiled for when that
minor changes what extensions link against, so a minor tag that is no longer
its major's newest keeps the last build made for it, while the major tag and
its newest minor follow the newest one. PGDG's index lists only the three
newest builds of a package, so the image build also reads PGDG's archive
(`pgdg-archive-source.sh`), where the build an older minor needs stays.

pgaudit refuses to load any way but `shared_preload_libraries`, so the image
preloads it next to `pg_stat_statements` on every volume: `init-ssl.sh`
writes `shared_preload_libraries = 'pg_stat_statements,pgaudit'` at initdb
and `wrapper.sh` adds whichever of the two is missing on every boot, to
volumes initialized before this and to an operator's own `ALTER SYSTEM` list
(which overrides `postgresql.conf` as a whole). Preloaded with `pgaudit.log`
unset it logs nothing and costs nothing; turning auditing on is

```sql
CREATE EXTENSION pgaudit;
ALTER SYSTEM SET pgaudit.log = 'ddl, role';
SELECT pg_reload_conf();
```

Audit lines land in the [server log stream](#server-log-stream). If you set
`shared_preload_libraries` yourself, use list syntax (`= pg_stat_statements,
pgaudit`): `ALTER SYSTEM` quotes a single `'a,b'` string as *one* library
name and the next boot refuses with `could not access file "a,b"`.

The [major version upgrade](#major-version-upgrades) job starts pg_upgrade's
target server with the same preload list the volume had, so an installed
pgaudit passes `--check`, and the upgraded database boots with it preloaded
again.

The image also ships [pg_cron](https://github.com/citusdata/pg_cron) (PGDG's
`postgresql-<major>-cron`, pinned at its 1.6 minor). It is preloaded the same
way as pgaudit, because its scheduler is a background worker that only starts
from `shared_preload_libraries`. It lives in pg_cron's default database,
`postgres`: create the extension there and schedule jobs into any database.

```sql
-- connected to the postgres database
CREATE EXTENSION pg_cron;
SELECT cron.schedule_in_database('nightly-vacuum', '0 3 * * *', 'VACUUM ANALYZE', 'railway');
```

The image does not point `cron.database_name` at `POSTGRES_DB` because the
launcher holds a session in its database from boot, whether or not the
extension is created, and that session blocks `DROP DATABASE`,
`CREATE DATABASE ... TEMPLATE` and `ALTER DATABASE ... RENAME` there (and so
`pg_restore --clean --create`). To move it anyway,
`ALTER SYSTEM SET cron.database_name = 'railway'` and restart; the database
must exist, or the launcher exits and is restarted every second with a
`FATAL` line each time.

The [major version upgrade](#major-version-upgrades) job carries pg_cron for
both majors, and the upgraded database's first boot runs the scheduled jobs
again. A `cron.database_name` moved with `ALTER SYSTEM` comes back with the
other `ALTER SYSTEM` settings on that first boot and takes effect on the
restart after it; until then the jobs do not run.

Schedules are in GMT unless `cron.timezone` says otherwise. Jobs connect
over loopback, which the image's `pg_hba.conf` trusts. The launcher takes
one of the `max_worker_processes` slots. A restored copy or a PITR fork
carries the source's `cron.job` rows and runs the same jobs against its own
data: unschedule there what should not run twice.

### Base distro

Every `Dockerfile.<major>` (and `Dockerfile.upgrade`) builds `FROM
postgres:<version>-${DEBIAN_RELEASE}` with `DEBIAN_RELEASE` pinned
explicitly — currently `trixie` (Debian 13, glibc 2.41) for every major.

The unsuffixed upstream tag (`postgres:16`) is a floating alias for whichever
Debian release docker-library currently prefers. It moved from bookworm
(glibc 2.36) to trixie (glibc 2.41) with no change in this repository, and the
daily rebuild republished the same `:16` tag on the new glibc. That is not a
cosmetic change: **a glibc bump changes libc collation order, which silently
invalidates every btree index on collatable text columns of a volume
initialized under the old glibc** — rows become unfindable through the index,
unique constraints stop holding, and foreign-key checks fail on rows that are
demonstrably there. PostgreSQL warns about the collation version mismatch on
every connection until the recorded version is refreshed; the wrapper now
reindexes before it refreshes (see [Collation drift at boot](#collation-drift-at-boot)),
but the distro must never move as a side effect of a nightly rebuild.

`trixie` was chosen because every published tag was already on it when the pin
landed (the published image config carries `PG_VERSION=<minor>-1.pgdg13+N` —
`pgdg13` is trixie, `pgdg12` bookworm — which is also how to check what a
published tag runs on without pulling it). Moving a major back to bookworm
would flip glibc a second time under every volume that has since been
reindexed on trixie.

To move a major to another release deliberately:

1. Change `ARG DEBIAN_RELEASE=` in `Dockerfile.<major>` (and `Dockerfile.upgrade`
   if the upgrade job's target majors move — pg_upgrade stamps the new cluster's
   collation versions with the job image's glibc, so it must match the runtime
   image that will serve the upgraded cluster). One PR, reviewed as a
   glibc/ICU change, not a packaging tweak.
2. Confirm `postgres:<minor>-<release>` exists upstream for every per-minor tag
   the build workflow still rebuilds (it rebuilds every published minor, not
   just the newest; `curl -s https://registry-1.docker.io/v2/library/postgres/tags/list`
   with an anonymous pull token lists them).
3. Expect the next boot of every volume on that major to detect the collation
   version change and rebuild its collation-dependent indexes concurrently
   before refreshing the version stamps. Plan the rollout around that load;
   large text-heavy databases reindex for a while.

The build workflow's content gate reads `DEBIAN_RELEASE` from the Dockerfile
and probes `postgres:<minor>-<release>`, so a rebuild is triggered by changes
to the *pinned* base, never by upstream moving the alias.

### Point-in-time recovery (opt-in)

The image ships with [pgBackRest](https://pgbackrest.org/) installed but
dormant. When `WAL_ARCHIVE_BUCKET` is unset (and the service isn't a
PITR-restored one — see below), the image behaves identically to a
vanilla SSL Postgres image — no archiving, no extra processes, no
config changes. When set, Postgres archives WAL segments continuously
to S3-compatible storage in **async mode** with
`archive-push-queue-max=5GiB`. If S3 stalls, WAL queues in the local spool
(`$PGDATA/pgbackrest-spool`, on the data volume so it survives container
restarts) without blocking Postgres; if the queue fills, pgBackRest drops
WAL and keeps Postgres running rather than letting `pg_wal` fill the data
volume.

The image reads a tool-agnostic `WAL_ARCHIVE_*` / `WAL_RECOVER_FROM_*`
env contract and translates internally to pgBackRest's native
`PGBACKREST_REPO{1,2}_S3_*`, so swapping pgBackRest for another archiver
in the future is a wrapper change rather than a cross-repo rewrite.

Invariant: `repo1` is always "this service's own destination bucket" —
the only place this service writes WAL. `repo2`, when present, is a
read-only recovery source. No two services ever share a destination
bucket. Which role(s) the image takes is decided purely by which env
contract is present:

- `WAL_ARCHIVE_*` only → archiving service. `repo1` = own bucket.
- `WAL_RECOVER_FROM_*` (+ `POSTGRES_RECOVERY_TARGET_TIME`) only → restored
  service. The source bucket is mounted read-only for the empty-volume
  `pgbackrest restore` and for `archive-get` during replay; once Postgres
  promotes, the service runs as plain non-archiving Postgres. **This is
  what Railway's managed PITR restore provisions**: the new service gets
  the source's variables with `WAL_ARCHIVE_*` stripped and
  `WAL_RECOVER_FROM_*` mirrored in, so it does not archive WAL until you
  enable Point-in-Time Recovery on it (which gives it its own bucket) —
  see [Point-in-Time Recovery](https://docs.railway.com/volumes/point-in-time-recovery).
- `WAL_ARCHIVE_*` + `WAL_RECOVER_FROM_*` together → restore with archiving
  from the start. `repo1` = this service's own destination bucket (the
  promoted timeline is archived there from its first segment), `repo2` =
  source's bucket (read-only during recovery; ignored after promote — the
  new timeline doesn't exist there). The image supports this for
  self-managed setups; the managed restore flow does not set both, so a
  managed restore always needs the separate enable step above to resume
  archiving.

`archive_command` points at `/usr/local/bin/pgbackrest-archive-push-wrapper.sh`
rather than calling `pgbackrest archive-push` directly. The wrapper tries the
real push; on failure it measures `pg_wal/`, and when it exceeds the
threshold (sized to half the data volume, capped at 5 GiB, floor 128 MiB —
override via `WAL_DROP_THRESHOLD_MB`) it
returns success to Postgres anyway, dropping the segment. This is the
never-halt safety net for failure modes that bypass pgBackRest's own
queue-max — bad credentials, deleted bucket, expired keys,
[pgbackrest#1848](https://github.com/pgbackrest/pgbackrest/issues/1848),
[#1726](https://github.com/pgbackrest/pgbackrest/issues/1726). When the
wrapper drops a segment the PITR window gets a coverage gap from that
segment to the next post-recovery base snapshot; below the threshold the
wrapper surfaces failures normally so transient errors retry on the next
`archive_timeout`.

The two thresholds are deliberately sized identically (both
`min(volume/2, 5GiB)`, floor 128 MiB — see `compute_volume_thresholds`):
- `archive-push-queue-max` (image-computed) governs the **spool**. Trips
  when the async worker can't drain it — most segments eventually land
  once the outage clears.
- `WAL_DROP_THRESHOLD_MB` (image-computed) governs **`pg_wal/`** when
  pgbackrest's foreground returns non-zero. Until 2026-07-02 this was a
  fixed 500 MiB cap — 10x smaller than queue-max. A 2026-07-01 Tigris
  `sjc` outage showed why that was wrong: transient S3 errors (500s,
  timeouts, connection resets) are exactly the failure queue-max's 5 GiB
  buffer is sized to absorb, but the smaller pg_wal check tripped first
  and silently dropped WAL well short of that budget (#104). Only two
  explicit no-recovery-possible errors (`NoSuchBucket`,
  `InvalidAccessKeyId`) still bypass the threshold and drop immediately —
  every other failure, hard or transient, gets the full computed budget
  before we give up on it.

Operator-facing env contract:

| Env var | Purpose |
|---|---|
| `WAL_ARCHIVE_BUCKET` | bucket name — gates archiving on this service |
| `WAL_ARCHIVE_ENDPOINT` | S3-compatible endpoint (e.g. `fly.storage.tigris.dev`) |
| `WAL_ARCHIVE_REGION` | bucket region |
| `WAL_ARCHIVE_KEY` / `WAL_ARCHIVE_SECRET` | bucket credentials |
| `WAL_ARCHIVE_PATH` | path prefix where archive-push writes (default `/pgbackrest`) |
| `WAL_RECOVER_FROM_BUCKET` / `_ENDPOINT` / `_REGION` / `_KEY` / `_SECRET` / `_PATH` | source-bucket coordinates on a PITR-restored fork; mounted as `repo2` (read-only) so `archive-get` and the empty-volume `pgbackrest restore` can pull source WAL during replay. Set by Railway on restore; not normally a manual knob. |
| `POSTGRES_RECOVERY_TARGET_TIME` | ISO 8601 timestamp; stages archive-recovery replay on next start |
| `POSTGRES_ARCHIVE_TIMEOUT` | seconds Postgres waits before forcing a WAL switch (default `60`) |
| `WAL_BACKUP_FULL_INTERVAL_HOURS` | image-owned full base-backup cadence (default `168` = weekly; `0` disables periodic fulls). Initial / gap-recovery fulls fire regardless. |
| `WAL_BACKUP_DIFF_INTERVAL_HOURS` | image-owned differential base-backup cadence (default `24`; `0` disables) |
| `WAL_BACKUP_RETENTION_FULL` | full backups kept by `pgbackrest expire` (default `4`) |
| `WAL_BACKUP_RETENTION_DIFF` | differentials kept by `pgbackrest expire` (default `14`) |
| `WAL_BACKUP_STALL_SECONDS` | a running base backup whose reported progress has not advanced for this long is killed and retried (default `1800`; the window grows with backup size so large backups are never cut between progress updates; `0` disables) |

Image-level tuning knobs:

| Env var | Purpose |
|---|---|
| `WAL_DROP_THRESHOLD_MB` | `pg_wal/` size at which the archive-push wrapper drops failing segments to keep Postgres running (default computed as half the data volume, capped at 5 GiB, floor 128 MiB — same formula as `PGBACKREST_ARCHIVE_PUSH_QUEUE_MAX`; falls back to a flat 5 GiB if volume size can't be detected). Outside the `PGBACKREST_*` namespace on purpose — pgBackRest treats unknown `PGBACKREST_*` vars as config options and warns about them on every push. |
| `PGBACKREST_ARCHIVE_PUSH_PROCESS_MAX` | parallel workers for `archive-push`. Default auto-sized as `clamp(cpus/8, 2, 8)`. |
| `PGBACKREST_ARCHIVE_GET_PROCESS_MAX` | parallel workers for `archive-get`. Default `1` (WAL replay is serial). |
| `PGBACKREST_BACKUP_PROCESS_MAX` | parallel workers for `backup`. Default `1`, independent of vCPU, to reduce contention with live queries on IOPS-limited volumes. Explicit overrides still win. |
| `PGBACKREST_RESTORE_PROCESS_MAX` | parallel workers for `restore`. Default auto-sized as `clamp(cpus, 1, 32)` (DB is down, but pgBackRest plateaus past ~32 workers). |
| `PGBACKREST_START_FAST` | native pgBackRest option. Default `n` in the image config: spread the backup-start checkpoint instead of forcing a fast one. Set `y` to opt into the previous behavior. |

Full and differential backups use one worker and `start-fast=n` by default.
This reduces reader concurrency and checkpoint write bursts; it is not a hard
IOPS or bytes/sec cap, and one reader can still saturate a busy volume. Backups
can take longer to start and finish. WAL shipping, archive-get, restore worker
counts, backup cadence and retention are unchanged. Redeploy to pick up the
new defaults; an existing explicit override continues to apply.

The default 30-minute pgBackRest `db-timeout` and backup stall window allow
for the normal checkpoint wait. If you use unusually long or slow checkpoints,
align `PGBACKREST_DB_TIMEOUT`, `PGBACKREST_PROTOCOL_TIMEOUT` (greater than
`db-timeout`) and `WAL_BACKUP_STALL_SECONDS` with that wait. Do not shorten the
stall window below the expected checkpoint duration.

The four worker overrides are template settings rendered by `wrapper.sh`.
The `pgbackrest` launcher removes them only from pgBackRest's environment
to keep unknown-option warnings out of `info --output=json`. Native
pgBackRest options remain available.

Archive-push and restore worker counts (`process-max`) are auto-sized at
container start from the cgroup-reported vCPU allocation (`cpu.max` on cgroup
v2, `cpu.cfs_quota_us` on v1, `nproc` as a fallback). Archive-get defaults to
one worker because replay is serial; backup defaults to one because volume
IOPS do not scale with vCPU. The `PGBACKREST_*_PROCESS_MAX` env vars (table
above) override each command independently. Changes take effect on the next
container restart.

Stanza initialization (`pgbackrest stanza-create --repo=1`) runs
automatically the first time the container boots with `WAL_ARCHIVE_BUCKET`
set: a background task waits for Postgres to accept connections, then
writes the stanza metadata into the bucket. The command is idempotent
and runs on every subsequent boot — already-correct repo metadata is a
no-op; a mismatch (e.g. `WAL_ARCHIVE_PATH` pointing at another cluster's
repo) errors loudly, which is the safety we want. The `--repo=1` scope
keeps stanza-create off `repo2` on a fork, where source already owns the
stanza and we have read-only intent.

All Postgres-side config the image manages (archive settings, recovery
settings) is written to `$PGDATA/conf.d/*.conf`, with a one-time
`include_dir = 'conf.d'` directive added to `postgresql.conf`. The image
does not touch `postgresql.auto.conf` — Postgres rewrites that file on
every `ALTER SYSTEM` call and strips comments, which would break any
sentinel-based cleanup. With the include-directory approach, file
existence *is* the sentinel: enable = write, disable = remove.

When `POSTGRES_RECOVERY_TARGET_TIME` is set, the container writes
`recovery_target_time`, `restore_command`, and
`recovery_target_action='promote'` into
`$PGDATA/conf.d/pgbackrest-recovery.conf` and creates `recovery.signal`.
Postgres enters archive recovery, replays WAL from the bucket to the
target timestamp, and promotes. The "PITR done" sentinel
(`$PGDATA/.pitr_configured`) is written on the boot **after** Postgres
removes `recovery.signal` (which it only does on successful promote), at
which point the recovery conf file is also removed. A failed replay
leaves the volume re-stageable — fix env vars and restart, no manual
file cleanup needed. Once the sentinel is written, later restarts skip
recovery entirely **even if `POSTGRES_RECOVERY_TARGET_TIME` is changed
to a different value** — the cluster has already promoted to a new
timeline and replaying again would corrupt it. To probe a different
target, restore from a fresh volume snapshot (or, advanced: remove
`$PGDATA/.pitr_configured` before the next start — and, if the service
was ever major-upgraded, the volume-root `.railway-major-upgrade.json`
too, since a completed upgrade marker is also read as "recovery done").

When `POSTGRES_RECOVERY_TARGET_TIME` is set on a brand-new container
(no `$PGDATA/PG_VERSION`), the wrapper runs `pgbackrest --repo=2 restore
--type=time --target=<T> --target-action=promote` against the source
bucket *before* `docker-entrypoint` initializes anything. pgBackRest
pulls the most recent base backup ≤ T plus the WAL chain forward into
`$PGDATA`, writes `recovery.signal` + recovery params, and Postgres
boots straight into archive recovery. A `.pgbackrest_restored` marker is
written on success; `configure_pgbackrest_recovery` defers to the
restore's own settings on subsequent starts of the same volume.

A restore brings back the roles as they were at the recovery target,
passwords included. Once the restored cluster promotes, the wrapper sets
the superuser's password (`POSTGRES_USER`, default `postgres`) from the
restored service's own `POSTGRES_PASSWORD`, so clients configured from
that service's variables can connect even when the source's password
changed after the target. It happens once per restore, tracked by
`$PGDATA/.pitr_superuser_password_pending`: a password changed in the
database later is left alone on every following start. Other roles keep
the passwords they had at the target.

#### Image-owned base backups

When `WAL_ARCHIVE_BUCKET` is set, the wrapper forks a background watcher
(`pgbackrest-backup-watcher.sh`) that polls Postgres every 60 s and
runs `pgbackrest backup` against the archive bucket when one of three
conditions holds:

1. **Initial backup** — `pg_stat_archiver.archived_count > 0` and no
   full has been recorded on this volume. Triggers the first
   `--type=full`, anchoring the PITR window from the first archived LSN
   forward.
2. **Gap recovery** — WAL is missing from the bucket: either a segment
   was dropped (by the archive-push wrapper or by pgBackRest's
   `archive-push-queue-max`; both touch
   `$PGDATA/.pgbackrest_gap_pending`) or the bucket has fallen
   `WAL_LAG_GAP_THRESHOLD_SEGMENTS` behind what Postgres handed off. Once
   the bucket receives WAL again, runs a differential so the PITR window
   resumes from a new restore point. The dropped segment itself remains
   unrestorable; everything from the new backup forward is. An
   `archive_command` failure that Postgres retries successfully
   (`pg_stat_archiver.failed_count` grows, nothing is dropped) loses no
   WAL and triggers no backup.
3. **Periodic** — `WAL_BACKUP_FULL_INTERVAL_HOURS` (default 168 h /
   weekly) for fulls, `WAL_BACKUP_DIFF_INTERVAL_HOURS` (default 24 h)
   for differentials. Set either to `0` to disable that schedule.

State persists at `$PGDATA/.pgbackrest_backup_state` (key=value lines:
`last_full_at`, `last_diff_at`, `last_full_failed_count`). The
bucket-side `pgbackrest --stanza=main info --output=json` is the
canonical source of truth for what actually exists in the repo; the
local file is a cache that survives restarts. A wiped volume re-derives
from a single redundant initial full — pgBackRest's stanza locks
prevent concurrent backups across cluster nodes.

#### Per-cluster archive paths

Each cluster archives under a sub-prefix derived from its
`system_identifier`:
`${WAL_ARCHIVE_PATH}/cluster-<system_identifier>`. The path is
persisted in `$PGDATA/.pgbackrest_repo_path` so the archive-push
wrapper, the backup watcher, and `pgbackrest stanza-create` all
converge on the same value.

Alongside it, `$PGDATA/.pgbackrest_repo_anchor` records the
`system_identifier` and `PG_VERSION` the path was derived from. The
marker wins verbatim on every boot, so this fingerprint is the only
thing that can tell "same cluster, same path" apart from "a different
cluster inherited this path" — see the archive re-anchoring paragraph
under [Major version upgrades](#major-version-upgrades). A volume
predating the file adopts its live identity on first boot and keeps
the path it already archives to.

Why per-cluster: a wipe-and-reuse-bucket cycle (operator drops the
data volume, redeploys the service against the same `WAL_ARCHIVE_BUCKET`)
produces a brand-new `system_identifier` from `initdb`. Without
discrimination, pgBackRest's stanza-create would refuse the new
cluster on system-id mismatch and the new cluster's WAL would never
land — silent data loss for any operator who didn't notice. With
per-cluster paths, the new cluster lands at
`cluster-<new_sysid>`, the previous cluster's archive stays put at
`cluster-<old_sysid>`, and both histories coexist. The bucket
becomes a multi-history store: list its `cluster-*` sub-prefixes to
enumerate every cluster that ever archived to it; pick a subprefix
to restore from.

`WAL_RECOVER_FROM_PATH` on a restored service must point at the
specific source-side `cluster-<sysid>` sub-prefix the user wants to
restore from — `pgbackrest restore` reads from one path. Railway
reads the bucket's per-cluster sub-prefixes and shows them as
separate "histories" in the restore UI.

In HA, every Postgres node runs the watcher and standbys exit early on
`SELECT pg_is_in_recovery()` — only the leader performs backups. v1 of
the watcher backs up from the primary; `--backup-standby` is a
follow-up. After a Patroni failover, the new leader's watcher takes
over; if its local state is stale, an extra full may run, which is
harmless.

**Queue-max-trip detection**: pgBackRest's `archive-push-queue-max` trip
drops segments and reports them to Postgres as archived. The archive-push
wrapper sees the drop in pgBackRest's output and touches the gap marker.
The backup watcher also checks independently, which covers an async
worker that is wedged without dropping anything: every
poll (`WAL_BACKUP_POLL_INTERVAL_SECONDS`, default 60s) it compares
`pg_stat_archiver.last_archived_wal` against the repo's archived
high-water mark (`pgbackrest info --output=json`); once the lag reaches
`WAL_LAG_GAP_THRESHOLD_SEGMENTS` (default 32 ≈ 512 MiB) it enters the
gap-recovery state machine the same way a wrapper drop does, so a
differential fires once the bucket receives WAL again instead of waiting
for the next periodic backup (#85, hardened by #86).

Before each backup the watcher reads `checkpoint_timeout` and
`checkpoint_completion_target` from the server. A backup opened without
`start-fast` waits for a spread checkpoint, up to about twice
`checkpoint_completion_target × checkpoint_timeout` when one is already
running, with no byte progress for the stall watchdog to see and under
pgBackRest's 30-minute `db-timeout`. When that worst case reaches the lower
of the two, the watcher adds `--start-fast` (one immediate checkpoint) and
logs why, instead of letting every backup time out. Setting
`PGBACKREST_START_FAST` (`y` or `n`) turns the heuristic off; pgBackRest reads
that variable directly and it wins over the config file.

`pgbackrest backup` is invoked with `--type=full` or `--type=diff`
depending on the trigger; `[global:backup] process-max=1` defaults to one
copy worker to reduce disk contention with live DB traffic. Backups run with
`--no-expire-auto`; `pgbackrest expire` is then
called as its own step right after a *successful* backup, and removes
fulls/diffs beyond `WAL_BACKUP_RETENTION_FULL` / `_DIFF`, plus the WAL
their manifests no longer pin. Splitting the two matters because
pgBackRest's default (`expire-auto=y`) folds expire into the same
command, so a transient expire failure (e.g. a slow S3-compatible
endpoint on the post-backup listing) would otherwise fail the whole
`backup` invocation even though the backup itself landed and is durable
— leaving the watcher's `last_full_at` unset and re-triggering a brand
new full upload every retry cycle instead of just deferring retention to
the next backup.

#### Retention

For PITR-enabled services, **`pgbackrest expire` is the sole WAL
retention authority** — no bucket-side lifecycle policy. Backup
manifests pin the WAL needed to make each backup restorable; expire
releases both together when a backup ages out. Earlier iterations
proposed a bucket-side TTL as a safety net but it's superfluous: any
TTL shorter than expire's horizon would yank WAL out from under live
manifests, and any TTL ≥ that horizon is redundant.

The default retention (full=4, diff=14, weekly fulls + daily diffs)
covers approximately a four-week PITR window before the oldest full
ages out. Tune via `WAL_BACKUP_RETENTION_FULL`,
`WAL_BACKUP_RETENTION_DIFF`, `WAL_BACKUP_FULL_INTERVAL_HOURS`,
`WAL_BACKUP_DIFF_INTERVAL_HOURS`.

### Disabling PITR

When `WAL_ARCHIVE_BUCKET` is removed (the gating env var), the
container on next start wipes the archive-side state so a later
re-enable starts from a clean slate:

- `$PGDATA/conf.d/pgbackrest.conf` (archive settings)
- `$PGDATA/.pgbackrest_backup_state` and `$PGDATA/.pgbackrest_gap_pending`
  (backup-watcher state — bucket-scoped, so re-enable starts from
  `NEEDS_INITIAL_BACKUP` rather than a stale cache)
- `/etc/pgbackrest/pgbackrest.conf` (image-level operator policy — only
  removed when both `WAL_ARCHIVE_BUCKET` and `WAL_RECOVER_FROM_BUCKET`
  are unset, since recovery-only services still need it)
- `$PGDATA/pgbackrest-spool` (staged segments are useless without a
  repo to push to; any in-flight WAL was already covered by the
  archive-push wrapper's drop-on-failure path)
- `$PGDATA/conf.d/pgbackrest-recovery.conf` and the
  `$PGDATA/.pitr_staging` / `$PGDATA/.pitr_configured` /
  `$PGDATA/.pgbackrest_restored` markers are scoped to
  `WAL_RECOVER_FROM_BUCKET` and only cleared when *that* variable goes
  away.

With the conf-file-as-sentinel model, removal IS the disable —
`archive_mode`, `archive_command`, and any recovery settings vanish on
next start. The `include_dir = 'conf.d'` line in `postgresql.conf` is
left in place; it's a no-op when the directory has no pgbackrest files,
and any user-added include files in `conf.d/` continue to work.

### Read-only credential (opt-in)

Set `READONLY_POSTGRES_PASSWORD` and the image keeps a second login role
beside the superuser: it reads every table, view and sequence of every
database and is given no way to change them. It is meant for whatever only has to look: a
dashboard, a report job, an agent.

| Variable | Meaning |
|---|---|
| `READONLY_POSTGRES_PASSWORD` | The role's password. Set: the role exists and can log in. Unset: a role this image created can no longer log in. |
| `READONLY_POSTGRES_USER` | The role's name. Default `railway_readonly`. |

The names these two had first, `READ_ONLY_PASSWORD` and `READ_ONLY_USER`, are
read where the new one is unset.

The variables are the source of truth and the role follows them on every
start, on a fresh volume and on one with years of data alike. Adding the
variable to an existing database and redeploying it sets the role up; a new
password is a variable change and a redeploy; a new name moves the credential
to that role and the previous one can no longer log in.

```
postgresql://railway_readonly:<READONLY_POSTGRES_PASSWORD>@<host>:5432/<database>
```

How it is read-only: the role is a member of `pg_read_all_data` and holds
nothing else, and its sessions start with `default_transaction_read_only`
on. What to know about that:

- A session can turn that setting off, so the privileges are the guard. The
  role can still do what `PUBLIC` can. On a cluster first created before
  PostgreSQL 15, `PUBLIC` may create tables in schema `public`, so the role
  can create (and write) tables of its own there. It cannot write to a table
  it was not granted. `REVOKE CREATE ON SCHEMA public FROM PUBLIC` closes
  that.
- `pg_read_all_data` covers the system catalogs, so the role sees every
  role's password verifier in `pg_authid`, and anything a superuser stored in
  a catalog in clear text (a user mapping's password, a subscription's
  connection string). A SCRAM verifier cannot be used to log in. An MD5 one
  can, where `pg_hba.conf` accepts `md5`, so **while any role that can log in
  still has an MD5 password the credential is not set up**; the log says so.
  The superuser's own is taken care of: when its MD5 password is the
  `POSTGRES_PASSWORD` this service was given, the same password is stored
  again as SCRAM on the start that sets the credential up. For any other
  role, set its password again (the server stores it as SCRAM) and redeploy.
- It does not bypass row-level security.
- A role named `READONLY_POSTGRES_USER` that this image did not create is left
  exactly as it is and the credential is not set up; the log says so. Pick
  another name with `READONLY_POSTGRES_USER`.
- PostgreSQL 13 has no `pg_read_all_data`: the credential is not set up
  there.
- After a point-in-time restore the role gets this service's
  `READONLY_POSTGRES_PASSWORD` once the cluster promotes, not the source's.

### A note about ports

By default, this image is hardcoded to listen on port `5432` regardless of what
is set in the `PGPORT` environment variable. We did this to allow connections
to the postgres service over the `RAILWAY_TCP_PROXY_PORT`. If you need to
change this behavior, feel free to build your own image without passing the
`--port` parameter to the `CMD` command in the Dockerfile.

## Major version upgrades

`Dockerfile.upgrade` builds a one-shot job image carrying two majors' server
binaries, driven by `upgrade-job.sh`. CI publishes one image per supported
(source → newer target) pair as
`ghcr.io/railwayapp-templates/postgres-ssl/upgrade:<from>-<to>`, which is what
the dashboard's upgrade workflow dispatches. Locally:

```bash
docker build -f Dockerfile.upgrade \
  --build-arg FROM_VERSION=16 --build-arg TO_VERSION=17 \
  -t postgres-upgrade:16-17 .
```

It runs against the database's own volume while the service is stopped, and
selects its mode from the `UPGRADE_JOB_MODE` env var — never `startCommand`
or a positional arg, which Railway can't rely on: how a deployment's
`startCommand` composes with the image's own `ENTRYPOINT` isn't
guaranteed. A positional arg
still works for local/manual runs and the e2e harness, which invoke the
script directly, but only as a fallback — an env var takes priority, and an
unrecognized positional arg refuses rather than silently defaulting to
`upgrade`:

| Mode | Effect |
|------|--------|
| `check` | `pg_upgrade --check` against a throwaway target cluster. Exit 1 = blockers, exit 2 = precondition refusal, exit 3 = environment failure (the quiesce could not start or stop the old server — its log is printed). Also proves the real upgrade's sibling directory slot is creatable on the volume, so a green check can't hide a volume-root permission problem the real run would hit. **Not strictly read-only**: a cluster that wasn't shut down cleanly (the platform stops containers with SIGKILL, so that's the normal case) is first quiesced — WAL replayed with the old binaries, then a clean shutdown — exactly what the next boot would have done. Only a cleanly-shut-down volume is checked without writes. |
| `upgrade` | `--check`, then `pg_upgrade --link`, then the completion marker and directory swap. |
| `status` | Prints the marker phase + on-disk major as JSON, for resume decisions. |
| `manifest` | Prints the target major's installable extensions as JSON. |

The job connects as the cluster's actual install user, and initdb's the
target cluster with the same name — pg_upgrade requires both clusters'
install users to match. It reads that user from the data directory: the
role with oid 10, asked of the old binaries in single-user mode once the
cluster is cleanly shut down. No env var names it reliably: on postgres-ssl
the official entrypoint initdb's with `--username="$POSTGRES_USER"` (a
custom-user service has no `postgres` role at all), on postgres-ha
`POSTGRES_USER` is the **app** user Patroni creates and the install user is
`PATRONI_SUPERUSER_USERNAME` (default `postgres`), and a standalone that
was converted to HA and reverted keeps its original install user and
Patroni's `patroni.dynamic.json` with no `PATRONI_*` variable left. The
variables are only the fallback when the read gives nothing (Patroni file
present: `PATRONI_SUPERUSER_USERNAME`, else `POSTGRES_USER`), and a wrong
name ends in pg_upgrade's own refusal. When pg_upgrade cannot log in to a
server it started, the result says so instead of reporting a blocker (still
exit 1). The target initdb also replays the service's
`POSTGRES_INITDB_ARGS` (evaled, exactly as the official entrypoint does at
init time), because pg_upgrade refuses any locale/encoding mismatch and a
cluster initialized with `--locale=C` could otherwise never pair with an
image-default target.
Every `RAILWAY_UPGRADE_RESULT:` payload is built with `jq --arg` (compact,
one line) so no on-disk byte a database superuser can write reaches the
workflow's JSON parser unescaped — and every passthrough of pg_upgrade
output, server logs, or failure lists is indented, so no
attacker-controlled byte can start a line with the result sentinel either.

Volumes with `recovery.signal` or `standby.signal` are refused outright by
both `check` and `upgrade` (exit 2): those shapes can't be upgraded in
place, and the quiesce would consume a mid-restore volume's recovery intent.
Finish or promote recovery first.

`.railway-major-upgrade.json` at the volume root is the commit point
(fsynced through the parent directory, and every write checked before any
directory is mutated): `upgraded` means pg_upgrade succeeded and recovery
must roll **forward**; `completed` means the swap is done. Both phases are
scoped to the marker's own version pair — a `completed` marker from a
previous upgrade of the same volume is history, not state, so chained
upgrades (16→17, later 17→18) work; an in-flight marker of a foreign pair
is refused. pg_upgrade disables the old cluster (renames its `pg_control`
to `pg_control.old`) **before** it links the first user relation file —
verified empirically, and pg_upgrade's own output prescribes the rename-back
as the recovery — so that rename alone never drives a roll-forward. If the
marker is lost, the job rolls forward only when its own completion sentinel
(written inside the target dir the moment pg_upgrade exits 0) is present;
`pg_control.old` without the sentinel is a crash mid-link, and the job rolls
back instead — it reverses the rename (safe while the target cluster has
never been started) and redoes the upgrade from scratch. The same rename-back
runs when pg_upgrade itself fails after disabling the old cluster, so that
failure leaves a bootable FROM-major volume rather than forcing a backup
restore. `wrapper.sh` refuses to boot while a non-completed marker exists, and
refuses any image whose major differs from the on-disk `PG_VERSION` — so no
mismatched boot can touch the data.

Both sides also hold a `flock` on the volume-root `.railway-volume.lock`:
the job exclusively for its run, the runtime container shared for its
lifetime. A job dispatched against a live database refuses instead of
corrupting the cluster, and a database deployed while a job is mid-flight
refuses to boot — in-image backstops for the orchestrator's own exclusion.

The lock lived at `.railway-major-upgrade.lock` until the rename: a name
that reads as an event marker, on a file every boot creates, kept being
cited during data-loss forensics as evidence that an automatic major
upgrade had run. Post-rename builds still lock the legacy path — the
runtime whenever the file exists, the job creating it — so mixed-build
runtime/job pairings keep excluding each other; both files now also carry
a self-describing note instead of being empty. The legacy file is never
deleted (unlinking an flock rendezvous splits racers across inodes) and is
never created by a post-rename boot, so on new volumes it only ever
appears where an upgrade job actually ran.

The job tolerates the platform's ungraceful container stop: it clears a stale
`postmaster.pid` and, when `pg_control` says the cluster was not shut down
cleanly, replays WAL with the old binaries and shuts down cleanly before
upgrading (pg_upgrade requires it).

Because `pg_upgrade` promotes a freshly `initdb`'d data directory, settings that
live in `postgresql.conf` do not carry over. The certificates survive at the
volume root, so `wrapper.sh` re-applies the `ssl` settings whenever the config
has none while certs exist — without that, an upgraded database comes back with
SSL off and rejects every `sslmode=require` client. `pg_hba.conf` gets the
same two-layer treatment: the job carries the old cluster's `pg_hba.conf`
(and `pg_ident.conf`) into the new data directory — it's the user's actual
config, custom rules included — and `wrapper.sh` re-appends the
`host all all all <method>` rule when (and only when) the file has been
reset to initdb's recognizable default shape — loopback host rules and
nothing else. A config the operator narrowed by address, database/user, or
TLS is an authored policy and is never silently re-widened; a file with no
host rules at all is a deliberate local-only lockdown and is left alone
too. One residual ambiguity is accepted knowingly: a config an operator
deliberately narrowed to *exactly* initdb's loopback-only shape is
byte-indistinguishable from a reset and gets the rule re-appended — on
Railway a loopback-only Postgres is unreachable by every real client
(private networking is a remote connection), so the shape reads as a reset,
not a policy. The PITR lifecycle sentinels (`.pitr_configured`,
`.pitr_staging`, `.pgbackrest_restored`) are carried across the swap too,
and a `completed` upgrade marker is itself treated as proof that recovery
already promoted — otherwise an upgraded PITR-restored fork (whose
`WAL_RECOVER_FROM_*` env stays set forever) would re-stage archive recovery
against the source bucket and never become ready.

`postgresql.conf` and `postgresql.auto.conf` (`ALTER SYSTEM` settings) are
deliberately **not** carried: either file can hold a GUC the target major
removed, and one unrecognized parameter there refuses the whole boot. The
user's tuning must not silently evaporate either, so the job stashes both
files at the volume root as `.pre-upgrade-<from>-postgresql.conf` /
`.pre-upgrade-<from>-postgresql.auto.conf` (they outlive the old data dir's
24 h reclaim) and records `needsConfigReview: true` in the completed marker.
`wrapper.sh` then self-heals it on the next boot: the stashed `auto.conf` is
re-applied one GUC at a time via `ALTER SYSTEM` — a GUC the new major
removed fails only its own statement (logged), never the boot; GUCs the
image itself manages (archiving/recovery machinery, connection paths, SSL
file paths) are never re-applied, and neither are the preload GUCs
(`shared_preload_libraries` & co.) or `dynamic_library_path`: `ALTER SYSTEM`
validates those only syntactically — the libraries load at postmaster or
connection start — so re-applying a value naming a library the new major's
image doesn't ship would pass the statement and then refuse every subsequent
boot, the exact failure not carrying the file exists to avoid (they stay in
the stash for manual review, and the image manages `pg_stat_statements` and
`pgaudit` preloading itself). A statement the server *rejects* still counts as a
verdict; only settings that never reached the server (connection lost
mid-restore, psql exit 2) keep the flag for a retry on the next boot.
`postgresql.conf` itself is initdb + entrypoint output, not a user surface,
so only its stash remains as reference.

#### Disk reclaim and rollback window

The pre-upgrade cluster is kept at `${PGDATA}.old-<from>` as the rollback
body. Because `pg_upgrade --link` hardlinks data files, that directory pins
every pre-upgrade inode — space freed in the upgraded database is not
returned to the volume while it exists. Once the upgrade is confirmed (the
upgraded database up and answering past a grace period, default 24 h from
the marker's `completedAt`; `UPGRADE_OLD_DIR_RETENTION_SECONDS` overrides),
`wrapper.sh` removes it in the background and stamps `oldDataDirRemovedAt`
in the marker. Until then it is the instant-rollback path; after that,
rollback means restoring the pre-upgrade backup.

Manual rollback is not a plain rename: pg_upgrade disables the old cluster
by renaming its `global/pg_control` to `.old` before linking, specifically
so it can't be started by accident while its files are shared via hardlinks
with the new cluster — restoring it means restoring that file too, not just
moving the directory back to `$PGDATA`. And if the job ever refuses because
a leftover `${PGDATA}.old-<from>` is already there, don't rename it to
another `${PGDATA}.old-*` name to get it out of the way — the background
reclaim above matches that whole glob and would delete it once the grace
period passes; move it outside the prefix entirely.

#### Collation self-heal

`pg_upgrade` preserves index files verbatim, but indexes on collatable
columns (text/varchar btrees) are only valid for the collation library that
built them, and the target image's glibc may differ from whatever built the
source cluster. The marker records `needsReindex: true` on every upgrade and
`wrapper.sh` self-heals it in the background on the next boot — outside the
upgrade window, so the database serves immediately either way:

- Staleness is detected **per collation** (no supported PostgreSQL tracks it
  per index: PG13 added `pg_depend.refobjversion`, PG14 reverted it): the
  database default's `datcollversion` and each named collation's
  `collversion` against their `*_actual_version()`.
- The recorded stamps can't always be trusted, and where they can't the
  suspect set is **widened instead of compared**: pg_upgrade from a pre-15
  source has no `datcollversion` to carry, so the new database is stamped
  with the *current* library's version and "not stale" there means nothing —
  every collation-dependent index is treated as suspect. And initdb-created
  (predefined) collations are re-stamped current by the new cluster's initdb
  even from 15+ sources — pg_dump only carries user-created ones — so their
  staleness is inferred per *provider*: any preserved stamp (the database
  default's, or a user-created collation's) proving that library changed
  marks every predefined collation of that provider suspect too. The one
  undetectable residue: a 15+ upgrade where a provider's library changed but
  no preserved stamp of that provider exists anywhere *and* an index uses
  only its predefined collations.
- Only the indexes depending on a suspect collation are rebuilt, with
  `REINDEX INDEX CONCURRENTLY` — except indexes backing exclusion
  constraints, which PostgreSQL refuses to rebuild concurrently and are
  rare enough to take the short non-concurrent lock instead. System
  catalogs are excluded (they cannot be reindexed concurrently and ship on
  C-locale name columns), as are other sessions' `pg_temp` schemas;
  partitioned parents are skipped in favor of their leaves (a parent
  rebuild would redo every leaf a second time). Leftover invalid `*_ccnew`
  indexes from an interrupted attempt are dropped first.
- The version stamps are refreshed only **after** the rebuilds succeed —
  never the reverse. While `needsReindex` is up, the boot-time blind
  collation-version refresh stands down (refreshing stamps without
  rebuilding would silently declare stale indexes current, which is exactly
  the wart this replaces).
- Same library on both sides (the common case) means an empty stale set and
  the flag clears with zero work; any failure keeps the flag and the next
  boot retries.
- `POST_UPGRADE_REINDEX_DISABLED=1` opts out of the automatic reindex
  entirely: every rebuild **and** every stamp refresh is skipped (refreshing
  without rebuilding would mask the staleness), `needsReindex` stays set,
  and the skip is logged. Default behavior is unchanged when unset.

Scope and caveats for both post-upgrade self-heals (this reindex and the
`ALTER SYSTEM` restore above):

- They act only on markers written by the current upgrade job, which records
  a `stashedAutoConf` field. A legacy marker (no such field) predates the
  self-heal and its flags belong to the dashboard-driven flow — the wrapper
  logs that it found one, skips, and leaves the flags set. Retroactively
  adopting an old marker would replay a months-old `auto.conf` stash over
  re-tuning done since, and (for ≥15 sources) trust collation stamps the old
  boot-time blind refresh already overwrote.
- "No operator in the loop" is a property of this **standalone** image:
  postgres-ha cluster members boot a different image without these forks,
  so on HA volumes the flags never self-clear and the dashboard-driven flow
  resolves them.
- The marker-driven self-heal covers upgrades. A plain image rebuild that
  ships a newer glibc/ICU **without** a major upgrade leaves no marker; that
  case is handled by the boot-time check below, which shares the same
  detect → rebuild → refresh machinery.

#### Collation drift at boot

On every boot (PG13+), once the database is out of recovery, `wrapper.sh`
compares every database's recorded collation versions with what the image's
libraries actually provide: the database default's `datcollversion` (PG15+)
and every named libc/ICU collation's `collversion` (PG13+). Current stamps
everywhere — the common case — cost a few catalog reads and no writes
(`collation-refresh: collation versions current in every database; nothing to do`).

A mismatch means the collation library changed under the volume: a same-tag
image rebuild on a newer Debian, a glibc/ICU security update, or a
bookworm-era backup restored onto a trixie image. The wrapper then:

- logs the mismatch per database (recorded vs. provided version),
- rebuilds every index that depends on a changed collation — the database
  default, any stale named collation, and (when any stamp of a provider
  proves that library changed) every predefined collation of that provider —
  with `REINDEX INDEX CONCURRENTLY`, one log line per index, falling back to
  a plain `REINDEX` only for exclusion-constraint indexes,
- refreshes that database's version stamps (`ALTER COLLATION … REFRESH
  VERSION`, `ALTER DATABASE … REFRESH COLLATION VERSION`) **only after every
  rebuild in it succeeded**.

If any rebuild fails, that database's stamps are left stale on purpose:
PostgreSQL keeps warning on every connection, the wrapper logs a WARNING
naming the count, and the next boot retries. The stale stamps are the
pending-work flag, so the process is idempotent across restarts and needs no
marker on the volume. C/POSIX collations are never versioned and never
rebuilt.

History: before this check existed, the boot-time refresh ran `ALTER DATABASE
… REFRESH COLLATION VERSION` **without** reindexing, so a same-tag rebuild
that moved the base from bookworm (glibc 2.36) to trixie (glibc 2.41)
silenced the warning and left the indexes invalid (incident of 2026-08-29).
A volume that went through that refresh still has its named libc collation
rows stamped with the old glibc — the old code never refreshed those — and
the provider inference above treats that as proof the library changed, so
such a volume is rebuilt on its first boot with the current wrapper. A
volume whose named stamps were *also* refreshed by hand leaves no evidence
and needs a one-off `REINDEX DATABASE`.

### Archive re-anchoring

`pg_upgrade` initdb's the target, so an upgraded service comes back with a new
`system_identifier` and a new `PG_VERSION` — a different cluster as far as
pgBackRest is concerned. Archiving has to follow it to
`${WAL_ARCHIVE_PATH}/cluster-<new_sysid>`: the previous prefix records the old
system id in its `archive.info`, so every `archive-push` against it fails and
`stanza-create` refuses the mismatch outright.

On every boot `wrapper.sh` compares `.pgbackrest_repo_anchor` against the
cluster on disk. On a mismatch in either component, and only when
`WAL_ARCHIVE_BUCKET` is set, it moves archiving before Postgres starts: flip the
repo-path marker to the new cluster's prefix, drop the old path's async spool
statuses (a stale `.ok` would make pgBackRest skip an upload the new path never
received), reset the backup-watcher state so a full lands immediately at the new
prefix, and `stanza-create` there. No epoch suffix is needed — a fresh system
identifier makes the path collision-free and deterministic, so an interrupted
attempt recomputes the same target. The previous cluster's archive is untouched
and stays restorable as its own history in the bucket.

Detection is the fingerprint, never the upgrade marker: the marker is
removed from consideration eventually, and detection must not depend on it.
To be precise about scope: a **PITR restore cannot trip this check** —
`pgbackrest restore` copies the source's data files, so the
`system_identifier` is preserved and the restored `$PGDATA` carries the
source's repo-path marker *and* its matching anchor. (Restored forks get
their own bucket via `WAL_ARCHIVE_*`, which is what keeps them off the
source's prefix; the anchor plays no part.) The upgrade job's directory
swap likewise promotes a freshly initdb'd data directory, so today's
in-place route derives the path fresh rather than exercising the re-anchor.
The re-anchor is therefore **defense in depth for routes that don't exist
yet**: any upgrade path that carries `$PGDATA`'s pgbackrest files forward
across a re-identification (a dump/restore fallback for the legacy
PGDATA-at-the-volume-root layout, a future restore flavor that rewrites
identity). Nothing here can fail the boot — an incomplete re-anchor is
logged loudly and retried by the backup watcher, because a database that is
up with degraded archiving beats one that refuses to start.

A product consequence of per-cluster paths, accepted deliberately: **the
PITR window restarts at a major upgrade.** Archiving moves to the new
cluster's prefix and an immediate full backup re-anchors the window there;
the old prefix stays in the bucket as a browsable, restorable history of
the pre-upgrade cluster, but nothing expires it — its retention was driven
by `pgbackrest expire` runs that now happen on the new prefix only. Adding
expiry/cleanup for orphaned `cluster-*` prefixes (after a safety window) is
an open follow-up on the Railway side; the image does
not delete archive data.

There's also a small tail gap at the old prefix specifically: WAL written
between the old cluster's last successful archive push and the upgrade
never reaches the old prefix (the upgrade job's own quiesce step archives
nothing new — see `ensure_clean_shutdown`'s docblock). The pre-upgrade
backup this feature always takes is what covers that point, not the old
archive.

Tests: `./test/e2e-upgrade.sh` (add `FROM_VERSION=14 TO_VERSION=17` to cover a
pre-16 source, where pg_upgrade's `reg*`/`aclitem` checks fire). CI runs the
harness on 16→17 and 17→18 — the latter pins the initdb data-checksums
default flip in 18, which needs explicit parity flags. The re-anchor
tests need a bucket, so they live in the archive harness instead:
`./test/e2e.sh t_upgrade_archive_reanchors_to_new_cluster_path
t_reanchor_stale_marker_after_upgrade t_reanchor_backfills_missing_anchor`.
