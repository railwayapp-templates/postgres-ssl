#!/usr/bin/env bash
# test/e2e-upgrade.sh — end-to-end test harness for the in-place major
# upgrade job (Dockerfile.upgrade + upgrade-job.sh) and the runtime
# wrapper's major-version guards.
#
# Builds the runtime images for FROM and TO majors (default 16 -> 17,
# override with FROM_VERSION/TO_VERSION) plus the dual-binary job image,
# then walks every assertion in sequence. Each assertion is a `t_*`
# function; failure dumps the relevant container logs. Final exit code is
# the count of failed tests.
#
# Run: ./test/e2e-upgrade.sh
# Or:  FROM_VERSION=15 TO_VERSION=17 ./test/e2e-upgrade.sh
# Or:  ./test/e2e-upgrade.sh t_upgrade_happy_path t_upgrade_idempotent
#
# Designed for a single-host docker daemon. Volumes are scoped per test.

set -uo pipefail

FROM_VERSION="${FROM_VERSION:-16}"
TO_VERSION="${TO_VERSION:-17}"
FROM_IMAGE="postgres-ssl-e2e:${FROM_VERSION}"
TO_IMAGE="postgres-ssl-e2e:${TO_VERSION}"
JOB_IMAGE="postgres-upgrade-e2e:${FROM_VERSION}-${TO_VERSION}"

# The chained-upgrade test (FROM -> TO -> TO+1 on one volume) needs a third
# major; it self-skips when no Dockerfile exists for it.
CHAIN_VERSION="$((TO_VERSION + 1))"
CHAIN_IMAGE="postgres-ssl-e2e:${CHAIN_VERSION}"
CHAIN_JOB_IMAGE="postgres-upgrade-e2e:${TO_VERSION}-${CHAIN_VERSION}"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PGDATA_IN_VOLUME="/var/lib/postgresql/data/pgdata"
MARKER_PATH="/var/lib/postgresql/data/.railway-major-upgrade.json"
# Docker network for the remote-client tests: the default bridge has no name
# resolution, a user-defined one does.
E2E_NET="upg-e2e-net"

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

fail_dump() {
  local label="$1"; shift
  echo "${R}--- failure detail (${label}) ---${N}" >&2
  for c in "$@"; do
    if docker ps -a --format '{{.Names}}' | grep "^${c}$" >/dev/null; then
      echo "${R}--- docker logs ${c} (last 60) ---${N}" >&2
      docker logs --tail 60 "$c" 2>&1 | sed 's/^/    /' >&2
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
  echo "  actual (tail):       $(echo "$haystack" | tail -5)"
  echo "  msg:                 $msg"
  return 1
}

assert_not_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if ! echo "$haystack" | grep -F -- "$needle" >/dev/null; then return 0; fi
  echo "  expected NOT to contain: $needle"
  echo "  msg:                     $msg"
  return 1
}

# ----- environment management ------------------------------------------------
# Always build. The scripts under test (wrapper.sh, upgrade-job.sh) are
# COPY'd into these images, so an existence check would silently test a stale
# copy of the very code being changed. Docker's layer cache makes the repeat
# build cheap — only the COPY layers re-run.
ensure_images() {
  for pair in "$FROM_VERSION:$FROM_IMAGE" "$TO_VERSION:$TO_IMAGE"; do
    local ver="${pair%%:*}" img="${pair#*:}"
    log "building runtime image $img"
    docker build -q -f "$REPO_ROOT/Dockerfile.${ver}" -t "$img" "$REPO_ROOT" >/dev/null || exit 1
  done
  log "building job image $JOB_IMAGE"
  docker build -q -f "$REPO_ROOT/Dockerfile.upgrade" \
    --build-arg "FROM_VERSION=$FROM_VERSION" --build-arg "TO_VERSION=$TO_VERSION" \
    -t "$JOB_IMAGE" "$REPO_ROOT" >/dev/null || exit 1
  docker network inspect "$E2E_NET" >/dev/null 2>&1 || docker network create "$E2E_NET" >/dev/null
}

# Built lazily by the chained-upgrade test only — a TO -> TO+1 job image is
# a full apt-install build, not worth paying when the test self-skips.
ensure_chain_images() {
  [ -f "$REPO_ROOT/Dockerfile.${CHAIN_VERSION}" ] || return 1
  log "building runtime image $CHAIN_IMAGE"
  docker build -q -f "$REPO_ROOT/Dockerfile.${CHAIN_VERSION}" -t "$CHAIN_IMAGE" "$REPO_ROOT" >/dev/null || return 1
  log "building job image $CHAIN_JOB_IMAGE"
  docker build -q -f "$REPO_ROOT/Dockerfile.upgrade" \
    --build-arg "FROM_VERSION=$TO_VERSION" --build-arg "TO_VERSION=$CHAIN_VERSION" \
    -t "$CHAIN_JOB_IMAGE" "$REPO_ROOT" >/dev/null || return 1
}

# Run a shell snippet against a (stopped) volume, via the job image.
in_volume() {
  local vol="$1" snippet="$2"
  docker run --rm --label postgres-upgrade-e2e=1 \
    -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$JOB_IMAGE" -c "$snippet"
}

# psql from a SECOND container over the docker network — a remote client, so
# it exercises pg_hba's `host all all all` rule rather than the loopback
# lines that make localhost-only tests blind to remote-auth regressions.
remote_psql() {
  local host="$1" sql="$2"
  docker run --rm --network "$E2E_NET" --label postgres-upgrade-e2e=1 \
    -e PGPASSWORD=test --entrypoint psql "$FROM_IMAGE" \
    -h "$host" -U postgres -d postgres -tAc "$sql" 2>&1
}

# Removing a container is asynchronous enough that the next `docker volume rm`
# can still see the volume as in-use. Wait for the name to actually disappear
# before returning, so callers can rely on the volume being free.
remove_container() {
  local name="$1" deadline=$(($(date +%s) + 30))
  docker rm -f "$name" >/dev/null 2>&1
  while [ "$(date +%s)" -lt "$deadline" ]; do
    docker ps -a --format '{{.Names}}' | grep -x "$name" >/dev/null || return 0
    sleep 1
  done
  echo "  container $name did not go away"
  return 1
}

# A volume that a dying container still holds fails to delete — and with the
# failure swallowed, the "fresh" volume silently carries the previous test's
# data (or its still-terminating postgres). Retry until the delete really
# succeeds, and fail the test rather than proceed on a dirty volume.
fresh_volume() {
  local vol="$1" deadline=$(($(date +%s) + 60))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if ! docker volume inspect "$vol" >/dev/null 2>&1; then
      docker volume create "$vol" >/dev/null
      return 0
    fi
    docker volume rm "$vol" >/dev/null 2>&1
    sleep 1
  done
  echo "  could not free volume $vol (still in use)"
  return 1
}

# Start a runtime postgres container on a volume. Extra docker args pass
# through after name+vol+image.
#
# Container names are reused across tests, so a leftover container of the same
# name must be removed first and the run must FAIL LOUDLY otherwise: a swallowed
# name conflict leaves the old container (on the old volume) answering, and every
# later psql in the test silently seeds or asserts against the wrong database.
run_pg() {
  local name="$1" vol="$2" image="$3"; shift 3
  remove_container "$name" || return 1
  if ! docker run -d --name "$name" --label postgres-upgrade-e2e=1 \
    -e "POSTGRES_PASSWORD=test" \
    -e "PGDATA=$PGDATA_IN_VOLUME" \
    "$@" \
    -v "$vol:/var/lib/postgresql/data" \
    "$image" >/dev/null; then
    echo "  docker run failed for container $name on volume $vol"
    return 1
  fi
}

# Waits for the FINAL server, never the temporary one docker-entrypoint runs
# during initdb to execute the init scripts. That temp server logs its own
# "ready to accept connections" and then shuts down, so both pg_isready on the
# unix socket and a log grep will happily match it — and a seed issued then dies
# with "the database system is shutting down". The discriminator is TCP: the
# temp server is started with listen_addresses='' and has no TCP listener, so a
# TCP-ready answer can only come from the real one.
wait_for_pg() {
  local container="$1" deadline=$(($(date +%s) + 120))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if docker exec "$container" pg_isready -q -h 127.0.0.1 -p 5432 -U postgres 2>/dev/null; then
      return 0
    fi
    if [ "$(docker inspect -f '{{.State.Status}}' "$container" 2>/dev/null)" = "exited" ]; then
      return 1
    fi
    sleep 1
  done
  return 1
}

psql_in() {
  local container="$1" sql="$2"
  docker exec "$container" psql -U postgres -tAc "$sql" 2>&1
}

# Same, but fails the test when postgres reports an error. Setup steps must
# never be silently swallowed — a seed that didn't run turns into a confusing
# "relation does not exist" three assertions later.
psql_must() {
  local container="$1" sql="$2" out
  out="$(psql_in "$container" "$sql")"
  if echo "$out" | grep -E "^(ERROR|FATAL|psql: error)" >/dev/null; then
    echo "  psql failed: $sql"
    echo "  output: $out"
    fail_dump "psql:$container" "$container"
    return 1
  fi
}

# Clean stop: shut postgres down through pg_ctl so pg_control records
# "shut down". `docker stop` alone is NOT clean on this image — bash as PID 1
# never forwards SIGTERM, so postgres is SIGKILLed after the grace period and
# leaves an unclean cluster plus a stale postmaster.pid (see kill_pg, which
# exercises that path deliberately).
stop_pg() {
  local name="$1"
  docker exec "$name" gosu postgres pg_ctl -D "$PGDATA_IN_VOLUME" -w -t 60 -m fast stop >/dev/null 2>&1
  docker stop -t 30 "$name" >/dev/null 2>&1
  remove_container "$name"
}

# Ungraceful stop: what the platform actually does when a deployment is
# stopped (and what any crash looks like) — unreplayed WAL, cluster state
# "in production", stale postmaster.pid.
kill_pg() {
  local name="$1"
  docker kill -s KILL "$name" >/dev/null 2>&1
  remove_container "$name"
}

# Run the upgrade job in a given mode on a volume; captures combined output.
# Sets JOB_OUT and JOB_RC.
run_job() {
  local vol="$1" mode="${2:-upgrade}"
  shift 2 2>/dev/null || true
  # Trailing args are extra docker-run options (e.g. -e OVERRIDE=x),
  # inserted before the image like any docker option must be.
  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" \
    "$@" \
    -v "$vol:/var/lib/postgresql/data" \
    "$JOB_IMAGE" "$mode" 2>&1)
  JOB_RC=$?
}

# Boot a runtime image on a volume and expect the wrapper to REFUSE (exit
# nonzero) with a message containing $3. Sets BOOT_OUT.
expect_boot_refusal() {
  local vol="$1" image="$2" needle="$3"
  local name="refusal-$RANDOM"
  docker run -d --name "$name" --label postgres-upgrade-e2e=1 \
    -e "POSTGRES_PASSWORD=test" -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" "$image" >/dev/null
  local deadline=$(($(date +%s) + 30)) status="running"
  while [ "$(date +%s)" -lt "$deadline" ]; do
    status="$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null)"
    [ "$status" = "exited" ] && break
    sleep 1
  done
  BOOT_OUT=$(docker logs "$name" 2>&1)
  local exit_code
  exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$name" 2>/dev/null)
  remove_container "$name"
  if [ "$status" != "exited" ] || [ "$exit_code" = "0" ]; then
    echo "  expected the container to exit nonzero (status=$status exit=$exit_code)"
    return 1
  fi
  assert_contains "$BOOT_OUT" "$needle" "refusal message"
}

# Seed a FROM-major cluster with recognizable data, then stop it cleanly.
# Leaves the volume ready for the job. $2 optional extra SQL.
seed_from_cluster() {
  local vol="$1" extra_sql="${2:-}"
  fresh_volume "$vol" || return 1
  run_pg seed-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg seed-pg || { fail_dump seed seed-pg; return 1; }
  psql_must seed-pg "CREATE TABLE upgrade_canary (id serial PRIMARY KEY, body text)" || return 1
  psql_must seed-pg "INSERT INTO upgrade_canary (body) SELECT 'row-' || g FROM generate_series(1, 1000) g" || return 1
  psql_must seed-pg "CREATE INDEX upgrade_canary_body_idx ON upgrade_canary (body)" || return 1
  psql_must seed-pg "CREATE EXTENSION IF NOT EXISTS vector" || return 1
  psql_must seed-pg "CREATE TABLE embeddings (id int, v vector(3)); INSERT INTO embeddings VALUES (1, '[1,2,3]')" || return 1
  psql_must seed-pg "CREATE EXTENSION IF NOT EXISTS postgis" || return 1
  psql_must seed-pg "CREATE TABLE places (id int, geom geometry(Point, 4326)); INSERT INTO places VALUES (1, ST_SetSRID(ST_MakePoint(-46.63, -23.55), 4326)); CREATE INDEX places_geom_idx ON places USING gist (geom)" || return 1
  if [ -n "$extra_sql" ]; then
    psql_must seed-pg "$extra_sql" || return 1
  fi
  # Prove the seed is durable before handing the volume to the job.
  assert_eq "$(psql_in seed-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "seed persisted" || return 1
  stop_pg seed-pg
}

# Reads one marker field. Uses a plain `.field` and maps jq's "null" to the
# empty string rather than `// empty`, because jq's `//` treats a literal
# `false` as absent — a boolean field read that way comes back empty.
marker_field() {
  local vol="$1" field="$2"
  docker run --rm -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$JOB_IMAGE" \
    -c "jq -r '.$field' $MARKER_PATH 2>/dev/null" | sed 's/^null$//'
}

volume_data_major() {
  local vol="$1"
  docker run --rm -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$JOB_IMAGE" \
    -c "cat $PGDATA_IN_VOLUME/PG_VERSION 2>/dev/null"
}

cleanup_all() {
  # CI sets this so its failure-diagnostics step can still `docker logs` the
  # containers — this trap otherwise removes them before that step runs,
  # making the collection loop dead code. The runner VM is discarded either
  # way, so nothing leaks.
  [ "${E2E_KEEP_CONTAINERS:-0}" = "1" ] && return 0
  docker ps -aq --filter label=postgres-upgrade-e2e=1 | xargs -r docker rm -f >/dev/null 2>&1
  docker volume ls -q | grep '^upg-e2e-' | xargs -r docker volume rm >/dev/null 2>&1
  docker network rm "$E2E_NET" >/dev/null 2>&1
}
trap cleanup_all EXIT

# ----- tests -------------------------------------------------------------------

# Regression: the new wrapper guards must not disturb a vanilla fresh init +
# boot + restart on the FROM major.
t_vanilla_boot() {
  local vol="upg-e2e-vanilla"
  fresh_volume "$vol" || return 1
  run_pg vanilla-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg vanilla-pg || { fail_dump vanilla vanilla-pg; return 1; }
  psql_in vanilla-pg "SELECT 1" | grep 1 >/dev/null || return 1
  docker restart vanilla-pg >/dev/null
  wait_for_pg vanilla-pg || { fail_dump vanilla-restart vanilla-pg; return 1; }
  stop_pg vanilla-pg
}

# check mode on a healthy cluster: exit 0, volume untouched, FROM still boots.
t_check_pass() {
  local vol="upg-e2e-checkpass"
  seed_from_cluster "$vol" || return 1
  run_job "$vol" check
  assert_eq "$JOB_RC" 0 "check mode exit code" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_contains "$JOB_OUT" '"ok":true' "machine-readable result" || return 1
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "data major untouched by check" || return 1
  run_pg checkpass-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg checkpass-pg || { fail_dump checkpass checkpass-pg; return 1; }
  assert_eq "$(psql_in checkpass-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "data intact after check" || return 1
  stop_pg checkpass-pg
}

