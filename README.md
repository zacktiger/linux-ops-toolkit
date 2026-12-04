# linux-ops-toolkit

Two small Bash tools for keeping an eye on a Linux server, written the way support and ops teams use them:
from cron or a systemd timer, with exit codes a monitoring system understands.

- **`healthcheck.sh`** checks disk, memory, CPU load, required processes, listening TCP ports and URLs.
  One line per check, then an overall status. Exit `0` OK, `1` WARN, `2` CRIT (the Nagios plugin convention).
- **`logscan.sh`** reports only the errors added to a log since its last run, and groups repeated ones.

Tested on Ubuntu 24.04: 22 tests, ShellCheck clean, run in CI on every push.

## healthcheck.sh

```
$ ./healthcheck.sh healthcheck.conf.example
OK    disk     / 1% used (overlay)
OK    disk     /etc/hosts 1% used (/dev/sde)
OK    memory   88% available (6739 of 7638 MiB)
OK    load     0.25 over 16 core(s) = 0.02 per core
CRIT  process  cron not running
CRIT  port     22 not listening
STATUS: CRIT (0 warning(s), 2 critical)
$ echo $?
2
```

(Real output from the Docker container, which has no cron or sshd running.)

Settings live in a config file of plain bash variables; see [`healthcheck.conf.example`](healthcheck.conf.example).
With `JSON_LOG` set, every run also appends one line such as
`{"time":"2026-12-04T12:40:01+00:00","host":"web1","status":"OK","warn":0,"crit":0}`, which is easy to graph or grep.

How each check works:

| Check | Source | Note |
|---|---|---|
| disk | `df -P` | skips tmpfs, devtmpfs and squashfs |
| memory | `/proc/meminfo` | uses `MemAvailable`, not `MemFree`: page cache counts as usable |
| load | `/proc/loadavg` + `nproc` | compared **per core**: a load of 4 is busy on 2 cores, idle on 16 |
| processes | `pgrep -x` | exact process name |
| ports | `/proc/net/tcp` and `tcp6` | reads the kernel's socket table (state `0A` = LISTEN), so it needs no `ss` or `netstat`; an established connection doesn't count as listening |
| URLs | `curl` | 2xx/3xx is OK; no answer within 5 s is CRIT |

## logscan.sh

```
$ ./logscan.sh /var/log/app.log
/var/log/app.log: 4 new line(s), 2 error(s), 1 warning(s)
most repeated errors:
      2 db: timeout after N ms
```

- It saves the log's inode and how many bytes it has read in a state file (`~/.local/state/logscan/`), so the next
  run starts where this one stopped.
- **Rotation:** a new inode (logrotate moved the file) or a file smaller than the saved offset (truncated) means
  start again from the top.
- **Half-written lines:** if the last line has no newline yet, it is left for the next run instead of being counted twice.
- Numbers are replaced by `N` before grouping, so "timeout after 31 ms" and "timeout after 45 ms" are one problem.
- Exit `1` when there are at least `ERROR_LIMIT` new errors (default 1), so cron or a monitor can alert on it.

## Run it on a schedule

systemd (every 5 minutes; results go to the journal):

```bash
sudo cp healthcheck.sh logscan.sh /usr/local/bin/
sudo cp healthcheck.conf.example /etc/healthcheck.conf     # then edit it
sudo cp systemd/healthcheck.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now healthcheck.timer
journalctl -u healthcheck.service -n 20                     # see the last runs
```

or cron:

```
*/5 * * * * /usr/local/bin/healthcheck.sh /etc/healthcheck.conf >> /var/log/healthcheck.log 2>&1
*/10 * * * * ERROR_LIMIT=5 /usr/local/bin/logscan.sh /var/log/app.log || echo "app errors" | logger -t logscan
```

The systemd units and cron lines are not exercised by the tests (the test container has no systemd).

## Tests

```bash
bash tests/run_tests.sh                                   # on any Linux machine
docker build -t lot . && docker run --rm lot              # from Windows or macOS: ShellCheck + tests on Ubuntu 24.04
```

The tests point `healthcheck.sh` at a fake `/proc` (`PROC=...`), so memory, load and sockets can be forced into
WARN and CRIT states, including a port that is only established and an IPv6 listener. The `logscan.sh` tests cover
appends, a half-written line, rotation, truncation and the error limit.

## Limits

- The config file is `source`d as bash, so it must be owned by root: whoever can edit it can run code as the checker.
- `logscan.sh` matches `ERROR`, `FATAL`, `CRITICAL` and `WARN`/`WARNING` as whole words. Other formats need the patterns changed.
- Disk thresholds are one setting for every filesystem.
