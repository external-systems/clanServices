#!/usr/bin/env bash
# lab.sh <machine> <command>: run a command on a machine of the running
# cozy-lab on the builder, through the lab's command directory. Bounded.
set -euo pipefail
machine=$1
shift
id=$(date +%s%N)
printf '%s' "$*" | timeout $((${LAB_WAIT:-300} + 30)) ssh -o BatchMode=yes -o ConnectTimeout=15 root@euc-hel-0 \
  "cat > /var/tmp/cozy-lab/cmd/$id-$machine.part && mv /var/tmp/cozy-lab/cmd/$id-$machine.part /var/tmp/cozy-lab/cmd/$id-$machine.cmd && timeout ${LAB_WAIT:-300} sh -c 'until [ -e /var/tmp/cozy-lab/cmd/$id-$machine.out ]; do sleep 1; done' && cat /var/tmp/cozy-lab/cmd/$id-$machine.out && rm -f /var/tmp/cozy-lab/cmd/$id-$machine.out"