# A prepared transaction is a version-independent pg_upgrade blocker: check
# exits 1, names it, and the FROM cluster still boots untouched.
#
# Deliberately NOT using reg*/aclitem columns here: pg_upgrade gates those
# checks on the SOURCE major (both fire from 14/15, neither fires from 16+),
# so they make a poor assertion for a harness parameterized over version
# pairs — and that gating is exactly what the dashboard preflight has to
# mirror.
t_check_blocker() {
  local vol="upg-e2e-blocker"
  fresh_volume "$vol" || return 1
  run_pg blocker-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg blocker-pg || { fail_dump blocker blocker-pg; return 1; }
  psql_in blocker-pg "ALTER SYSTEM SET max_prepared_transactions = 10" >/dev/null
  docker restart blocker-pg >/dev/null
  wait_for_pg blocker-pg || { fail_dump blocker-restart blocker-pg; return 1; }
  psql_in blocker-pg "BEGIN; CREATE TABLE prep_canary (x int); PREPARE TRANSACTION 'e2e_blocker_tx'" >/dev/null
  assert_eq "$(psql_in blocker-pg 'SELECT count(*) FROM pg_prepared_xacts')" "1" "prepared transaction staged" || return 1
  stop_pg blocker-pg

  run_job "$vol" check
  assert_eq "$JOB_RC" 1 "check mode exit code with blocker" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_contains "$JOB_OUT" "prepared transaction" "blocker named in output" || return 1

  # Untouched: the old cluster still boots and the blocker is still there.
  run_pg blocker2-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg blocker2-pg || { fail_dump blocker2 blocker2-pg; return 1; }
  assert_eq "$(psql_in blocker2-pg 'SELECT count(*) FROM pg_prepared_xacts')" "1" "cluster untouched by a failed check" || return 1
  psql_in blocker2-pg "ROLLBACK PREPARED 'e2e_blocker_tx'" >/dev/null
  stop_pg blocker2-pg
}

# reg*/aclitem columns never block from a >=16 source (verified for 16→17);
# whether they block from any GIVEN pre-16 source is not a clean rule, and the
# two checks don't even share the same rule with EACH OTHER — verified
# directly by running this suite with FROM_VERSION=14 and FROM_VERSION=15:
# reg* blocks from BOTH 14 and 15; aclitem blocks from 15 but NOT from 14
# (pg_upgrade's own checks evidently depend on what changed across that
# specific pair's span, not on the source major alone — an earlier version of
# this comment claimed 14→15 fired neither, which a real run contradicted for
# reg*). This runs on whichever pre-16 pair the suite is invoked with and
# asserts pg_upgrade agrees with what THAT pair is known to do — it is not a
# general statement about every pre-16 source. This is the same real-world
# gating the dashboard preflight's version check mirrors.
#
# Seeded and checked SEPARATELY, not both columns in one cluster: pg_upgrade
# runs its consistency checks in a fixed sequence and stops at the first
# fatal one, so with both columns present the reg* check (which comes first)
# preempts aclitem's — its message never prints, not because the gating
# didn't fire, but because that check never ran.
t_check_blocker_pre16_types() {
  if [ "$FROM_VERSION" -ge 16 ]; then
    note "skipped: only verified to fire on a pre-16 source (16→17 confirmed clean)"
    return 0
  fi
  local vol="upg-e2e-pre16types"
  seed_from_cluster "$vol" "CREATE TABLE t_regproc (c regproc)" || return 1
  run_job "$vol" check
  assert_eq "$JOB_RC" 1 "check exit code with a reg* blocker" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_contains "$JOB_OUT" "reg* data types" "reg* blocker named" || return 1

  if [ "$FROM_VERSION" -lt 15 ]; then
    note "skipped aclitem sub-case: verified to fire from 15 but NOT from 14"
    return 0
  fi
  local vol2="upg-e2e-pre16types-aclitem"
  seed_from_cluster "$vol2" "CREATE TABLE t_aclitem (c aclitem)" || return 1
  run_job "$vol2" check
  assert_eq "$JOB_RC" 1 "check exit code with an aclitem blocker" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_contains "$JOB_OUT" "aclitem" "aclitem blocker named" || return 1
}

# Wrong source major: a FROM->TO job pointed at a TO-major volume refuses.
t_refuses_wrong_major() {
  local vol="upg-e2e-wrongmajor"
  fresh_volume "$vol" || return 1
  run_pg wrong-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg wrong-pg || { fail_dump wrongmajor wrong-pg; return 1; }
  stop_pg wrong-pg
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 2 "job refuses wrong source major" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "this job upgrades $FROM_VERSION" "message names the majors" || return 1
}

# The platform stops deployments by killing the container, so the job must
# handle an unclean cluster: replay WAL with the old binaries, shut down
# cleanly, then upgrade. Without this, pg_upgrade refuses and every real
# upgrade fails. Committed rows written right before the kill must survive.
t_recovers_unclean_shutdown() {
  local vol="upg-e2e-unclean"
  fresh_volume "$vol" || return 1
  run_pg unclean-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg unclean-pg || { fail_dump unclean unclean-pg; return 1; }
  psql_must unclean-pg "CREATE TABLE unclean_canary (id int)" || return 1
  psql_must unclean-pg "INSERT INTO unclean_canary SELECT generate_series(1, 500)" || return 1
  psql_must unclean-pg "CHECKPOINT" || return 1
  psql_must unclean-pg "INSERT INTO unclean_canary SELECT generate_series(501, 700)" || return 1
  kill_pg unclean-pg

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade after unclean shutdown" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" "replaying WAL" "recovery path was taken" || return 1
  assert_eq "$(marker_field "$vol" phase)" "completed" "marker completed" || return 1

  run_pg unclean2-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg unclean2-pg || { fail_dump unclean2 unclean2-pg; return 1; }
  assert_eq "$(psql_in unclean2-pg 'SELECT count(*) FROM unclean_canary')" "700" "post-checkpoint rows replayed and upgraded" || return 1
  stop_pg unclean2-pg
}

# The quiesce start's failure line must be SELF-DIAGNOSING: die()'s one line
# is the only output that survives into the platform's progress record (the
# job log dies with its container), so a postmaster that DIES during
# recovery must be reported as a crash carrying the server's own last error
# — never the misleading "within Ns" timeout wording — and a fast death
# earns exactly one in-job retry first. Emptying pg_wal makes recovery PANIC
# immediately ("could not locate a valid checkpoint record"): deterministic
# fast death, both attempts.
t_quiesce_crash_reports_server_error() {
  local vol="upg-e2e-quiesce-crash"
  fresh_volume "$vol" || return 1
  run_pg quiesce-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg quiesce-pg || { fail_dump quiesce quiesce-pg; return 1; }
  psql_must quiesce-pg "CREATE TABLE quiesce_canary (id int)" || return 1
  kill_pg quiesce-pg
  in_volume "$vol" "rm -f ${PGDATA_IN_VOLUME}/pg_wal/0*" || return 1

  run_job "$vol" check
  assert_eq "$JOB_RC" 3 "check dies on a crash-dead quiesce" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" "retrying once" "fast death earned one in-job retry" || return 1
  assert_contains "$JOB_OUT" "failed to start for crash recovery" "crash wording, not timeout wording" || return 1
  assert_contains "$JOB_OUT" "last server error:" "server's own error line surfaced in the die() line" || return 1
}


# A second concurrent job on the same volume is refused (activity-retry race).
t_refuses_concurrent_job() {
  local vol="upg-e2e-concurrent"
  seed_from_cluster "$vol" || return 1
  # Hold the lock from a sleeper container, then try a real job.
  docker run -d --name lockholder --label postgres-upgrade-e2e=1 \
    -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$JOB_IMAGE" \
    -c "exec 9>/var/lib/postgresql/data/.railway-volume.lock; flock 9; sleep 60" >/dev/null
  sleep 2
  run_job "$vol" upgrade
  local rc="$JOB_RC" out="$JOB_OUT"
  docker rm -f lockholder >/dev/null 2>&1
  assert_eq "$rc" 2 "second job refused" || { echo "$out" | tail -10; return 1; }
  assert_contains "$out" "holds the upgrade lock" "lock message" || return 1
}

# The rename's transition contract: builds from before it rendezvous on the
# legacy .railway-major-upgrade.lock, and both directions must still exclude.
# A pre-rename runtime (shared holder on the legacy path) refuses the job,
# and a pre-rename job (exclusive holder on the legacy path) refuses a boot.
t_legacy_lock_still_excludes() {
  local vol="upg-e2e-legacylock"
  seed_from_cluster "$vol" || return 1

  # Direction 1: old runtime alive → new job refused. Old wrapper holds the
  # legacy path SHARED for its container's lifetime; simulate exactly that.
  docker run -d --name legacy-rt-holder --label postgres-upgrade-e2e=1 \
    -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$JOB_IMAGE" \
    -c "exec 9>>/var/lib/postgresql/data/.railway-major-upgrade.lock; flock -s 9; sleep 60" >/dev/null
  sleep 2
  run_job "$vol" upgrade
  local rc="$JOB_RC" out="$JOB_OUT"
  docker rm -f legacy-rt-holder >/dev/null 2>&1
  assert_eq "$rc" 2 "job refused while a pre-rename runtime holds the legacy lock" \
    || { echo "$out" | tail -10; return 1; }
  assert_contains "$out" "holds the upgrade lock" "legacy lock message" || return 1

  # Direction 2: old job mid-flight → new runtime refuses to boot. Old jobs
  # hold the legacy path EXCLUSIVELY; the wrapper contends on it whenever the
  # file exists (it does here — direction 1 created it).
  docker run -d --name legacy-job-holder --label postgres-upgrade-e2e=1 \
    -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$JOB_IMAGE" \
    -c "exec 9>>/var/lib/postgresql/data/.railway-major-upgrade.lock; flock 9; sleep 60" >/dev/null
  sleep 2
  rc=0
  expect_boot_refusal "$vol" "$FROM_IMAGE" "upgrade job is currently running" || rc=1
  docker rm -f legacy-job-holder >/dev/null 2>&1
  return "$rc"
}

# The whole point: upgrade succeeds, marker completes, the TO image boots,
# and every seeded object (rows, index, pgvector data) survived.
t_upgrade_happy_path() {
  local vol="upg-e2e-happy"
  seed_from_cluster "$vol" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_eq "$(marker_field "$vol" phase)" "completed" "marker phase" || return 1
  assert_eq "$(marker_field "$vol" needsReindex)" "true" "collation-reindex flag recorded" || return 1
  assert_eq "$(marker_field "$vol" needsConfigReview)" "true" "config-review flag recorded" || return 1
  # postgresql{,.auto}.conf are not carried; their reference copies must land
  # at the volume root, where they outlive the old dir's 24h reclaim.
  in_volume "$vol" "test -f /var/lib/postgresql/data/.pre-upgrade-${FROM_VERSION}-postgresql.conf \
    && test -f /var/lib/postgresql/data/.pre-upgrade-${FROM_VERSION}-postgresql.auto.conf" \
    || { echo "  pre-upgrade config stash missing at the volume root"; return 1; }
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "on-disk major is now TO" || return 1
  # The rollback body must survive the upgrade itself (reclaim is a separate,
  # grace-gated path — see t_old_datadir_reclaimed).
  in_volume "$vol" "test -f ${PGDATA_IN_VOLUME}.old-${FROM_VERSION}/PG_VERSION" \
    || { echo "  pgdata.old-${FROM_VERSION} missing right after the upgrade"; return 1; }

  run_pg happy-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg happy-pg || { fail_dump happy happy-pg; return 1; }
  assert_eq "$(psql_in happy-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "rows survived" || return 1
  assert_contains "$(psql_in happy-pg "SELECT body FROM upgrade_canary WHERE body = 'row-500'")" "row-500" "index-reachable row" || return 1
  assert_eq "$(psql_in happy-pg 'SELECT count(*) FROM embeddings')" "1" "pgvector rows survived" || return 1
  assert_contains "$(psql_in happy-pg "SELECT v <-> '[1,2,3]' FROM embeddings LIMIT 1")" "0" "pgvector operator works on TO major" || return 1
  assert_eq "$(psql_in happy-pg "SELECT id FROM places WHERE ST_DWithin(geom, ST_SetSRID(ST_MakePoint(-46.63, -23.55), 4326), 0.01)")" "1" "PostGIS query works on TO major" || return 1
  assert_contains "$(psql_in happy-pg 'SHOW server_version')" "$TO_VERSION." "server is TO major" || return 1
  # The upgrade promotes a freshly initdb'd data directory, so its
  # postgresql.conf starts without the image's TLS key exchange line. A
  # database that lands on PostgreSQL 18 must offer the hybrid post-quantum
  # group from its first boot there (older majors cannot take a group list).
  if [ "$TO_VERSION" -ge 18 ]; then
    local kex
    assert_eq "$(psql_in happy-pg 'SHOW ssl_groups')" "X25519MLKEM768:SecP384r1MLKEM1024/X25519:secp384r1:prime256v1" "upgraded database offers the hybrid groups first" || return 1
    kex=$(docker exec happy-pg bash -c 'openssl s_client -starttls postgres -connect 127.0.0.1:5432 -groups X25519MLKEM768 </dev/null 2>&1' || true)
    assert_contains "$kex" "Negotiated TLS1.3 group: X25519MLKEM768" "upgraded database negotiates the hybrid key exchange" || return 1
  fi
  stop_pg happy-pg
}

# Re-running a completed upgrade is a no-op success (activity retries).
t_upgrade_idempotent() {
  local vol="upg-e2e-happy"
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "idempotent re-run exit code" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" '"alreadyDone":true' "no-op signaled" || return 1
}

# status mode reports the terminal state for the workflow's resume decision.
t_status_mode() {
  local vol="upg-e2e-happy"
  run_job "$vol" status
  assert_eq "$JOB_RC" 0 "status exit code" || return 1
  assert_contains "$JOB_OUT" '"phase":"completed"' "status phase" || return 1
  assert_contains "$JOB_OUT" "\"dataMajor\":\"$TO_VERSION\"" "status data major" || return 1
}

# manifest mode lists the TO major's installable extensions (preflight feed).
t_manifest_mode() {
  local vol="upg-e2e-happy"
  run_job "$vol" manifest
  assert_eq "$JOB_RC" 0 "manifest exit code" || return 1
  assert_contains "$JOB_OUT" '"vector"' "pgvector present in manifest" || return 1
  assert_contains "$JOB_OUT" '"pgaudit"' "pgaudit present in manifest" || return 1
  assert_contains "$JOB_OUT" '"postgis"' "PostGIS present in manifest" || return 1
  assert_contains "$JOB_OUT" '"pg_cron"' "pg_cron present in manifest" || return 1
  assert_contains "$JOB_OUT" '"pg_stat_statements"' "contrib extension present" || return 1
  if [ "$TO_VERSION" -ge 15 ]; then
    assert_contains "$JOB_OUT" '"pgmq"' "pgmq present in manifest" || return 1
  fi
}

# pgmq has no shared library, so pg_upgrade carries it as plain catalog
# objects and tables: a queue created on the FROM major keeps its unread
# message, and takes new ones, on the TO major. pgmq ships from Postgres 15.
t_pgmq_survives_upgrade() {
  if [ "$FROM_VERSION" -lt 15 ]; then
    note "skipped: pgmq ships from Postgres 15, the $FROM_VERSION image does not carry it"
    return 0
  fi
  local vol="upg-e2e-pgmq"
  fresh_volume "$vol" || return 1
  run_pg pgmq-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg pgmq-pg || { fail_dump pgmq pgmq-pg; return 1; }
  psql_must pgmq-pg "CREATE EXTENSION pgmq" || return 1
  psql_must pgmq-pg "SELECT pgmq.create('jobs')" || return 1
  psql_must pgmq-pg "SELECT pgmq.send('jobs', '{\"n\": 1}')" || return 1
  stop_pg pgmq-pg

  run_job "$vol" check
  assert_eq "$JOB_RC" 0 "--check passes with pgmq installed on the source" || { echo "$JOB_OUT" | tail -30; return 1; }
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code" || { echo "$JOB_OUT" | tail -30; return 1; }

  run_pg pgmq2-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg pgmq2-pg || { fail_dump pgmq2 pgmq2-pg; return 1; }
  assert_eq "$(psql_in pgmq2-pg "SELECT count(*) FROM pg_extension WHERE extname = 'pgmq'")" "1" "pgmq extension survived the upgrade" || return 1
  assert_eq "$(psql_in pgmq2-pg "SELECT message->>'n' FROM pgmq.read('jobs', 30, 1)")" "1" "the message sent before the upgrade is read after it" || return 1
  psql_must pgmq2-pg "SELECT pgmq.send('jobs', '{\"n\": 2}')" || return 1
  assert_eq "$(psql_in pgmq2-pg "SELECT queue_length FROM pgmq.metrics('jobs')")" "2" "the queue takes new messages on the TO major" || return 1
  stop_pg pgmq2-pg
}

