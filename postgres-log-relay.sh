#!/bin/bash
# postgres-log-relay.sh <spool dir> — LOG_TO_STDOUT=json's other half.
#
# Postgres's logging collector writes two files side by side in the spool:
#   *.json  the server log, one JSON object per line (log_destination=jsonlog)
#   *.log   whatever its children print on stderr without going through the
#           server log, which is where archive_command output lands: every
#           pgBackRest line, and every "dropping WAL" warning from
#           pgbackrest-archive-push-wrapper.sh
# Both are followed. Each line leaves on stdout as a single-line JSON object
# with the `level` a log pipeline reads severity from. Every field Postgres
# wrote is kept.
#
# Files rather than a named pipe: the collector blocks when a pipe's reader
# stalls, and every backend blocks behind the collector. If this script stops,
# the database does not notice.
#
# Runs until <spool dir>/.stop exists, then drains what is left and exits 0.
set -uo pipefail

SPOOL="$1"
export LC_ALL=C

# A line that is neither jsonlog nor a format known here keeps the severity it
# has on stderr: error.
TO_LEVEL='
def pg_level:
  if   startswith("DEBUG")          then "debug"
  elif . == "WARNING"               then "warn"
  elif IN("ERROR", "FATAL", "PANIC") then "error"
  else "info" end;
def pgbackrest_level:
  if   IN("DEBUG", "TRACE")         then "debug"
  elif . == "WARN"                  then "warn"
  elif IN("INFO", "DETAIL")         then "info"
  else "error" end;
select(length > 0)
| . as $raw
| (fromjson? | objects | select(has("error_severity"))
   | {level: (.error_severity | pg_level)} + .)
  // {level: (
       ($raw | capture("P[0-9]{2,} +(?<l>[A-Z]+): ").l | pgbackrest_level)
       // ($raw | capture("\\] (?<l>[A-Z]+[1-5]?):  ").l | pg_level)
       // "error"),
     message: $raw}
'

declare -A FD PART
STOPPING=0

# Prints what one stream gained since the last call. File names carry their
# start time, so the glob lists them oldest first. A file is finished once a
# newer one exists (the collector opens the new file before it closes the old
# one, and never goes back) or once Postgres is gone. Both are looked at
# BEFORE reading, so the read that follows is guaranteed to reach the end.
drain() {
  local ext="$1" line fd files
  files=("$SPOOL"/*."$ext")
  [ -e "${files[0]}" ] || return 0
  if [ -z "${FD[$ext]:-}" ]; then
    exec {fd}<"${files[0]}" || return 0
    FD[$ext]=$fd
    PART[$ext]=""
  fi
  while IFS= read -r -u "${FD[$ext]}" line; do
    printf '%s\n' "${PART[$ext]}$line" || exit 1
    PART[$ext]=""
  done
  PART[$ext]+="$line" # a line the collector is still writing
  if [ "$STOPPING" = 1 ] || [ "${#files[@]}" -gt 1 ]; then
    [ -z "${PART[$ext]}" ] || printf '%s\n' "${PART[$ext]}" || exit 1
    fd="${FD[$ext]}"
    exec {fd}<&-
    unset "FD[$ext]"
    rm -f "${files[0]}"
    drain "$ext"
  fi
}

follow() {
  while :; do
    [ -e "$SPOOL/.stop" ] && STOPPING=1
    drain json
    drain log
    [ "$STOPPING" = 1 ] && return 0
    sleep 0.5
  done
}

# If jq dies, start over from the oldest file still in the spool: up to one
# file is printed twice, and nothing is lost.
until follow | jq --unbuffered -cR "$TO_LEVEL"; do
  echo "postgres-log-relay: restarting" >&2
  sleep 1
done
