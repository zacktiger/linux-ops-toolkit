#!/usr/bin/env bash
# Plain-bash tests for healthcheck.sh and logscan.sh. Run on Linux: bash tests/run_tests.sh
# healthcheck.sh reads a fake /proc (PROC=...) so memory, load and ports can be forced into any state.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

pass=0
fail=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

check() {  # check <name> <expected exit> <actual exit> <output> [text the output must contain]
  local name=$1 want=$2 got=$3 out=$4 needle=${5:-}
  if [[ $got == "$want" ]] && { [[ -z $needle ]] || grep -qF -- "$needle" <<< "$out"; }; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name: exit $got, wanted $want${needle:+, output should contain \"$needle\"}"
    while IFS= read -r line; do echo "     | $line"; done <<< "$out"
  fi
}

fake_proc() {  # fake_proc <dir> <MemAvailable kB of 1000000> <load> [hex port in LISTEN]
  mkdir -p "$1/net"
  printf 'MemTotal:       1000000 kB\nMemAvailable:   %s kB\n' "$2" > "$1/meminfo"
  echo "$3 0.50 0.50 1/100 1234" > "$1/loadavg"
  {
    echo "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode"
    if [[ -n ${4:-} ]]; then
      echo "   0: 00000000:$4 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1 1 0 100 0 0 10 0"
    fi
    # port 8080 (1F90) in state 01 = ESTABLISHED: open, but not listening
    echo "   1: 0100007F:1F90 0100007F:C350 01 00000000:00000000 00:00000000 00000000     0        0 2 1 0 20 4 30 10 -1"
  } > "$1/net/tcp"
  echo "  sl  local_address                         remote_address                        st tx_queue rx_queue" > "$1/net/tcp6"  # real tables start with a header
}

hc() {  # hc <config lines...>: run healthcheck.sh with a config made of the given lines
  local conf="$tmp/hc.conf"
  printf '%s\n' 'DISK_WARN=101' 'DISK_CRIT=102' "$@" > "$conf"   # disk neutral unless a test overrides it
  out=$(PROC="$tmp/proc" ./healthcheck.sh "$conf" 2>&1)
  rc=$?
}

# ---- healthcheck.sh ---------------------------------------------------------------------------
fake_proc "$tmp/proc" 500000 0.10 0016   # 50% memory free, idle, port 22 listening
hc 'PROCESSES=(bash)' 'PORTS=(22)'
check "healthy host is OK" 0 "$rc" "$out" "STATUS: OK"

fake_proc "$tmp/proc" 150000 0.10
hc
check "15% memory available is WARN" 1 "$rc" "$out" "WARN  memory   15% available"

fake_proc "$tmp/proc" 50000 0.10
hc
check "5% memory available is CRIT" 2 "$rc" "$out" "CRIT  memory   5% available"

fake_proc "$tmp/proc" 500000 1000
hc
check "huge load per core is CRIT" 2 "$rc" "$out" "CRIT  load"

fake_proc "$tmp/proc" 500000 0.10 0016
hc 'PORTS=(8080)'
check "an established (not listening) port is CRIT" 2 "$rc" "$out" "8080 not listening"

hc 'PORTS=(22)'
check "IPv4 listening port is found" 0 "$rc" "$out" "OK    port     22 listening"

fake_proc "$tmp/proc" 500000 0.10
echo "   0: 00000000000000000000000000000000:01BB 00000000000000000000000000000000:0000 0A 0 0 0 0 0 1 1 0 100 0 0 10 0" >> "$tmp/proc/net/tcp6"
hc 'PORTS=(443)'
check "IPv6 listening port is found" 0 "$rc" "$out" "443 listening"

hc 'PROCESSES=(no-such-proc-x)'
check "missing process is CRIT" 2 "$rc" "$out" "no-such-proc-x not running"

hc 'DISK_WARN=0' 'DISK_CRIT=101'
check "disk over the warn line is WARN" 1 "$rc" "$out" "WARN  disk"

hc "JSON_LOG=$tmp/hc.jsonl"
check "JSON log line written" 0 "$rc" "$(cat "$tmp/hc.jsonl" 2>/dev/null)" '"status":"OK"'

if command -v curl > /dev/null; then
  hc 'URLS=(http://127.0.0.1:9/)'
  check "unreachable URL is CRIT" 2 "$rc" "$out" "no answer"
fi

out=$(./healthcheck.sh "$tmp/does-not-exist.conf" 2>&1)
check "unreadable config exits 3" 3 $? "$out" "cannot read config"

# ---- logscan.sh -------------------------------------------------------------------------------
log="$tmp/app.log"
st="$tmp/state"
ls_run() { out=$(ERROR_LIMIT=${LIMIT:-1} ./logscan.sh "$log" "$st" 2>&1); rc=$?; }

printf '%s\n' "2026-12-04 10:00:01 INFO started" \
  "2026-12-04 10:00:02 ERROR db: timeout after 31 ms" \
  "2026-12-04 10:00:03 WARN slow request" \
  "2026-12-04 10:00:04 ERROR db: timeout after 45 ms" > "$log"
ls_run
check "first run counts errors and warnings" 1 "$rc" "$out" "4 new line(s), 2 error(s), 1 warning(s)"
check "repeated errors grouped with numbers as N" 1 "$rc" "$out" "2 db: timeout after N ms"

ls_run
check "second run with nothing new" 0 "$rc" "$out" "0 new line(s), 0 error(s)"

echo "2026-12-04 10:01:00 ERROR disk full on /var" >> "$log"
ls_run
check "only appended lines are read" 1 "$rc" "$out" "1 new line(s), 1 error(s)"

printf '2026-12-04 10:02:00 ERROR half-writ' >> "$log"
ls_run
check "a half-written line is not counted yet" 0 "$rc" "$out" "0 new line(s), 0 error(s)"
printf 'ten line\n' >> "$log"
ls_run
check "it is counted once complete" 1 "$rc" "$out" "half-written line"

printf '%s\n' "2026-12-04 11:00:00 ERROR after rotation" > "$log.new" && mv "$log.new" "$log"
ls_run
check "rotated log (new inode) is read from the start" 1 "$rc" "$out" "rotated or truncated"

: > "$log"
ls_run
check "truncated log is noticed" 0 "$rc" "$out" "rotated or truncated"

printf '%s\n' "ERROR a" "ERROR b" > "$log"
LIMIT=5 ls_run
check "under ERROR_LIMIT exits 0" 0 "$rc" "$out" "2 error(s)"

out=$(./logscan.sh "$tmp/missing.log" "$st" 2>&1)
check "missing log exits 3" 3 $? "$out" "cannot read"

echo
echo "$pass passed, $fail failed"
((fail == 0))
