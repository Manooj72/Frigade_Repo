#!/bin/bash
# Frigate backend on the server (started by frigate.service). Same as ~/run-frigate.sh in WSL,
# without the WSL driver path: logs go to the journal and to /dev/shm/logs/frigate/current for the UI.
set -o pipefail
cd /opt/frigate/app
source /opt/frigate/venv/bin/activate

# CUDA/cuDNN libs installed by pip in the venv (the kernel driver comes from the system)
NV_LIBS=$(ls -d /opt/frigate/venv/lib/python3.*/site-packages/nvidia/*/lib 2>/dev/null | tr '\n' ':')
export LD_LIBRARY_PATH="${NV_LIBS}${LD_LIBRARY_PATH:-}"

UI_LOG=/dev/shm/logs/frigate/current
mkdir -p "$(dirname "$UI_LOG")" /tmp/cache
: > "$UI_LOG"

# timestamped copy for the UI (plain bash: gawk is not installed on Ubuntu by default)
python3 -u -m frigate 2>&1 \
  | tee >(while IFS= read -r line; do printf '%(%Y-%m-%d %H:%M:%S)T  %s\n' -1 "$line"; done >> "$UI_LOG")
