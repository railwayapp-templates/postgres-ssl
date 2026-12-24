#!/usr/bin/env bash
# Runs the real log relay against a spool written the way Postgres's logging
# collector writes it: levels, a line completed later, a rotation, a restart
# after jq dies, and the drain on stop.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELAY="$ROOT/postgres-log-relay.sh"
WORK=$(mktemp -d)
RELAY_PID=""
trap '[ -z "$RELAY_PID" ] || kill "$RELAY_PID" 2>/dev/null; rm -rf "$WORK"' EXIT

failures=0
check() {
  local name="$1" want="$2" got="$3"
  [ "$want" = "$got" ] && return 0
  echo "FAIL [$name]: want '$want', got '$got'"
  failures=$((failures + 1))
}
start() {
  SPOOL="$WORK/$1"
  OUT="$WORK/$1.out"
  mkdir "$SPOOL"
  "$RELAY" "$SPOOL" >"$OUT" 2>/dev/null &
  RELAY_PID=$!
}
stop() {
  touch "$SPOOL/.stop"
  wait "$RELAY_PID"
  check "$1: exit code" 0 $?
  RELAY_PID=""
}
wait_lines() {
  for _ in $(seq 1 100); do
    [ "$(wc -l <"$OUT")" -ge "$1" ] && return 0
    sleep 0.1
  done
}

# Levels.
level_of() {
  SPOOL=$(mktemp -d -p "$WORK")
  printf '%s\n' "$2" >"$SPOOL/a.$1"
  touch "$SPOOL/.stop"
  "$RELAY" "$SPOOL" | jq -r .level
}
for pair in DEBUG5:debug LOG:info INFO:info NOTICE:info WARNING:warn ERROR:error FATAL:error PANIC:error; do
  check "server ${pair%:*}" "${pair#*:}" "$(level_of json "{\"error_severity\":\"${pair%:*}\",\"message\":\"m\"}")"
done
check "pgBackRest INFO" info "$(level_of log "2026-01-01 00:00:00.000 P00   INFO: pushed WAL file '01' to the archive")"
check "pgBackRest WARN" warn "$(level_of log "2026-01-01 00:00:00.000 P00   WARN: dropped WAL file '01'")"
check "pgBackRest ERROR" error "$(level_of log "2026-01-01 00:00:00.000 P00  ERROR: [082]: unable to push WAL file '01'")"
check "archive wrapper" error "$(level_of log "pgbackrest-wrapper: dropping 01 to keep Postgres up")"
check "damaged JSON" error "$(level_of json '{"error_severity":"LOG","mess')"

# Fields are kept, whatever the message holds.
start fields
printf '%s\n' '{"error_severity":"ERROR","message":"a \"quoted\"\nline\\n é","state_code":"42601"}' >"$SPOOL/1.json"
stop fields
check "fields" '["error","a \"quoted\"\nline\\n é","42601"]' "$(jq -c '[.level, .message, .state_code]' "$OUT")"

# A line is printed once it is complete, and only once.
start partial
printf '%s' '{"error_severity":"LOG",' >"$SPOOL/1.json"
sleep 1.2
check "partial line held back" 0 "$(wc -l <"$OUT")"
printf '%s\n' '"message":"whole"}' >>"$SPOOL/1.json"
wait_lines 1
check "completed line" whole "$(jq -r .message "$OUT")"
stop partial
check "completed line printed once" 1 "$(wc -l <"$OUT")"

# Rotation: every line, in order; the finished file is removed, the live one kept.
start rotation
for i in $(seq 1 500); do echo "{\"error_severity\":\"LOG\",\"message\":\"$i\"}"; done >"$SPOOL/1.json"
for i in $(seq 501 1000); do echo "{\"error_severity\":\"LOG\",\"message\":\"$i\"}"; done >"$SPOOL/2.json"
wait_lines 1000
sleep 0.6
check "rotated file removed" "$SPOOL/2.json" "$(echo "$SPOOL"/*.json)"
echo '{"error_severity":"LOG","message":"1001"}' >>"$SPOOL/2.json"
stop rotation
check "rotation order" "$(seq 1 1001)" "$(jq -r .message "$OUT")"

# jq dies: the relay starts over and nothing is lost.
start restart
echo '{"error_severity":"LOG","message":"before"}' >"$SPOOL/1.json"
wait_lines 1
pkill -KILL -P "$RELAY_PID" -x jq
echo '{"error_severity":"LOG","message":"after"}' >>"$SPOOL/1.json"
for _ in $(seq 1 100); do grep -q after "$OUT" && break; sleep 0.1; done
stop restart
check "line written after jq died" 1 "$(jq -r 'select(.message == "after") | 1' "$OUT")"

if [ "$failures" -gt 0 ]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "log relay: all checks passed"
