#!/bin/bash
#
# collector-uwsgi-diag.sh - show what the collector uwsgi workers are doing
#
# Run as root on the host that runs the collector uwsgi (host or container
# pids both work: the script enters the uwsgi network namespace to reach
# the stats server).
#
# Usage:
#   collector-uwsgi-diag.sh [-w] [-r rounds] [-i interval] [-t cpu_threshold] [-p master_pid]
#
#   -r  number of snapshots (default 5)
#   -i  seconds between snapshots (default 10)
#   -t  worker cpu % over a 2s sample above which its stack is dumped (default 50)
#   -p  uwsgi master pid (default: autodetect)
#   -s  stats server address (default 127.0.0.1:9191)
#   -w  watch: poll the stats server every 5 seconds, and start the snapshots
#       only when all workers are busy or requests wait in the listen queue,
#       in 3 polls in a row (15 seconds).
#       Use it to catch an intermittent hang, for example in a screen or with
#       nohup, and leave it running until the hang occurs.
#
# Optional environment:
#   PYSPY=/path/to/py-spy      py-spy binary (default: found in PATH)
#   MYSQL_CMD="mysql -h ... -u ... -p..."   also dump the db processlist, the
#                                           innodb status, the open
#                                           transactions and the lock waits,
#                                           and find the process and the
#                                           python stack of the sessions
#                                           blocking the others
#   LOG_CMD="docker logs mycontainer"       command printing the uwsgi log
#                                           (default: autodetect journal/docker)
#
# Output: /tmp/uwsgi-diag-<host>-<date>.tar.gz, to send back to OpenSVC.

ROUNDS=5
INTERVAL=10
THRESHOLD=50
MASTER=
STATS=127.0.0.1:9191
WATCH=

while getopts "r:i:t:p:s:wh" o; do
	case $o in
	r) ROUNDS=$OPTARG ;;
	i) INTERVAL=$OPTARG ;;
	t) THRESHOLD=$OPTARG ;;
	p) MASTER=$OPTARG ;;
	s) STATS=$OPTARG ;;
	w) WATCH=1 ;;
	*) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 1 ;;
	esac
done

if [ "$(id -u)" != 0 ]; then
	echo "run as root (py-spy and /proc/<pid>/stack need it)" >&2
	exit 1
fi

OUT=/tmp/uwsgi-diag-$(hostname -s)-$(date +%Y%m%d-%H%M%S)
mkdir -p "$OUT" || exit 1
exec > >(tee -a "$OUT/summary.txt") 2>&1

PYSPY=${PYSPY:-$(command -v py-spy)}
PYTHON=$(command -v python3 || command -v python2 || command -v python)

# --- find the uwsgi master and workers ------------------------------------

if [ -z "$MASTER" ]; then
	for pid in $(pgrep -x uwsgi); do
		ppid=$(awk '{print $4}' /proc/$pid/stat 2>/dev/null)
		[ "$(cat /proc/$ppid/comm 2>/dev/null)" = uwsgi ] && continue
		MASTER=$pid
		break
	done
fi
if [ -z "$MASTER" ]; then
	echo "no uwsgi master process found, use -p <pid>" >&2
	exit 1
fi

workers() {
	pgrep -P "$MASTER" -x uwsgi
}

echo "=== uwsgi master pid $MASTER"
tr '\0' ' ' </proc/$MASTER/cmdline; echo
echo "=== py-spy: ${PYSPY:-not found (stacks fall back to /proc/<pid>/stack and wchan)}"
echo "=== output dir: $OUT"
echo

# --- helpers ---------------------------------------------------------------

# cpu ticks (utime+stime) of a pid
ticks() {
	awk '{print $14+$15}' /proc/$1/stat 2>/dev/null
}

# pid of a process in its own pid namespace (the pid the stats server shows
# when uwsgi runs in a container)
nspid() {
	awk '/^NSpid:/{print $NF}' /proc/$1/status 2>/dev/null
}

# print "<pid> <cpu%> <container pid>" for each worker, measured over 2 seconds
worker_cpu() {
	local hz=$(getconf CLK_TCK)
	declare -A t0
	for pid in $(workers); do t0[$pid]=$(ticks $pid); done
	sleep 2
	for pid in "${!t0[@]}"; do
		t1=$(ticks $pid)
		[ -z "$t1" ] && continue
		echo "$pid $(( (t1 - t0[$pid]) * 100 / hz / 2 )) $(nspid $pid)"
	done | sort -k2 -n -r
}

