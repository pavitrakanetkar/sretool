# sretool

DevOps / SRE / sysadmin toolkit written in Bash.


```text
./sretool.sh audit            # is this host healthy?
./sretool.sh learn all        # the shell-scripting course, with live demos
./sretool.sh learn roadmap    # developer -> SRE learning path
./sretool.sh selftest         # the toolkit's own unit tests
```

---

## Requirements

| Needed | Notes |
|---|---|
| Linux, **bash >= 4.4** | Checked at startup. macOS ships bash 3.2, so install a newer bash first. |
| GNU coreutils, `awk`, `sed`, `tar`, `gzip`, `find`, `df`, `ps` | Standard on virtually every distro. |
| `flock` (util-linux) | Used by `backup` for single-instance locking. |
| `curl` | `http` command. |
| `openssl` | `tls` command. |
| `ss` (iproute2) | Optional. Without it, the listening-port check in `secaudit` is skipped. |
| `systemd` / `timedatectl` | Optional. Without them, the systemd and NTP checks in `audit` are skipped. |
| `ssh` | `fanout` command. |

Install:

```bash
chmod +x sretool.sh
sudo install -m 0755 sretool.sh /usr/local/bin/sretool   # optional
```

---

## Usage

```text
sretool.sh [-v] [-q] [-n] COMMAND [args]
```

| Global option | Meaning |
|---|---|
| `-v` | Debug logging |
| `-q` | Errors only |
| `-n` | Dry run: side effects are logged, not executed (honoured by `backup`, `watchdog` restart) |
| `-h`, `-V` | Help, version |


### Exit codes

| Code | Meaning |
|---|---|
| `0` | OK |
| `1` | WARN |
| `2` | CRIT |
| `3` | UNKNOWN (for example a missing dependency) |
| `64` | Usage error |
| `130` / `143` | Interrupted by SIGINT / SIGTERM |

These follow the monitoring (Nagios) convention, so any command that reports severity can gate a CI/CD pipeline or feed a monitoring system directly.

---

## Commands

### `audit`: host health snapshot
Load as a percentage of CPU capacity, iowait and hypervisor steal (sampled over 1 s), memory and swap, OOM-killer events, disk and **inode** usage per filesystem, failed systemd units, NTP sync, zombie processes, system-wide file-descriptor usage, pending reboot, top CPU and memory consumers.

```bash
sretool audit || echo "host needs attention"
WARN_DISK=70 CRIT_DISK=85 sretool audit
```

### `secaudit`: baseline security review
SSH `PermitRootLogin` and `PasswordAuthentication`, extra UID 0 accounts, empty passwords, `/etc/shadow` permissions, world-writable files in `/etc`, sudo `NOPASSWD` rules, ASLR, and well-known datastore or admin ports (Redis, MongoDB, Docker API, etc.) listening on all interfaces.

```bash
sudo sretool secaudit
```


### `http`: parallel availability and latency checks
```bash
sretool http [-j JOBS] [-t TIMEOUT_S] [-s SLOW_MS] URL...
sretool http -s 500 https://example.com https://example.org
```
Reports status code, time-to-first-byte and total time per URL. 4xx/5xx or connection failure is CRIT; slower than `-s` is WARN. Transport errors are retried with backoff and jitter. Output keeps input order.

### `tls`: certificate expiry
```bash
sretool tls example.com example.org:8443
```
WARN under `WARN_CERT_DAYS` (21), CRIT under `CRIT_CERT_DAYS` (7). Hostnames or IPv4 only; bracketed IPv6 literals are not parsed.

### `port`: TCP reachability
```bash
sretool port db.internal 5432 [timeout_s]
```
Uses bash's `/dev/tcp`, so `nc` is not required.

### `logstat`: access-log analysis
```bash
sretool logstat /var/log/nginx/access.log 15
sretool logstat /var/log/nginx/access.log.2.gz
zcat access.log.*.gz | sretool logstat - 20
```
Expects the common/combined log format. Shows totals, bytes, 5xx rate, status classes, top client IPs, top paths (query strings stripped) and busiest minutes.

### `disk-hogs`: who ate the disk?
```bash
sudo sretool disk-hogs /var 10
```
Largest directories (single filesystem), files over 100 MiB, and **deleted-but-still-open files**, which is the usual reason `df` says full while `du` says empty. Fix by restarting or reloading the listed process.

### `backup`: atomic, verified, rotated
```bash
sretool backup [-k KEEP] [-e EXCLUDE_GLOB]... SRC DEST_DIR
sretool -n backup -k 14 -e '*.log' -e node_modules /srv/app /mnt/backups   # preview
sretool backup-verify /mnt/backups/app-20261126-020000.tar.gz
```
- Writes to a hidden `.partial` file, verifies gzip and tar structure, then renames atomically. A failed or killed run leaves nothing half-written.
- Writes a `.sha256` file next to each archive.
- Keeps the newest `KEEP` archives (default 7), rotating older ones out.
- Takes a `flock`, so overlapping cron runs exit with code 2 instead of colliding.
- Files are created `0600` (the script sets `umask 077`).

Cron example:

```cron
15 2 * * *  /usr/local/bin/sretool -q backup -k 14 /srv/app /mnt/backups
```

### `watchdog`: health check, restart, circuit breaker
```bash
sretool watchdog -c 'curl -fsS localhost:8080/health' -r 'systemctl restart myapp' -i 10 -m 3
sretool watchdog -o -c 'systemctl is-active --quiet nginx' -r 'systemctl restart nginx'   # run once
```
| Flag | Meaning |
|---|---|
| `-c` | Check command (healthy = exit 0) |
| `-r` | Restart command (optional) |
| `-i` | Seconds between checks (default 10) |
| `-m` | Max consecutive restarts before the breaker opens (default 3) |
| `-o` | Run once and exit with the result |

