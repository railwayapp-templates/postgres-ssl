#!/bin/bash
# pgbackrest-archive-push-wrapper.sh — invoked by Postgres as archive_command.
#
# Wraps `pgbackrest archive-push` so that any kind of archive failure (hard
# repo error, stuck async worker, anything else) cannot fill disk and halt
# Postgres. When pgbackrest fails AND pg_wal/ + pgbackrest-spool/ combined
# have grown past a threshold (WAL_DROP_THRESHOLD_MB; sized by wrapper.sh's
# compute_volume_thresholds to min(5 GiB, ~50% of volume) with operator
# override via this env var), the wrapper returns success to Postgres
# anyway. Postgres recycles the WAL segment as if archiving were disabled.
# The PITR window gets a coverage gap from this segment forward; below the
# threshold pg_stat_archiver.failed_count climbs normally and the dashboard
# surfaces "PITR broken — fix archiving config", so the underlying issue
# (bad creds, deleted bucket, expired keys, …) gets fixed before the
# threshold trips and the failure signal disappears.
#
# Special case: if the bucket actively does not exist (S3 NoSuchBucket error)
# or its credentials were revoked (InvalidAccessKeyId), there is no recovery
# without operator action — retrying is pointless and letting WAL accumulate
# up to the threshold wastes disk. In that case the wrapper drops immediately
# (returns 0) regardless of pg_wal size.
#
# The env var name avoids the PGBACKREST_* prefix on purpose: pgBackRest
# treats every PGBACKREST_* variable as a config option and warns about
# unknown names on every invocation. WAL_DROP_THRESHOLD_MB sits outside
# that namespace so it doesn't pollute logs.
#
# WAL_DROP_THRESHOLD_MB matches pgBackRest's own archive-push-queue-max
# (also ≤5 GiB, same volume-proportional sizing — see wrapper.sh), and the
# two are checked as ONE combined budget (pg_wal + spool, not each
# independently), rather than the pre-2026-07-01 design of two INDEPENDENT
# thresholds. Before that date this threshold was 10x smaller (≤500 MiB) on
# the theory that anything reaching this wrapper's non-zero-exit path was a
# hard, unrecoverable failure (bad creds, deleted bucket) not worth holding
# disk for — but that's wrong for transient S3-side errors (500s, timeouts,
# connection resets), which is exactly what pgBackRest's own
# archive-push-queue-max spool is designed to absorb generously, "most
# segments eventually get pushed" once the outage clears. Those errors also
# return non-zero from pgbackrest's foreground and used to trip this
# threshold 10x sooner than the spool's own budget, silently truncating the
# PITR window during an outage the spool could otherwise have ridden out.
# Simply raising this threshold to match the spool's without combining them
# would have let the two accumulate independently — up to ~2x the intended
# on-disk budget when both pg_wal (foreground copy-to-spool failing) and the
# spool (foreground succeeding, background upload stalled) fill up at once.
# Summing them means the combined WAL-related footprint during any outage
# — transient or hard — never exceeds the single configured budget. Only
# the two explicit no-recovery-possible errors above bypass it and drop
# immediately.
#
# Below the threshold the wrapper surfaces pgbackrest's failure to Postgres
# normally, so transient errors retry on the next archive_timeout instead
# of being silently dropped.
#
# Cost of the two `du -sb` calls here: only fires when archive-push fails.
# Under normal operation pgbackrest succeeds in async mode (segment written
# to spool, returns in milliseconds) and the wrapper exits before either du
# runs. When pgbackrest IS failing, archive_command retries on every WAL
# switch (default archive_timeout=60s) — and pg_wal has by definition
# stopped being recycled, so it's a few dozen segments at most; the spool is
# bounded by the same threshold. A directory traversal of a few dozen small
# files every minute, twice, is the cheapest thing happening on this host
# while S3 is unreachable. Not worth caching.

set -u

WAL_FILE="${1:-}"
if [ -z "$WAL_FILE" ]; then
  echo "pgbackrest-wrapper: missing WAL file argument" >&2
  exit 1
fi

PGDATA="${PGDATA:-/var/lib/postgresql/data}"