# pgaudit on BOTH sides of the job image (Dockerfile.upgrade): pg_upgrade
# starts the OLD server with the volume's own shared_preload_libraries, so
# the FROM major's pgaudit.so must resolve, and --check verifies every
# library the catalog references ($libdir/pgaudit, via the extension's
# event-trigger functions) against the TO major's binaries — by LOADing it
# on the target server, which pgaudit refuses unless preloaded there too, so
# the job carries the old cluster's preload list onto the target server
# (new_server_preload_options in upgrade-job.sh). Config restore still never
# re-applies preload GUCs, but the image preloads pgaudit itself, so the
# upgraded database's first boot has it loaded and its DDL (event triggers
# included) works at once.
t_pgaudit_survives_upgrade() {
  local vol="upg-e2e-pgaudit"
  fresh_volume "$vol" || return 1
  run_pg pgaudit-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg pgaudit-pg || { fail_dump pgaudit pgaudit-pg; return 1; }
  assert_eq "$(psql_in pgaudit-pg 'SHOW shared_preload_libraries')" "pg_stat_statements,pgaudit,pg_cron" "image preloads pgaudit on the FROM major" || return 1
  psql_must pgaudit-pg "CREATE EXTENSION pgaudit" || return 1
  psql_must pgaudit-pg "CREATE TABLE pgaudit_canary (id int)" || return 1
  stop_pg pgaudit-pg

  run_job "$vol" check
  assert_eq "$JOB_RC" 0 "--check passes with pgaudit preloaded and installed on the source" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" "target server starts with shared_preload_libraries=pg_stat_statements,pgaudit,pg_cron" "preload list carried onto the target server" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code" || { echo "$JOB_OUT" | tail -30; return 1; }

  run_pg pgaudit2-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg pgaudit2-pg || { fail_dump pgaudit2 pgaudit2-pg; return 1; }
  assert_eq "$(psql_in pgaudit2-pg "SELECT count(*) FROM pg_extension WHERE extname = 'pgaudit'")" "1" "pgaudit extension survived the upgrade" || return 1
  assert_eq "$(psql_in pgaudit2-pg 'SHOW shared_preload_libraries')" "pg_stat_statements,pgaudit,pg_cron" "image preloads pgaudit on the TO major's first boot" || return 1
  psql_must pgaudit2-pg "SET pgaudit.log = 'ddl'; CREATE TABLE pgaudit_after_upgrade (id int)" || return 1
  assert_contains "$(docker logs pgaudit2-pg 2>&1)" "AUDIT: SESSION" "pgaudit logs DDL on the TO major" || return 1
  assert_eq "$(psql_in pgaudit2-pg 'SELECT count(*) FROM pgaudit_canary')" "0" "pre-upgrade table readable" || return 1
  stop_pg pgaudit2-pg
}

# pg_cron on both sides of the job image, like pgaudit: the image preloads
# it on the FROM major and the job carries the preload list onto the target
# server. pg_upgrade drops and recreates the postgres database on the target,
# the database pg_cron's launcher holds a session in; pg_cron starts no
# launcher in binary-upgrade mode, which this proves by the upgrade passing.
# The upgraded database's first boot runs the job scheduled before it.
t_pg_cron_survives_upgrade() {
  local vol="upg-e2e-pgcron"
  fresh_volume "$vol" || return 1
  run_pg pgcron-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg pgcron-pg || { fail_dump pgcron pgcron-pg; return 1; }
  psql_must pgcron-pg "CREATE EXTENSION pg_cron" || return 1
  psql_must pgcron-pg "CREATE TABLE cron_ticks (at timestamptz)" || return 1
  psql_must pgcron-pg "SELECT cron.schedule('tick', '1 seconds', 'INSERT INTO cron_ticks VALUES (now())')" || return 1
  stop_pg pgcron-pg

  run_job "$vol" check
  assert_eq "$JOB_RC" 0 "--check passes with pg_cron installed on the source" || { echo "$JOB_OUT" | tail -30; return 1; }
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code" || { echo "$JOB_OUT" | tail -30; return 1; }

  run_pg pgcron2-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg pgcron2-pg || { fail_dump pgcron2 pgcron2-pg; return 1; }
  assert_eq "$(psql_in pgcron2-pg "SELECT jobname FROM cron.job")" "tick" "the job survived the upgrade" || return 1
  local before after=0 deadline=$(($(date +%s) + 30))
  before=$(psql_in pgcron2-pg "SELECT count(*) FROM cron_ticks")
  while [ "$(date +%s)" -lt "$deadline" ]; do
    after=$(psql_in pgcron2-pg "SELECT count(*) FROM cron_ticks")
    [ "${after:-0}" -gt "$before" ] 2>/dev/null && break
    sleep 1
  done
  [ "${after:-0}" -gt "$before" ] 2>/dev/null || { echo "  the job did not run on the TO major ($before -> $after)"; fail_dump pgcron2 pgcron2-pg; return 1; }
  stop_pg pgcron2-pg
}

# pg_upgrade promotes a freshly initdb'd data directory, so postgresql.conf
# loses the ssl settings while the certificates survive at the volume root.
# A database that comes back with SSL off rejects every sslmode=require client,
# so the wrapper must re-apply the settings from the config's own state.
t_ssl_survives_upgrade() {
  local vol="upg-e2e-ssl"
  seed_from_cluster "$vol" || return 1
  run_pg ssl-before "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg ssl-before || { fail_dump ssl-before ssl-before; return 1; }
  assert_eq "$(psql_in ssl-before 'SHOW ssl')" "on" "ssl on before upgrade" || return 1
  stop_pg ssl-before

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code" || { echo "$JOB_OUT" | tail -20; return 1; }

  run_pg ssl-after "$vol" "$TO_IMAGE" || return 1
  wait_for_pg ssl-after || { fail_dump ssl-after ssl-after; return 1; }
  assert_eq "$(psql_in ssl-after 'SHOW ssl')" "on" "ssl still on after upgrade" || return 1
  # And a TLS connection actually completes, not just the setting being
  # present. assert_eq, not assert_contains: pg_stat_ssl.ssl is boolean ('t'
  # or 'f'), and with stderr captured too, a contains-"t" check would pass on
  # almost any connection error message as well as the real answer.
  assert_eq "$(docker exec ssl-after psql 'sslmode=require host=localhost user=postgres dbname=postgres' -tAc 'SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()' 2>&1)" "t" "sslmode=require connection is encrypted" || return 1
  stop_pg ssl-after
}

# After the upgraded database boots, the staged statistics rebuild runs and
# flips needsAnalyze off.
t_analyze_staged() {
  local vol="upg-e2e-happy"
  run_pg analyze-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg analyze-pg || { fail_dump analyze analyze-pg; return 1; }
  local deadline=$(($(date +%s) + 120))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(marker_field "$vol" needsAnalyze)" = "false" ] && break
    sleep 5
  done
  if [ "$(marker_field "$vol" needsAnalyze)" != "false" ]; then
    fail_dump analyze analyze-pg
    stop_pg analyze-pg
    echo "  needsAnalyze never flipped to false"
    return 1
  fi
  # The collation reindex forks on the same boot and rebuilds indexes on the
  # very tables the staged ANALYZE is sampling; run together they deadlock
  # (ShareUpdateExclusiveLock vs REINDEX CONCURRENTLY's wait on the ANALYZE
  # transaction) and the statistics pass is pushed to the next boot. The
  # reindex must therefore start only after the analyze has finished: its
  # first index touch — or its zero-work verdict — has to follow the
  # "statistics rebuild complete" line, and the flag must still self-clear.
  deadline=$(($(date +%s) + 180))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(marker_field "$vol" needsReindex)" = "false" ] && break
    sleep 5
  done
  local logs analyze_done reindex_start
  logs=$(docker logs analyze-pg 2>&1)
  assert_eq "$(marker_field "$vol" needsReindex)" "false" "reindex flag self-cleared on the same boot" || { fail_dump analyze analyze-pg; stop_pg analyze-pg; return 1; }
  assert_contains "$logs" "reindex waits for the staged statistics rebuild" "reindex fork saw the pending analyze and waited" || { stop_pg analyze-pg; return 1; }
  analyze_done=$(echo "$logs" | grep -n "post-upgrade: statistics rebuild complete" | head -1 | cut -d: -f1)
  reindex_start=$(echo "$logs" | grep -nE "post-upgrade: (reindexing |reindexed [0-9]+ collation-dependent|no collation-dependent indexes to rebuild|collation library unchanged)" | head -1 | cut -d: -f1)
  if [ -z "$analyze_done" ] || [ -z "$reindex_start" ] || [ "$analyze_done" -ge "$reindex_start" ]; then
    echo "  expected the statistics rebuild to complete (line $analyze_done) before the reindex touched an index (line $reindex_start)"
    echo "$logs" | grep -nE "post-upgrade: (statistics|reindex|no collation|collation library)" | sed 's/^/    /'
    stop_pg analyze-pg
    return 1
  fi
  if echo "$logs" | grep "deadlock detected" >/dev/null; then
    echo "  the staged analyze and the reindex still deadlocked"
    echo "$logs" | grep -n "deadlock" | sed 's/^/    /'
    stop_pg analyze-pg
    return 1
  fi
  stop_pg analyze-pg
  return 0
}

# No marker, TO image on FROM data: the wrapper refuses with an explicit
# message BEFORE postgres touches anything.
t_mismatch_boot_failstop() {
  local vol="upg-e2e-mismatch"
  seed_from_cluster "$vol" || return 1
  expect_boot_refusal "$vol" "$TO_IMAGE" "does not upgrade the data files" || return 1
}

# After a completed upgrade, booting the OLD image is also refused loudly.
t_old_image_on_upgraded_data() {
  local vol="upg-e2e-happy"
  expect_boot_refusal "$vol" "$FROM_IMAGE" "data directory holds major version $TO_VERSION" || return 1
}

# A non-completed marker blocks EVERY runtime boot — both majors. An
# UNREADABLE marker must refuse too: a file we cannot parse still means an
# upgrade touched this volume, and "nothing in flight" is the one
# interpretation that can lose data (same contract as postgres-ha's guards).
t_boot_refused_mid_upgrade() {
  local vol="upg-e2e-midmarker"
  seed_from_cluster "$vol" || return 1
  docker run --rm -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$JOB_IMAGE" \
    -c "echo '{\"phase\": \"upgraded\", \"from\": \"$FROM_VERSION\", \"to\": \"$TO_VERSION\"}' > $MARKER_PATH"
  expect_boot_refusal "$vol" "$FROM_IMAGE" "upgrade is in progress" || return 1
  expect_boot_refusal "$vol" "$TO_IMAGE" "upgrade is in progress" || return 1

  docker run --rm -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$JOB_IMAGE" \
    -c "echo '{not json' > $MARKER_PATH"
  expect_boot_refusal "$vol" "$FROM_IMAGE" "marker phase: unreadable" || return 1
  in_volume "$vol" "rm -f $MARKER_PATH"
}

# The upgrade job only writes its first marker on pg_upgrade's own success —
# a crash DURING --link leaves no marker at all. pg_control.old present with
# pg_control absent (pg_upgrade renames it before linking the first relation
# file) is that exact shape, and PG_VERSION is untouched by the rename, so it
# still matches the FROM image — the version-mismatch guard would not catch
# this either without a dedicated check.
t_pg_control_disabled_without_marker_refused() {
  local vol="upg-e2e-pgcontrolold"
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "mv $PGDATA_IN_VOLUME/global/pg_control $PGDATA_IN_VOLUME/global/pg_control.old" || return 1
  expect_boot_refusal "$vol" "$FROM_IMAGE" "interrupted major version upgrade" || return 1
}

# Belt-and-suspenders guard for a crash between finish_swap's two renames:
# $PGDATA itself is gone at that point (renamed to .old-<from>), so the
# pg_control.old guard above (which looks under $PGDATA) has nothing to
# check — this is the shape only the sibling-directory check catches.
# Reconstructs the disk exactly as a crash there would leave it: no
# $PGDATA, the old (disabled) cluster at .old-<from>, the finished new
# cluster at .upgrade-<to>, no marker.
t_upgrade_siblings_without_pgdata_refused() {
  local vol="upg-e2e-siblingsnodata"
  seed_from_cluster "$vol" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "initial upgrade" || { echo "$JOB_OUT" | tail -20; return 1; }
  in_volume "$vol" "
    set -e
    cd /var/lib/postgresql/data
    mv pgdata pgdata.upgrade-${TO_VERSION}
    rm -f $MARKER_PATH
  " || return 1
  expect_boot_refusal "$vol" "$TO_IMAGE" "upgrade-job sibling directories exist" || return 1
  in_volume "$vol" "test -d ${PGDATA_IN_VOLUME}.upgrade-${TO_VERSION}" \
    || { echo "  sibling directory got touched despite the refusal"; return 1; }
}

# Crash between the two directory renames: marker=upgraded, old dir moved
# aside, no $PGDATA. Re-running the job completes the swap deterministically.
t_resume_after_crash_between_swaps() {
  local vol="upg-e2e-crashswap"
  seed_from_cluster "$vol" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "initial upgrade" || return 1
  # Reconstruct the crash window: pgdata back to "old moved aside, new not
  # yet promoted", marker back to phase=upgraded.
  docker run --rm -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$JOB_IMAGE" -c "
    set -e
    cd /var/lib/postgresql/data
    mv pgdata pgdata.upgrade-${TO_VERSION}
    echo '{\"phase\": \"upgraded\", \"from\": \"$FROM_VERSION\", \"to\": \"$TO_VERSION\"}' > $MARKER_PATH
  "
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "resume exit code" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_eq "$(marker_field "$vol" phase)" "completed" "marker completed after resume" || return 1
  run_pg resume-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg resume-pg || { fail_dump resume resume-pg; return 1; }
  assert_eq "$(psql_in resume-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "data intact after resume" || return 1
  stop_pg resume-pg
}

# pg_hba.conf: initdb writes only local/loopback lines; the `host all all all`
# rule that admits remote clients is appended by the official entrypoint at
# init time and must survive the upgrade (the job carries the old pg_hba
# across the swap) — a localhost-only check can't see this regression, so
# assert from a SECOND container over the docker network. Custom user rules
# must survive too. Then strip the host rules to simulate any other path that
# regenerates pg_hba, and assert the wrapper self-heals it from config state.
t_remote_auth_survives_upgrade() {
  local vol="upg-e2e-remotehba"
  seed_from_cluster "$vol" || return 1

  run_pg hba-before "$vol" "$FROM_IMAGE" --network "$E2E_NET" || return 1
  wait_for_pg hba-before || { fail_dump hba-before hba-before; return 1; }
  assert_eq "$(remote_psql hba-before 'SELECT 1')" "1" "remote client connects before upgrade" || return 1
  # A recognizable user-added rule, to prove the carry preserves custom lines
  # rather than resetting to a default file.
  docker exec hba-before bash -c \
    "echo 'host all all 192.0.2.0/24 trust # e2e-custom-hba-rule' >> $PGDATA_IN_VOLUME/pg_hba.conf" || return 1
  stop_pg hba-before

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code" || { echo "$JOB_OUT" | tail -20; return 1; }

  run_pg hba-after "$vol" "$TO_IMAGE" --network "$E2E_NET" || return 1
  wait_for_pg hba-after || { fail_dump hba-after hba-after; return 1; }
  assert_eq "$(remote_psql hba-after 'SELECT count(*) FROM upgrade_canary')" "1000" \
    "remote client connects and reads data after upgrade" || return 1
  assert_contains "$(docker exec hba-after cat "$PGDATA_IN_VOLUME/pg_hba.conf" 2>&1)" \
    "e2e-custom-hba-rule" "custom pg_hba rule carried across the upgrade" || return 1
  stop_pg hba-after

  # Wrapper self-heal layer: reset pg_hba to initdb's default shape — local
  # lines plus the loopback host rules and nothing else, which is what any
  # path that regenerates the file actually produces. The heal is keyed on
  # exactly that shape (see t_narrowed_hba_not_rewidened for the negative),
  # so remote auth must come back on the next boot.
  in_volume "$vol" "printf '%s\n' \
    'local all all trust' \
    'host all all 127.0.0.1/32 trust' \
    'host all all ::1/128 trust' \
    'local replication all trust' \
    'host replication all 127.0.0.1/32 trust' \
    'host replication all ::1/128 trust' \
    > $PGDATA_IN_VOLUME/pg_hba.conf" || return 1
  run_pg hba-healed "$vol" "$TO_IMAGE" --network "$E2E_NET" || return 1
  wait_for_pg hba-healed || { fail_dump hba-healed hba-healed; return 1; }
  assert_contains "$(docker logs hba-healed 2>&1)" "re-appending" "wrapper reported the pg_hba heal" || return 1
  assert_eq "$(remote_psql hba-healed 'SELECT 1')" "1" "remote client connects after the wrapper heal" || return 1
  stop_pg hba-healed
}

