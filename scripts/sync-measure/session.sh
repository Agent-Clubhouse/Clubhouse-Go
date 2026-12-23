#!/bin/bash
S=$(cd "$(dirname "$0")/.." && pwd)
# session.sh <label> [scenario ...] : one measurement session. Run as: GO_SIM_UDID=$(cat $S/sim.udid) /tmp/go-slot $S/harness/session.sh <label>
[ -f $S/desktop/.webpack/.e2e-live-sha ] || { echo "no desktop build"; exit 3; }
# One session at a time on this simulator. Also waits out a session started before this lock existed, and go-slot's shutdown of the simulator after it.
K=$S/data/.session.lock; waited=0
while pgrep -f "$S/harness/run.py" > /dev/null || ! mkdir $K 2>/dev/null; do
  o=$(cat $K/pid 2>/dev/null); [ -n "$o" ] && ! kill -0 $o 2>/dev/null && rm -rf $K
  waited=1; sleep 5
done
echo $$ > $K/pid; trap 'rm -rf $K' EXIT; [ $waited = 1 ] && sleep 20
python3 -u $S/harness/run.py "$@"; code=$?
last=$(ls -td $S/data/$1-* | head -1); python3 $S/harness/analyze.py $last > $last/summary.txt 2>&1; echo "SESSION $1 exit $code $last"
exit $code
