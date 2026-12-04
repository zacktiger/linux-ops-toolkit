#!/usr/bin/env bash
# healthcheck.sh: a one-shot health check for a Linux host.
#
# Checks disk, memory, CPU load, required processes, listening TCP ports and URLs. Prints one line
# per check and exits like a monitoring plugin: 0 = OK, 1 = WARN, 2 = CRIT, 3 = bad config.
#
# Usage: healthcheck.sh [config-file]
#        With no argument it uses ./healthcheck.conf, then /etc/healthcheck.conf, then the defaults below.

set -uo pipefail

# ---- defaults (override any of these in the config file) ---------------------------------------
DISK_WARN=80          # % of a filesystem used
DISK_CRIT=90
MEM_WARN=20           # % of memory still available (lower is worse)
MEM_CRIT=10
LOAD_WARN=1.0         # 1-minute load average per CPU core
LOAD_CRIT=2.0
PROCESSES=()          # process names that must be running, e.g. (nginx sshd)
PORTS=()              # TCP ports that must be listening, e.g. (22 80)
URLS=()               # URLs that must answer 2xx or 3xx, e.g. (http://localhost/health)
JSON_LOG=""           # if set, append one JSON line per run to this file
PROC="${PROC:-/proc}" # where to read kernel stats; the tests point this at a fake /proc

conf="${1:-}"
if [[ -z $conf ]]; then
  for c in ./healthcheck.conf /etc/healthcheck.conf; do
    if [[ -f $c ]]; then conf=$c; break; fi
  done
fi
if [[ -n $conf ]]; then
  [[ -r $conf ]] || { echo "cannot read config: $conf" >&2; exit 3; }
  # The config is plain bash variables. Keep it owned by root: whoever can edit it runs code here.
  # shellcheck source=/dev/null
  source "$conf"
fi

warn=0
crit=0

report() {  # report <OK|WARN|CRIT> <check> <detail>
  printf '%-5s %-8s %s\n' "$1" "$2" "$3"
  case $1 in
    WARN) warn=$((warn + 1)) ;;
    CRIT) crit=$((crit + 1)) ;;
  esac
}

level() {  # level <value> <warn> <crit> [low]: OK/WARN/CRIT; decimals allowed; "low" = smaller is worse
  awk -v v="$1" -v w="$2" -v c="$3" -v low="${4:-}" 'BEGIN {
    if (low) { if (v <= c) print "CRIT"; else if (v <= w) print "WARN"; else print "OK" }
    else     { if (v >= c) print "CRIT"; else if (v >= w) print "WARN"; else print "OK" }
  }'
}

check_disk() {
  local fs use mount
  # -P: one line per filesystem (POSIX format). Skip memory-backed and read-only image filesystems.
  while read -r fs _ _ _ use mount; do
    use=${use%\%}
    report "$(level "$use" "$DISK_WARN" "$DISK_CRIT")" disk "$mount ${use}% used ($fs)"
  done < <(df -P -x tmpfs -x devtmpfs -x squashfs 2>/dev/null | tail -n +2)
}

check_memory() {
  local total avail pct
  # MemAvailable, not MemFree: free memory excludes cache the kernel would hand back on demand.
  total=$(awk '/^MemTotal:/ {print $2}' "$PROC/meminfo" 2>/dev/null)
  avail=$(awk '/^MemAvailable:/ {print $2}' "$PROC/meminfo" 2>/dev/null)
  if [[ -z $total || -z $avail ]]; then
    report WARN memory "cannot read $PROC/meminfo"
    return
  fi
  pct=$((avail * 100 / total))
  report "$(level "$pct" "$MEM_WARN" "$MEM_CRIT" low)" memory \
    "${pct}% available ($((avail / 1024)) of $((total / 1024)) MiB)"
}

check_load() {
  local load cores per
  read -r load _ < "$PROC/loadavg"
  cores=$(nproc 2>/dev/null || echo 1)
  # A load of 4 is busy on 2 cores and idle on 16, so compare load per core.
  per=$(awk -v l="$load" -v c="$cores" 'BEGIN { printf "%.2f", l / c }')
  report "$(level "$per" "$LOAD_WARN" "$LOAD_CRIT")" load "$load over $cores core(s) = $per per core"
}

check_processes() {
  local p
  for p in "${PROCESSES[@]}"; do
    if pgrep -x "$p" > /dev/null 2>&1; then
      report OK process "$p running"
    else
      report CRIT process "$p not running"
    fi
  done
}

listening_ports() {  # every TCP port in LISTEN state, in decimal, one per line
  local f hex
  # Read the kernel's socket tables directly, so this works without ss or netstat installed.
  # Column 2 is local_address as HEXIP:HEXPORT; column 4 is the state, and 0A means LISTEN.
  for f in "$PROC/net/tcp" "$PROC/net/tcp6"; do
    [[ -r $f ]] || continue
    awk 'NR > 1 && $4 == "0A" { n = split($2, a, ":"); print a[n] }' "$f"
  done | while read -r hex; do echo $((16#$hex)); done | sort -un
}

check_ports() {
  local open port
  open=$(listening_ports)
  for port in "${PORTS[@]}"; do
    if grep -qx "$port" <<< "$open"; then
      report OK port "$port listening"
    else
      report CRIT port "$port not listening"
    fi
  done
}

check_urls() {
  local url code
  for url in "${URLS[@]}"; do
    if ! command -v curl > /dev/null; then
      report WARN url "curl not installed, skipped $url"
      continue
    fi
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$url")
    case $code in
      2?? | 3??) report OK url "$url -> HTTP $code" ;;
      000) report CRIT url "$url -> no answer" ;;
      *) report CRIT url "$url -> HTTP $code" ;;
    esac
  done
}

check_disk
check_memory
check_load
check_processes
check_ports
check_urls

if ((crit)); then
  status=CRIT rc=2
elif ((warn)); then
  status=WARN rc=1
else
  status=OK rc=0
fi
echo "STATUS: $status ($warn warning(s), $crit critical)"

if [[ -n $JSON_LOG ]]; then
  printf '{"time":"%s","host":"%s","status":"%s","warn":%d,"crit":%d}\n' \
    "$(date -Is)" "${HOSTNAME:-$(uname -n)}" "$status" "$warn" "$crit" >> "$JSON_LOG"
fi
exit "$rc"