# A PITR-restored fork keeps WAL_RECOVER_FROM_* + POSTGRES_RECOVERY_TARGET_TIME
# set forever; only the sentinels inside $PGDATA (.pitr_configured /
# .pgbackrest_restored) record that recovery already promoted. If the swap
# loses them, the first post-upgrade boot re-stages archive recovery against
# the SOURCE bucket and the database hangs at "the database system is
# starting up" forever. The job must carry the sentinels across; the wrapper
# must also treat the completed marker itself as proof (defense in depth).
# The postgres-ha image pins the role passwords the cluster was created with
# in $PGDATA/.railway_credentials (mode 0600, owner postgres) so a variable
# edit cannot desynchronize Patroni from the roles. pg_upgrade preserves the
# roles but not that file: the job must carry it, byte for byte and with its
# mode, or the upgraded cluster adopts the (possibly edited) variables as its
# pin and the reseeded replicas cannot authenticate to the leader. A volume
# without the file (every standalone volume) must come out without one.
t_credential_pin_survives_upgrade() {
  local vol="upg-e2e-credpin"
  local pin='{"superuser_pass":"su-original","repl_pass":"repl-original","app_pass":"app-original"}'
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "printf '%s' '$pin' > $PGDATA_IN_VOLUME/.railway_credentials \
    && chown postgres:postgres $PGDATA_IN_VOLUME/.railway_credentials \
    && chmod 0600 $PGDATA_IN_VOLUME/.railway_credentials" || return 1

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code" || { echo "$JOB_OUT" | tail -20; return 1; }

  local carried
  carried="$(in_volume "$vol" "cat $PGDATA_IN_VOLUME/.railway_credentials" 2>&1)"
  assert_eq "$carried" "$pin" "credential pin carried byte for byte into the upgraded data dir" || return 1
  local mode
  mode="$(in_volume "$vol" "stat -c '%a %U' $PGDATA_IN_VOLUME/.railway_credentials" 2>&1)"
  assert_eq "$mode" "600 postgres" "credential pin keeps mode 0600 and owner postgres" || return 1

  # The upgraded cluster still boots and serves on the TO major with the pin
  # in place (the standalone image does not read it; it must not trip on it).
  run_pg credpin-after "$vol" "$TO_IMAGE" || return 1
  wait_for_pg credpin-after || { fail_dump credpin-after credpin-after; return 1; }
  stop_pg credpin-after

  # A volume that never had a pin (every standalone volume) comes out without one.
  local plain="upg-e2e-nopin"
  seed_from_cluster "$plain" || return 1
  run_job "$plain" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code (no pin)" || { echo "$JOB_OUT" | tail -20; return 1; }
  in_volume "$plain" "test ! -e $PGDATA_IN_VOLUME/.railway_credentials" \
    || { echo "  a credential pin appeared on a volume that never had one"; return 1; }
}

t_pitr_fork_survives_upgrade() {
  local vol="upg-e2e-pitrfork"
  local recover_env=(
    -e "WAL_RECOVER_FROM_BUCKET=e2e-nonexistent-bucket"
    -e "WAL_RECOVER_FROM_ENDPOINT=e2e.invalid"
    -e "WAL_RECOVER_FROM_REGION=auto"
    -e "WAL_RECOVER_FROM_KEY=junk"
    -e "WAL_RECOVER_FROM_SECRET=junk"
    -e "POSTGRES_RECOVERY_TARGET_TIME=2026-01-01 00:00:00+00"
  )
  seed_from_cluster "$vol" || return 1
  # The restored-fork post-promote shape: both sentinels present.
  in_volume "$vol" "touch $PGDATA_IN_VOLUME/.pitr_configured $PGDATA_IN_VOLUME/.pgbackrest_restored \
    && chown postgres:postgres $PGDATA_IN_VOLUME/.pitr_configured $PGDATA_IN_VOLUME/.pgbackrest_restored" || return 1

  # Baseline: the fork shape boots on the FROM major without re-staging.
  run_pg fork-before "$vol" "$FROM_IMAGE" "${recover_env[@]}" || return 1
  wait_for_pg fork-before || { fail_dump fork-before fork-before; return 1; }
  stop_pg fork-before

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code" || { echo "$JOB_OUT" | tail -20; return 1; }
  in_volume "$vol" "test -f $PGDATA_IN_VOLUME/.pitr_configured && test -f $PGDATA_IN_VOLUME/.pgbackrest_restored" \
    || { echo "  PITR sentinels did not survive the swap"; return 1; }

  # The regression: with the same fork env, the upgraded database must become
  # READY (no recovery staged against the unreachable source bucket).
  run_pg fork-after "$vol" "$TO_IMAGE" "${recover_env[@]}" || return 1
  wait_for_pg fork-after || { fail_dump fork-after fork-after; return 1; }
  local logs; logs="$(docker logs fork-after 2>&1)"
  assert_not_contains "$logs" "PITR replay staged" "no recovery re-staged after upgrade" || return 1
  in_volume "$vol" "test ! -f $PGDATA_IN_VOLUME/recovery.signal" \
    || { echo "  recovery.signal appeared on the upgraded fork"; return 1; }
  assert_eq "$(psql_in fork-after 'SELECT count(*) FROM upgrade_canary')" "1000" "data intact on the upgraded fork" || return 1
  stop_pg fork-after

  # Defense-in-depth layer: even with the sentinels gone (an older job, a
  # manual wipe), the completed marker alone must prevent re-staging.
  in_volume "$vol" "rm -f $PGDATA_IN_VOLUME/.pitr_configured $PGDATA_IN_VOLUME/.pgbackrest_restored" || return 1
  run_pg fork-marker "$vol" "$TO_IMAGE" "${recover_env[@]}" || return 1
  wait_for_pg fork-marker || { fail_dump fork-marker fork-marker; return 1; }
  assert_not_contains "$(docker logs fork-marker 2>&1)" "PITR replay staged" \
    "completed marker alone prevents re-staging" || return 1
  stop_pg fork-marker
}

# Upgrading the same volume twice (FROM -> TO, then TO -> TO+1) must land on
# TO+1 with the data intact. Regression: a completed marker from the FIRST
# pair used to read as "already done" for ANY pair — the second job reported
# success as a silent no-op, the workflow flipped the image tag, and the
# service boot-refused on a major mismatch after a "successful" upgrade.
t_second_upgrade_reaches_next_major() {
  if [ ! -f "$REPO_ROOT/Dockerfile.${CHAIN_VERSION}" ]; then
    note "skipped: no Dockerfile.${CHAIN_VERSION} to chain onto"
    return 0
  fi
  ensure_chain_images || return 1
  local vol="upg-e2e-chain"
  seed_from_cluster "$vol" || return 1

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "first upgrade exit code" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "data major after first upgrade" || return 1

  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" \
    "$CHAIN_JOB_IMAGE" upgrade 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "second upgrade exit code" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_not_contains "$JOB_OUT" '"alreadyDone"' "second upgrade actually ran (no silent no-op)" || return 1
  assert_eq "$(marker_field "$vol" phase)" "completed" "marker phase after chain" || return 1
  assert_eq "$(marker_field "$vol" to)" "$CHAIN_VERSION" "marker records the second pair" || return 1
  assert_eq "$(volume_data_major "$vol")" "$CHAIN_VERSION" "data major after second upgrade" || return 1

  remove_container chain-pg
  docker run -d --name chain-pg --label postgres-upgrade-e2e=1 \
    -e "POSTGRES_PASSWORD=test" -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" "$CHAIN_IMAGE" >/dev/null || return 1
  wait_for_pg chain-pg || { fail_dump chain chain-pg; return 1; }
  assert_eq "$(psql_in chain-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "data intact after two upgrades" || return 1
  assert_contains "$(psql_in chain-pg 'SHOW server_version')" "$CHAIN_VERSION." "server is TO+1" || return 1
  stop_pg chain-pg
}

# Regression for the reclaim fix: chaining two upgrades before the first's
# background reclaim ever runs (no runtime boot in between — exactly what the
# sibling test above does) leaves TWO .old-<major> siblings on the volume at
# once. wrapper.sh used to gate a single `rm -rf .old-*` off the LATEST
# marker's completedAt alone, so an orphaned older generation was held
# hostage to the newer upgrade's own clock instead of being reclaimed on its
# own schedule (and, with a shorter retention override on the later upgrade,
# could be swept before its OWN retention had actually elapsed). Each
# sibling's mtime is set once — by the mv that created it — and is an
# independent per-generation clock: back-date the first generation past its
# own default 24h retention while leaving the second one fresh, and confirm
# only the first is reclaimed.
t_chained_upgrade_reclaims_by_own_age() {
  if [ ! -f "$REPO_ROOT/Dockerfile.${CHAIN_VERSION}" ]; then
    note "skipped: no Dockerfile.${CHAIN_VERSION} to chain onto"
    return 0
  fi
  ensure_chain_images || return 1
  local vol="upg-e2e-chainreclaim"
  seed_from_cluster "$vol" || return 1

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "first upgrade exit code" || { echo "$JOB_OUT" | tail -20; return 1; }

  # No runtime boot here on purpose: the first upgrade's own reclaim fork
  # never gets a chance to run, so its rollback body survives untouched into
  # the second upgrade.
  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" \
    "$CHAIN_JOB_IMAGE" upgrade 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "second upgrade exit code" || { echo "$JOB_OUT" | tail -30; return 1; }
  in_volume "$vol" "test -d ${PGDATA_IN_VOLUME}.old-${FROM_VERSION} && test -d ${PGDATA_IN_VOLUME}.old-${TO_VERSION}" \
    || { echo "  premise broken: expected both .old-${FROM_VERSION} and .old-${TO_VERSION} to exist after chaining"; return 1; }

  # Back-date the FIRST generation past the default 24h retention; leave the
  # second one at its real (just-created) mtime.
  in_volume "$vol" "touch -d '@$(( $(date +%s) - 90000 ))' ${PGDATA_IN_VOLUME}.old-${FROM_VERSION}" || return 1

  remove_container chainreclaim-pg
  docker run -d --name chainreclaim-pg --label postgres-upgrade-e2e=1 \
    -e "POSTGRES_PASSWORD=test" -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" "$CHAIN_IMAGE" >/dev/null || return 1
  wait_for_pg chainreclaim-pg || { fail_dump chainreclaim chainreclaim-pg; return 1; }

  local deadline=$(($(date +%s) + 120)) reclaimed=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if docker logs chainreclaim-pg 2>&1 | grep -F "reclaiming the pre-upgrade data dir (${PGDATA_IN_VOLUME}.old-${FROM_VERSION})" >/dev/null; then
      reclaimed=1; break
    fi
    sleep 3
  done
  if [ "$reclaimed" != "1" ]; then
    echo "  the back-dated .old-${FROM_VERSION} was never reclaimed"
    fail_dump chainreclaim chainreclaim-pg
    stop_pg chainreclaim-pg
    return 1
  fi

  in_volume "$vol" "test ! -e ${PGDATA_IN_VOLUME}.old-${FROM_VERSION}" \
    || { echo "  back-dated .old-${FROM_VERSION} still present"; stop_pg chainreclaim-pg; return 1; }
  # The fresh (just-created) second generation must NOT have been swept along
  # with it — its own 24h default retention has not elapsed.
  in_volume "$vol" "test -d ${PGDATA_IN_VOLUME}.old-${TO_VERSION}" \
    || { echo "  fresh .old-${TO_VERSION} was reclaimed early — generations are not independent"; stop_pg chainreclaim-pg; return 1; }
  assert_eq "$(psql_in chainreclaim-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "data intact after partial reclaim" \
    || { stop_pg chainreclaim-pg; return 1; }
  stop_pg chainreclaim-pg
}

