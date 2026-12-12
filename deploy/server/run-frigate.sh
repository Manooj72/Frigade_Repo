#!/bin/bash
# Frigate backend on the server, started by frigate.service. Logs go to the journal and, timestamped,
# to /dev/shm/logs/frigate/current for the UI's Logs page.
set -o pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
VENV=${FRIGATE_VENV:-$HOME/frigate-venv}
cd "$REPO"
# shellcheck disable=SC1091
source "$VENV/bin/activate"

# CUDA/cuDNN libraries installed by pip in the venv (the kernel driver comes from the system)
NV_LIBS=$(ls -d "$VENV"/lib/python3.*/site-packages/nvidia/*/lib 2>/dev/null | tr '\n' ':')
export LD_LIBRARY_PATH="${NV_LIBS}${LD_LIBRARY_PATH:-}"
# WSL: the NVIDIA driver and nvidia-smi come from Windows
if [ -d /usr/lib/wsl/lib ]; then
  export LD_LIBRARY_PATH="/usr/lib/wsl/lib:$LD_LIBRARY_PATH" PATH="$PATH:/usr/lib/wsl/lib"
fi

mkdir -p /tmp/cache
UI_LOG=/dev/shm/logs/frigate/current
: > "$UI_LOG" 2>/dev/null || UI_LOG=/dev/null

python3 -u -m frigate 2>&1 \
  | gawk '{ print strftime("%Y-%m-%d %H:%M:%S") "  " $0; fflush() }' \
  | tee -a "$UI_LOG"
