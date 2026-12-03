#!/usr/bin/env bash
#===============================================================================
# sretool — a DevOps / SRE / sysadmin toolkit that is also a shell-scripting course
#
# Every function in this file is both:
#   (1) a real, usable operations tool, and
#   (2) a worked example of an expert shell idiom (marked with "IDIOM:" comments).
#
# Quick start:
#   ./sretool.sh help              # list commands
#   ./sretool.sh learn             # interactive lessons with live demos
#   ./sretool.sh learn roadmap     # the path from developer to SRE
#   ./sretool.sh selftest          # the toolkit's own unit tests
#   ./sretool.sh audit             # host health snapshot (Nagios-style exit codes)
#
# Requires bash >= 4.4 and GNU coreutils/util-linux (Linux).
#===============================================================================

# ---- 0. Bash version gate: must come BEFORE any 4.4-only feature ------------
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
  echo "bash >= 4.4 required (found ${BASH_VERSION})" >&2
  exit 1
fi

# ---- 1. Strict mode ("unofficial bash strict mode") -------------------------
# -E  ERR trap is inherited by functions/subshells   -e  exit on error
# -u  unset variable is an error                      -o pipefail  pipeline fails if ANY stage fails
set -Eeuo pipefail
# inherit_errexit: command substitutions obey -e. nullglob: unmatched glob -> empty
# (not the literal pattern). extglob: richer patterns such as @(a|b).
shopt -s inherit_errexit nullglob extglob
# Word-split only on newline/tab: an unquoted "$var" containing spaces will not
# silently explode into several arguments. Functions that parse space-separated
# columns declare:  local IFS=$' \t\n'
IFS=$'\n\t'
# Files we create are private by default (backups, temp files). Loosen explicitly.
umask 077

# ---- 2. Constants & configuration (env-overridable, with defaults) ----------
readonly VERSION=1.0.0
readonly SCRIPT_NAME=${0##*/}
# Exit codes follow the monitoring (Nagios) convention, plus sysexits(3) for usage.
readonly EX_OK=0 EX_WARN=1 EX_CRIT=2 EX_UNKNOWN=3 EX_USAGE=64

# IDIOM: ": ${VAR:=default}" assigns a default only if unset/empty, without running anything.
: "${LOG_LEVEL:=info}"        # debug|info|warn|error
: "${LOG_FORMAT:=text}"       # text|json (json for log shippers)
: "${WARN_DISK:=80}" "${CRIT_DISK:=90}"        # % used (blocks and inodes)
: "${WARN_MEM:=85}"  "${CRIT_MEM:=95}"         # % used (MemTotal - MemAvailable)
: "${WARN_LOAD:=70}" "${CRIT_LOAD:=100}"       # load1 as % of CPU cores
: "${WARN_CERT_DAYS:=21}" "${CRIT_CERT_DAYS:=7}"
: "${HTTP_TIMEOUT:=10}" "${HTTP_SLOW_MS:=800}" "${HTTP_RETRIES:=2}"
: "${SSH_BIN:=ssh}"

DRY_RUN=0
STATUS=0                      # worst severity seen by report(): 0 OK, 1 WARN, 2 CRIT
CLEANUP_PATHS=()              # stack of temp paths removed on exit
LOCK_FD=

# IDIOM: associative array as a lookup table.
declare -A LEVELS=([debug]=0 [info]=1 [warn]=2 [error]=3)
[[ -v LEVELS[$LOG_LEVEL] ]] || { echo "invalid LOG_LEVEL '$LOG_LEVEL'" >&2; exit "$EX_USAGE"; }

# IDIOM: emit colour only when talking to a human terminal and NO_COLOR is unset.
if [[ -t 1 && -t 2 && -z ${NO_COLOR:-} ]]; then
  C_RED=$'\e[31m' C_GRN=$'\e[32m' C_YEL=$'\e[33m' C_BLU=$'\e[34m' C_DIM=$'\e[2m' C_BLD=$'\e[1m' C_RST=$'\e[0m'
else
  C_RED= C_GRN= C_YEL= C_BLU= C_DIM= C_BLD= C_RST=
fi

#===============================================================================
# 3. Core library: logging, errors, cleanup, locking, retries, parallelism
#===============================================================================

# IDIOM: printf '%(fmt)T' -1 formats "now" using a bash builtin: no fork to date(1).
log() {
  local IFS=' '                     # "$*" joins with the first char of IFS: restore a space here
  local lvl=$1; shift
  (( LEVELS[$lvl] >= LEVELS[$LOG_LEVEL] )) || return 0
  local msg="$*" color=
  if [[ $LOG_FORMAT == json ]]; then
    msg=${msg//\\/\\\\}; msg=${msg//\"/\\\"}
    printf '{"ts":"%(%Y-%m-%dT%H:%M:%S%z)T","level":"%s","msg":"%s"}\n' -1 "$lvl" "$msg" >&2
    return 0
  fi
  case $lvl in
    debug) color=$C_DIM ;; info) color=$C_BLU ;; warn) color=$C_YEL ;; error) color=$C_RED ;;
  esac
  # ${lvl^^} upper-cases (bash 4+). Logs go to STDERR; stdout is reserved for data.
  printf '%(%Y-%m-%dT%H:%M:%S%z)T %s%-5s%s %s\n' -1 "$color" "${lvl^^}" "$C_RST" "$msg" >&2
}

die() { local code=$1; shift; log error "$*"; exit "$code"; }   # log() restores a sane IFS itself