# checksum_flag derives the target's --data-checksums / --no-data-checksums
# from the OLD cluster's own pg_controldata, specifically so a user's stale
# POSTGRES_INITDB_ARGS can't mismatch the pairing. That only protects
# anything when the derived flag is non-empty AND initdb is last-wins on a
# repeated toggle — which needs a target where --no-data-checksums actually
# exists (18+, where the default flipped to ON), so this rides the chain
# pair (17→18 by default) rather than the suite's main FROM→TO. Without the
# derived flag coming after the user's in the initdb invocation, this would
# refuse at --check with "old cluster does not use data checksums but the
# new one does" instead of upgrading.
t_custom_initdb_args_checksums_flag_wins() {
  if [ ! -f "$REPO_ROOT/Dockerfile.${CHAIN_VERSION}" ]; then
    note "skipped: no Dockerfile.${CHAIN_VERSION} to chain onto"
    return 0
  fi
  if [ "$CHAIN_VERSION" -lt 18 ]; then
    # --no-data-checksums doesn't exist before 18 (added alongside the
    # default flip), so checksum_flag() derives nothing for a checksums-off
    # old cluster below that target — there is no override for this test to
    # prove wins, and the user's --data-checksums would legitimately take
    # effect and mismatch. Needs a real 18+ target; this suite's own
    # FROM/TO env vars decide which pair the chain lands on.
    note "skipped: chain target $CHAIN_VERSION predates --no-data-checksums (needs 18+)"
    return 0
  fi
  ensure_chain_images || return 1
  local vol="upg-e2e-checksumflag"
  seed_from_cluster "$vol" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "first upgrade (to the checksums-off default) exit code" || { echo "$JOB_OUT" | tail -20; return 1; }

  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" -e "POSTGRES_INITDB_ARGS=--data-checksums" \
    -v "$vol:/var/lib/postgresql/data" \
    "$CHAIN_JOB_IMAGE" upgrade 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "chain upgrade succeeds despite a contradicting POSTGRES_INITDB_ARGS" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_eq "$(volume_data_major "$vol")" "$CHAIN_VERSION" "data major after chain upgrade" || return 1

  local checksum_version
  checksum_version=$(docker run --rm -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$CHAIN_JOB_IMAGE" \
    -c "/usr/lib/postgresql/${CHAIN_VERSION}/bin/pg_controldata $PGDATA_IN_VOLUME 2>/dev/null | awk -F: '/Data page checksum version/ {gsub(/ /,\"\",\$2); print \$2}'")
  assert_eq "$checksum_version" "0" "derived checksum_flag won — target matches the OLD cluster, not the user's stale flag" || return 1
}

# An in-flight (phase=upgraded) marker belonging to a DIFFERENT version pair
# must not drive this job's directory swap — its upgrade dirs belong to the
# other job. Refuse loudly, volume untouched. The planted marker uses NUMERIC
# majors on purpose: more than one producer writes this file (postgres-ha's
# workflow tolerates numeric majors for the same reason), and jq's -r read
# must normalize them rather than misread the pair.
t_foreign_pair_upgraded_marker_refused() {
  local vol="upg-e2e-foreignpair"
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "echo '{\"phase\": \"upgraded\", \"from\": 13, \"to\": 14}' > $MARKER_PATH" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 2 "foreign-pair upgraded marker refused" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "so it stops here" "refusal names the mismatch" || return 1
  assert_contains "$JOB_OUT" "13 to 14" "numeric marker majors normalized in the message" || return 1
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "volume untouched" || return 1

  # check mode must also name the in-flight marker instead of preflighting
  # over another job's half-done state.
  run_job "$vol" check
  assert_eq "$JOB_RC" 2 "check refused on a foreign in-flight marker" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "already in progress" "check names the in-flight marker" || return 1
  in_volume "$vol" "rm -f $MARKER_PATH"
}

# A marker phase this job does not recognize (the HA workflow's "reseed" on a
# replica volume, or a future writer's state) is someone else's in-flight
# state: both modes must refuse rather than overwrite it at the commit point.
t_unknown_marker_phase_refused() {
  local vol="upg-e2e-unknownphase"
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "echo '{\"phase\": \"reseed\", \"from\": \"$FROM_VERSION\", \"to\": \"$TO_VERSION\"}' > $MARKER_PATH" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 2 "unknown phase refused by upgrade" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "not this job's to resolve" "refusal names the foreign phase" || return 1
  run_job "$vol" check
  assert_eq "$JOB_RC" 2 "unknown phase refused by check" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "volume untouched" || return 1

  # An UNREADABLE marker is someone's in-flight state we cannot even name:
  # both modes must refuse rather than proceed over (and overwrite) it.
  in_volume "$vol" "echo '{not json' > $MARKER_PATH" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 2 "unreadable marker refused by upgrade" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "can't be read. Check the file or delete it" "refusal names the unreadable marker" || return 1
  run_job "$vol" check
  assert_eq "$JOB_RC" 2 "unreadable marker refused by check" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "volume still untouched" || return 1

  # status has no mutation to refuse, so instead of dying it must say the
  # phase is unreadable — reporting "none" here would tell the workflow
  # nothing is in flight, when the truth is unknown.
  run_job "$vol" status
  assert_eq "$JOB_RC" 0 "status still exits 0 on an unreadable marker" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" '"phase":"unreadable"' "status reports unreadable, not none" || return 1

  in_volume "$vol" "rm -f $MARKER_PATH"
}

# The in-image job-vs-runtime backstop: with the database container RUNNING
# on the volume (its wrapper holds the shared flock for the container's
# lifetime — through docker-entrypoint's exec of postgres, which is exactly
# what this proves), both job modes must refuse, and the database must be
# unharmed. Without this, a job racing a live runtime bricks the volume
# while reporting ok:true.
t_job_refused_while_runtime_live() {
  local vol="upg-e2e-joblock"
  fresh_volume "$vol" || return 1
  run_pg lockrt-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg lockrt-pg || { fail_dump lockrt lockrt-pg; return 1; }
  psql_must lockrt-pg "CREATE TABLE lock_canary (id int); INSERT INTO lock_canary VALUES (1)" || return 1

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 2 "upgrade refused while runtime is live" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "holds the upgrade lock" "refusal names the lock" || return 1
  run_job "$vol" check
  assert_eq "$JOB_RC" 2 "check refused while runtime is live" || { echo "$JOB_OUT" | tail -10; return 1; }

  # The database kept running through both refusals.
  assert_eq "$(psql_in lockrt-pg 'SELECT count(*) FROM lock_canary')" "1" "database unharmed" || return 1
  stop_pg lockrt-pg

  # And with the runtime stopped, the same job succeeds — the lock is released
  # with the container, not leaked.
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade succeeds once the runtime is stopped" || { echo "$JOB_OUT" | tail -20; return 1; }
}

# The runtime-vs-job direction of the same lock: a database deployed while
# an upgrade job holds the exclusive flock must refuse to boot.
t_runtime_refused_while_job_locked() {
  local vol="upg-e2e-rtlock"
  seed_from_cluster "$vol" || return 1
  docker run -d --name rt-lockholder --label postgres-upgrade-e2e=1 \
    -v "$vol:/var/lib/postgresql/data" --entrypoint /bin/sh "$JOB_IMAGE" \
    -c "exec 9>/var/lib/postgresql/data/.railway-volume.lock; flock 9; sleep 60" >/dev/null
  sleep 2
  local rc=0
  expect_boot_refusal "$vol" "$FROM_IMAGE" "upgrade job is currently running" || rc=1
  docker rm -f rt-lockholder >/dev/null 2>&1
  return "$rc"
}

# recovery.signal / standby.signal volumes are refused by BOTH modes, and the
# signal file is not consumed: check's quiesce would otherwise eat a
# mid-restore volume's recovery intent (replaying to "whatever WAL is local"
# instead of the configured target), and a standby that PASSES check would
# still fail the real run.
t_recovery_shapes_refused() {
  local vol="upg-e2e-recshape"
  seed_from_cluster "$vol" || return 1
  local sig
  for sig in recovery.signal standby.signal; do
    in_volume "$vol" "touch $PGDATA_IN_VOLUME/$sig && chown postgres:postgres $PGDATA_IN_VOLUME/$sig" || return 1
    run_job "$vol" check
    assert_eq "$JOB_RC" 2 "check refuses a $sig volume" || { echo "$JOB_OUT" | tail -10; return 1; }
    assert_contains "$JOB_OUT" "$sig" "refusal names $sig" || return 1
    run_job "$vol" upgrade
    assert_eq "$JOB_RC" 2 "upgrade refuses a $sig volume" || { echo "$JOB_OUT" | tail -10; return 1; }
    in_volume "$vol" "test -f $PGDATA_IN_VOLUME/$sig" \
      || { echo "  $sig was consumed by the refused job"; return 1; }
    in_volume "$vol" "rm -f $PGDATA_IN_VOLUME/$sig" || return 1
  done

  # The volume is still upgradeable once the signals are gone.
  run_job "$vol" check
  assert_eq "$JOB_RC" 0 "check passes after the signals are removed" || { echo "$JOB_OUT" | tail -10; return 1; }
}

# The marker-lost window: pg_upgrade finished (old cluster's pg_control
# renamed to pg_control.old, the job's completion sentinel written) but the
# marker is gone. The disk shape alone must drive the roll-forward; without
# it the volume is bricked in both directions. Reconstructed from a
# completed upgrade: put the dirs back to "post-pg_upgrade, pre-swap",
# re-plant the sentinel (finish_swap removes it from the promoted dir; in
# the real window finish_swap never ran, so it is present), delete the
# marker. The sentinel is load-bearing: pg_control.old alone means only
# that linking STARTED — see t_crash_mid_link_rolls_back_and_reruns for
# the shape where it must NOT roll forward.
t_marker_lost_after_pg_upgrade_resumes() {
  local vol="upg-e2e-lostmarker"
  seed_from_cluster "$vol" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "initial upgrade" || { echo "$JOB_OUT" | tail -20; return 1; }
  # The premise: pg_upgrade --link really does rename pg_control away.
  in_volume "$vol" "test -f ${PGDATA_IN_VOLUME}.old-${FROM_VERSION}/global/pg_control.old" \
    || { echo "  premise broken: pg_upgrade left no pg_control.old"; return 1; }
  in_volume "$vol" "
    set -e
    cd /var/lib/postgresql/data
    mv pgdata pgdata.upgrade-${TO_VERSION}
    touch pgdata.upgrade-${TO_VERSION}/.railway_pg_upgrade_complete
    mv pgdata.old-${FROM_VERSION} pgdata
    rm -f $MARKER_PATH
  " || return 1

  # This resume now writes a phase=upgraded marker before calling
  # finish_swap (matching the other two entries into it), closing a window
  # where a crash between finish_swap's two renames during THIS specific
  # path left no marker at all — a black-box success-path assertion can't
  # distinguish that fix being present from absent (finish_swap's own final
  # write lands "completed" either way), so this is verified by code
  # reading, not by this test. t_upgrade_siblings_without_pgdata_refused is
  # the actual regression backstop: it proves wrapper.sh now refuses to
  # boot on the disk shape that ordering gap could have produced, whatever
  # its root cause.
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "marker-less resume exit code" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_contains "$JOB_OUT" "disk shape shows a finished pg_upgrade" "roll-forward inferred from disk" || return 1
  assert_eq "$(marker_field "$vol" phase)" "completed" "marker rebuilt as completed" || return 1
  run_pg lostmarker-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg lostmarker-pg || { fail_dump lostmarker lostmarker-pg; return 1; }
  assert_eq "$(psql_in lostmarker-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "data intact after marker-less resume" || return 1
  stop_pg lostmarker-pg
}

# The inverse of the marker-lost window: pg_upgrade renames the old
# cluster's pg_control BEFORE it links the first user relation file
# (verified empirically — its own output prescribes the rename-back as the
# recovery), so "pg_control.old present" is NOT proof pg_upgrade finished.
# A crash mid-link leaves that rename plus a PARTIALLY-linked target dir;
# without the completion sentinel the resume must roll BACK — reverse the
# rename and redo the upgrade from scratch — never promote the partial
# target (the old inference did exactly that: silent data loss).
t_crash_mid_link_rolls_back_and_reruns() {
  local vol="upg-e2e-midlink"
  seed_from_cluster "$vol" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "initial upgrade" || { echo "$JOB_OUT" | tail -20; return 1; }
  # Reconstruct the mid-link crash: the old cluster back in place still
  # DISABLED (global/pg_control.old — pg_upgrade renamed it in place and the
  # swap carried it into pgdata.old-<from>), a partial target dir
  # (PG_VERSION present, no completion sentinel), no marker. Removing the
  # promoted dir first only drops hardlink counts; the old files survive.
  in_volume "$vol" "
    set -e
    cd /var/lib/postgresql/data
    rm -rf pgdata
    mv pgdata.old-${FROM_VERSION} pgdata
    mkdir -p pgdata.upgrade-${TO_VERSION}
    echo ${TO_VERSION} > pgdata.upgrade-${TO_VERSION}/PG_VERSION
    chown -R postgres:postgres pgdata.upgrade-${TO_VERSION}
    rm -f $MARKER_PATH
  " || return 1
  in_volume "$vol" "test -f ${PGDATA_IN_VOLUME}/global/pg_control.old && test ! -f ${PGDATA_IN_VOLUME}/global/pg_control" \
    || { echo "  premise broken: reconstructed old cluster is not in the disabled shape"; return 1; }

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "mid-link crash resume exit code" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" "rolling back to the old cluster" "roll-back path taken, not roll-forward" || return 1
  assert_contains "$JOB_OUT" "restored global/pg_control" "the disable was reversed" || return 1
  assert_eq "$(marker_field "$vol" phase)" "completed" "re-run completed" || return 1
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "data major is TO after the re-run" || return 1

  run_pg midlink-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg midlink-pg || { fail_dump midlink midlink-pg; return 1; }
  assert_eq "$(psql_in midlink-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "data intact after roll-back + re-run" || return 1
  stop_pg midlink-pg
}

# Running out of space MID-LINK leaves the half-linked shape recover mode
# exists to clean up — both modes refuse up front instead. Docker named
# volumes report the HOST filesystem's free space, so the deterministic way
# to exercise the refusal is an absurd floor override; the default floor's
# pass-path is exercised by every other test in this file.
t_free_space_precondition_refuses() {
  local vol="upg-e2e-freespace"
  seed_from_cluster "$vol" || return 1

  run_job "$vol" check -e "UPGRADE_MIN_FREE_MB=999999999"
  assert_eq "$JOB_RC" 2 "check refused below the free-space floor" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "free up space or grow the volume" "actionable free-space message" || return 1

  run_job "$vol" upgrade -e "UPGRADE_MIN_FREE_MB=999999999"
  assert_eq "$JOB_RC" 2 "upgrade refused below the free-space floor" || { echo "$JOB_OUT" | tail -10; return 1; }
  # Refused before any mutation: the volume still boots FROM and re-checks green.
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "volume untouched by the refusal" || return 1
  run_job "$vol" check
  assert_eq "$JOB_RC" 0 "check green again at the default floor" || { echo "$JOB_OUT" | tail -10; return 1; }
}

# recover mode is the workflow's automatic-availability arm: a job that died
# BEFORE the commit point must be reversible to a bootable FROM-major volume
# with no human involved and no upgrade redo. Reconstruct the same mid-link
# crash shape as t_crash_mid_link_rolls_back_and_reruns, but resolve it with
# recover instead of re-running the upgrade.
t_recover_returns_midlink_crash_to_bootable() {
  local vol="upg-e2e-recover"
  seed_from_cluster "$vol" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "initial upgrade" || { echo "$JOB_OUT" | tail -20; return 1; }
  in_volume "$vol" "
    set -e
    cd /var/lib/postgresql/data
    rm -rf pgdata
    mv pgdata.old-${FROM_VERSION} pgdata
    mkdir -p pgdata.upgrade-${TO_VERSION}
    echo ${TO_VERSION} > pgdata.upgrade-${TO_VERSION}/PG_VERSION
    chown -R postgres:postgres pgdata.upgrade-${TO_VERSION}
    rm -f $MARKER_PATH
  " || return 1
  in_volume "$vol" "test -f ${PGDATA_IN_VOLUME}/global/pg_control.old && test ! -f ${PGDATA_IN_VOLUME}/global/pg_control" \
    || { echo "  premise broken: reconstructed old cluster is not in the disabled shape"; return 1; }

  run_job "$vol" recover
  assert_eq "$JOB_RC" 0 "recover exit code" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" "restored global/pg_control" "the disable was reversed" || return 1
  assert_contains "$JOB_OUT" '"mode":"recover"' "machine-readable recover result" || return 1
  in_volume "$vol" "test ! -e ${PGDATA_IN_VOLUME}.upgrade-${TO_VERSION}" \
    || { echo "  partial target dir survived recover"; return 1; }
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "data major is FROM after recover" || return 1

  run_pg recover-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg recover-pg || { fail_dump recover recover-pg; return 1; }
  assert_eq "$(psql_in recover-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "data intact after recover" || return 1
  stop_pg recover-pg

  # Idempotent: a second recover on the now-healthy FROM volume is a no-op
  # success, which is what the workflow's retry semantics need.
  run_job "$vol" recover
  assert_eq "$JOB_RC" 0 "recover is idempotent on a healthy FROM volume" || { echo "$JOB_OUT" | tail -10; return 1; }
}

# recover must never roll BACKWARD over a committed upgrade: at or past the
# commit point (upgraded marker, or the finished-run disk shape with the
# completion sentinel) it refuses toward upgrade mode's roll-forward.
t_recover_refuses_past_commit_point() {
  local vol="upg-e2e-recover-refuse"
  seed_from_cluster "$vol" || return 1

  # Shape 1: phase=upgraded marker (the durable commit point).
  in_volume "$vol" "printf '%s' '{\"phase\":\"upgraded\",\"from\":\"${FROM_VERSION}\",\"to\":\"${TO_VERSION}\"}' > $MARKER_PATH" || return 1
  run_job "$vol" recover
  assert_eq "$JOB_RC" 2 "refused on an upgraded marker" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "already passed its point of no return" "points at upgrade mode" || return 1
  in_volume "$vol" "rm -f $MARKER_PATH" || return 1

  # Shape 2: no marker, but the finished-run disk shape (pg_control.old +
  # completion sentinel in a TO-major target dir) — a lost marker write.
  in_volume "$vol" "
    set -e
    cd /var/lib/postgresql/data
    mv pgdata/global/pg_control pgdata/global/pg_control.old
    mkdir -p pgdata.upgrade-${TO_VERSION}
    echo ${TO_VERSION} > pgdata.upgrade-${TO_VERSION}/PG_VERSION
    touch pgdata.upgrade-${TO_VERSION}/.railway_pg_upgrade_complete
    chown -R postgres:postgres pgdata.upgrade-${TO_VERSION}
  " || return 1
  run_job "$vol" recover
  assert_eq "$JOB_RC" 2 "refused on the finished-run disk shape" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "Run the major version upgrade again to finish switching" "points at running the upgrade again" || return 1
  # And the refusal touched nothing: the shape is still resolvable forward.
  in_volume "$vol" "test -f ${PGDATA_IN_VOLUME}/global/pg_control.old && test -f ${PGDATA_IN_VOLUME}.upgrade-${TO_VERSION}/.railway_pg_upgrade_complete" \
    || { echo "  refusal mutated the volume"; return 1; }
}

# The wrapper self-heals BOTH post-upgrade config concerns without an
# operator: ALTER SYSTEM settings come back one GUC at a time (a GUC the new
# major removed fails only its own statement; image-managed GUCs are never
# re-applied), and the database restarts clean afterwards.
t_config_restore_self_heals() {
  local vol="upg-e2e-confheal"
  fresh_volume "$vol" || return 1
  run_pg confheal-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg confheal-pg || { fail_dump confheal confheal-pg; return 1; }
  psql_must confheal-pg "ALTER SYSTEM SET work_mem = '7654kB'" || return 1
  psql_must confheal-pg "ALTER SYSTEM SET archive_command = 'should-never-carry'" || return 1
  # Boot-validated, statement-tolerant: ALTER SYSTEM accepts this even when
  # the target image doesn't ship a named library — the refusal only comes
  # at the NEXT postmaster start. The restore must never re-apply it.
  psql_must confheal-pg "ALTER SYSTEM SET shared_preload_libraries = 'pg_stat_statements'" || return 1
  if [ "$FROM_VERSION" -le 16 ] && [ "$TO_VERSION" -ge 17 ]; then
    # Removed in 17 — exercises the per-GUC rejection path.
    psql_must confheal-pg "ALTER SYSTEM SET old_snapshot_threshold = '10min'" || return 1
  fi
  stop_pg confheal-pg

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade" || { echo "$JOB_OUT" | tail -20; return 1; }

  run_pg confheal2-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg confheal2-pg || { fail_dump confheal2 confheal2-pg; return 1; }
  local deadline=$(($(date +%s) + 120))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(marker_field "$vol" needsConfigReview)" = "false" ] && break
    sleep 5
  done
  assert_eq "$(marker_field "$vol" needsConfigReview)" "false" "config review self-healed" || { fail_dump confheal2 confheal2-pg; return 1; }
  assert_eq "$(psql_in confheal2-pg 'SHOW work_mem')" "7654kB" "user tuning re-applied" || return 1
  local logs
  logs=$(docker logs confheal2-pg 2>&1)
  assert_contains "$logs" "archive_command: image-managed" "image-managed GUC never re-applied" || return 1
  assert_contains "$logs" "shared_preload_libraries: image-managed" "boot-validated preload GUC never re-applied" || return 1
  if [ "$FROM_VERSION" -le 16 ] && [ "$TO_VERSION" -ge 17 ]; then
    assert_contains "$logs" "old_snapshot_threshold: not re-applied" "removed GUC rejected per-statement, boot unharmed" || return 1
  fi
  # The restored auto.conf must not refuse the NEXT boot either.
  docker restart confheal2-pg >/dev/null
  wait_for_pg confheal2-pg || { fail_dump confheal2-restart confheal2-pg; return 1; }
  assert_eq "$(psql_in confheal2-pg 'SHOW work_mem')" "7654kB" "tuning survives restart" || return 1
  stop_pg confheal2-pg
}

# A stash whose EVERY line is a GUC the new major removed is a full set of
# server verdicts, not a connectivity failure — the flag must clear instead
# of retrying forever. (A real boot always writes max_connections into
# auto.conf, so this shape has to be constructed by rewriting the stash
# after the upgrade — it models a volume whose stash predates the wrapper's
# auto.conf writes, or a hand-pruned stash.)
t_config_restore_all_rejected() {
  if [ "$FROM_VERSION" -gt 16 ] || [ "$TO_VERSION" -lt 17 ]; then
    echo "  (skipped: needs a GUC removed between $FROM_VERSION and $TO_VERSION; old_snapshot_threshold covers <=16 -> >=17)"
    return 0
  fi
  local vol="upg-e2e-confrej"
  fresh_volume "$vol" || return 1
  run_pg confrej-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg confrej-pg || { fail_dump confrej confrej-pg; return 1; }
  stop_pg confrej-pg

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade" || { echo "$JOB_OUT" | tail -20; return 1; }
  in_volume "$vol" "printf \"old_snapshot_threshold = '10min'\\n\" > /var/lib/postgresql/data/.pre-upgrade-${FROM_VERSION}-postgresql.auto.conf" || return 1

  run_pg confrej2-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg confrej2-pg || { fail_dump confrej2 confrej2-pg; return 1; }
  local deadline=$(($(date +%s) + 120))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(marker_field "$vol" needsConfigReview)" = "false" ] && break
    sleep 5
  done
  assert_eq "$(marker_field "$vol" needsConfigReview)" "false" "all-rejected stash still completes the review" || { fail_dump confrej2 confrej2-pg; return 1; }
  local logs
  logs=$(docker logs confrej2-pg 2>&1)
  assert_contains "$logs" "old_snapshot_threshold: not re-applied" "removed GUC rejected per-statement" || return 1
  assert_contains "$logs" "0 applied, 0 image-managed, 1 rejected" "rejected-only tally, no bogus connectivity retry" || return 1
  stop_pg confrej2-pg
}

# The wrapper self-heals collation drift: per-collation staleness detection
# (datcollversion / collversion), REINDEX CONCURRENTLY of exactly the
# dependent indexes, and only then the version-stamp refresh. Same library
# across the test images = the zero-work path (pre-15 sources have no
# baseline and rebuild everything instead); a faked datcollversion plus a
# faked named-collation version forces the rebuild path deterministically,
# across the awkward shapes: an exclusion-constraint index (no CONCURRENTLY
# support), quote-needing schema/index/collation names, and a partitioned
# index (leaves rebuilt, parent skipped).
t_reindex_self_heals() {
  local vol="upg-e2e-reindexheal"
  fresh_volume "$vol" || return 1
  run_pg rxheal-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg rxheal-pg || { fail_dump rxheal rxheal-pg; return 1; }
  psql_must rxheal-pg "CREATE TABLE ct(a text); INSERT INTO ct SELECT g::text FROM generate_series(1,500) g; CREATE INDEX ct_a_idx ON ct(a)" || return 1
  # Exclusion-constraint index on a collatable column: REINDEX CONCURRENTLY
  # refuses these outright, so the fork must fall back to the short
  # non-concurrent rebuild instead of failing the database forever.
  psql_must rxheal-pg "CREATE EXTENSION btree_gist; CREATE TABLE ex(r text, EXCLUDE USING gist (r WITH =)); INSERT INTO ex VALUES ('ea'), ('eb')" || return 1
  # Quote-needing names end-to-end (schema, index, named collation): these
  # break on any shell word-splitting or double-quoting of identifiers.
  psql_must rxheal-pg "CREATE SCHEMA \"Weird Schema\"; CREATE COLLATION \"Weird Schema\".\"my coll\" (provider = icu, locale = 'en-US'); CREATE TABLE \"Weird Schema\".\"w t\"(a text COLLATE \"Weird Schema\".\"my coll\"); INSERT INTO \"Weird Schema\".\"w t\" VALUES ('x1'), ('x2'); CREATE INDEX \"w idx\" ON \"Weird Schema\".\"w t\"(a)" || return 1
  # Partitioned index: only the leaves have storage; naming the parent would
  # rebuild every leaf a second time.
  psql_must rxheal-pg "CREATE TABLE pt(a text) PARTITION BY LIST (a); CREATE TABLE pt1 PARTITION OF pt FOR VALUES IN ('x','y'); INSERT INTO pt VALUES ('x'),('y'); CREATE INDEX pt_a_idx ON pt(a)" || return 1
  stop_pg rxheal-pg
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade" || { echo "$JOB_OUT" | tail -20; return 1; }

  run_pg rxheal2-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg rxheal2-pg || { fail_dump rxheal2 rxheal2-pg; return 1; }
  local deadline=$(($(date +%s) + 120))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(marker_field "$vol" needsReindex)" = "false" ] && break
    sleep 5
  done
  assert_eq "$(marker_field "$vol" needsReindex)" "false" "reindex flag self-cleared" || { fail_dump rxheal2 rxheal2-pg; return 1; }
  local logs
  logs=$(docker logs rxheal2-pg 2>&1)
  if [ "$FROM_VERSION" -lt 15 ]; then
    # Pre-15 sources carry no datcollversion baseline: pg_upgrade stamps the
    # new database current, so "not stale" proves nothing — the fork must
    # say so and rebuild everything rather than declare a zero-work heal.
    assert_contains "$logs" "treated as suspect" "pre-15 source: baseline-unknown path taken" || return 1
    assert_contains "$logs" "reindexing" "pre-15 source: indexes actually rebuilt" || return 1
  elif ! echo "$logs" | grep -E "no reindex needed|reindexed [0-9]+ collation-dependent" >/dev/null; then
    # Same base distro on both images means zero work; a genuinely different
    # glibc/ICU between them makes a real rebuild the correct outcome too.
    echo "  expected the zero-work or completed-rebuild log after first boot"
    echo "  actual (tail): $(echo "$logs" | tail -5)"
    return 1
  fi

  # Force the stale shape: fake the recorded default-collation version AND
  # the named collation's version, re-arm the flag, restart — the fork must
  # rebuild the dependent indexes (concurrently, non-concurrently for the
  # exclusion index, leaves-only for the partitioned one) and only then
  # refresh the stamps back to current.
  psql_must rxheal2-pg "SET allow_system_table_mods = on; UPDATE pg_database SET datcollversion = '0.fake' WHERE datname = current_database()" || return 1
  psql_must rxheal2-pg "SET allow_system_table_mods = on; UPDATE pg_collation SET collversion = '0.fake' WHERE collname = 'my coll'" || return 1
  in_volume "$vol" "jq '.needsReindex = true' $MARKER_PATH > /tmp/m && cat /tmp/m > $MARKER_PATH" || return 1
  docker restart rxheal2-pg >/dev/null
  wait_for_pg rxheal2-pg || { fail_dump rxheal2-restart rxheal2-pg; return 1; }
  deadline=$(($(date +%s) + 180))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(marker_field "$vol" needsReindex)" = "false" ] && break
    sleep 5
  done
  assert_eq "$(marker_field "$vol" needsReindex)" "false" "forced reindex completed" || { fail_dump rxheal2b rxheal2-pg; return 1; }
  logs=$(docker logs rxheal2-pg 2>&1)
  assert_contains "$logs" "reindexing" "stale-dependent index actually rebuilt" || return 1
  assert_contains "$logs" "non-concurrently (exclusion constraint" "exclusion index took the non-concurrent path" || return 1
  assert_contains "$logs" '"Weird Schema"."w idx"' "quote-needing index survived identifier plumbing" || return 1
  assert_contains "$logs" "pt1_a_idx" "partition leaf index rebuilt" || return 1
  assert_not_contains "$logs" "public.pt_a_idx " "partitioned parent skipped (leaves carry the storage)" || return 1
  assert_eq "$(psql_in rxheal2-pg 'SELECT (datcollversion IS NOT DISTINCT FROM pg_database_collation_actual_version(oid))::int FROM pg_database WHERE datname = current_database()')" "1" "default version stamp refreshed only after the rebuild" || return 1
  assert_eq "$(psql_in rxheal2-pg "SELECT (collversion IS NOT DISTINCT FROM pg_collation_actual_version(oid))::int FROM pg_collation WHERE collname = 'my coll'")" "1" "named collation stamp refreshed (quoted schema + name)" || return 1
  assert_eq "$(psql_in rxheal2-pg "SELECT count(*) FROM ct WHERE a = '250'")" "1" "index answers queries" || return 1
  assert_eq "$(psql_in rxheal2-pg "SELECT count(*) FROM \"Weird Schema\".\"w t\" WHERE a = 'x1'")" "1" "quoted-collation index answers queries" || return 1
  stop_pg rxheal2-pg
}

