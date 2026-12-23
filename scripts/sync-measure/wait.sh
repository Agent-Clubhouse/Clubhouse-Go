#!/bin/bash
# wait.sh [seconds]: returns as soon as the queued session logs something that needs attention, or after the limit; then prints where things stand.
S=$(cd "$(dirname "$0")/.." && pwd); L=$S/data/queue.log; M=$S/data/.seen; seen=$(cat $M 2>/dev/null || echo 0); end=$((SECONDS+${1:-110}))
while [ $SECONDS -lt $end ]; do tail -n +$((seen+1)) $L | grep -qE "SESSION|QUEUE|Traceback|GO BUILD|error:|LOW DISK| load [0-9]+$" && break; sleep 3; done
tail -n +$((seen+1)) $L | grep -v "^ *done\|^{" | cut -c1-180; wc -l < $L | tr -d ' ' > $M
echo "-- $(date +%T) load $(sysctl -n vm.loadavg) battery $(pmset -g batt | grep -oE '[0-9]+%; [a-z]+') disk $(df -g /System/Volumes/Data | awk 'END{print $4}')G job $(pgrep -f 'go-slot.*GSM_|go-slot /bin/bash' | wc -l | tr -d ' ')"
for f in /tmp/go-ui-wait/*; do [ -f "$f" ] && echo "ui waiter ${f##*/} $(( $(date +%s) - $(cat $f) ))s"; done; tail -1 /tmp/go-slot-admit.log
