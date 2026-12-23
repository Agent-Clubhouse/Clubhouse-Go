#!/bin/bash
S=$(cd "$(dirname "$0")/.." && pwd)
# session.sh <label> [scenario ...] : one measurement session. Run as: GO_SIM_UDID=$(cat $S/sim.udid) /tmp/go-slot $S/harness/session.sh <label>
[ -f $S/desktop/.webpack/.e2e-live-sha ] || { echo "no desktop build"; exit 3; }
python3 -u $S/harness/run.py "$@"; code=$?
last=$(ls -td $S/data/$1-* | head -1); python3 $S/harness/analyze.py $last > $last/summary.txt 2>&1; echo "SESSION $1 exit $code $last"
exit $code