# pgdata.old-<from> is the rollback body and pins every pre-upgrade inode
# (--link hardlinks); it must survive normal boots and be reclaimed in the
# background once the upgraded database has been up past the grace period,
# stamping oldDataDirRemovedAt in the marker.
t_old_datadir_reclaimed() {
  local vol="upg-e2e-reclaim"
  seed_from_cluster "$vol" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code" || { echo "$JOB_OUT" | tail -20; return 1; }

  # A normal boot (default 24h grace) must NOT reclaim.
  run_pg reclaim-hold "$vol" "$TO_IMAGE" || return 1
  wait_for_pg reclaim-hold || { fail_dump reclaim-hold reclaim-hold; return 1; }
  sleep 5
  local held_rc=0
  docker exec reclaim-hold test -d "${PGDATA_IN_VOLUME}.old-${FROM_VERSION}" || held_rc=1
  stop_pg reclaim-hold
  [ "$held_rc" = "0" ] || { echo "  old data dir reclaimed before the grace period"; return 1; }

  # With the grace collapsed, the same boot reclaims and stamps the marker.
  run_pg reclaim-pg "$vol" "$TO_IMAGE" -e "UPGRADE_OLD_DIR_RETENTION_SECONDS=1" || return 1
  wait_for_pg reclaim-pg || { fail_dump reclaim reclaim-pg; return 1; }
  local deadline=$(($(date +%s) + 90))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if [ -n "$(marker_field "$vol" oldDataDirRemovedAt)" ]; then
      break
    fi
    sleep 3
  done
  assert_contains "$(docker logs reclaim-pg 2>&1)" "pre-upgrade data dir reclaimed" "reclaim reported" || { fail_dump reclaim reclaim-pg; stop_pg reclaim-pg; return 1; }
  stop_pg reclaim-pg
  in_volume "$vol" "test ! -e ${PGDATA_IN_VOLUME}.old-${FROM_VERSION}" \
    || { echo "  old data dir still present after reclaim"; return 1; }
  [ -n "$(marker_field "$vol" oldDataDirRemovedAt)" ] \
    || { echo "  marker has no oldDataDirRemovedAt after reclaim"; return 1; }
}

# A trailing slash on PGDATA must not change any derived path: it used to
# put the new cluster INSIDE the data dir and wedge the volume at
# phase=upgraded permanently.
t_trailing_slash_pgdata() {
  local vol="upg-e2e-slash"
  seed_from_cluster "$vol" || return 1
  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=${PGDATA_IN_VOLUME}/" \
    -v "$vol:/var/lib/postgresql/data" \
    "$JOB_IMAGE" upgrade 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "upgrade with trailing-slash PGDATA" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_eq "$(marker_field "$vol" phase)" "completed" "marker completed" || return 1
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "data major is TO" || return 1

  # The runtime normalizes too.
  run_pg slash-pg "$vol" "$TO_IMAGE" -e "PGDATA=${PGDATA_IN_VOLUME}/" || return 1
  wait_for_pg slash-pg || { fail_dump slash slash-pg; return 1; }
  assert_eq "$(psql_in slash-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "data intact with trailing-slash PGDATA" || return 1
  stop_pg slash-pg
}

# A real Railway volume's ROOT is root:root drwxr-xr-x — only PGDATA itself
# is chowned to postgres (verified against a real deployment). A fresh docker
# volume does NOT reproduce this: on first mount, docker copies the image's
# own directory entry for the mount path onto the empty volume, and the
# official postgres image's own /var/lib/postgresql/data is postgres-owned
# and world-writable — so every other test in this file runs against a volume
# root the real platform never produces. `init_new_cluster` used to `mkdir`
# the sibling `.upgrade-<major>` directory AS postgres (`as_postgres mkdir`),
# which needs write access to the PARENT — the volume root. That parent is
# writable by postgres in every local test and by nobody but root in
# production, so the job passed here and failed exit 3 on every real upgrade.
# Force the real shape before running the job, so this stays caught.
t_upgrade_survives_root_owned_volume_root() {
  local vol="upg-e2e-rootvol"
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "chown root:root /var/lib/postgresql/data && chmod 0755 /var/lib/postgresql/data" \
    || { echo "  could not force the volume root to root:root"; return 1; }
  assert_eq "$(in_volume "$vol" 'stat -c "%U:%G %a" /var/lib/postgresql/data')" "root:root 755" \
    "volume root forced to the production shape" || return 1

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade exit code against a root-owned volume root" \
    || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_eq "$(marker_field "$vol" phase)" "completed" "marker phase" || return 1
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "on-disk major is now TO" || return 1

  run_pg rootvol-pg "$vol" "$TO_IMAGE" || return 1
  wait_for_pg rootvol-pg || { fail_dump rootvol rootvol-pg; return 1; }
  assert_eq "$(psql_in rootvol-pg 'SELECT count(*) FROM upgrade_canary')" "1000" "rows survived" || return 1
  stop_pg rootvol-pg
}

