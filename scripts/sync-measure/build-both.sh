#!/bin/bash
S=$(cd "$(dirname "$0")/.." && pwd)
set -e
$S/harness/build-go.sh 20ab1e711 before
$S/harness/build-go.sh 56c2dcc61 after-a
$S/harness/build-go.sh 91067f461 after-b1
