#!/bin/bash
# Local test of the image the way a Race pod runs it: ./race-test/workspace mounted as /workspace,
# camera login only via environment variables, GPU on. UI: http://127.0.0.1:18971 (login), API inside on 5000.
#   bash docker/race/test-run.sh [image] [shm]     stop: docker rm -f frigate-race-test
set -euo pipefail
IMG=${1:-frigate-race:0.19-test}
SHM=${2:-1g}
WS=$HOME/race-test/workspace
mkdir -p "$WS"
# camera login from the laptop's own config (not printed)
read -r U P < <(python3 - <<'EOF'
import re
t = open("/config/config.yml").read()
m = re.search(r"rtsp://([^:]+):(.+)@203\.101\.42\.153:", t)
print(m.group(1), m.group(2))
EOF
)
docker rm -f frigate-race-test >/dev/null 2>&1 || true
docker run -d --name frigate-race-test --gpus all --shm-size "$SHM" \
  -e NVIDIA_DRIVER_CAPABILITIES=all -e TZ=Asia/Kolkata \
  -e FRIGATE_RTSP_USER="$U" -e FRIGATE_RTSP_PASSWORD="$P" \
  -e FRIGATE_NVR_HOST=203.101.42.153 -e FRIGATE_NVR_PORT=554 \
  -v "$WS":/workspace -p 18971:8971 "$IMG" >/dev/null
echo "started frigate-race-test ($IMG, shm $SHM)"