After `-m` failed restarts the breaker opens, the tool exits with code 2 and stops restarting, so a human gets involved rather than the script flapping a broken service forever. Five consecutive healthy checks close the breaker.

> `-c` and `-r` are executed with `bash -c`. Only pass strings you control.

### `fanout`: run a command across a fleet
```bash
sretool fanout -f hosts.txt [-j JOBS] [-u USER] -- COMMAND ARGS...
sretool fanout -f hosts.txt -j 20 -u deploy -- systemctl is-active nginx
```
`hosts.txt` is one host per line; blank lines and `#` comments are ignored. Output is prefixed `[host]` and kept grouped per host. Exit code is non-zero if any host failed. Arguments are re-quoted with `printf %q`, so spaces and special characters survive the remote shell intact. Requires non-interactive (key-based) ssh. `SSH_BIN` overrides the ssh binary, which is handy for testing.

### `slo`: error-budget arithmetic
```bash
sretool slo 99.9 30
sretool slo 99.95 30 -e 120 -r 2400000      # with observed errors / requests
```
Prints the error budget, allowed downtime, and, when you supply errors and requests, the burn rate and budget consumed, with a page-or-ticket verdict using the commonly used 14.4x (fast burn) and 6x (slow burn) thresholds.

### `learn` and `selftest`
```bash
sretool learn              # list lessons
sretool learn strict       # one lesson
sretool learn all          # everything
sretool selftest           # 15 unit tests for the helper library
```

---

## Configuration (environment variables)

| Variable | Default | Purpose |
|---|---|---|
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, `error` |
| `LOG_FORMAT` | `text` | `json` for log shippers |
| `NO_COLOR` | unset | Disable colour (also auto-disabled when not a TTY) |
| `WARN_DISK` / `CRIT_DISK` | `80` / `90` | Disk and inode % used |
| `WARN_MEM` / `CRIT_MEM` | `85` / `95` | Memory % used |
| `WARN_LOAD` / `CRIT_LOAD` | `70` / `100` | load1 as % of CPU cores |
| `WARN_CERT_DAYS` / `CRIT_CERT_DAYS` | `21` / `7` | Days to certificate expiry |
| `HTTP_TIMEOUT` | `10` | Seconds per request |
| `HTTP_SLOW_MS` | `800` | Latency above this is WARN |
| `HTTP_RETRIES` | `2` | Attempts on transport errors |
| `SSH_BIN` | `ssh` | ssh binary used by `fanout` |

---

## Using it in pipelines and monitoring

```bash
# Gate a deploy on host health
sretool -q audit || exit 1

# Nagios / Icinga / Sensu style check (exit code is the contract)
sretool -q secaudit >/dev/null

# Structured logs for your log pipeline
LOG_FORMAT=json sretool -v http https://example.com 2>>/var/log/sretool.jsonl
```

---

## The shell techniques it teaches

| Technique | Where to look in the source |
|---|---|
| Strict mode and its pitfalls (`((i++))`, SIGPIPE, `local v=$(...)`, `IFS`) | Section 1; `learn strict` |
| Cleanup trap that preserves the exit code; ERR stack trace | `cleanup`, `on_err` |
| `flock` locking on a bash-allocated fd | `acquire_lock` |
| Exponential backoff with full jitter | `retry` |
| Bounded parallelism with `wait -n`, ordered output | `pmap` |
| Atomic file writes | `atomic_write`, `cmd_backup` |
| Namerefs, associative arrays, `mapfile` | `level_for`, `LEVELS`, `cmd_secaudit` |
| Pure-bash helpers (no forks), `printf '%(...)T'` | `log`, `human_bytes`, `join_by` |
| Dry-run wrapper | `run` |
| Safe command dispatch (no `eval`) | `main` |
| Source guard for testability | last line of the file |
| Unit tests in shell | `cmd_selftest` |

---

## Design notes and limitations

- **Linux only.** It uses `/proc`, GNU `find -printf`, GNU `date -d`, `stat -c`, and `flock`.
- **`IFS=$'\n\t'` is set globally** as a safety measure. Functions that parse space-separated columns restore it locally (`local IFS=$' \t\n'`). If you extend the script, do the same, or you will hit the exact bug the lessons describe.
- **Checks are point-in-time snapshots**, not continuous monitoring. Pair them with Prometheus, Nagios or similar for trending and alerting.
- **`secaudit` is a baseline**, not a compliance scan. Some checks need root to see everything.
- **The `tls` check** parses `host[:port]` and does not support bracketed IPv6 literals.
- **`fanout`** accepts unknown host keys on first contact (`StrictHostKeyChecking=accept-new`). Pre-populate `known_hosts` if your threat model requires it.

## Testing

```bash
./sretool.sh selftest        # unit tests for the helper library
bash -n sretool.sh           # syntax check
shellcheck sretool.sh        # recommended: study each warning
```

## Extending it

Add a function named `cmd_<name>` (underscores for hyphens: `cmd_disk_hogs` is invoked as `disk-hogs`). It is automatically available as a subcommand. Add a line to `usage()` and, ideally, a test to `cmd_selftest`. Use `report LEVEL label message` for severity output and `return "$STATUS"` to propagate the worst result as the exit code.

## Suggested practice

1. Read `sretool.sh` top to bottom once, after running `learn all`.
2. Break it on purpose: remove `|| true` from a `grep -c`, or replace `fails=$((fails+1))` with `((fails++))`, and watch what strict mode does.
3. Add a command of your own (`dns-check`, `cert-inventory`, `k8s-pods`) with tests.
4. Wire `audit` and `backup` into cron or a systemd timer, then simulate failures and see what you would be alerted about.
5. Work through `learn roadmap`.
