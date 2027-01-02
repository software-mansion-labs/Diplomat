# One job on this machine: gives it a folder of its own, runs it, and holds it to the quota
# it declared. POSIX sh. The daemon writes it into the job's folder and starts it detached,
# so a job keeps its limits while the daemon's machine is asleep or offline.
#
#   sh job.sh launch <id>       starts `supervise` apart from this connection
#   sh job.sh supervise <dir>   runs the job in <dir> to its end
#   sh job.sh poll <id>...      prints this machine's readings and each job's status
#   sh job.sh check <id>        runs a job's progress command now, prints its history
#   sh job.sh reap <id>         ends what a job whose supervisor died left running
#
# <dir> is ~/offload/jobs/<id>:
#   spec       cores= memory_mb= template=          set by the daemon
# On the user's own machine DIPLOMAT_SHARE is the percent of it that jobs may use.
#   limit      seconds it may run, rewritten to extend it
#   command    progress.command    outputs (one pattern a line)    inputs.tgz
#   stop       written by the daemon to cancel it
#   status     key=value, rewritten every TICK seconds
#   log        what the command prints
#   progress   "<seconds run> <value>" a line
#   work/      the command's folder: a copy of the template, but for its .shared, with the inputs
#              over it. Deleted at the end
#   results/   what `outputs` matched, moved out of work/
#
# A job is its command's process and everything that came from it: children, whatever shares
# a process group with one, and what carries its DIPLOMAT_JOB. All of it ends with the command.

mode=$1
shift
os=$(uname -s)
TICK=${DIPLOMAT_TICK:-3}
ROOT=$HOME/offload
SELF=$0
# Or a `cd` to a relative path could end up in a folder of the user's.
unset CDPATH

# ---- reading processes ----

# `processes` prints one a line: pid, parent, group, memory in KB, CPU seconds with those of the
# children it waited for, and 1 if it ended and its parent has not noticed yet.

if [ "$os" = Darwin ]; then
  # ps has no time of finished children, without which a build of short-lived compilers would
  # seem idle. proc_pid_rusage has (syscall 336, call 9, struct rusage_info_v2), in clock
  # ticks, along with the memory footprint Activity Monitor shows.
  processes() {
    ps -A -o pid=,ppid=,pgid=,stat=,rss= | perl -ane 'BEGIN { chomp($hz = `sysctl -n hw.tbfrequency`) }
      my $b = "\0" x 512;
      my ($kb, $s) = ($F[4], 0);
      if (syscall(336, 9, $F[0] + 0, 2, 0, $b, 0) == 0) {
        my @r = unpack "x16Q12", $b;
        ($kb, $s) = ($r[7] / 1024, ($r[0] + $r[1] + $r[10] + $r[11]) / $hz);
      }
      printf "%d %d %d %d %.2f %d\n", @F[0 .. 2], $kb, $s, $F[3] =~ /^Z/;' 2>/dev/null
  }
  # The environment of Apple's own programs is hidden, so the job's first process is known by
  # its arguments, and the rest as what came from it.
  carrying() {
    ps -A -E -o pid=,command= 2>/dev/null | awk -v v="DIPLOMAT_JOB=$1" -v d="$ROOT/jobs/$1" '{
      for (i = 2; i <= NF; i++) if ($i == v || ($i == "work" && $(i + 1) == d)) { print $1; next } }'
  }
  sample() {
    top -l 2 -s 1 -stats pid,ppid,cpu,command | awk -v n="$(sysctl -n hw.ncpu)" '
      /^CPU usage/ { idle = $7 + 0 }
      $1 == "PID" { on = 1; k = 0; next }
      on && $1 ~ /^[0-9]/ { p = ($1 + 0) " " ($2 + 0) " " $3 / 100; $1 = $2 = $3 = ""; row[k++] = p $0 }
      END { printf "busy=%.2f\n", n * (100 - idle) / 100; for (i = 0; i < k; i++) print "P", row[i] }'
  }
