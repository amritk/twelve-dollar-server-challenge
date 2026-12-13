#!/usr/bin/env bash
# One measured run of the server for a hypothesis. Run on the server box:
#
#   hypo/probe.sh <label> [NAME=VALUE ...]
#
# It starts bin/feed on a fresh copy of the seed database with STATS=1 and the
# given settings, waits while you run the load from the other machine, and on
# Enter prints what the kernel and the server counted during the run. The
# full logs are kept in hypo/out/<label>/. Nothing here changes a setting of
# the box. DB, JWT_SECRET, HOST and PORT come from the environment.
set -euo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="${1:?usage: probe.sh <label> [NAME=VALUE ...]}"; shift || true
OUT="$DIR/hypo/out/$LABEL"; mkdir -p "$OUT"
SEED="${DB:-$DIR/../../seed/feed.db}"
cp "$SEED" "$OUT/feed.db"; rm -f "$OUT/feed.db-wal" "$OUT/feed.db-shm"

snap() {
  {
    # TcpExt and Tcp counters as name=value lines.
    awk '{p=$1; if (p in h) {n=split(h[p],k," "); split($0,v," "); for(i=2;i<=n;i++) print p k[i] "=" v[i]} else h[p]=$0}' /proc/net/netstat /proc/net/snmp
    # Packets dropped and budget overruns in softirq, summed over CPUs.
    local d=0 q=0 a b c _
    while read -r a b c _; do d=$((d + 16#$b)); q=$((q + 16#$c)); done < /proc/net/softnet_stat
    echo "softnet_dropped=$d"; echo "softnet_time_squeeze=$q"
    awk '/^cpu /{print "cpu_user="$2; print "cpu_system="$4; print "cpu_idle="$5; print "cpu_iowait="$6; print "cpu_irq="$7; print "cpu_softirq="$8; print "cpu_steal="$9}' /proc/stat
  } > "$1"
}

ulimit -n "$(ulimit -Hn)"
env "$@" STATS=1 SQLITE_PATH="$OUT/feed.db" JWT_SECRET="${JWT_SECRET:-twelve-dollar-challenge}" \
  HOST="${HOST:-0.0.0.0}" PORT="${PORT:-80}" setsid "$DIR/bin/feed" > "$OUT/server.log" 2>&1 &
SRV=$!
trap 'kill -- -$SRV 2>/dev/null || kill $SRV 2>/dev/null || true' EXIT
sleep 1
kill -0 $SRV 2>/dev/null || { echo "server did not start:"; cat "$OUT/server.log"; exit 1; }
snap "$OUT/before"
echo "[$LABEL] serving on ${HOST:-0.0.0.0}:${PORT:-80} with: $*"
echo "Run the load now, e.g.  k6 run -e BASE_URL=http://<this box> -e VUS=310000 -e DURATION=2m bench/load.js"
read -r -p "Press Enter when the load has finished... " _
snap "$OUT/after"
for p in $(pgrep -g "$(ps -o pgid= -p $SRV | tr -d ' ')" 2>/dev/null); do
  echo "pid $p $(tr '\0' ' ' < /proc/$p/cmdline | grep -o 'prefork[^ ]*' | head -1) $(grep -E 'VmHWM' /proc/$p/status | tr -s '\t ' ' ') cpu_ticks=$(awk '{print $14"+"$15}' /proc/$p/stat)"
done > "$OUT/procs" 2>/dev/null || true

echo; echo "== $LABEL: $*"
echo "-- kernel counters that moved (after - before)"
awk -F= 'NR==FNR{b[$1]=$2; next} {d=$2-b[$1]; if (d!=0 && $1 ~ /Listen|Retrans|Timeouts|Drop|Prune|MemoryPressure|SynRetrans|softnet|^cpu_|TcpActiveOpens|TcpPassiveOpens|TcpAttemptFails|TcpEstabResets|TCPAbort/) print "  " $1 " +" d}' "$OUT/before" "$OUT/after"
echo "-- CPU share of the box during the run"
awk -F= 'NR==FNR{b[$1]=$2; next} /^cpu_/{d[$1]=$2-b[$1]; t+=d[$1]} END{for(k in d) printf "  %s %.1f%%\n", k, 100*d[k]/t}' "$OUT/before" "$OUT/after" | sort
echo "-- server loop, worst 10 s window of each"
grep -h '^stats ' "$OUT/server.log" | awk '{for(i=2;i<=NF;i++){split($i,a,"="); if(a[2]+0>m[a[1]]) m[a[1]]=a[2]+0; if(a[1]~/walHolds|walExp/) s[a[1]]+=a[2]}} END{printf "  maxPassMs=%d maxCommitMs=%d walMaxMs=%d maxHeldMs=%d commitMs=%d | total walHolds=%d walExp=%d\n", m["maxPassMs"], m["maxCommitMs"], m["walMaxMs"], m["maxHeldMs"], m["commitMs"], s["walHolds"], s["walExp"]}'
echo "-- checkpointer, worst 10 s window"
grep -h '^ckpt ' "$OUT/server.log" | awk '{for(i=2;i<=NF;i++){split($i,a,"="); v=a[2]; sub(/ms/,"",v); if(a[1]=="max" && i<6 && v+0>pm) pm=v+0; if(a[1]=="maxFrames" && v+0>mf) mf=v+0}} END{printf "  slowest passive=%dms maxFrames=%d\n", pm, mf}'
echo "-- processes"; cat "$OUT/procs" 2>/dev/null | sed 's/^/  /'
echo "logs: $OUT"
