#!/bin/bash
# Build the frigate-race image from this fork.  bash docker/race/build.sh [tag]
set -euo pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
HERE=$REPO/docker/race
CTX=$HERE/context
TAG=${1:-frigate-race:0.19-$(git -C "$REPO" rev-parse --short HEAD)}

echo "==> context"
rm -rf "$CTX"; mkdir -p "$CTX/models"
cp "$REPO/frigate/data_processing/common/license_plate/mixin.py" "$CTX/mixin.py"

echo "==> web UI build (fork)"
(cd "$REPO/web" && npm run build >/dev/null)
cp -a "$REPO/web/dist" "$CTX/web"

echo "==> models from /config/model_cache"
cp -a /config/model_cache/. "$CTX/models/"
du -sh "$CTX/models"

echo "==> config template (no credentials)"
~/frigate-venv/bin/python3 "$HERE/make_template.py" /config/config.yml "$CTX/config.template.yml"

echo "==> docker build $TAG"
# host network: the shm-shim stage installs gcc with apt (Docker's build network can't reach the internet on this WSL setup)
docker build --network host -t "$TAG" "$HERE"
docker image ls "${TAG%%:*}"