else
  hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
  page=$(($(getconf PAGESIZE 2>/dev/null || echo 4096) / 1024))
  processes() {
    cat /proc/[0-9]*/stat 2>/dev/null | awk -v hz="$hz" -v page="$page" '{
      pid = $1; sub(/^.*\) /, ""); print pid, $2, $3, $22 * page, ($12 + $13 + $14 + $15) / hz, $1 == "Z" }'
  }
  carrying() { grep -lzx "DIPLOMAT_JOB=$1" /proc/[0-9]*/environ 2>/dev/null | tr -cs '0-9\n' ' '; }
  # nproc would count only what the CPU quota of its own cgroup allows.
  cpus() {
    awk '/^Cpus_allowed_list/ { n = split($2, r, ","); for (i = 1; i <= n; i++) { k = split(r[i], e, "-"); c += (k > 1 ? e[2] - e[1] : 0) + 1 } }
      END { if (!c) exit 1; print c }' /proc/self/status 2>/dev/null || nproc 2>/dev/null || getconf _NPROCESSORS_ONLN
  }
  sample() {
    { head -1 /proc/stat; cat /proc/uptime /proc/[0-9]*/stat; sleep "${DIPLOMAT_SAMPLE:-1}"
      head -1 /proc/stat; cat /proc/uptime /proc/[0-9]*/stat; } 2>/dev/null |
      awk -v n="$(cpus)" -v l="$(cut -d' ' -f1 /proc/loadavg)" -v hz="$hz" -v s="${DIPLOMAT_SAMPLE:-1}" '
      $1 == "cpu" { t1 = t; i1 = idle; t = 0; for (i = 2; i <= 9; i++) t += $i; idle = $5 + $6; round++; next }
      NF == 2 { up1 = up; up = $1; next }
      { p = $1; c = $0; sub(/^[^(]*\(/, "", c); sub(/\)[^)]*$/, "", c); sub(/^.*\) /, "")
        if (round < 2) was[p] = $12 + $13; else if (p in was) { parent[p] = $2; used[p] = $12 + $13 - was[p]; name[p] = c } }
      END {
        printf "busy=%.2f\n", (t > t1 ? n * (1 - (idle - i1) / (t - t1)) : l)
        if (up > up1) s = up - up1
        for (p in used) print "P", p, parent[p], used[p] / hz / s, name[p] }'
  }
fi

# `sample` prints the cores busy over a second (without a /proc/stat that moves, as on Android,
# the load average) and each process as "P pid parent cores name". `outside` adds to the first
# the program that used most, without the processes of the jobs it is given.
outside() {
  awk -v jobs="$(for id; do cat "$ROOT/jobs/$id/supervisor" 2>/dev/null; echo; done | tr '\n' ' ')" '
    BEGIN { n = split(jobs, a, " "); for (i = 1; i <= n; i++) job[a[i]] = 1 }
    $1 != "P" { print; next }
    { p = $2; parent[p] = $3; cores[p] = $4; $1 = $2 = $3 = $4 = ""; sub(/^ +/, ""); sub(/ +$/, ""); name[p] = $0 }
    END {
      for (p in cores) if (cores[p] > 0) {
        to = name[p]
        q = p
        for (i = 0; i < 64 && q > 1; i++) {
          if (q in job) { to = ""; break }
          if (name[q] ~ /^(com\.apple\.Virtua|krunkit|containerd-shim|conmon)/) { to = "containers and virtual machines"; break }
          q = parent[q]
        }
        if (to != "") sum[to] += cores[p]
      }
      for (to in sum) if (sum[to] > most) { most = sum[to]; who = to }
      if (who != "") printf "busiest=%.2f %s\n", most, who
    }'
}

# ---- a job's processes ----