# Defensive gate: if WAL_ARCHIVE_BUCKET is unset or empty at the time
# archive_command fires, archiving is not configured for this service.
# The normal path is wrapper.sh's clear_pgbackrest_state_if_disabled
# removing $PGDATA/conf.d/pgbackrest.conf so postgres never picks up
# archive_command in the first place — but a redeploy that didn't run,
# pinning to an older postgres-ssl tag that predates the cleanup, or a
# leftover ALTER SYSTEM SET archive_command in postgresql.auto.conf can
# all leak the archive_command setting onto a postgres that has no
# bucket. Surfacing pgbackrest's FileMissingError (exit 103) to Postgres
# in that state produces tens of thousands of "archive_command failed"
# lines a day for a service whose PITR is intentionally off. Return 0
# so pg_wal recycles; the log line below is the only signal admins need
# to clear the stale config (redeploy, or unset archive_command).
if [ -z "${WAL_ARCHIVE_BUCKET:-}" ]; then
  echo "pgbackrest-wrapper: WAL_ARCHIVE_BUCKET is unset; archive_command should not be installed. Dropping ${WAL_FILE} to keep Postgres up — redeploy the service so wrapper.sh can clean up the stale conf, or update the source image if a redeploy doesn't fix it." >&2
  exit 0
fi

PGWAL_THRESHOLD_MB="${WAL_DROP_THRESHOLD_MB:-5120}"
# A malformed numeric knob must never degrade silently: bash arithmetic
# evaluates non-numeric strings to 0, and a 0 threshold here means "drop
# WAL on ANY archive failure" — a typo like 5gb would silently truncate
# PITR. But refusing to run is worse: this script IS archive_command, so an
# exit here fails every invocation forever, Postgres retains WAL, and the
# disk fills with the anti-disk-fill escape hatch disabled. Log loudly and
# fall back to the same volume-proportional threshold wrapper.sh's
# compute_volume_thresholds would have exported absent the override —
# min(5 GiB, ~50% of volume), floor 128 MiB; 5 GiB when the volume size is
# unreadable. Archiving keeps working; only the destructive drop stays
# gated, on a sane threshold.
case "$PGWAL_THRESHOLD_MB" in
  ''|*[!0-9]*)
    FALLBACK_THRESHOLD_MB=5120
    VOLUME_TOTAL_KIB=$(df -Pk "${RAILWAY_VOLUME_MOUNT_PATH:-/var/lib/postgresql/data}" 2>/dev/null | awk 'NR==2 { print $2 }')
    case "$VOLUME_TOTAL_KIB" in
      ''|*[!0-9]*) : ;;
      *)
        FALLBACK_THRESHOLD_MB=$(( VOLUME_TOTAL_KIB / 1024 / 2 ))
        [ "$FALLBACK_THRESHOLD_MB" -gt 5120 ] && FALLBACK_THRESHOLD_MB=5120
        [ "$FALLBACK_THRESHOLD_MB" -lt 128 ] && FALLBACK_THRESHOLD_MB=128
        ;;
    esac
    echo "pgbackrest-wrapper: WAL_DROP_THRESHOLD_MB='${WAL_DROP_THRESHOLD_MB}' is not a non-negative integer; using the computed default ${FALLBACK_THRESHOLD_MB} MiB instead (bash arithmetic would evaluate it as 0 and drop WAL on any failure; refusing to run would fail every archive_command and fill the disk)" >&2
    PGWAL_THRESHOLD_MB="$FALLBACK_THRESHOLD_MB"
    ;;
esac
PGWAL_THRESHOLD_BYTES=$(( PGWAL_THRESHOLD_MB * 1024 * 1024 ))

