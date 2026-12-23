#!/bin/bash
S=$(cd "$(dirname "$0")/.." && pwd)
# [SCEN="names"] [BUILD="ref label"] queue.sh <label>: waits for a UI slot, runs one session (SCEN limits it to those scenarios), then optionally builds the next ref in the same slot.
# Exits with REQUEUE if the slot came so late that a 2-hour job limit would cut the run short. GSM_ names: go-slot's own variables overwrite exported ones.
export GSM_H=$S/harness GSM_ASKED=${GSM_ASKED:-$(date +%s)} GSM_LABEL=$1 GSM_SCEN=$SCEN GSM_BUILD=$BUILD GO_SIM_UDID=$(cat $S/sim.udid)
/tmp/go-slot /bin/bash -c '[ $(($(date +%s) - GSM_ASKED)) -gt 3300 ] && { echo "REQUEUE $GSM_LABEL: slot came too late"; exit 9; }
$GSM_H/session.sh $GSM_LABEL $GSM_SCEN; code=$?; [ -n "$GSM_BUILD" ] && $GSM_H/build-go.sh $GSM_BUILD; exit $code'
echo "QUEUE-DONE $GSM_LABEL exit $?"