pids= groups= cg= scope= root= mine= total= rss=0 peak_rss=0
# The job's live processes: pids, groups, rss (MB) and the CPU seconds the job used so far.
# Ended ones count until their parent takes over their seconds, or it would seem to use them
# all at once.
look() {
  [ -z "$scope" ] || [ -n "$cg" ] || {
    cg=$(sed -n 's/^0:://p' "/proc/$root/cgroup" 2>/dev/null)
    case $cg in *"/diplomat-$id.scope") cg=/sys/fs/cgroup$cg ;; *) cg= ;; esac
  }
  [ -z "$cg" ] || pids="$pids $(cat "$cg/cgroup.procs" 2>/dev/null | tr '\n' ' ')"
  set -- $(processes | awk -v pids="$pids" -v groups="$groups" -v me=$$ -v mine="$mine" '
    { parent[$1] = $2; group[$1] = $3; kb[$1] = $4; secs[$1] = $5; dead[$1] = $6 }
    END {
      n = split(groups, a, ","); for (i = 1; i <= n; i++) if (a[i] != "") G[a[i]] = 1
      n = split(pids, a, " "); for (i = 1; i <= n; i++) if (a[i] in parent && a[i] != me) in_job[a[i]] = 1
      do {
        more = 0
        for (p in parent) if (!(p in in_job) && p != me && ((parent[p] in in_job) || (group[p] in G))) { in_job[p] = 1; more = 1 }
        for (p in in_job) if (group[p] != mine && !(group[p] in G)) { G[group[p]] = 1; more = 1 }
      } while (more)
      for (p in in_job) { r += kb[p]; s += secs[p]; if (!dead[p]) P = P " " p; if (group[p] != mine && !(group[p] in seen)) { seen[group[p]] = 1; Q = Q "," group[p] } }
      printf "%d %.2f %s %s\n", r / 1024, s, (Q == "" ? "," : Q), P
    }')
  rss=$1 total=$2 groups=$3
  shift 3
  pids=$*
  [ "$rss" -le "$peak_rss" ] || peak_rss=$rss
}

# Ends every process of the job: asked first, then killed.
finish() {
  pids="$pids $(carrying "$id" | tr '\n' ' ')"
  look
  [ -z "$pids" ] || kill -TERM $pids 2>/dev/null
  n=0
  while [ $n -lt 20 ]; do
    look
    [ -n "$pids" ] || break
    [ $n -lt 8 ] || kill -KILL $pids 2>/dev/null
    n=$((n + 1))
    sleep 1
  done
}

# On the user's own machine all jobs run in one slice, held to their share of the cores and
# yielding to the desktop. Agents moved into agents.slice are held to it with them.
hold_share() {
  [ -n "$DIPLOMAT_SHARE" ] && command -v systemctl >/dev/null 2>&1 || return 0
  quota=$(($(cpus) * DIPLOMAT_SHARE))
  [ $quota -ge 100 ] || quota=100
  systemctl --user set-property --runtime agents.slice "CPUQuota=$quota%" CPUWeight=10 2>/dev/null
}

# ---- the command, as the agent's login shell would run it ----

# $1: a file of commands, run by bash where there is one, stopping at the first that fails.
# What the login profile prints is dropped.
as_login() {
  DIPLOMAT_FILE=$1 "${SHELL:-/bin/sh}" -lc 'cd "$DIPLOMAT_WORK" 2>&4 && exec $(command -v bash || echo sh) -e "$DIPLOMAT_FILE" >&3 2>&4 3>&- 4>&-' 3>&1 4>&2 >/dev/null 2>&1
}

quota_env() {
  export DIPLOMAT_JOB="$id" DIPLOMAT_WORK="$dir/work" DIPLOMAT_CORES="$cores"
  [ -z "$template" ] || export DIPLOMAT_TEMPLATE="$ROOT/templates/$template" DIPLOMAT_CACHE="$ROOT/templates/$template/.shared"
  # How the common build tools are told their number of parallel jobs.
  export MAKEFLAGS="-j$cores" CMAKE_BUILD_PARALLEL_LEVEL="$cores" CARGO_BUILD_JOBS="$cores" \
    GOMAXPROCS="$cores" RAYON_NUM_THREADS="$cores" OMP_NUM_THREADS="$cores"
}

load_job() {
  dir=$1
  id=${dir##*/}
  case $id in j-?*) cd "$dir" || exit 1 ;; *) exit 1 ;; esac
  . ./spec
}

case $mode in

launch)
  load_job "$ROOT/jobs/$1"
  [ ! -f supervisor ] || exit 0
  set -- sh "$dir/job.sh" supervise "$dir"
  ! command -v setsid >/dev/null 2>&1 || set -- setsid "$@"
  nohup "$@" >/dev/null 2>&1 </dev/null &
  n=0
  while [ ! -f status ] && [ $n -lt 20 ]; do n=$((n + 1)); sleep 1; done
  [ -f status ]
  ;;