# raw stats server json, fetched from the uwsgi network namespace
fetch_stats() {
	local host=${STATS%:*} port=${STATS##*:}
	local code="import socket,sys
s=socket.create_connection(('$host',$port),5)
b=b''
while True:
    d=s.recv(65536)
    if not d: break
    b+=d
sys.stdout.write(b.decode('utf-8','replace'))"
	"$PYTHON" -c "$code" 2>/dev/null && return
	nsenter -t "$MASTER" -n "$PYTHON" -c "$code"
}

# one line per worker: id pid status requests rss, and the request it serves
# $1: the cpu.txt file of the round, to show the host pid and the cpu % too
summarize_stats() {
	"$PYTHON" -c '
import json,sys
cpu={}
for line in open(sys.argv[1]):
    f=line.split()
    if len(f)==3: cpu[f[2]]=(f[0],f[1])
try:
    d=json.loads(sys.stdin.read(),strict=False)
except Exception as e:
    print("cannot parse stats: %s" % e); sys.exit(0)
print("%-3s %-8s %-9s %-4s %-6s %-9s %-7s %s" % ("id","pid","host_pid","cpu%","status","requests","rss_MB","current request"))
for w in d.get("workers",[]):
    reqs=[]
    for c in w.get("cores",[]):
        if not c.get("in_request"): continue
        v=dict(x.split("=",1) for x in c.get("vars",[]) if "=" in x)
        reqs.append("%s %s%s from %s" % (v.get("REQUEST_METHOD","?"), v.get("HTTP_HOST",""),
            v.get("REQUEST_URI","(no vars in stats)"), v.get("REMOTE_ADDR","?")))
    hpid,pcpu=cpu.get(str(w.get("pid")),("?","?"))
    print("%-3s %-8s %-9s %-4s %-6s %-9s %-7s %s" % (w.get("id"),w.get("pid"),hpid,pcpu,w.get("status"),
        w.get("requests"),w.get("rss",0)//1048576," | ".join(reqs) or "-"))
' "$1"
}

# print "<busy workers> <workers> <listen queue>" from the stats json on stdin
saturation() {
	"$PYTHON" -c '
import json,sys
try:
    d=json.loads(sys.stdin.read(),strict=False)
except Exception:
    print("0 1 0"); sys.exit(0)
w=d.get("workers",[])
print("%d %d %d" % (len([x for x in w if x.get("status")=="busy"]),len(w),d.get("listen_queue",0)))
'
}

# the open transactions and the lock waits, then, for each session blocking
# another or in a transaction for more than 60s, the process owning its
# connection and its python stack, in $1/db-blockers.txt
db_locks() {
	local R=$1 ids id host port line pid
	$MYSQL_CMD -e "SELECT trx_mysql_thread_id, trx_started, trx_state, trx_rows_locked, trx_rows_modified, LEFT(trx_query, 200) AS trx_query
		FROM information_schema.INNODB_TRX ORDER BY trx_started" >"$R/innodb-trx.txt" 2>&1
	$MYSQL_CMD -e "SELECT r.trx_mysql_thread_id AS waiting, b.trx_mysql_thread_id AS blocking
		FROM information_schema.INNODB_LOCK_WAITS w
		JOIN information_schema.INNODB_TRX r ON r.trx_id = w.requesting_trx_id
		JOIN information_schema.INNODB_TRX b ON b.trx_id = w.blocking_trx_id" >"$R/lock-waits.txt" 2>&1
	ids=$($MYSQL_CMD -N -B -e "SELECT b.trx_mysql_thread_id
		FROM information_schema.INNODB_LOCK_WAITS w
		JOIN information_schema.INNODB_TRX b ON b.trx_id = w.blocking_trx_id
		UNION SELECT trx_mysql_thread_id FROM information_schema.INNODB_TRX
		WHERE trx_started < NOW() - INTERVAL 60 SECOND" 2>/dev/null | tr '\n' ' ')
	echo "--- db: $(sed -n '2,$p' "$R/lock-waits.txt" | wc -l) lock waits; sessions blocking or in a transaction for more than 60s: ${ids:-none} (see $R/db-blockers.txt)"
	[ -z "$ids" ] && return
	# The tcp connections seen from the uwsgi network namespace, with the host
	# pid of their process: the client side of a db connection names it.
	nsenter -t "$MASTER" -n ss -tnp >"$R/ss.txt" 2>&1 || ss -tnp >"$R/ss.txt" 2>&1
	for id in $ids; do
		host=$($MYSQL_CMD -N -B -e "SELECT HOST FROM information_schema.PROCESSLIST WHERE ID = $id" 2>/dev/null)
		echo "=== db session $id from ${host:-?}"
		port=${host##*:}
		case $port in
		''|*[!0-9]*) echo "no tcp port: a unix socket or a gone session"; continue ;;
		esac
		line=$(awk -v p=":$port" '$4 ~ p"$"' "$R/ss.txt" | head -1)
		pid=$(echo "$line" | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2)
		if [ -z "$pid" ]; then
			echo "no local process owns port $port: the client runs on another host (${host%:*})"
			continue
		fi
		echo "connection: $line"
		ps -o pid=,ppid=,lstart=,etime=,cmd= -p "$pid"
		echo "container: $(grep -o -m1 -E '[0-9a-f]{64}' /proc/$pid/cgroup 2>/dev/null || echo none)"
		if [ -n "$PYSPY" ]; then
			echo "--- python stack"
			"$PYSPY" dump --pid "$pid" 2>&1
			"$PYSPY" dump --locals --pid "$pid" >"$R/pyspy-locals-blocker-$pid.txt" 2>&1
		fi
	done >"$R/db-blockers.txt" 2>&1
	grep -E "^=== db session|^ *[0-9]+ +[0-9]+ " "$R/db-blockers.txt"
}

# --- watch -------------------------------------------------------------------

if [ -n "$WATCH" ]; then
	echo "=== watch: waiting for all workers busy or a listen queue during 15s (poll every 5s)"
	hits=0
	while true; do
		read -r busy total queue < <(fetch_stats | saturation)
		if [ "$busy" -ge "$total" ] || [ "$queue" -gt 0 ]; then
			hits=$((hits + 1))
		else
			hits=0
		fi
		if [ "$hits" -ge 3 ]; then
			echo "=== watch: triggered at $(date '+%F %T'): $busy/$total workers busy, listen queue $queue"
			break
		fi
		sleep 5
	done
fi

# --- snapshots ---------------------------------------------------------------

for round in $(seq 1 "$ROUNDS"); do
	R=$OUT/round$round
	mkdir -p "$R"
	echo "##### round $round/$ROUNDS $(date '+%F %T')"
	uptime

	worker_cpu >"$R/cpu.txt"

	echo "--- stats server"
	fetch_stats >"$R/stats.json"
	summarize_stats "$R/cpu.txt" <"$R/stats.json"

	if [ -n "$MYSQL_CMD" ]; then
		$MYSQL_CMD -e "SHOW FULL PROCESSLIST" >"$R/processlist.txt" 2>&1
		echo "--- db: $(grep -vc Sleep "$R/processlist.txt") non-sleeping connections (see $R/processlist.txt)"
		# The TRANSACTIONS section names the transactions waiting for a lock
		# and the one holding it.
		$MYSQL_CMD -e "SHOW ENGINE INNODB STATUS\G" >"$R/innodb-status.txt" 2>&1
		echo "--- db: $(grep -c "LOCK WAIT" "$R/innodb-status.txt") transactions in lock wait (see $R/innodb-status.txt)"
		db_locks "$R"
	fi

	while read -r pid cpu cpid; do
		[ "$cpu" -lt "$THRESHOLD" ] && continue
		echo "--- worker pid $pid (container pid $cpid) at $cpu% cpu"
		if [ -n "$PYSPY" ]; then
			"$PYSPY" dump --pid "$pid" >"$R/pyspy-$pid.txt" 2>&1
			"$PYSPY" dump --locals --pid "$pid" >"$R/pyspy-locals-$pid.txt" 2>&1
			# innermost frames of the python stack
			sed -n '1,25p' "$R/pyspy-$pid.txt"
		else
			echo "wchan: $(cat /proc/$pid/wchan 2>/dev/null)"
			cat /proc/$pid/stack >"$R/kstack-$pid.txt" 2>/dev/null
		fi
		if command -v strace >/dev/null; then
			timeout 5 strace -c -f -p "$pid" >"$R/strace-$pid.txt" 2>&1
		fi
	done <"$R/cpu.txt"

	echo
	[ "$round" -lt "$ROUNDS" ] && sleep "$INTERVAL"
done

# --- requests killed by harakiri ------------------------------------------------

echo "##### requests killed by harakiri (last 7 days)"
if [ -z "$LOG_CMD" ]; then
	cid=$(grep -o -m1 -E '[0-9a-f]{64}' /proc/$MASTER/cgroup 2>/dev/null)
	if [ -n "$cid" ] && command -v docker >/dev/null; then
		LOG_CMD="docker logs --since 168h $cid"
	elif command -v podman >/dev/null && [ -n "$cid" ]; then
		LOG_CMD="podman logs --since 168h $cid"
	else
		LOG_CMD="journalctl --since -7d _PID=$MASTER"
	fi
fi
echo "log command: $LOG_CMD"
$LOG_CMD 2>&1 | grep -E "HARAKIRI|WAS managing request" >"$OUT/harakiri.txt"
echo "$(grep -c "HARAKIRI ON WORKER" "$OUT/harakiri.txt") harakiri kills. Top killed requests:"
# uwsgi 2.0: "HARAKIRI [core 0] <addr> - GET <uri> since <ts>", older: "WAS managing request <uri>"
sed -n -r 's/.*HARAKIRI \[core [0-9]+\] .* - [A-Z]+ ([^ ]+) since.*/\1/p; s/.*managing request ([^ ]+).*/\1/p' "$OUT/harakiri.txt" |
	sed 's/?.*//' |
	sort | uniq -c | sort -n -r | head -20

tar czf "$OUT.tar.gz" -C "$(dirname "$OUT")" "$(basename "$OUT")"
echo
echo "##### send $OUT.tar.gz to OpenSVC"