# Per-cluster repo-path: read the marker written by pgbackrest-init.sh /
# wrapper.sh's bootstrap subshell. Without this, every archive-push would
# go to the ${WAL_ARCHIVE_PATH} root and a wipe-and-reuse-bucket scenario
# would collide on stanza identity. With it, archive-push targets
# ${WAL_ARCHIVE_PATH}/cluster-<sysid> and post-wipe clusters get their own
# sub-prefix instead of trying to overwrite the predecessor's repo.
#
# A marker pgBackRest can never accept (not beginning with `/`, empty,
# multi-line — same check as wrapper.sh's pgbackrest_repo_path_is_usable) is
# not exported: it would fail this push at option parsing. wrapper.sh
# re-derives such a marker at boot, and rewrites pgbackrest.conf's repo1-path
# with it, so falling back to the conf is falling back to the repaired path.
if [ -f "$PGDATA/.pgbackrest_repo_path" ]; then
  MARKER_REPO_PATH=$(cat "$PGDATA/.pgbackrest_repo_path" 2>/dev/null || true)
  case "$MARKER_REPO_PATH" in
    *$'\n'*|*$'\r'*) MARKER_REPO_PATH_USABLE=0 ;;
    /*) MARKER_REPO_PATH_USABLE=1 ;;
    *) MARKER_REPO_PATH_USABLE=0 ;;
  esac
  if [ "$MARKER_REPO_PATH_USABLE" = "1" ]; then
    PGBACKREST_REPO1_PATH="$MARKER_REPO_PATH"
    export PGBACKREST_REPO1_PATH
  else
    echo "pgbackrest-wrapper: repo-path marker holds \"${MARKER_REPO_PATH}\", which pgBackRest can never use; not exporting it (pgbackrest.conf's repo1-path applies)" >&2
  fi
fi

# pgBackRest 2.58 rejects --repo on archive-push (it pushes to whatever
# repos are configured). Multi-repo scoping for forks is enforced upstream
# by ensuring repo2 is dropped from the rendered config post-promote, not
# at the archive-push call site.
pgb_out=$(pgbackrest --stanza=main archive-push "$WAL_FILE" 2>&1)
PGB_RC=$?
[ -n "$pgb_out" ] && printf '%s\n' "$pgb_out" >&2
if [ "$PGB_RC" -eq 0 ]; then
  # pgBackRest's own archive-push-queue-max drop also returns 0: it discards
  # the queued segments, reports each as archived, and says so only in a
  # warning ("dropped WAL file '<segment>' because archive queue exceeded
  # <size>"). The WAL is gone from the PITR chain exactly as in the drops
  # below, so leave the same signal for pgbackrest-backup-watcher.sh.
  case "$pgb_out" in
    *"dropped WAL file"*"archive queue exceeded"*)
      touch "$PGDATA/.pgbackrest_gap_pending" 2>/dev/null || true
      ;;
  esac
  exit 0
fi

# In async mode the foreground output above is brief (just "command begin").
# The async worker writes the real error (HTTP response, S3 error code, etc.)
# to a spool status file. Print it so the actual failure reason appears in
# deployment logs instead of being invisible.
WAL_BASENAME=$(basename "$WAL_FILE")
SPOOL_ERR="${PGDATA}/pgbackrest-spool/archive/main/out/${WAL_BASENAME}.error"
if [ -f "$SPOOL_ERR" ]; then
  printf 'pgbackrest-wrapper: async spool error for %s (rc=%s):\n' "$WAL_BASENAME" "$PGB_RC" >&2
  cat "$SPOOL_ERR" >&2
fi

# Bucket deleted: when the bucket no longer exists Tigris returns NoSuchBucket
# on read paths, but validates credentials before checking bucket existence on
# write paths (archive-push is a PUT). Railway revokes the bucket credentials
# when the bucket is deleted, so in practice pgBackRest sees InvalidAccessKeyId
# on the PUT. Both errors mean no recovery without operator action — drop
# immediately rather than accumulating WAL up to the threshold. The async
# spool's .error file carries the same verdicts in async mode, where the
# foreground output does not — grep both.
if { printf '%s\n' "$pgb_out"; [ -f "$SPOOL_ERR" ] && cat "$SPOOL_ERR"; } \
  | grep -qE 'NoSuchBucket|InvalidAccessKeyId|SignatureDoesNotMatch'; then
  echo "pgbackrest-wrapper: bucket gone or credentials revoked/rotated (NoSuchBucket, InvalidAccessKeyId or SignatureDoesNotMatch); dropping ${WAL_FILE} immediately. Point-in-time recovery now has a gap from $(date -u +%Y-%m-%dT%H:%M:%SZ)." >&2
  touch "$PGDATA/.pgbackrest_gap_pending" 2>/dev/null || true
  exit 0
fi

# Free-space backstop (2026-10-22 incident): WAL_DROP_THRESHOLD_MB is sized from
# the volume's TOTAL size (min 5 GiB, 50% of volume), not from what is actually
# free. On a volume where the database already occupies most of the space the
# disk fills long before pg_wal+spool reach that threshold, and Postgres crashes
# with "No space left on device" — which is what took 65 services down when the
# archive bucket credentials were rotated. Whatever the threshold says, once the
# data filesystem has less than max(256 MiB, 10% of its size) free and
# archive-push is failing, drop the segment so Postgres can recycle it.
FS_FREE_KIB=$(df -Pk "$PGDATA" 2>/dev/null | awk 'NR==2 {print $4}')
FS_TOTAL_KIB=$(df -Pk "$PGDATA" 2>/dev/null | awk 'NR==2 {print $2}')
case "${FS_FREE_KIB:-}${FS_TOTAL_KIB:-}" in
  ''|*[!0-9]*) ;;
  *)
    FS_FLOOR_KIB=$(( FS_TOTAL_KIB / 10 ))
    [ "$FS_FLOOR_KIB" -lt 262144 ] && FS_FLOOR_KIB=262144
    if [ "$FS_FREE_KIB" -lt "$FS_FLOOR_KIB" ]; then
      echo "pgbackrest-wrapper: data volume has $(( FS_FREE_KIB / 1024 )) MiB free (floor $(( FS_FLOOR_KIB / 1024 )) MiB) and archive-push is failing; dropping ${WAL_FILE} to keep Postgres up. Point-in-time recovery now has a gap from $(date -u +%Y-%m-%dT%H:%M:%SZ)." >&2
      touch "$PGDATA/.pgbackrest_gap_pending" 2>/dev/null || true
      exit 0
    fi
    ;;
esac

PGWAL_BYTES=$(du -sb "$PGDATA/pg_wal" 2>/dev/null | awk '{print $1}')
if [ -z "${PGWAL_BYTES:-}" ]; then
  exit "$PGB_RC"
fi

# Shared budget: pg_wal/ and pgbackrest-spool/ are two separate directories
# both holding WAL bytes that haven't reached S3, so they must count against
# the SAME threshold, not each get their own. Without this, a stall could
# hold WAL_DROP_THRESHOLD_MB in pg_wal (foreground copy-to-spool failing)
# AND archive-push-queue-max in the spool (foreground succeeding, background
# upload stalled) at the same time — up to ~2x the intended budget on disk.
SPOOL_BYTES=$(du -sb "$PGDATA/pgbackrest-spool" 2>/dev/null | awk '{print $1}')
: "${SPOOL_BYTES:=0}"
TOTAL_BYTES=$(( PGWAL_BYTES + SPOOL_BYTES ))

if [ "$TOTAL_BYTES" -ge "$PGWAL_THRESHOLD_BYTES" ]; then
  PGWAL_MB=$(( PGWAL_BYTES / 1024 / 1024 ))
  SPOOL_MB=$(( SPOOL_BYTES / 1024 / 1024 ))
  echo "pgbackrest-wrapper: pg_wal+spool at ${PGWAL_MB}+${SPOOL_MB} MiB (threshold ${PGWAL_THRESHOLD_MB} MiB combined) and archive-push failing; dropping ${WAL_FILE} to keep Postgres up. Point-in-time recovery now has a gap from $(date -u +%Y-%m-%dT%H:%M:%SZ)." >&2
  # Signal to pgbackrest-backup-watcher.sh that a gap was just created. The
  # watcher takes a fresh full backup once archiving recovers, sealing the
  # gap forward (the dropped segment itself is unrestorable, as before).
  touch "$PGDATA/.pgbackrest_gap_pending" 2>/dev/null || true
  exit 0
fi

exit "$PGB_RC"
