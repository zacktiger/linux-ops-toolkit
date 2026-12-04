#!/usr/bin/env bash
# logscan.sh: report the errors added to a log file since the last run.
#
# It remembers how far it read (the file's inode and a byte offset) in a small state file, so each
# run reads only new lines. If the log was rotated (new inode) or truncated (now smaller than the
# offset), it starts again from the top. A half-written last line is left for the next run.
# Repeated errors are grouped with their numbers replaced by N, so "timeout after 31 ms" and
# "timeout after 45 ms" count as one problem.
#
# Usage: logscan.sh <logfile> [state-dir]
# Env:   ERROR_LIMIT (default 1)  exit 1 when at least this many new errors were found
#        TOP         (default 5)  how many of the most repeated errors to show
# Exit:  0 = under the limit, 1 = at or over the limit, 3 = usage error or unreadable file

set -uo pipefail

log=${1:-}
state_dir=${2:-${XDG_STATE_HOME:-$HOME/.local/state}/logscan}
ERROR_LIMIT=${ERROR_LIMIT:-1}
TOP=${TOP:-5}
ERR='\b(ERROR|FATAL|CRITICAL)\b'
WRN='\bWARN(ING)?\b'

[[ -n $log ]] || { echo "usage: logscan.sh <logfile> [state-dir]" >&2; exit 3; }
[[ -r $log ]] || { echo "cannot read $log" >&2; exit 3; }

mkdir -p "$state_dir"
state="$state_dir/$(realpath "$log" | md5sum | cut -c1-16).state"
inode=$(stat -c %i "$log")
size=$(stat -c %s "$log")

last_inode=""
offset=0
if [[ -f $state ]]; then read -r last_inode offset < "$state"; fi
if [[ -n $last_inode ]] && { [[ $last_inode != "$inode" ]] || ((offset > size)); }; then
  echo "note: $log was rotated or truncated; reading it from the start"
  offset=0
fi

tmp=$(mktemp)
trap 'rm -f "$tmp" "$tmp.lines"' EXIT
# Read exactly the bytes between the saved offset and the size we measured, even if the file grows meanwhile.
tail -c +"$((offset + 1))" "$log" | head -c "$((size - offset))" > "$tmp"

consumed=$(wc -c < "$tmp")
if [[ -n $(tail -c 1 "$tmp") ]]; then
  # The last line has no newline yet (the app is still writing it): leave it for the next run.
  consumed=$((consumed - $(tail -n 1 "$tmp" | wc -c)))
fi
head -c "$consumed" "$tmp" > "$tmp.lines"

lines=$(wc -l < "$tmp.lines")
errors=$(grep -cE "$ERR" "$tmp.lines")
warnings=$(grep -cE "$WRN" "$tmp.lines")
echo "$log: $lines new line(s), $errors error(s), $warnings warning(s)"

if ((errors > 0)); then
  echo "most repeated errors:"
  grep -E "$ERR" "$tmp.lines" |
    sed -E "s/.*$ERR:?[[:space:]]*//; s/[0-9]+/N/g" |
    sort | uniq -c | sort -rn | head -n "$TOP"
fi

echo "$inode $((offset + consumed))" > "$state"
if ((errors >= ERROR_LIMIT)); then exit 1; fi
exit 0