# The job's own process: fills work/, then runs the command.
work)
  load_job "$1"
  quota_env
  prepare() {
    mkdir -p work
    if [ -n "$template" ]; then
      from=$ROOT/templates/$template
      [ -d "$from" ] || { echo "the template $template is not on this machine"; return 1; }
      # Clones where the disk can make them (they take no room until something changes), else
      # copies.
      for f in "$from"/* "$from"/.[!.]* "$from"/..?*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        [ "${f##*/}" != .shared ] || continue
        if [ "$os" = Darwin ]; then cp -cRp "$f" work/
        else cp -a --reflink=auto "$f" work/
        fi || return 1
      done
      mkdir -p "$from/.shared" || return 1
    fi
    [ ! -f inputs.tgz ] || { tar -xzf inputs.tgz -C work && rm -f inputs.tgz; }
  }
  if prepare >> log 2>&1; then
    : > started
    as_login "$dir/command" >> log 2>&1 </dev/null
    code=$?
    # Read here: the scope and its counters are gone with this process.
    cg=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null)
    case $cg in *"/diplomat-$id.scope") ! grep -q '^oom_kill [1-9]' "/sys/fs/cgroup$cg/memory.events" || : > oom ;; esac
  else
    : > unprepared
    code=1
  fi
  echo $code > exit.new
  # Empty when the disk is full. The supervisor then has the code from this process.
  [ ! -s exit.new ] || mv -f exit.new exit
  exit $code
  ;;

