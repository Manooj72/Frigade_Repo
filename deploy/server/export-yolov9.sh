#!/bin/bash
# Export a YOLOv9 detection model to ONNX for Frigate - the YOLOv9 recipe from
# docs/data/object_detectors_models.yaml, without Docker. Run as the normal user (not root).
#
#   bash deploy/server/export-yolov9.sh <s|m> [output_dir]      default output: /config/model_cache
#
# Result: <output_dir>/yolov9-<size>-320.onnx. Needs internet (CPU-only torch, ~1 GB), takes a few minutes.
set -euo pipefail
SIZE=${1:?usage: export-yolov9.sh <s|m> [output_dir]}
OUT=${2:-/config/model_cache}
IMG=320
WORK=${YOLOV9_WORK:-$HOME/yolov9-export}
export PATH="$HOME/.local/bin:$PATH"
case "$SIZE" in s|m) ;; *) echo "size must be s or m" >&2; exit 1;; esac
command -v uv >/dev/null || { echo "uv is missing - run deploy/server/install.sh first" >&2; exit 1; }

mkdir -p "$WORK" "$OUT"
cd "$WORK"
[ -d venv ] || uv venv -q --python 3.11 venv
# shellcheck disable=SC1091
source venv/bin/activate
[ -d yolov9 ] || git clone -q https://github.com/WongKinYiu/yolov9.git
cd yolov9

# CPU-only torch keeps the download small; the export does not need a GPU
uv pip install -q torch torchvision --index-url https://download.pytorch.org/whl/cpu
grep -viE '^(torch|torchvision)([<>=]|$)' requirements.txt > ../requirements-no-torch.txt
uv pip install -q -r ../requirements-no-torch.txt
uv pip install -q onnx==1.18.0 onnxruntime "onnx-simplifier==0.4.*" onnxscript

[ -s "yolov9-$SIZE.pt" ] || curl -fsSL -o "yolov9-$SIZE.pt" \
  "https://github.com/WongKinYiu/yolov9/releases/download/v0.1/yolov9-$SIZE-converted.pt"
sed -i "s/ckpt = torch.load(attempt_download(w), map_location='cpu')/ckpt = torch.load(attempt_download(w), map_location='cpu', weights_only=False)/g" models/experimental.py
python export.py --weights "./yolov9-$SIZE.pt" --imgsz $IMG --simplify --include onnx
cp "yolov9-$SIZE.onnx" "$OUT/yolov9-$SIZE-$IMG.onnx"
ls -l "$OUT/yolov9-$SIZE-$IMG.onnx"