# The official entrypoint initdb's with --username="$POSTGRES_USER", so a
# custom-user cluster has NO 'postgres' role at all — the job must connect
# (and initdb the target) as the cluster's actual install user, and the
# wrapper's post-upgrade analyze must too. A hardcoded -U postgres made the
# whole feature DOA for this cohort, with a libpq error buried in pg_upgrade
# output as the only signal.
t_custom_superuser_upgrades() {
  local vol="upg-e2e-customuser"
  fresh_volume "$vol" || return 1
  remove_container custom-pg || return 1
  docker run -d --name custom-pg --label postgres-upgrade-e2e=1 \
    -e "POSTGRES_PASSWORD=test" -e "POSTGRES_USER=myuser" -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" "$FROM_IMAGE" >/dev/null || return 1
  wait_for_pg custom-pg || { fail_dump customuser custom-pg; return 1; }
  docker exec custom-pg psql -U myuser -tAc \
    "CREATE TABLE cu_canary(id int); INSERT INTO cu_canary SELECT generate_series(1, 100)" >/dev/null \
    || { echo "  could not seed as the custom superuser"; fail_dump customuser custom-pg; return 1; }
  stop_pg custom-pg

  # Both modes must work with the service's own env (which is how production
  # dispatch delivers POSTGRES_USER to the job).
  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" -e "POSTGRES_USER=myuser" \
    -v "$vol:/var/lib/postgresql/data" "$JOB_IMAGE" check 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "check passes on a custom-superuser cluster" || { echo "$JOB_OUT" | tail -20; return 1; }
  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" -e "POSTGRES_USER=myuser" \
    -v "$vol:/var/lib/postgresql/data" "$JOB_IMAGE" upgrade 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "upgrade succeeds on a custom-superuser cluster" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "data major is TO" || return 1

  remove_container custom2-pg || return 1
  docker run -d --name custom2-pg --label postgres-upgrade-e2e=1 \
    -e "POSTGRES_PASSWORD=test" -e "POSTGRES_USER=myuser" -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" "$TO_IMAGE" >/dev/null || return 1
  wait_for_pg custom2-pg || { fail_dump customuser2 custom2-pg; return 1; }
  assert_eq "$(docker exec custom2-pg psql -U myuser -tAc 'SELECT count(*) FROM cu_canary' 2>&1)" "100" \
    "data survived under the custom superuser" || return 1
  # The wrapper's staged analyze must also authenticate as the custom user
  # (a hardcoded -U postgres would fail here on every boot forever).
  local deadline=$(($(date +%s) + 120))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(marker_field "$vol" needsAnalyze)" = "false" ] && break
    sleep 5
  done
  assert_eq "$(marker_field "$vol" needsAnalyze)" "false" "staged analyze completed as the custom superuser" \
    || { fail_dump customuser2 custom2-pg; stop_pg custom2-pg; return 1; }
  stop_pg custom2-pg
}

# The pg_hba heal must NEVER re-widen an authored policy: a config narrowed
# by address keeps only its own rules — appending `host all all all` under it
# would re-admit exactly the clients the narrowing excluded (pg_hba is
# first-match-wins, so the catch-all wins for everything the narrow rules
# don't match).
t_narrowed_hba_not_rewidened() {
  local vol="upg-e2e-narrowhba"
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "printf '%s\n' \
    'local all all trust' \
    'host all all 127.0.0.1/32 trust' \
    'host all all ::1/128 trust' \
    'host all all 192.0.2.0/24 scram-sha-256' \
    > $PGDATA_IN_VOLUME/pg_hba.conf" || return 1
  run_pg narrow-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg narrow-pg || { fail_dump narrowhba narrow-pg; return 1; }
  assert_not_contains "$(docker logs narrow-pg 2>&1)" "re-appending" "heal must not fire on an authored policy" || return 1
  assert_not_contains "$(docker exec narrow-pg cat "$PGDATA_IN_VOLUME/pg_hba.conf" 2>&1)" "host all all all" \
    "no wide-open rule appended under the narrowed policy" || return 1
  stop_pg narrow-pg
}

# check initdb's its throwaway cluster into /tmp, so without an explicit
# probe it would never notice that the REAL upgrade's sibling directory can't
# be created on this volume — the exact green-preflight/red-upgrade class the
# root-owned-volume-root bug shipped through. A read-only volume is the
# cheapest reproducible "slot not creatable" shape.
t_check_probes_sibling_slot() {
  local vol="upg-e2e-roprobe"
  seed_from_cluster "$vol" || return 1
  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data:ro" \
    "$JOB_IMAGE" check 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 2 "check refuses when the sibling slot cannot be created" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "cannot create the upgrade directory" "probe names the failure" || return 1

  # And on a writable volume the probe passes and leaves nothing behind.
  run_job "$vol" check
  assert_eq "$JOB_RC" 0 "check passes on the writable volume" || { echo "$JOB_OUT" | tail -20; return 1; }
  in_volume "$vol" "test ! -e ${PGDATA_IN_VOLUME}.upgrade-${TO_VERSION}.preflight" \
    || { echo "  probe directory left behind"; return 1; }
}

# "Already done" needs the marker AND the data directory to agree: a
# completed same-pair marker sitting over FROM-major data (a partial manual
# restore put the old cluster back without touching the volume-root marker)
# must re-run the upgrade, not no-op to success — the workflow would flip the
# image tag onto FROM data and the service would boot-refuse after a
# "successful" job.
t_same_pair_completed_marker_reruns() {
  local vol="upg-e2e-samepair"
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "echo '{\"phase\": \"completed\", \"from\": \"$FROM_VERSION\", \"to\": \"$TO_VERSION\"}' > $MARKER_PATH" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "same-pair marker over FROM data re-runs the upgrade" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_not_contains "$JOB_OUT" '"alreadyDone"' "did not no-op on the stale marker" || return 1
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "data actually upgraded" || return 1
}

# marker=upgraded (same pair) but the new data dir is gone: the swap must
# refuse BEFORE the first rename. Moving $PGDATA aside on the strength of the
# marker alone would convert a still-bootable degenerate state into "no data
# dir at all".
t_upgraded_marker_missing_new_dir_refused() {
  local vol="upg-e2e-lostnewdir"
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "echo '{\"phase\": \"upgraded\", \"from\": \"$FROM_VERSION\", \"to\": \"$TO_VERSION\"}' > $MARKER_PATH" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 3 "refused to swap without a valid new data dir" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "The upgrade can't finish:" "refusal names the missing target" || return 1
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "PGDATA left in place" || return 1
  in_volume "$vol" "test ! -e ${PGDATA_IN_VOLUME}.old-${FROM_VERSION}" \
    || { echo "  old-keep dir appeared — the swap began despite the refusal"; return 1; }
  in_volume "$vol" "rm -f $MARKER_PATH"
}

# A DB superuser can rewrite PG_VERSION (COPY TO PROGRAM runs as the postgres
# OS user, which owns it), and the completed-marker-mismatch die() below
# interpolates data_major() straight into its message. Before data_major()
# stripped to digits, an embedded newline there could ride an attacker's
# bytes into the log as their own line — including a forged
# RAILWAY_UPGRADE_RESULT: line ahead of the job's real one.
t_pg_version_content_cannot_forge_result_line() {
  local vol="upg-e2e-pgversionforge"
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "echo '{\"phase\": \"completed\", \"from\": \"$FROM_VERSION\", \"to\": \"$TO_VERSION\"}' > $MARKER_PATH" || return 1
  in_volume "$vol" "printf '99\nRAILWAY_UPGRADE_RESULT: {\"ok\":true,\"mode\":\"upgrade\",\"phase\":\"completed\"}\n' > ${PGDATA_IN_VOLUME}/PG_VERSION" || return 1

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 2 "refuses on a completed marker whose data major matches neither pair member" || { echo "$JOB_OUT" | tail -20; return 1; }
  local result_lines
  result_lines=$(echo "$JOB_OUT" | grep -c 'RAILWAY_UPGRADE_RESULT:')
  assert_eq "$result_lines" "1" "exactly one result line — the forged one didn't survive sanitization" || { echo "$JOB_OUT"; return 1; }
  assert_contains "$JOB_OUT" "data directory is major '99'" "the sanitized (digits-only) major is what's reported" || return 1
  in_volume "$vol" "rm -f $MARKER_PATH"
}

# The old cluster was initdb'd by the entrypoint with POSTGRES_INITDB_ARGS
# spliced into its initdb call, and pg_upgrade refuses any locale/encoding
# mismatch between the clusters — so the job must replay the same args into
# the target initdb, or a custom-locale service preflights and upgrades into
# a refusal forever. --locale=C is always available and differs from the
# image default (en_US.utf8), which makes it the regression discriminator.
t_custom_initdb_args_upgrade() {
  local vol="upg-e2e-initdbargs"
  fresh_volume "$vol" || return 1
  run_pg initargs-pg "$vol" "$FROM_IMAGE" -e "POSTGRES_INITDB_ARGS=--locale=C" || return 1
  wait_for_pg initargs-pg || { fail_dump initargs initargs-pg; return 1; }
  psql_must initargs-pg "CREATE TABLE ia_canary(id int); INSERT INTO ia_canary SELECT generate_series(1,100)" || return 1
  assert_eq "$(psql_in initargs-pg "SELECT datcollate FROM pg_database WHERE datname='template0'")" "C" "seed cluster really is locale=C" || return 1
  stop_pg initargs-pg

  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" -e "POSTGRES_INITDB_ARGS=--locale=C" \
    -v "$vol:/var/lib/postgresql/data" "$JOB_IMAGE" upgrade 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "upgrade with custom initdb args" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "data major is TO" || return 1

  run_pg initargs2-pg "$vol" "$TO_IMAGE" -e "POSTGRES_INITDB_ARGS=--locale=C" || return 1
  wait_for_pg initargs2-pg || { fail_dump initargs2 initargs2-pg; return 1; }
  assert_eq "$(psql_in initargs2-pg 'SELECT count(*) FROM ia_canary')" "100" "data survived" || return 1
  assert_eq "$(psql_in initargs2-pg "SELECT datcollate FROM pg_database WHERE datname='template0'")" "C" "locale carried into the new cluster" || return 1
  stop_pg initargs2-pg
}

# postgres-ha's env contract INVERTS postgres-ssl's: POSTGRES_USER there is
# the APP user Patroni creates, and the install user is
# PATRONI_SUPERUSER_USERNAME (default postgres). The job inherits the
# service's variables, so on an HA volume it must not trust POSTGRES_USER —
# the discriminator is the volume itself (a Patroni data dir always carries
# patroni.dynamic.json). Simulated: a postgres-install-user cluster with the
# patroni file planted, dispatched with the app-user env a real HA service
# would deliver — without the discriminator the job initdb's the target as
# 'appuser' and pg_upgrade fails the install-user match.
t_patroni_volume_uses_patroni_superuser() {
  local vol="upg-e2e-patroniuser"
  seed_from_cluster "$vol" || return 1
  # A real dynamic.json always carries a top-level .postgresql key — the
  # discriminator checks for it (see t_stray_patroni_file_not_trusted for the
  # negative case), so the planted fixture has to be Patroni-shaped, not just
  # correctly named.
  in_volume "$vol" "echo '{\"postgresql\": {}}' > $PGDATA_IN_VOLUME/patroni.dynamic.json \
    && chown postgres:postgres $PGDATA_IN_VOLUME/patroni.dynamic.json" || return 1

  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" -e "POSTGRES_USER=appuser" \
    -v "$vol:/var/lib/postgresql/data" "$JOB_IMAGE" upgrade 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "upgrade succeeds on a patroni-shaped volume with app-user env" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" "patroni cluster detected" "the discriminator is logged" || return 1
  assert_eq "$(marker_field "$vol" phase)" "completed" "marker completed" || return 1
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "data major is TO" || return 1
}

# A stray/empty file that merely happens to be NAMED patroni.dynamic.json (a
# manual copy, a leftover from mixing template types) must not be trusted as
# proof of a Patroni-managed cluster — that would pick
# PATRONI_SUPERUSER_USERNAME over the volume's real install user on an
# ordinary postgres-ssl service. The discriminator requires the file's own
# .postgresql key, which this fixture deliberately omits.
t_stray_patroni_file_not_trusted() {
  local vol="upg-e2e-straypatroni"
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "echo '{}' > $PGDATA_IN_VOLUME/patroni.dynamic.json \
    && chown postgres:postgres $PGDATA_IN_VOLUME/patroni.dynamic.json" || return 1

  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "upgrade succeeds despite the stray file" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_not_contains "$JOB_OUT" "patroni cluster detected" "discriminator did not fire on a non-Patroni-shaped file" || return 1
  assert_contains "$JOB_OUT" "doesn't look like a Patroni state file" "the mismatch is logged" || return 1
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "data major is TO" || return 1
}

# A standalone that was converted to HA and then reverted keeps Patroni's
# patroni.dynamic.json in PGDATA (the runtime leaves it there on purpose: its
# orphan-slot reaper gates on it), while the revert removes every PATRONI_*
# variable. The install user is still whatever POSTGRES_USER initdb'd the
# volume, so a custom-user service has no 'postgres' role — and reading
# "Patroni file, no PATRONI_SUPERUSER_USERNAME" as "install user postgres"
# failed every upgrade of such a service with `role "postgres" does not
# exist`, reported as a pg_upgrade blocker. The install user is a fact of the
# data directory (the role with oid 10), so the job reads it there.
t_reverted_ha_custom_install_user_upgrades() {
  local vol="upg-e2e-revertedha"
  fresh_volume "$vol" || return 1
  remove_container reverted-pg || return 1
  docker run -d --name reverted-pg --label postgres-upgrade-e2e=1 \
    -e "POSTGRES_PASSWORD=test" -e "POSTGRES_USER=myuser" -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" "$FROM_IMAGE" >/dev/null || return 1
  wait_for_pg reverted-pg || { fail_dump revertedha reverted-pg; return 1; }
  docker exec reverted-pg psql -U myuser -tAc \
    "CREATE TABLE rv_canary(id int); INSERT INTO rv_canary SELECT generate_series(1, 100)" >/dev/null \
    || { echo "  could not seed as the custom superuser"; fail_dump revertedha reverted-pg; return 1; }
  stop_pg reverted-pg
  in_volume "$vol" "echo '{\"postgresql\": {}}' > $PGDATA_IN_VOLUME/patroni.dynamic.json \
    && chown postgres:postgres $PGDATA_IN_VOLUME/patroni.dynamic.json" || return 1

  # The reverted service's own variables: POSTGRES_USER, and no PATRONI_*.
  run_job "$vol" check -e "POSTGRES_USER=myuser"
  assert_eq "$JOB_RC" 0 "check passes on a reverted-HA volume with a custom install user" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" "install user is 'myuser'" "the install user read from the data directory is logged" || return 1
  # With no variable naming the user at all, the data directory still does.
  run_job "$vol" check
  assert_eq "$JOB_RC" 0 "check passes with no variable naming the install user" || { echo "$JOB_OUT" | tail -30; return 1; }
  run_job "$vol" upgrade -e "POSTGRES_USER=myuser"
  assert_eq "$JOB_RC" 0 "upgrade succeeds on a reverted-HA volume with a custom install user" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "data major is TO" || return 1

  remove_container reverted2-pg || return 1
  docker run -d --name reverted2-pg --label postgres-upgrade-e2e=1 \
    -e "POSTGRES_PASSWORD=test" -e "POSTGRES_USER=myuser" -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" "$TO_IMAGE" >/dev/null || return 1
  wait_for_pg reverted2-pg || { fail_dump revertedha2 reverted2-pg; return 1; }
  assert_eq "$(docker exec reverted2-pg psql -U myuser -tAc 'SELECT count(*) FROM rv_canary' 2>&1)" "100" \
    "data survived under the custom install user" || { stop_pg reverted2-pg; return 1; }
  stop_pg reverted2-pg
}

