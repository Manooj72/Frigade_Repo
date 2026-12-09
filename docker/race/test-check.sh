#!/bin/bash
# Status of the local test container: entry script, models on CUDA, cameras, GPU decode, shm
C=frigate-race-test
docker ps --filter name=$C --format '{{.Names}}  {{.Status}}'
echo "== entry script =="; docker logs $C 2>&1 | grep -a 'race-entry' | head -8
echo "== startup =="; docker logs $C 2>&1 | grep -a -E 'Starting Frigate|on CUDA|yolov9-m-320.onnx loaded|Traceback|shm' | grep -v sqlite-vec | head -12
echo "== camera stats =="
docker exec $C curl -s -m5 http://127.0.0.1:5000/api/stats | python3 -c '
import json, sys
s = json.load(sys.stdin)
for c, v in s["cameras"].items():
    print("  %s: camera_fps %s  detection_fps %s  skipped %s" % (c, v["camera_fps"], v["detection_fps"], v["skipped_fps"]))
d = next(iter(s["detectors"].values())); print("  detector inference ms:", d["inference_speed"])
print("  gpu:", s.get("gpu_usages"))
' 2>&1 | head -12
echo "== camera errors (last 5) =="; docker logs $C 2>&1 | grep -a -E 'ERROR' | grep -v sqlite-vec | tail -5 | cut -c1-200
echo "== hwaccel in created config =="; grep -n 'hwaccel' $HOME/race-test/workspace/frigate-data/config/config.yml
echo "== persisted on /workspace =="; ls $HOME/race-test/workspace/frigate-data/ $HOME/race-test/workspace/frigate-data/config | head
echo "== shm in container =="; docker exec $C df -h /dev/shm | tail -1