# IDIOM: ERR trap gives you a poor-man's stack trace on any unexpected failure.
on_err() {
  local rc=$? i
  log error "command failed (rc=$rc): '$BASH_COMMAND'"
  for (( i = 1; i < ${#FUNCNAME[@]}; i++ )); do
    log debug "  at ${FUNCNAME[i]}() line ${BASH_LINENO[i-1]}"
  done
}

# IDIOM: a single EXIT trap that (a) preserves the exit code and (b) cleans up.
# EXIT fires on normal exit, on `exit`, on `die`, and after INT/TERM handlers.
cleanup() {
  local rc=$?
  trap - EXIT INT TERM ERR            # never re-enter the handler
  local p
  for p in "${CLEANUP_PATHS[@]}"; do rm -rf -- "$p"; done
  [[ -n $LOCK_FD ]] && exec {LOCK_FD}>&-    # closing the fd releases the flock
  exit "$rc"
}
trap on_err ERR
trap cleanup EXIT
trap 'die 130 "interrupted (SIGINT)"' INT
trap 'die 143 "terminated (SIGTERM)"' TERM

need_cmd() {
  local IFS=' ' c missing=()
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  (( ${#missing[@]} == 0 )) || die "$EX_UNKNOWN" "missing required command(s): ${missing[*]}"
}

# IDIOM: a dry-run wrapper. Route every side effect through run() and you get --dry-run for free.
run() {
  local IFS=' '                       # so "$*" in the log line is space-joined
  if (( DRY_RUN )); then log info "[dry-run] $*"; else log debug "exec: $*"; "$@"; fi
}

# IDIOM: advisory lock on an fd. The kernel drops it if the process dies, so there
# are no stale lock files (unlike PID files). {LOCK_FD} lets bash pick a free fd.
acquire_lock() {
  local name=$1 dir=${XDG_RUNTIME_DIR:-/tmp}
  exec {LOCK_FD}>"$dir/$SCRIPT_NAME.$name.lock"
  flock -n "$LOCK_FD" || die "$EX_CRIT" "another '$name' run is already active"
}

# IDIOM: retry with exponential backoff + full jitter (what every client talking
# to a flaky dependency should do; jitter prevents thundering herds).
#   retry <attempts> <base_delay_s> -- cmd args...
retry() {
  local IFS=' '
  local -i attempts=$1 n=1 delay rc
  local base=$2
  shift 3
  until "$@"; do
    rc=$?
    if (( n >= attempts )); then
      log warn "giving up after $n attempt(s): $*"
      return "$rc"
    fi
    delay=$(( base * (1 << (n - 1)) ))
    (( delay > 30 )) && delay=30
    delay=$(( RANDOM % (delay + 1) ))
    log debug "attempt $n failed (rc=$rc); sleeping ${delay}s"
    (( delay > 0 )) && sleep "$delay"
    n+=1
  done
}

# IDIOM: bounded parallelism with `wait -n` (bash >= 4.3), no GNU parallel needed.
# Each job's output goes to its own file, then is printed IN ORDER (no interleaving).
# Returns non-zero if any job failed.   pmap <max_jobs> <function> <arg>...
pmap() {
  local -i max=$1 i running=0 fails=0
  local fn=$2; shift 2
  local -a args=("$@")
  local wd; wd=$(mktemp -d)
  CLEANUP_PATHS+=("$wd")
  for (( i = 0; i < ${#args[@]}; i++ )); do
    if (( running >= max )); then
      wait -n || fails=$(( fails + 1 ))   # NOT ((fails++)): that returns 1 when fails==0 and trips set -e
      running=$(( running - 1 ))
    fi
    "$fn" "${args[i]}" >"$wd/$i.out" 2>&1 &
    running=$(( running + 1 ))
  done
  while (( running > 0 )); do
    wait -n || fails=$(( fails + 1 ))
    running=$(( running - 1 ))
  done
  for (( i = 0; i < ${#args[@]}; i++ )); do cat -- "$wd/$i.out"; done
  rm -rf -- "$wd"
  (( fails == 0 ))
}

# IDIOM: write a file atomically: temp file in the SAME directory (same filesystem),
# then rename(2), which is atomic. Readers never see a half-written file.
atomic_write() {
  local dest=$1 mode=${2:-644} tmp
  tmp=$(mktemp "${dest}.XXXXXX")
  CLEANUP_PATHS+=("$tmp")
  cat >"$tmp"
  chmod "$mode" "$tmp"
  mv -f -- "$tmp" "$dest"
}

# IDIOM: pure-bash helpers: no subprocess per call. Joining with a local IFS.
join_by() { local IFS=$1; shift; printf '%s' "$*"; }

human_bytes() {
  local -i b=$1 i=0 frac=0
  local -a units=(B KiB MiB GiB TiB PiB)
  while (( b >= 1024 && i < 5 )); do
    frac=$(( (b % 1024) * 10 / 1024 )); b=$(( b / 1024 )); i+=1
  done
  if (( i == 0 )); then printf '%d B' "$b"; else printf '%d.%d %s' "$b" "$frac" "${units[i]}"; fi
}

# IDIOM: nameref (bash 4.3+) = "return by reference" without a subshell or global.
level_for() {
  local -i value=$1 warn=$2 crit=$3
  local -n _out=$4
  if (( value >= crit )); then _out=CRIT; elif (( value >= warn )); then _out=WARN; else _out=OK; fi
}

# Print one check result and ratchet the global status to the worst severity seen.
report() {
  local IFS=' ' lvl=$1 label=$2; shift 2
  local color=$C_RST sev=0
  case $lvl in
    OK) color=$C_GRN ;; INFO) color=$C_BLU ;;
    WARN) color=$C_YEL sev=1 ;; CRIT) color=$C_RED sev=2 ;;
  esac
  if (( sev > STATUS )); then STATUS=$sev; fi
  printf '%s%-5s%s %-16s %s\n' "$color" "$lvl" "$C_RST" "$label" "$*"
}

tcp_open() {  # tcp_open host port [timeout]. IDIOM: bash's /dev/tcp pseudo-device; no nc needed.
  timeout "${3:-3}" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null
}

#===============================================================================
# 4. Commands
#===============================================================================

# ---- audit: host health snapshot -------------------------------------------
audit_cpu() {
  local IFS=$' \t\n' l1 l5 l15 _
  local -i cores pct
  read -r l1 l5 l15 _ < /proc/loadavg
  cores=$(nproc)
  # IDIOM: bash has no floats. "0.52" -> "052" is parsed as OCTAL, so force base 10 with 10#.
  pct=$(( 10#${l1/./} / cores ))     # load1*100 / cores = load as a % of capacity
  local lvl; level_for "$pct" "$WARN_LOAD" "$CRIT_LOAD" lvl
  report "$lvl" load "1/5/15m = $l1 $l5 $l15 on $cores core(s) (${pct}% of capacity)"

  # CPU pressure that load average hides: I/O wait and hypervisor steal, sampled over 1s.
  local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2
  read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
  sleep 1
  read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
  local -i total=$(( (u2+n2+s2+i2+w2+q2+sq2+st2) - (u1+n1+s1+i1+w1+q1+sq1+st1) ))
  (( total > 0 )) || total=1
  local -i iow=$(( (w2 - w1) * 100 / total )) stl=$(( (st2 - st1) * 100 / total ))
  level_for "$iow" 20 40 lvl; report "$lvl" iowait "${iow}% of CPU time waiting on disk"
  level_for "$stl" 5 15 lvl;  report "$lvl" steal  "${stl}% stolen by hypervisor (noisy neighbour if high)"
}

audit_mem() {
  local IFS=': ' k v _
  local -A mem=()
  while read -r k v _; do mem[$k]=$v; done < /proc/meminfo
  local -i total=${mem[MemTotal]} avail=${mem[MemAvailable]} pct
  pct=$(( (total - avail) * 100 / total ))
  local lvl; level_for "$pct" "$WARN_MEM" "$CRIT_MEM" lvl
  report "$lvl" memory "${pct}% used; $(human_bytes $((avail * 1024))) available of $(human_bytes $((total * 1024)))"
  local -i swap_t=${mem[SwapTotal]} swap_f=${mem[SwapFree]}
  if (( swap_t > 0 )); then
    pct=$(( (swap_t - swap_f) * 100 / swap_t ))
    level_for "$pct" 30 70 lvl; report "$lvl" swap "${pct}% used"
  else
    report INFO swap "no swap configured"
  fi
  # IDIOM: `|| true` after grep -c: grep exits 1 on zero matches, which pipefail+set -e would treat as fatal.
  local -i oom
  oom=$({ dmesg 2>/dev/null | grep -ciE 'out of memory|oom-kill' ; } || true)
  if (( oom > 0 )); then report WARN oom "$oom OOM-killer event(s) in kernel log"; else report OK oom "no OOM kills visible in dmesg"; fi
}

audit_disk() {
  local IFS=$' \t\n' fs size used avail pct mnt lvl
  while read -r fs size used avail pct mnt; do
    pct=${pct%\%}
    level_for "$pct" "$WARN_DISK" "$CRIT_DISK" lvl
    report "$lvl" "disk $mnt" "${pct}% used, $(human_bytes $((avail * 1024))) free ($fs)"
  done < <(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | tail -n +2)
  # Inode exhaustion looks like "No space left on device" with free blocks: a classic outage.
  while read -r fs size used avail pct mnt; do
    [[ $pct == *% ]] || continue
    pct=${pct%\%}
    level_for "$pct" "$WARN_DISK" "$CRIT_DISK" lvl
    [[ $lvl == OK ]] || report "$lvl" "inodes $mnt" "${pct}% of inodes used"
  done < <(df -Pi -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | tail -n +2)
}

audit_system() {
  if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null; then
    local -a failed
    mapfile -t failed < <(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}')
    if (( ${#failed[@]} )); then report CRIT systemd "failed units: $(join_by ', ' "${failed[@]}")"
    else report OK systemd "no failed units"; fi
    local sync
    sync=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)
    case $sync in yes) report OK time "clock synchronised (NTP)";;
                  no)  report WARN time "clock NOT synchronised; TLS, Kerberos, logs and distributed systems suffer";;
                  *)   report INFO time "could not determine NTP state";; esac
  fi
  # IDIOM: awk for counting, because `grep -c` has the exit-status trap above.
  local -i zombies
  zombies=$(ps -eo stat= | awk '/^Z/ {n++} END {print n+0}')
  if (( zombies > 0 )); then report WARN zombies "$zombies zombie process(es): a parent isn't reaping children"; else report OK zombies none; fi
  local -i fa fu fm
  read -r fa fu fm < /proc/sys/fs/file-nr
  local lvl; level_for $(( (fa - fu) * 100 / fm )) 60 85 lvl
  report "$lvl" "file-descriptors" "$((fa - fu)) of $fm system-wide limit in use"
  [[ -f /var/run/reboot-required ]] && report WARN reboot "reboot required (kernel/libc updates pending)"
  # IDIOM: `ps | head` under pipefail dies with SIGPIPE (141). Use awk 'NR<=n' to take the top N safely.
  report INFO top-cpu "$(ps -eo comm=,pcpu= --sort=-pcpu | awk 'NR<=3 {printf "%s(%s%%) ", $1, $2}')"
  report INFO top-mem "$(ps -eo comm=,pmem= --sort=-pmem | awk 'NR<=3 {printf "%s(%s%%) ", $1, $2}')"
}

cmd_audit() {
  report INFO host "$(hostname) | $(uname -sr) | up $(uptime -p 2>/dev/null | sed 's/^up //')"
  audit_cpu; audit_mem; audit_disk; audit_system
  local verdict=(OK WARN CRIT)
  printf '\nOverall: %s (exit %d)\n' "${verdict[STATUS]}" "$STATUS"
  return "$STATUS"
}

# ---- http: parallel latency/availability checks -----------------------------
http_probe() {
  curl -sS -o /dev/null -L --connect-timeout 5 --max-time "$HTTP_TIMEOUT" \
    -w '%{http_code} %{time_connect} %{time_starttransfer} %{time_total}\n' -- "$1"
}

http_one() {
  local IFS=$' \t\n' url=$1 out code tc tf tt
  out=$(retry "$HTTP_RETRIES" 1 -- http_probe "$url" 2>/dev/null) || true
  out=${out##*$'\n'}                  # IDIOM: keep the last line via parameter expansion, no subprocess
  if ! read -r code tc tf tt <<<"$out" || [[ ! $code =~ ^[0-9]{3}$ ]]; then
    printf 'CRIT  ---  %s  (connection failed or timed out)\n' "$url"; return 1
  fi
  # curl prints seconds as 0.012345; strip the dot -> microseconds, force base 10.
  local -i ms=$(( 10#${tt/./} / 1000 )) ttfb=$(( 10#${tf/./} / 1000 ))
  local lvl=OK
  [[ $code == [45]* || $code == 000 ]] && lvl=CRIT
  [[ $lvl == OK ]] && (( ms > HTTP_SLOW_MS )) && lvl=WARN
  printf '%-5s %s  ttfb=%dms total=%dms  %s\n' "$lvl" "$code" "$ttfb" "$ms" "$url"
  [[ $lvl != CRIT ]]
}

cmd_http() {
  local OPTIND=1 opt jobs=8
  while getopts ':j:t:s:' opt; do
    case $opt in
      j) jobs=$OPTARG ;; t) HTTP_TIMEOUT=$OPTARG ;; s) HTTP_SLOW_MS=$OPTARG ;;
      *) die "$EX_USAGE" "http: bad option -${OPTARG}" ;;
    esac
  done
  shift $(( OPTIND - 1 ))
  (( $# )) || die "$EX_USAGE" "usage: http [-j jobs] [-t timeout_s] [-s slow_ms] URL..."
  need_cmd curl
  pmap "$jobs" http_one "$@"
}

# ---- tls: certificate expiry ------------------------------------------------
tls_one() {
  local target=$1 host=${1%%:*} port=443 end exp
  [[ $1 == *:* ]] && port=${1##*:}
  if ! end=$(timeout 10 openssl s_client -servername "$host" -connect "$host:$port" </dev/null 2>/dev/null \
             | openssl x509 -noout -enddate 2>/dev/null); then
    printf 'CRIT  %s: cannot retrieve certificate\n' "$target"; return 1
  fi
  exp=$(date -d "${end#notAfter=}" +%s)
  local -i days=$(( (exp - $(printf '%(%s)T' -1)) / 86400 ))
  local lvl=OK
  (( days < WARN_CERT_DAYS )) && lvl=WARN
  (( days < CRIT_CERT_DAYS )) && lvl=CRIT
  printf '%-5s %-30s expires in %d days (%s)\n' "$lvl" "$target" "$days" "${end#notAfter=}"
  [[ $lvl != CRIT ]]
}

cmd_tls() {
  (( $# )) || die "$EX_USAGE" "usage: tls host[:port]..."
  need_cmd openssl timeout
  pmap 8 tls_one "$@"
}

# ---- port: TCP reachability -------------------------------------------------
cmd_port() {
  (( $# >= 2 )) || die "$EX_USAGE" "usage: port HOST PORT [timeout_s]"
  if tcp_open "$@"; then echo "open  $1:$2"; else echo "closed/filtered  $1:$2"; return "$EX_CRIT"; fi
}

# ---- logstat: web-log analysis ---------------------------------------------
cmd_logstat() {
  local file=${1:--} top=${2:-10}
  local -a src
  case $file in            # IDIOM: build the reader as an ARRAY, then expand it quoted
    -)    src=(cat) ;;
    *.gz) [[ -r $file ]] || die "$EX_USAGE" "cannot read $file"; src=(zcat -- "$file") ;;
    *)    [[ -r $file ]] || die "$EX_USAGE" "cannot read $file"; src=(cat -- "$file") ;;
  esac
  "${src[@]}" | awk -v top="$top" '
    { total++; ip[$1]++; split($7, p, "?"); path[p[1]]++
      s = $9; class[substr(s, 1, 1) "xx"]++; if (s ~ /^5/) e5++
      bytes += ($10 ~ /^[0-9]+$/ ? $10 : 0); minute[substr($4, 2, 17)]++ }
    END {
      if (!total) { print "no parsable lines (expects combined log format)"; exit 1 }
      printf "requests=%d  bytes=%d  5xx-rate=%.2f%%\n", total, bytes, 100 * e5 / total
      cmd = "sort -k2 -r"; print "\n-- status classes"
      for (c in class) printf "  %-5s %d\n", c, class[c] | cmd; close(cmd)
      cmd = "sort -rn | head -n " top; print "\n-- top client IPs"
      for (k in ip) printf "  %7d %s\n", ip[k], k | cmd; close(cmd)
      print "\n-- top paths"
      for (k in path) printf "  %7d %s\n", path[k], k | cmd; close(cmd)
      print "\n-- busiest minutes"
      for (k in minute) printf "  %7d %s\n", minute[k], k | cmd; close(cmd)
    }'
}

# ---- disk-hogs: who ate the disk? ------------------------------------------
cmd_disk_hogs() {
  local path=${1:-/} n=${2:-10} size file pid comm link target
  log info "largest directories under $path (single filesystem)"
  { du -xk --max-depth=1 -- "$path" 2>/dev/null || true; } | sort -rn | awk -v n="$n" 'NR <= n' |
    while IFS=$'\t' read -r size file; do printf '  %10s  %s\n' "$(human_bytes $((size * 1024)))" "$file"; done
  log info "files larger than 100 MiB"
  { find "$path" -xdev -type f -size +100M -printf '%s\t%p\n' 2>/dev/null || true; } | sort -rn | awk -v n="$n" 'NR <= n' |
    while IFS=$'\t' read -r size file; do printf '  %10s  %s\n' "$(human_bytes "$size")" "$file"; done
  # The #1 "df says full, du says empty" cause: deleted files still held open by a process.
  log info "deleted-but-still-open files (space is NOT freed until the process closes/restarts)"
  while IFS= read -r link; do
    pid=${link#/proc/}; pid=${pid%%/*}
    target=$(readlink -- "$link" 2>/dev/null) || continue      # process exited meanwhile: skip
    { read -r comm < "/proc/$pid/comm"; } 2>/dev/null || continue
    printf '  pid %-7s %-16s %s\n' "$pid" "$comm" "$target"
  done < <({ find /proc/[0-9]*/fd -maxdepth 1 -type l -lname '*(deleted)' 2>/dev/null || true; } | sort -u | awk 'NR <= 20')
}

# ---- backup: atomic, verified, rotated, single-instance ---------------------
cmd_backup() {
  local OPTIND=1 opt keep=7 p
  local -a excludes=() ex=()
  while getopts ':k:e:' opt; do
    case $opt in
      k) keep=$OPTARG ;; e) excludes+=("$OPTARG") ;;
      *) die "$EX_USAGE" "backup: bad option -${OPTARG}" ;;
    esac
  done
  shift $(( OPTIND - 1 ))
  (( $# == 2 )) || die "$EX_USAGE" "usage: [-n] backup [-k KEEP] [-e EXCLUDE]... SRC DEST_DIR"
  [[ $keep =~ ^[1-9][0-9]*$ ]] || die "$EX_USAGE" "-k must be a positive integer"
  local src=${1%/} dest=$2
  [[ -n $src && -e $src ]] || die "$EX_USAGE" "source '$1' does not exist"
  need_cmd tar gzip sha256sum
  acquire_lock backup

  local base stamp final tmp
  base=$(basename -- "$src"); stamp=$(printf '%(%Y%m%d-%H%M%S)T' -1)
  final=$dest/$base-$stamp.tar.gz; tmp=$dest/.${final##*/}.partial
  for p in "${excludes[@]}"; do ex+=(--exclude="$p"); done

  run mkdir -p -- "$dest"
  if (( DRY_RUN )); then log info "[dry-run] would write $final (keep $keep)"; return 0; fi

  CLEANUP_PATHS+=("$tmp")                       # a failed/killed run leaves no partial file behind
  tar -C "$(dirname -- "$src")" "${ex[@]}" -czf "$tmp" -- "$base"
  gzip -t "$tmp"                                # verify compression stream
  tar -tzf "$tmp" >/dev/null                    # verify archive structure
  mv -f -- "$tmp" "$final"                      # atomic publish
  ( cd -- "$dest" && sha256sum -- "${final##*/}" >"${final##*/}.sha256" )

  # Rotation. Timestamps sort lexically == chronologically, and nullglob makes the array empty if no match.
  local -a all=("$dest/$base"-*.tar.gz)
  local -i excess=$(( ${#all[@]} - keep )) i
  for (( i = 0; i < excess; i++ )); do
    log info "rotating out ${all[i]##*/}"
    rm -f -- "${all[i]}" "${all[i]}.sha256"
  done
  log info "backup ok: $final ($(human_bytes "$(stat -c %s -- "$final")")), keeping $keep"
}

cmd_backup_verify() {
  [[ -r ${1:-} && -r ${1:-}.sha256 ]] || die "$EX_USAGE" "usage: backup-verify ARCHIVE.tar.gz (needs ARCHIVE.tar.gz.sha256 beside it)"
  ( cd -- "$(dirname -- "$1")" && sha256sum -c -- "$(basename -- "$1").sha256" )
}

# ---- watchdog: health check + restart with a circuit breaker -----------------
cmd_watchdog() {
  local OPTIND=1 opt check= restart= interval=10 once=0
  local -i max=3 restarts=0 healthy=0
  while getopts ':c:r:i:m:o' opt; do
    case $opt in
      c) check=$OPTARG ;; r) restart=$OPTARG ;; i) interval=$OPTARG ;; m) max=$OPTARG ;; o) once=1 ;;
      *) die "$EX_USAGE" "watchdog: bad option -${OPTARG}" ;;
    esac
  done
  [[ -n $check ]] || die "$EX_USAGE" "usage: watchdog -c 'CHECK CMD' [-r 'RESTART CMD'] [-i secs] [-m max_restarts] [-o(nce)]"
  log info "watchdog start: check=[$check] restart=[${restart:-none}] interval=${interval}s max=$max"
  while :; do
    if bash -c "$check" >/dev/null 2>&1; then
      healthy+=1
      if (( healthy >= 5 )); then restarts=0; fi      # sustained health closes the breaker
      log debug "healthy ($healthy)"
      (( once )) && return 0
    else
      healthy=0
      log warn "check failed"
      if [[ -z $restart ]]; then (( once )) && return "$EX_CRIT"
      else
        if (( restarts >= max )); then log error "circuit open after $restarts restarts: paging a human"; return "$EX_CRIT"; fi
        restarts+=1
        log warn "restart attempt $restarts/$max"
        run bash -c "$restart" || log error "restart command itself failed"
        sleep 1
        if bash -c "$check" >/dev/null 2>&1; then log info "recovered"; (( once )) && return 0
        elif (( once )); then return "$EX_CRIT"; fi
      fi
    fi
    # IDIOM: `sleep & wait $!` lets traps fire immediately; a foreground sleep delays signal handling.
    sleep "$interval" & wait $!
  done
}

# ---- secaudit: baseline security review (read-mostly; more output as root) ---
sshd_opt() {   # first match wins in sshd; drop-ins are read first
  local -a files=(/etc/ssh/sshd_config.d/*.conf /etc/ssh/sshd_config)
  (( ${#files[@]} )) || return 0
  awk -v k="$1" 'tolower($1) == k { print tolower($2); exit }' "${files[@]}" 2>/dev/null || true
}

cmd_secaudit() {
  local v mode
  v=$(sshd_opt permitrootlogin)
  case ${v:-default} in
    yes)                      report CRIT ssh-root "PermitRootLogin yes" ;;
    no|prohibit-password|without-password|forced-commands-only) report OK ssh-root "PermitRootLogin $v" ;;
    *)                        report INFO ssh-root "not set explicitly (distro default applies)" ;;
  esac
  v=$(sshd_opt passwordauthentication)
  case ${v:-default} in
    yes) report WARN ssh-password "PasswordAuthentication yes (prefer keys + MFA)" ;;
    no)  report OK ssh-password "PasswordAuthentication no" ;;
    *)   report INFO ssh-password "not set explicitly" ;;
  esac
  local -a extra
  mapfile -t extra < <(awk -F: '$3 == 0 && $1 != "root" {print $1}' /etc/passwd)
  if (( ${#extra[@]} )); then report CRIT uid0 "extra UID 0 accounts: $(join_by ', ' "${extra[@]}")"; else report OK uid0 "only root has UID 0"; fi
  if [[ -r /etc/shadow ]]; then
    mapfile -t extra < <(awk -F: '$2 == "" {print $1}' /etc/shadow)
    if (( ${#extra[@]} )); then report CRIT empty-pw "accounts with EMPTY password: $(join_by ', ' "${extra[@]}")"; else report OK empty-pw "no empty passwords"; fi
  else report INFO empty-pw "run as root to check /etc/shadow"; fi
  if [[ -e /etc/shadow ]]; then
    mode=$(stat -c %a /etc/shadow)
    if (( 8#$mode & 8#027 )); then report CRIT shadow-perms "/etc/shadow mode $mode is too open"; else report OK shadow-perms "/etc/shadow mode $mode"; fi
  fi
  mapfile -t extra < <(find /etc -xdev -type f -perm -0002 2>/dev/null | awk 'NR <= 5')
  if (( ${#extra[@]} )); then report CRIT world-writable "in /etc: $(join_by ', ' "${extra[@]}")"; else report OK world-writable "no world-writable files in /etc"; fi
  local -a sudoers=(/etc/sudoers /etc/sudoers.d/*)
  if [[ -r /etc/sudoers ]]; then
    mapfile -t extra < <(grep -lE '^[^#]*NOPASSWD' "${sudoers[@]}" 2>/dev/null || true)
    if (( ${#extra[@]} )); then report WARN sudo-nopasswd "NOPASSWD rules in: $(join_by ', ' "${extra[@]}")"; else report OK sudo-nopasswd "no NOPASSWD rules"; fi
  fi
  if [[ -r /proc/sys/kernel/randomize_va_space ]]; then
    v=$(< /proc/sys/kernel/randomize_va_space)
    if [[ $v == 2 ]]; then report OK aslr "full ASLR enabled"; else report WARN aslr "randomize_va_space=$v (want 2)"; fi
  fi
  if command -v ss >/dev/null; then
    local IFS=$' \t\n' laddr port
    local -a open_ports=() risky=()
    local -A danger=([23]=telnet [2375]=docker-api [6379]=redis [9200]=elasticsearch [11211]=memcached [27017]=mongodb [3306]=mysql [5432]=postgres)
    while read -r _ _ _ laddr _; do
      if [[ $laddr == 0.0.0.0:* || $laddr == \*:* || $laddr == \[::\]:* ]]; then
        port=${laddr##*:}; open_ports+=("$port")
        [[ -v danger[$port] ]] && risky+=("$port(${danger[$port]})")
      fi
    done < <(ss -H -tln 2>/dev/null)
    if (( ${#risky[@]} )); then report WARN exposed "datastore/admin ports on ALL interfaces: $(join_by ', ' "${risky[@]}")"
    else report OK exposed "no well-known risky ports on all interfaces"; fi
    (( ${#open_ports[@]} )) && report INFO listeners "wildcard listeners: $(join_by ',' "${open_ports[@]}")"
  else report INFO listeners "'ss' not installed"; fi
  return "$STATUS"
}

# ---- fanout: run a command on many hosts in parallel over ssh -----------------
FANOUT_CMD=() FANOUT_USER=
fanout_one() {
  local host=$1 target=$1 remote
  [[ -n $FANOUT_USER ]] && target=$FANOUT_USER@$host
  # IDIOM: printf %q re-quotes each word so it survives the REMOTE shell unchanged (no injection).
  remote=$(printf '%q ' "${FANOUT_CMD[@]}")
  "$SSH_BIN" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -- "$target" "$remote" 2>&1 |
    awk -v h="$host" '{ print "[" h "] " $0 }'
}

cmd_fanout() {
  local OPTIND=1 opt hostfile= jobs=10
  while getopts ':f:j:u:' opt; do
    case $opt in
      f) hostfile=$OPTARG ;; j) jobs=$OPTARG ;; u) FANOUT_USER=$OPTARG ;;
      *) die "$EX_USAGE" "fanout: bad option -${OPTARG}" ;;
    esac
  done
  shift $(( OPTIND - 1 ))
  [[ ${1:-} == -- ]] && shift
  [[ -r $hostfile ]] && (( $# )) || die "$EX_USAGE" "usage: fanout -f HOSTFILE [-j jobs] [-u user] -- command args..."
  FANOUT_CMD=("$@")
  local -a hosts
  mapfile -t hosts < <(grep -vE '^[[:space:]]*(#|$)' "$hostfile" || true)
  (( ${#hosts[@]} )) || die "$EX_USAGE" "no hosts in $hostfile"
  log info "running on ${#hosts[@]} host(s), $jobs at a time"
  pmap "$jobs" fanout_one "${hosts[@]}"
}

# ---- slo: error-budget arithmetic ------------------------------------------
cmd_slo() {
  local opt errors= requests=
  local -a pos=()
  # IDIOM: getopts stops at the first non-option; loop so flags may appear anywhere.
  while (( $# )); do
    local OPTIND=1
    if getopts ':e:r:' opt "$@"; then
      case $opt in e) errors=$OPTARG ;; r) requests=$OPTARG ;; *) die "$EX_USAGE" "slo: bad option -${OPTARG}" ;; esac
      shift $(( OPTIND - 1 ))
    else
      pos+=("$1"); shift
    fi
  done
  local target=${pos[0]:-} days=${pos[1]:-30}
  [[ $target =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "$EX_USAGE" "usage: slo TARGET_PERCENT [WINDOW_DAYS] [-e ERRORS -r REQUESTS]   e.g. slo 99.9 30"
  awk -v t="$target" -v d="$days" -v e="${errors:-0}" -v r="${requests:-0}" 'BEGIN {
    budget = (100 - t) / 100
    printf "SLO %.3f%% over %d days\n", t, d
    printf "  error budget       : %.4f%% of requests/time\n", budget * 100
    printf "  allowed downtime   : %.1f minutes (%.2f hours)\n", d * 1440 * budget, d * 24 * budget
    printf "  per day / per hour : %.1f s / %.2f s\n", 86400 * budget, 3600 * budget
    if (r > 0) {
      burn = (e / r) / budget
      printf "\n  observed error rate: %.4f%%  ->  burn rate %.2fx\n", 100 * e / r, burn
      printf "  budget consumed    : %.1f%% of the window\n", 100 * (e / r) / budget
      if (burn > 14.4)    print "  VERDICT: PAGE. 14.4x burns a 30d budget in ~2 days (fast-burn alert)"
      else if (burn > 6)  print "  VERDICT: PAGE. 6x sustained over 6h (slow-burn alert)"
      else if (burn > 1)  print "  VERDICT: TICKET. burning faster than budget allows"
      else                print "  VERDICT: OK. within budget"
    } }'
}

#===============================================================================
# 5. selftest: unit tests for the helpers (yes, shell code deserves tests)
#===============================================================================
T_PASS=0 T_FAIL=0
assert_eq() {
  if [[ $1 == "$2" ]]; then T_PASS=$(( T_PASS + 1 )); printf '  %sok%s    %s\n' "$C_GRN" "$C_RST" "$3"
  else T_FAIL=$(( T_FAIL + 1 )); printf '  %sFAIL%s  %s\n         want: %q\n          got: %q\n' "$C_RED" "$C_RST" "$3" "$1" "$2"; fi
}

T_COUNTER=0
t_flaky() { T_COUNTER=$(( T_COUNTER + 1 )); (( T_COUNTER >= 3 )); }
t_job()   { echo "job $1"; [[ $1 != 3 ]]; }

cmd_selftest() {
  echo "sretool selftest"
  assert_eq "1.5 KiB"  "$(human_bytes 1536)"            "human_bytes 1536"
  assert_eq "0 B"      "$(human_bytes 0)"               "human_bytes 0"
  assert_eq "2.0 GiB"  "$(human_bytes $((2 * 1024 ** 3)))" "human_bytes 2GiB"
  assert_eq "a,b,c"    "$(join_by , a b c)"             "join_by with comma"
  assert_eq "a b"      "$(join_by ' ' a b)"             "join_by with space"
  local lvl
  level_for 85 80 90 lvl; assert_eq WARN "$lvl" "level_for warn band (nameref)"
  level_for 95 80 90 lvl; assert_eq CRIT "$lvl" "level_for crit band"
  level_for 10 80 90 lvl; assert_eq OK   "$lvl" "level_for ok band"

  local d; d=$(mktemp -d); CLEANUP_PATHS+=("$d")
  echo old >"$d/f"; echo new | atomic_write "$d/f"
  assert_eq "new" "$(< "$d/f")" "atomic_write replaces content"
  assert_eq "644" "$(stat -c %a "$d/f")" "atomic_write sets mode"

  T_COUNTER=0
  retry 5 0 -- t_flaky 2>/dev/null; assert_eq 3 "$T_COUNTER" "retry succeeds on 3rd attempt"
  T_COUNTER=-10
  local rc=0; retry 2 0 -- t_flaky 2>/dev/null || rc=$?
  assert_eq 1 "$rc" "retry propagates failure status"

  local out; rc=0
  out=$(pmap 2 t_job 1 2 3 4) || rc=$?
  assert_eq $'job 1\njob 2\njob 3\njob 4' "$out" "pmap preserves input order"
  assert_eq 1 "$rc" "pmap reports a failed job"

  if tcp_open 127.0.0.1 1 1; then rc=0; else rc=1; fi
  assert_eq 1 "$rc" "tcp_open: closed port is detected"
  printf '\n%d passed, %d failed\n' "$T_PASS" "$T_FAIL"
  (( T_FAIL == 0 ))
}

#===============================================================================
# 6. learn: a guided course; every lesson runs real code you can copy
#===============================================================================
# demo() runs a snippet in a CLEAN bash (so strict mode here doesn't interfere),
# shows the code, its output, and the exit status.
demo() {
  local rc=0 out
  printf '  %s$ %s%s\n' "$C_DIM" "$1" "$C_RST"
  out=$(bash -c "$1" 2>&1) || rc=$?
  [[ -z $out ]] || printf '%s\n' "$out" | sed 's/^/      /'
  printf '      %s[exit %d]%s\n\n' "$C_DIM" "$rc" "$C_RST"
}
h() { printf '\n%s== %s ==%s\n' "$C_BLD" "$1" "$C_RST"; }

lesson_strict() {
  h "1. Strict mode and the traps INSIDE strict mode"
  echo "  set -Eeuo pipefail catches most bugs, but experts know its sharp edges:"
  demo 'set -e; i=0; ((i++)); echo reached'
  echo "  ^ ((i++)) evaluates to 0 (false) the first time, so -e kills the script. Use i=\$((i+1)) or i+=1 on an integer var."
  demo 'set -eo pipefail; yes | head -n1'
  echo "  ^ head quits early, yes dies with SIGPIPE (141), pipefail reports it. Take the top N with awk 'NR<=n'."
  demo 'set -e; f() { local v=$(false); echo "still running: local masked the failure"; }; f'
  echo "  ^ 'local v=\$(cmd)' returns local's status, hiding cmd's. Declare first, then assign:"
  demo 'set -e; f() { local v; v=$(false); echo unreachable; }; f'
  demo 'set -u; echo "${undefined:-default}"; echo "$undefined"'
}

lesson_quoting() {
  h "2. Quoting, word splitting and arrays"
  echo "  Rule: quote every expansion unless you can say WHY not. Use arrays for lists of arguments."
  demo 'd=$(mktemp -d); cd "$d"; f="my file.txt"; touch "$f"; ls $f; echo ---; ls "$f"; rm -rf "$d"'
  demo 'f() { printf "[%s]" "$@"; echo; printf "[%s]" "$*"; echo; }; f "a b" c'
  echo "  ^ \"\$@\" keeps arguments separate; \"\$*\" glues them into one string."
  demo 'args=(--name "John Smith" --force); printf "<%s>\n" "${args[@]}"'
  demo 'cmd=(ls -l /tmp); "${cmd[@]}" >/dev/null && echo "command stored in an array runs safely"'
}

lesson_expansion() {
  h "3. Parameter expansion: string handling without sed/awk/cut"
  demo 'v=/var/log/nginx/access.log.gz; echo "${v##*/}"; echo "${v%.gz}"; echo "${v%/*}"; echo "${v//\//:}"; echo "${v^^}"; echo "${#v} chars"'
  demo 'echo "${NOPE:-fallback}"; echo "${NOPE:=assigned}"; echo "$NOPE"; echo "${HOME:?HOME must be set}" >/dev/null && echo guard-passed'
  demo 'n=08; echo $((10#$n + 1)); echo $((n + 1))'
  echo "  ^ leading zero means octal in arithmetic; 10# forces decimal (a classic bug with dates and load averages)."
}

lesson_redirect() {
  h "4. Redirection, here-docs and process substitution"
  demo 'd=$(mktemp -d); cd "$d"; ls /nope 2>&1 >o.txt; echo "--- file has: [$(cat o.txt)]"; ls /nope >o.txt 2>&1; echo "--- now file has: [$(cat o.txt)]"; rm -rf "$d"'
  echo "  ^ redirections apply left to right: '>file 2>&1' (correct) vs '2>&1 >file' (stderr still on the terminal)."
  demo 'diff <(printf "a\nb\n") <(printf "a\nc\n")'
  demo 'read -r first rest <<< "hello big world"; echo "first=$first rest=$rest"'
  demo 'cat <<EOF
  heredoc with expansion: user=$USER-ish, sum=$((2+3))
EOF
cat <<'"'"'EOF'"'"'
  quoted delimiter = literal: $USER $((2+3))
EOF'
}

lesson_subshell() {
  h "5. Subshells: why your variable vanished"
  demo 'c=0; printf "a\nb\n" | while read -r l; do c=$((c+1)); done; echo "pipe: c=$c"'
  demo 'c=0; while read -r l; do c=$((c+1)); done < <(printf "a\nb\n"); echo "process substitution: c=$c"'
  demo 'shopt -s lastpipe; c=0; printf "a\nb\n" | while read -r l; do c=$((c+1)); done; echo "lastpipe: c=$c"'
  echo "  ^ each pipeline stage is a subshell; its variables die with it. Feed loops with < <(cmd) instead."
}

lesson_traps() {
  h "6. Signals, traps and graceful shutdown"
  demo 'trap "echo cleanup runs on every exit path" EXIT; echo working; exit 3'
  echo "  ^ EXIT trap + preserved status is how you guarantee temp files, locks and mounts are released."
  demo 'sleep 5 & sp=$!; trap "kill $sp 2>/dev/null; echo got TERM, shutting down cleanly; exit 0" TERM; (sleep 0.2; kill -TERM $$) & wait $sp'
  echo "  ^ 'sleep N & wait \$!' lets traps run instantly; a foreground sleep would delay the handler until it finishes."
}

lesson_concurrency() {
  h "7. Concurrency: locks, atomic writes, job pools"
  demo 'd=$(mktemp -d); exec 9>"$d/lock"; flock -n 9 && echo "first holder got the lock"; (exec 8>"$d/lock"; flock -n 8 || echo "second holder refused"); rm -rf "$d"'
  demo 's=$SECONDS; for i in 1 2 3; do sleep 1 & done; wait; echo "3 one-second jobs took $((SECONDS-s))s because they ran in parallel"'
  demo 'd=$(mktemp -d); echo old >"$d/cfg"; t=$(mktemp "$d/cfg.XXXX"); echo new >"$t"; mv -f "$t" "$d/cfg"; echo "readers saw old OR new, never half: $(cat "$d/cfg")"; rm -rf "$d"'
  echo "  See pmap() (wait -n pool), acquire_lock() and atomic_write() in this very file."
}

lesson_idempotent() {
  h "8. Idempotency: safe to run twice, or a thousand times"
  demo 'd=$(mktemp -d); cd "$d"; for i in 1 2 3; do mkdir -p conf; grep -qxF "ulimit -n 65535" conf/profile 2>/dev/null || echo "ulimit -n 65535" >>conf/profile; ln -sfn conf current; done; echo "profile has $(wc -l <conf/profile) line after 3 runs"; cd /; rm -rf "$d"'
  echo "  Converge to a desired state; never blindly append. This is the core idea behind Ansible, Terraform and Kubernetes."
}

lesson_observability() {
  h "9. Observability inside scripts"
  demo 'printf "%(%FT%T%z)T\n" -1; f() { echo "${FUNCNAME[0]} called from line ${BASH_LINENO[0]}"; }; f'
  demo 'out=$(ls /nope 2>/dev/null) || echo "captured nothing, exit status was nonzero"; echo "stdout is data; stderr is for humans/logs"'
  echo "  Exit codes are an API: 0 OK, 1 WARN, 2 CRIT, 3 UNKNOWN (monitoring convention), 64 usage (sysexits)."
  echo "  Try: LOG_FORMAT=json ./$SCRIPT_NAME -v audit   # machine-parseable logs"
}

lesson_roadmap() {
  h "The path from developer to SRE (use the tools above as your lab)"
  cat <<'EOF'
  PHASE 1 · Linux & shell fluency (weeks 1-4)
     processes, signals, /proc, systemd units and journald, permissions/ACLs/capabilities,
     filesystems (inodes, mounts, LVM), strace/lsof/ss/perf.   Lab: sretool audit, disk-hogs, secaudit.
  PHASE 2 · Networking (weeks 3-6)
     TCP handshake/TIME_WAIT, DNS resolution chain, TLS, HTTP/2, load balancing, iptables/nftables.
     Lab: sretool http / tls / port; capture with tcpdump and explain every packet.
  PHASE 3 · Automation & IaC (weeks 5-10)
     Git workflows, CI/CD, Terraform/OpenTofu, Ansible, containers, image hygiene, secrets management.
     Lab: make every sretool command run from a pipeline with its exit code gating the deploy.
  PHASE 4 · Orchestration (weeks 8-14)
     Kubernetes scheduling, probes, requests/limits, networking, RBAC, operators, GitOps (Argo/Flux).
  PHASE 5 · Reliability engineering (weeks 10-20)
     SLI/SLO/error budgets (sretool slo), the 4 golden signals, Prometheus/Grafana/OpenTelemetry,
     alerting on symptoms, capacity planning, load testing, chaos experiments, graceful degradation.
  PHASE 6 · Incident response & culture (continuous)
     on-call, runbooks, blameless postmortems, change management, toil budgets. Run game days.
  PHASE 7 · Depth (ongoing)
     kernel internals, eBPF, distributed-systems theory, databases at scale, performance engineering.

  Habit that makes experts: for every incident or outage you read about, ask "which signal would have
  caught this, what is the blast radius, how do we roll back in under 5 minutes?"
EOF
}

cmd_learn() {
  local IFS=' '
  local -a topics=(strict quoting expansion redirect subshell traps concurrency idempotent observability roadmap)
  local topic=${1:-}
  case $topic in
    '')  echo "Lessons (run: $SCRIPT_NAME learn <name>  |  learn all):"
         printf '  %s\n' "${topics[@]}" ;;
    all) for topic in "${topics[@]}"; do "lesson_$topic"; done ;;
    *)   if [[ " ${topics[*]} " == *" $topic "* ]]; then "lesson_$topic"; else die "$EX_USAGE" "unknown lesson '$topic'"; fi ;;
  esac
}

#===============================================================================
# 7. CLI: usage, global options, dispatch
#===============================================================================
usage() {
  cat <<EOF
$SCRIPT_NAME $VERSION: DevOps / SRE / sysadmin toolkit and shell course

USAGE
  $SCRIPT_NAME [-v] [-q] [-n] COMMAND [args]

GLOBAL OPTIONS
  -v  debug logging     -q  errors only     -n  dry-run (side effects are only printed)

OPERATIONS
  audit                         CPU/iowait/steal, memory, swap, OOM, disk, inodes, systemd, NTP, zombies, FDs
  secaudit                      SSH, UID 0, empty passwords, perms, sudo NOPASSWD, ASLR, exposed ports
  http   [-j N -t S -s MS] URL... parallel availability + latency checks
  tls    host[:port]...         certificate expiry
  port   HOST PORT [timeout]    TCP reachability via /dev/tcp
  logstat [FILE|-] [TOPN]       web access-log analysis (plain, .gz or stdin)
  disk-hogs [PATH] [N]          largest dirs/files + deleted-but-open files
  backup [-k KEEP] [-e GLOB]... SRC DEST
                                atomic, verified, rotated tar.gz backup; single-instance lock
  backup-verify ARCHIVE         check the sha256 of a backup
  watchdog -c CHECK [-r RESTART] [-i S] [-m MAX] [-o]
                                health check + restart with a circuit breaker
  fanout -f HOSTS [-j N] [-u USER] -- CMD...
                                parallel ssh across a fleet, output prefixed per host
  slo    TARGET% [DAYS] [-e ERR -r REQ]
                                error-budget and burn-rate maths

LEARNING
  learn [topic|all|roadmap]     guided lessons with live demos
  selftest                      run the unit tests

ENVIRONMENT
  LOG_LEVEL LOG_FORMAT WARN_DISK CRIT_DISK WARN_MEM CRIT_MEM WARN_LOAD CRIT_LOAD
  WARN_CERT_DAYS CRIT_CERT_DAYS HTTP_TIMEOUT HTTP_SLOW_MS HTTP_RETRIES SSH_BIN NO_COLOR

EXIT CODES   0 OK   1 WARN   2 CRIT   3 UNKNOWN/missing dependency   64 usage error
EXAMPLES
  $SCRIPT_NAME audit || echo "host needs attention"
  $SCRIPT_NAME -n backup -k 14 -e '*.log' /srv/app /mnt/backups
  $SCRIPT_NAME http -s 500 https://example.com https://example.org
  $SCRIPT_NAME slo 99.95 30 -e 120 -r 2400000
EOF
}

main() {
  local OPTIND=1 opt
  while getopts ':vqnhV' opt; do
    case $opt in
      v) LOG_LEVEL=debug ;; q) LOG_LEVEL=error ;; n) DRY_RUN=1 ;;
      h) usage; exit 0 ;; V) echo "$VERSION"; exit 0 ;;
      *) die "$EX_USAGE" "unknown option -${OPTARG} (try: $SCRIPT_NAME help)" ;;
    esac
  done
  shift $(( OPTIND - 1 ))
  (( $# )) || { usage; exit "$EX_USAGE"; }

  local cmd=$1; shift
  [[ $cmd == help ]] && { usage; exit 0; }
  # IDIOM: table-free dispatch: map "disk-hogs" -> cmd_disk_hogs, but ONLY if the name is
  # a plain slug and the function exists. User input never reaches eval or an arbitrary function.
  [[ $cmd =~ ^[a-z][a-z-]*$ ]] || die "$EX_USAGE" "invalid command '$cmd'"
  local fn=cmd_${cmd//-/_}
  declare -F "$fn" >/dev/null || die "$EX_USAGE" "unknown command '$cmd' (try: $SCRIPT_NAME help)"

  local rc=0
  "$fn" "$@" || rc=$?       # capture the status without tripping set -e / ERR trap
  exit "$rc"
}

# IDIOM: only run main when executed, not when sourced (lets you `source` this file in tests).
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