supervise)
  load_job "$1"
  echo $$ > supervisor
  : > log
  state=preparing used=0 cpu=0 now_cpu=0 peak_cpu=0 quiet=0 code= reason= detail=
  value= moved_at=0 moves=0 first_value= log_size=0
  began=$(date +%s)
  put() {
    # The last one stays when the disk is full.
    cat > status.new <<S && mv -f status.new status
state=$state
used=$used
limit=$limit
cpu=$cpu
now_cpu=$now_cpu
peak_cpu=$peak_cpu
rss_mb=$rss
peak_rss_mb=$peak_rss
quiet=$quiet
value=$value
first_value=$first_value
moved_at=$moved_at
moves=$moves
log_bytes=$log_size
began=$began
beat=$(date +%s)
ended=$ended
exit=$code
reason=$reason
detail=$detail
S
  }
  ended= told=
  read -r limit < limit
  put
  [ "$os" != Darwin ] || caffeinate -i -w $$ 2>/dev/null &

  # Jobs the daemon never came back for. The folder of one that runs changes every TICK.
  find "$ROOT/jobs" -mindepth 1 -maxdepth 1 -type d -mtime +7 | while read -r old; do chmod -R u+w "$old"; rm -rf "$old"; done 2>/dev/null

  # Limits the kernel keeps, where systemd runs this user's processes. A scope lives in the
  # user's manager, which without lingering stops at the last logout.
  scope=
  if command -v systemd-run >/dev/null 2>&1 && command -v loginctl >/dev/null 2>&1; then
    me=$(id -un)
    lingers() { loginctl show-user "$me" -p Linger 2>/dev/null | grep -q yes; }
    { lingers || { loginctl enable-linger >/dev/null 2>&1 && lingers; }; } &&
      systemd-run --user --scope --collect -q -p OOMPolicy=continue -p MemoryMax=64M -p CPUQuota=100% true >/dev/null 2>&1 && scope=1
  fi
  hold_share
  # A session of its own, so nothing it starts shares a process group with this supervisor.
  alone() {
    if command -v setsid >/dev/null 2>&1; then exec setsid "$@"
    else exec perl -e 'use POSIX; POSIX::setsid(); exec @ARGV' "$@"; fi
  }
  if [ -n "$scope" ]; then
    alone systemd-run --user --scope --collect -q --unit="diplomat-$id" ${DIPLOMAT_SHARE:+--slice=agents-jobs.slice} -p "MemoryMax=${memory_mb}M" -p MemorySwapMax=0 -p OOMPolicy=continue \
      -p "CPUQuota=$((cores * 100))%" sh "$SELF" work "$dir" </dev/null >> log 2>&1 &
  else
    alone sh "$SELF" work "$dir" </dev/null >> log 2>&1 &
  fi
  root=$!

  pids=$root cpu_used=0
  mine=$(processes | awk -v p=$$ '$1 == p {print $3}')
  # Runs the progress command aside, for at most 30 s; `note_progress` takes its first number.
  checking= checked_at=0
  check_progress() {
    checked_at=$(date +%s)
    ( quota_env; as_login "$dir/progress.command" </dev/null 2>/dev/null > value.new; mv -f value.new value.out ) &
    checking=$!
  }
  note_progress() {
    [ -n "$checking" ] || return 0
    if [ -f value.out ]; then
      v=$(awk 'match($0, /[0-9]+(\.[0-9]+)?/) {print substr($0, RSTART, RLENGTH); exit}' value.out)
      rm -f value.out
      if [ -n "$v" ]; then
        echo "$used $v" >> progress
        [ -n "$first_value" ] || first_value=$v
        if [ -n "$value" ] && awk "BEGIN {exit !($v > $value)}"; then moves=$((moves + 1)) moved_at=$used quiet=0; fi
        value=$v
      fi
    elif [ $(($(date +%s) - checked_at)) -ge 30 ]; then
      kill -KILL $(processes | awk -v top="$checking" '{ parent[$1] = $2 } END {
        T[top] = 1
        do { more = 0; for (p in parent) if (!(p in T) && (parent[p] in T)) { T[p] = 1; more = 1 } } while (more)
        for (p in T) print p }') 2>/dev/null
      mv -f want unanswered 2>/dev/null
    else
      return 0
    fi
    checking=
    rm -f want
  }

  last=$began window=0 window_cpu=0 ticks=0 before=0
  while :; do
    sleep "$TICK"
    now=$(date +%s)
    dt=$((now - last))
    last=$now
    # A machine that slept did not run the job.
    [ $dt -ge 0 ] && [ $dt -le 30 ] || dt=$TICK
    ticks=$((ticks + 1))
    [ $((ticks % 10)) -ne 0 ] || pids="$pids $(carrying "$id" | tr '\n' ' ')"
    look
    # Cores in use, evened out over about 10 s. A total that fell lost a process, not time.
    eval "$(awk -v t="$total" -v b="$before" -v dt="$dt" -v u="$cpu_used" -v c="$cpu" -v top="$peak_cpu" 'BEGIN {
      d = t > b ? t - b : 0; if (dt > 0) c = c * 0.7 + d / dt * 0.3
      printf "cpu_used=%.2f now_cpu=%.2f cpu=%.2f peak_cpu=%.2f", u + d, (dt > 0 ? d / dt : 0), c, (c > top ? c : top) }')"
    before=$total
    if [ "$state" = preparing ]; then
      [ -f started ] && state=running window=0 window_cpu=$cpu_used
      [ $((now - began)) -lt 1800 ] || reason=prepare detail="copying the template and the inputs took over 30 minutes"
    else
      used=$((used + dt))
      window=$((window + dt))
    fi
    size=$(($(wc -c < log)))
    if [ "$size" != "$log_size" ] || awk "BEGIN {exit !($cpu > 0.05)}"; then quiet=0; else quiet=$((quiet + dt)); fi
    log_size=$size
    read -r limit < limit
    if [ -f progress.command ] && [ "$state" = running ]; then
      note_progress
      [ -n "$checking" ] || { [ ! -f want ] && [ $((now - checked_at)) -lt "${DIPLOMAT_PROGRESS_EVERY:-60}" ]; } || check_progress
    fi

    if [ -f exit ]; then
      read -r code < exit
      [ ! -f unprepared ] || reason=prepare detail=$(tail -n 1 log | tr -d '\r')
      [ ! -f oom ] || reason=memory
    else
      case " $pids " in *" $root "*) ;; *) [ -f exit ] || { wait "$root"; code=$?; } ;; esac
      [ -z "$cg" ] || ! grep -q '^oom_kill [1-9]' "$cg/memory.events" 2>/dev/null || reason=memory
      [ -n "$cg" ] || [ "$rss" -le "$memory_mb" ] || reason=memory
      if [ -z "$cg" ] && [ $window -ge "${DIPLOMAT_WINDOW:-60}" ]; then
        over=$(awk -v s="$window_cpu" -v e="$cpu_used" -v w=$window -v n="$cores" 'BEGIN {
          c = (e - s) / w; most = n * 1.25; if (most < n + 0.5) most = n + 0.5; if (c > most) printf "%.1f", c }')
        [ -z "$over" ] || reason=cores detail="it used $over cores over a minute"
        window=0 window_cpu=$cpu_used
      fi
      [ "$used" -lt "$limit" ] || reason=time
      [ "$(df -Pk . | awk 'NR == 2 {print int($4 / 1048576)}')" -ge 3 ] || reason=disk detail="under 3 GB was left on the disk"
      [ ! -f stop ] && [ -f spec ] || reason=cancelled
    fi
    [ "$reason" != memory ] || [ -n "$detail" ] || detail="it reached the $memory_mb MB it asked for"
    [ -z "$code$reason" ] || break
    put
  done
  finish
  [ -z "$scope" ] || systemctl --user stop "diplomat-$id.scope" >/dev/null 2>&1

  # The command may have taken these away.
  find work -type d ! -perm -700 -exec chmod u+rwx {} \; 2>/dev/null
  mkdir -p results
  (
    cd "$dir/work" || exit
    nl='
'
    while IFS= read -r pattern; do
      IFS=$nl kept=
      for f in $pattern; do
        case ${f##*/} in . | ..) continue ;; esac
        [ -e "$f" ] || [ -L "$f" ] || continue
        into=../results/$(dirname "./$f")
        # A folder of which an earlier pattern kept a part cannot be moved, but copied over it.
        if mkdir -p "$into" && { mv -f "./$f" "$into/" || cp -Rp "./$f" "$into/"; } 2>/dev/null; then kept=${kept:-1}; else kept=0; fi
      done
      [ "$kept" = 1 ] || [ -e "../results/$pattern" ] || echo "$pattern" >> ../missing
    done < ../outputs
  )
  log_size=$(($(wc -c < log)))
  state=ended cpu=0 now_cpu=0 rss=0 ended=$(date +%s)
  put && told=1
  # Package caches can be read-only.
  chmod -R u+w "$dir/work" 2>/dev/null
  rm -rf "$dir/work" "$dir/inputs.tgz"
  [ -n "$told" ] || put
  ;;

poll)
  hold_share
  echo __RM_BEGIN__
  if [ "$os" = Darwin ]; then
    sample | outside "$@"
    echo "load1=$(sysctl -n vm.loadavg | awk '{print $2}')"
    echo load_waits=1 # it counts threads that only wait
    echo "available_mb=$(($(sysctl -n hw.memsize) / 1048576 * $(sysctl -n kern.memorystatus_level) / 100))"
    echo "pressure=$(sysctl -n kern.memorystatus_vm_pressure_level)"
  else
    sample | outside "$@"
    echo "load1=$(cut -d' ' -f1 /proc/loadavg)"
    awk '/^MemAvailable/ {print "available_mb=" int($2 / 1024)}' /proc/meminfo
  fi
  df -Pk "$HOME" | awk 'NR == 2 {print "free_mb=" int($4 / 1024)}'
  echo "now=$(date +%s)"
  for id; do
    echo "job=$id"
    d=$ROOT/jobs/$id
    # Before its status, or one that ends in between would seem to have died.
    pid=$(cat "$d/supervisor" 2>/dev/null) && ps -p "$pid" -o args= 2>/dev/null | grep -q "$id" && echo alive=1
    [ -f "$d/status" ] && cat "$d/status" || echo "state=absent"
  done
  echo __RM_END__
  ;;

reap)
  load_job "$ROOT/jobs/$1"
  finish
  systemctl --user stop "diplomat-$id.scope" >/dev/null 2>&1
  chmod -R u+w "$dir/work" 2>/dev/null
  rm -rf "$dir/work" "$dir/inputs.tgz"
  ;;

check)
  d=$ROOT/jobs/$1
  rm -f "$d/unanswered"
  : > "$d/want"
  n=0
  while [ -f "$d/want" ] && [ -f "$d/status" ] && [ $n -lt 50 ]; do n=$((n + 1)); sleep 1; done
  echo __RM_BEGIN__
  if [ -f "$d/want" ] || [ -f "$d/unanswered" ]; then echo unanswered=1; fi
  sed 's/^/at=/' "$d/progress" 2>/dev/null
  echo "job=$1"
  cat "$d/status" 2>/dev/null
  echo __RM_END__
  ;;
esac