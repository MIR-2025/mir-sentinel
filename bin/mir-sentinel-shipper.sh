#!/bin/bash
#
# log-dir-shipper.sh -- watch a directory of .log files and ship each line to
# MIR's /internal/logs/ingest. The basename of each file (without .log) becomes
# the source tag. New .log files dropped into the directory are picked up
# within RESCAN_INTERVAL seconds without restarting the shipper.
#
# This mirrors MIR's local externalLogTail.ts: one watcher, one directory,
# automatic source naming from filename. Run one of these per remote box,
# not one per site.
#
# Usage:
#   ./log-dir-shipper.sh [log-dir]
#
# Defaults:
#   log-dir        /opt/common
#   MIR_INGEST_URL https://mirregistry.com/internal/logs/ingest
#
# Override either by passing an arg or setting MIR_INGEST_URL in env.
#
# Optional env:
#   BATCH_INTERVAL    flush interval in seconds                 (default: 1)
#   BATCH_MAX         max lines per flush per source            (default: 100)
#   RESCAN_INTERVAL   how often to scan for new .log files (s)  (default: 30)
#
# Requires: bash >= 4 (associative arrays), tail, curl, jq, awk, mktemp.

set -euo pipefail

LOG_DIR="${1:-/opt/common}"

MIR_INGEST_URL="${MIR_INGEST_URL:-https://mirregistry.com/internal/logs/ingest}"

BATCH_INTERVAL="${BATCH_INTERVAL:-1}"
BATCH_MAX="${BATCH_MAX:-100}"
RESCAN_INTERVAL="${RESCAN_INTERVAL:-30}"

if [[ ! -d "$LOG_DIR" ]]; then
  echo "Not a directory: $LOG_DIR" >&2
  exit 2
fi

for cmd in tail curl jq awk mktemp; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Required command not found: $cmd" >&2
    exit 2
  fi
done

WORK=$(mktemp -d)
FIFO="$WORK/bus"
TAIL_PIDS="$WORK/pids"
mkfifo "$FIFO"
: > "$TAIL_PIDS"

cleanup() {
  if [[ -f "$TAIL_PIDS" ]]; then
    while IFS= read -r pid; do
      [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
    done < "$TAIL_PIDS"
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 0' INT TERM

# Hold the FIFO's write side open on this process too, so the reader never
# sees EOF if all tails happen to die simultaneously. Open in read+write mode
# (<>) rather than write-only (>) because opening a FIFO write-only blocks
# until a reader appears -- and our reader (FD 3) is opened later in the
# script. Read+write open never blocks on a FIFO.
exec 4<>"$FIFO"

declare -A STARTED
declare -A COUNTS

start_tail() {
  local file="$1"
  local source
  source=$(basename "$file" .log)

  # Server-side validation requires [a-zA-Z0-9_-]{1,64}. Skip silently if the
  # filename doesn't qualify -- the line would 400 anyway.
  if [[ ! "$source" =~ ^[a-zA-Z0-9_-]{1,64}$ ]]; then
    return
  fi
  if [[ -n "${STARTED[$source]:-}" ]]; then
    return
  fi

  # Background a subshell running tail -> awk(prefix with source\t) -> FIFO.
  # The subshell PID is what `$!` returns and what we kill on shutdown; SIGTERM
  # propagates to the tail and awk children.
  # Cap line length so each "source\tline\n" write stays under PIPE_BUF (4096B)
  # and is therefore atomic on the shared FIFO -- long lines could otherwise
  # interleave across the concurrent tail writers.
  ( tail -F -n 0 "$file" 2>/dev/null | awk -v s="$source" '{ l=$0; if (length(l) > 4000) l=substr(l,1,4000); print s"\t"l; fflush() }' > "$FIFO" ) &
  echo "$!" >> "$TAIL_PIDS"
  STARTED[$source]=1
  echo "[$(date '+%F %T')] tailing $file (source=$source)" >&2
}

scan() {
  shopt -s nullglob
  for f in "$LOG_DIR"/*.log; do
    start_tail "$f"
  done
  shopt -u nullglob
}

flush_source() {
  local source="$1"
  local buf="$WORK/buf.$source"
  [[ -s "$buf" ]] || return

  local n
  n=$(wc -l < "$buf" | tr -d ' ')

  local body
  body=$(jq -Rsc --arg s "$source" 'rtrimstr("\n") | split("\n") | {source: $s, lines: .}' < "$buf")

  local code
  code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 10 \
      -X POST "$MIR_INGEST_URL" \
      -H "Content-Type: application/json" \
      --data-binary "$body" 2>/dev/null) || code="000"

  if [[ "$code" != "204" ]]; then
    echo "[$(date '+%F %T')] [$source] ingest HTTP $code (dropped $n lines)" >&2
  fi

  : > "$buf"
}

flush_all() {
  local s
  for s in "${!COUNTS[@]}"; do
    if [[ "${COUNTS[$s]:-0}" -gt 0 ]]; then
      flush_source "$s"
      COUNTS[$s]=0
    fi
  done
}

# Initial scan + periodic rescan in background
scan
(
  while sleep "$RESCAN_INTERVAL"; do
    scan
  done
) &
echo "$!" >> "$TAIL_PIDS"

# Periodic flush tick. A blocking read() can't be interrupted mid-record -- the
# old `read -t` consumed then discarded a partial record when its deadline landed
# mid-record, dropping the first byte of the next record's source tag (nafco ->
# afco). Drive the time-based flush with a sentinel record every BATCH_INTERVAL
# instead of a read timeout. Written to FD 4 (the held-open FIFO write side).
(
  while sleep "$BATCH_INTERVAL"; do
    printf '__tick__\t\n' >&4
  done
) &
echo "$!" >> "$TAIL_PIDS"

exec 3<"$FIFO"

echo "[$(date '+%F %T')] shipping $LOG_DIR/*.log to $MIR_INGEST_URL (interval=${BATCH_INTERVAL}s, max=$BATCH_MAX/source, rescan=${RESCAN_INTERVAL}s)"

# Blocking read (no -t): a timed read returns having already consumed bytes when
# its deadline lands mid-record, and the discarded prefix desynced the framing --
# dropping the first byte of the next record's source tag (nafco -> afco). With a
# blocking read every record arrives whole; the __tick__ sentinel (above) drives
# the periodic flush the timeout used to. The held-open FD 4 means read never
# sees EOF, so the loop blocks rather than exiting.
while IFS=$'\t' read -r source line <&3; do
  if [[ "$source" == "__tick__" ]]; then
    flush_all
  elif [[ -n "$source" ]]; then
    printf '%s\n' "$line" >> "$WORK/buf.$source"
    COUNTS[$source]=$((${COUNTS[$source]:-0} + 1))
    if [[ "${COUNTS[$source]}" -ge "$BATCH_MAX" ]]; then
      flush_source "$source"
      COUNTS[$source]=0
    fi
  fi
done