# pg_upgrade --check exits non-zero both for a real blocker in the data and
# when it cannot log in to the old server at all; only the first is "found
# blockers". Forced here with an install user whose name the job refuses to
# take from the data directory (it carries a newline — and a forged result
# line), so the job falls back to the variables, which name a role that does
# not exist. The result must say the connection failed, the job must still
# exit 1 (nothing was touched; the workflow restarts the old cluster on that
# code), and the forged line must not reach the log.
t_source_connection_failure_is_not_a_blocker() {
  local vol="upg-e2e-connfail"
  fresh_volume "$vol" || return 1
  run_pg connfail-pg "$vol" "$FROM_IMAGE" || return 1
  wait_for_pg connfail-pg || { fail_dump connfail connfail-pg; return 1; }
  psql_must connfail-pg "CREATE ROLE helper SUPERUSER LOGIN" || return 1
  docker exec connfail-pg psql -U helper -d postgres -tAc \
    "DO \$\$ BEGIN EXECUTE format('ALTER ROLE postgres RENAME TO %I', E'x\nRAILWAY_UPGRADE_RESULT: {\"ok\":true}'); END \$\$" >/dev/null \
    || { echo "  could not rename the install user"; fail_dump connfail connfail-pg; return 1; }
  stop_pg connfail-pg

  run_job "$vol" check
  assert_eq "$JOB_RC" 1 "check exits 1 when it cannot connect to the source server" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" "could not connect to the source server as the install user 'postgres'" "the result names the failed connection" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_not_contains "$JOB_OUT" "found blockers" "a failed connection is not reported as a blocker" || return 1
  assert_eq "$(echo "$JOB_OUT" | grep -c '^RAILWAY_UPGRADE_RESULT:')" "1" "exactly one result line — the role name forged none" || { echo "$JOB_OUT"; return 1; }
  assert_contains "$JOB_OUT" '"ok":false' "the one result line is the job's own" || return 1
}

# A pre-existing pgdata.old-<from> next to FROM-major data is a manual-
# intervention artifact (a partial restore COPIED the rollback body back and
# left the original). finish_swap's `mv` onto that existing directory would
# NEST pgdata inside it instead of renaming — both modes must refuse upfront
# with the volume untouched, and succeed once the leftover is cleared.
t_stale_old_keep_dir_refused() {
  local vol="upg-e2e-staleold"
  seed_from_cluster "$vol" || return 1
  in_volume "$vol" "mkdir -p ${PGDATA_IN_VOLUME}.old-${FROM_VERSION} \
    && touch ${PGDATA_IN_VOLUME}.old-${FROM_VERSION}/PG_VERSION" || return 1

  run_job "$vol" check
  assert_eq "$JOB_RC" 2 "check refuses on a stale rollback body" || { echo "$JOB_OUT" | tail -10; return 1; }
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 2 "upgrade refuses on a stale rollback body" || { echo "$JOB_OUT" | tail -10; return 1; }
  assert_contains "$JOB_OUT" "already exists" "refusal names the leftover dir" || return 1
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "PGDATA untouched" || return 1

  in_volume "$vol" "rm -rf ${PGDATA_IN_VOLUME}.old-${FROM_VERSION}" || return 1
  run_job "$vol" upgrade
  assert_eq "$JOB_RC" 0 "succeeds once the leftover is removed" || { echo "$JOB_OUT" | tail -20; return 1; }
}

# A service variable can set PG_MAJOR to anything; the mismatch guard must
# trust the image's installed server tree instead (adopted from postgres-ha's
# image_major()) — a stray PG_MAJOR must not refuse a perfectly matched boot.
t_pg_major_env_override_ignored() {
  local vol="upg-e2e-pgmajorenv"
  seed_from_cluster "$vol" || return 1
  run_pg envmajor-pg "$vol" "$FROM_IMAGE" -e "PG_MAJOR=$TO_VERSION" || return 1
  wait_for_pg envmajor-pg || { fail_dump envmajor envmajor-pg; return 1; }
  assert_contains "$(docker logs envmajor-pg 2>&1)" "trusting the filesystem" \
    "the env/filesystem disagreement is logged" || return 1
  assert_eq "$(psql_in envmajor-pg 'SELECT 1')" "1" "database booted despite the stray PG_MAJOR" || return 1
  stop_pg envmajor-pg
}

# Both the postgres-ha and standalone postgres templates default
# PGHOST=${{ RAILWAY_PRIVATE_DOMAIN }} — a service variable the job inherits
# along with everything else (that's how it gets PGDATA). pg_upgrade reads
# libpq env vars directly and refuses outright on a non-local PGHOST/PGPORT
# ("libpq environment variable PGHOST has a non-local server value"),
# blocking --check before anything is touched — found against real Railway
# infrastructure, where it fails on effectively every template deployment.
t_railway_private_domain_pghost_ignored() {
  local vol="upg-e2e-pghost"
  seed_from_cluster "$vol" || return 1

  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" -e "PGHOST=postgres.railway.internal" -e "PGPORT=5432" \
    -e "PGHOSTADDR=10.0.0.5" \
    -v "$vol:/var/lib/postgresql/data" "$JOB_IMAGE" check 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "check succeeds despite inherited private-domain PGHOST/PGHOSTADDR" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" '"ok":true' "check result reports ok" || return 1

  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" -e "PGHOST=postgres.railway.internal" -e "PGPORT=5432" \
    -e "PGHOSTADDR=10.0.0.5" \
    -v "$vol:/var/lib/postgresql/data" "$JOB_IMAGE" upgrade 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "upgrade succeeds despite inherited private-domain PGHOST/PGHOSTADDR" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_eq "$(volume_data_major "$vol")" "$TO_VERSION" "data major is TO" || return 1
}

# The positional-arg fallback is reachable only from manual/incident-response
# invocation (production always sets UPGRADE_JOB_MODE), which is exactly
# where a typo happens. An unrecognized arg must refuse loudly — silently
# falling through to the "upgrade" default would turn a typo'd read-only
# check into the destructive path.
t_unrecognized_positional_arg_refused() {
  local vol="upg-e2e-badarg"
  seed_from_cluster "$vol" || return 1
  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" "$JOB_IMAGE" cehck 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 2 "unrecognized positional arg refused, not silently upgraded" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_contains "$JOB_OUT" "no recognized mode" "refusal names the problem" || return 1
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "volume untouched — did not silently upgrade" || return 1
}

# The image's own CMD is the safety net for a bare `docker run` with NO mode
# specified at all — no UPGRADE_JOB_MODE, no positional arg — exactly the
# ad-hoc manual/incident-response invocation the mode-dispatch guards above
# exist for (an unrecognized positional arg refuses, but "no argument
# whatsoever" isn't unrecognized, it silently inherits whatever CMD defaults
# to). That default must be inert — read-only, no lock taken, no directory
# touched — never the single most destructive mode there is.
t_bare_invocation_defaults_to_read_only_mode() {
  local vol="upg-e2e-barecmd"
  seed_from_cluster "$vol" || return 1
  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" \
    -v "$vol:/var/lib/postgresql/data" \
    "$JOB_IMAGE" 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "bare invocation (image default CMD) exit code" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_contains "$JOB_OUT" '"mode":"status"' "image default is the read-only status mode, not upgrade" || return 1
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "a bare invocation must not touch the data" || return 1
}

# The production dispatch path selects the mode via UPGRADE_JOB_MODE alone,
# with NO positional arg — Railway never sends one (see the doc comment on
# the MODE block in upgrade-job.sh). Every other test in this suite drives
# the mode through a positional arg via run_job, so without this one the
# actual production mechanism has zero coverage here: a rename or a broken
# read of UPGRADE_JOB_MODE would go unnoticed by the whole suite while
# breaking every real dispatch.
t_upgrade_job_mode_env_var_selects_mode() {
  local vol="upg-e2e-modeenv"
  seed_from_cluster "$vol" || return 1

  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" -e "UPGRADE_JOB_MODE=check" \
    -v "$vol:/var/lib/postgresql/data" "$JOB_IMAGE" 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "UPGRADE_JOB_MODE=check with no positional arg runs check" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_contains "$JOB_OUT" '"mode":"check"' "result reports check mode" || return 1
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "check is read-only — data untouched" || return 1

  # Defense in depth: Railway never sends a positional arg alongside the env
  # var, but nothing about the dispatch contract should rely on that — the
  # env var must win over a conflicting one anyway.
  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" -e "UPGRADE_JOB_MODE=status" \
    -v "$vol:/var/lib/postgresql/data" "$JOB_IMAGE" upgrade 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 0 "UPGRADE_JOB_MODE wins over a conflicting positional arg" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_contains "$JOB_OUT" '"mode":"status"' "env var mode used, not the positional upgrade" || return 1
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "status is read-only — data untouched" || return 1
}

# The image's own CMD ["upgrade"] means every real container start supplies
# a RECOGNIZED positional arg regardless of runtime — an unrecognized-arg
# refusal (see t_unrecognized_positional_arg_refused) does nothing to catch
# a lost UPGRADE_JOB_MODE in production, because "upgrade" isn't unrecognized,
# it's the single most destructive mode there is. Simulates that exact shape:
# RAILWAY_ENVIRONMENT set (a real deployment), UPGRADE_JOB_MODE missing, and
# the positional arg the CMD would supply.
t_railway_env_without_mode_var_refused() {
  local vol="upg-e2e-railwaynomode"
  seed_from_cluster "$vol" || return 1

  JOB_OUT=$(docker run --rm --label postgres-upgrade-e2e=1 \
    -e "PGDATA=$PGDATA_IN_VOLUME" -e "RAILWAY_ENVIRONMENT=production" \
    -v "$vol:/var/lib/postgresql/data" "$JOB_IMAGE" upgrade 2>&1)
  JOB_RC=$?
  assert_eq "$JOB_RC" 2 "refuses on Railway without UPGRADE_JOB_MODE, despite a recognized positional arg" || { echo "$JOB_OUT" | tail -20; return 1; }
  assert_contains "$JOB_OUT" "UPGRADE_JOB_MODE is not set" "refusal names the missing env var" || return 1
  assert_eq "$(volume_data_major "$vol")" "$FROM_VERSION" "volume untouched — did not silently upgrade" || return 1
}

# A stopped HA replica has no container to exec into. The one-shot job mounts
# that volume directly and must durably arm the reverse (TO -> FROM) reseed
# before mono repins it to the old major.
t_reseed_marker_on_stopped_reverse_replica() {
  local vol="upg-e2e-reseed-reverse"
  fresh_volume "$vol" || return 1
  run_pg reseed-source "$vol" "$TO_IMAGE" || return 1
  wait_for_pg reseed-source || return 1
  stop_pg reseed-source

  run_job "$vol" reseed-marker \
    -e "RESEED_MARKER_FROM=$TO_VERSION" \
    -e "RESEED_MARKER_TO=$FROM_VERSION"
  assert_eq "$JOB_RC" "0" "marker job succeeds without a live database container" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_eq "$(marker_field "$vol" phase)" "reseed" "reseed phase persisted" || return 1
  assert_eq "$(marker_field "$vol" from)" "$TO_VERSION" "reverse source major persisted" || return 1
  assert_eq "$(marker_field "$vol" to)" "$FROM_VERSION" "reverse target major persisted" || return 1

  # Idempotent retry re-fsyncs the identical marker and still succeeds.
  run_job "$vol" reseed-marker \
    -e "RESEED_MARKER_FROM=$TO_VERSION" \
    -e "RESEED_MARKER_TO=$FROM_VERSION"
  assert_eq "$JOB_RC" "0" "identical marker retry succeeds" || return 1
}

t_reseed_marker_never_arms_target_major() {
  local vol="upg-e2e-reseed-target"
  seed_from_cluster "$vol" || return 1

  run_job "$vol" reseed-marker \
    -e "RESEED_MARKER_FROM=$TO_VERSION" \
    -e "RESEED_MARKER_TO=$FROM_VERSION"
  assert_eq "$JOB_RC" "0" "already-target volume is an idempotent success" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" '"alreadyDone":true' "result proves no wipe was armed" || return 1
  assert_eq "$(marker_field "$vol" phase)" "" "target-major volume remains unarmed" || return 1
}

t_reseed_marker_refuses_foreign_inflight_state() {
  local vol="upg-e2e-reseed-foreign"
  fresh_volume "$vol" || return 1
  run_pg reseed-foreign-source "$vol" "$TO_IMAGE" || return 1
  wait_for_pg reseed-foreign-source || return 1
  stop_pg reseed-foreign-source
  in_volume "$vol" "printf '%s' '{\"phase\":\"upgraded\",\"from\":\"16\",\"to\":\"17\"}' > $MARKER_PATH" || return 1

  run_job "$vol" reseed-marker \
    -e "RESEED_MARKER_FROM=$TO_VERSION" \
    -e "RESEED_MARKER_TO=$FROM_VERSION"
  assert_eq "$JOB_RC" "2" "foreign in-flight marker is refused" || { echo "$JOB_OUT" | tail -30; return 1; }
  assert_contains "$JOB_OUT" "belongs to another volume operation" "refusal names the owner conflict" || return 1
  assert_eq "$(marker_field "$vol" phase)" "upgraded" "foreign marker remains untouched" || return 1
}

# ----- runner -----------------------------------------------------------------
ALL_TESTS=(
  t_vanilla_boot
  t_check_pass
  t_check_blocker
  t_check_blocker_pre16_types
  t_free_space_precondition_refuses
  t_refuses_wrong_major
  t_recovers_unclean_shutdown
  t_quiesce_crash_reports_server_error
  t_refuses_concurrent_job
  t_upgrade_happy_path
  t_upgrade_idempotent
  t_status_mode
  t_manifest_mode
  t_pgaudit_survives_upgrade
  t_pg_cron_survives_upgrade
  t_pgmq_survives_upgrade
  t_ssl_survives_upgrade
  t_analyze_staged
  t_config_restore_self_heals
  t_config_restore_all_rejected
  t_reindex_self_heals
  t_old_image_on_upgraded_data
  t_mismatch_boot_failstop
  t_boot_refused_mid_upgrade
  t_pg_control_disabled_without_marker_refused
  t_upgrade_siblings_without_pgdata_refused
  t_resume_after_crash_between_swaps
  t_remote_auth_survives_upgrade
  t_pitr_fork_survives_upgrade
  t_credential_pin_survives_upgrade
  t_second_upgrade_reaches_next_major
  t_chained_upgrade_reclaims_by_own_age
  t_custom_initdb_args_checksums_flag_wins
  t_foreign_pair_upgraded_marker_refused
  t_job_refused_while_runtime_live
  t_runtime_refused_while_job_locked
  t_legacy_lock_still_excludes
  t_recovery_shapes_refused
  t_marker_lost_after_pg_upgrade_resumes
  t_crash_mid_link_rolls_back_and_reruns
  t_recover_returns_midlink_crash_to_bootable
  t_recover_refuses_past_commit_point
  t_old_datadir_reclaimed
  t_trailing_slash_pgdata
  t_upgrade_survives_root_owned_volume_root
  t_custom_superuser_upgrades
  t_narrowed_hba_not_rewidened
  t_check_probes_sibling_slot
  t_same_pair_completed_marker_reruns
  t_upgraded_marker_missing_new_dir_refused
  t_pg_version_content_cannot_forge_result_line
  t_custom_initdb_args_upgrade
  t_patroni_volume_uses_patroni_superuser
  t_stray_patroni_file_not_trusted
  t_reverted_ha_custom_install_user_upgrades
  t_source_connection_failure_is_not_a_blocker
  t_stale_old_keep_dir_refused
  t_unknown_marker_phase_refused
  t_pg_major_env_override_ignored
  t_railway_private_domain_pghost_ignored
  t_unrecognized_positional_arg_refused
  t_bare_invocation_defaults_to_read_only_mode
  t_upgrade_job_mode_env_var_selects_mode
  t_railway_env_without_mode_var_refused
  t_reseed_marker_on_stopped_reverse_replica
  t_reseed_marker_never_arms_target_major
  t_reseed_marker_refuses_foreign_inflight_state
)

TESTS=("${@:-}")
if [ -z "${TESTS[0]}" ]; then TESTS=("${ALL_TESTS[@]}"); fi

ensure_images
for t in "${TESTS[@]}"; do
  log "running $t"
  if "$t"; then ok "$t"; else ko "$t"; fi
done

echo
log "results: ${G}${PASS} passed${N}, ${R}${FAIL} failed${N}"
if [ "$FAIL" -gt 0 ]; then
  for t in "${FAILED_TESTS[@]}"; do echo "  ${R}✗${N} $t"; done
fi
exit "$FAIL"
