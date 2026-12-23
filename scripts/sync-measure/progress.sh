#!/bin/bash
# progress.sh <label> [seconds]: wait.sh, then trial counts of the newest run of that label.
S=$(cd "$(dirname "$0")/.." && pwd); $S/harness/wait.sh ${2:-45}; d=$(ls -td $S/data/$1-* | head -1)
python3 - $d <<'P'
import json,sys,collections
c=collections.OrderedDict()
for l in open(sys.argv[1]+'/trials.jsonl'):
    t=json.loads(l); r=c.setdefault(t['scenario'],[0,0,0]); r[0]+=1; r[1]+=not t['ok']; r[2]+=t['load']>40
print(' | '.join(f'{k}: {n} done, {f} failed, {h} high load' for k,(n,f,h) in c.items()))
P
