#!/bin/bash
# Builds an offline Frigate bundle from this (non-Docker, WSL) install for a native
# Ubuntu/Debian + NVIDIA server. Run in WSL as the Frigate user; needs internet once
# (Python wheels, standalone Python, static ffmpeg). See README.md.
#
#   bash deploy/bundle/make-bundle.sh [output_dir]        default: /mnt/d/frigate-bundle-<date>
#   SKIP_MEDIA=1 bash deploy/bundle/make-bundle.sh       leave recordings/clips out
#
# Frigate is stopped only while the database is copied (about a minute) and started again
# right after (unless it was not running).
set -euo pipefail

SRC=~/frigate
VENV=~/frigate-venv
CONFIG=/config
MEDIA=/media/frigate
LABELMAP=/labelmap
NGINX=/usr/local/nginx
HERE=$(cd "$(dirname "$0")" && pwd)
DATE=$(date +%Y%m%d)
OUT=${1:-/mnt/d/frigate-bundle-$DATE}
STAGE=$OUT/stage                       # becomes frigate-bundle-<date>.tar.gz
PY_SERIES=3.11
FFMPEG_SERIES=8.1        # closest to the ffmpeg 8.0 this install runs today; newest release if gone

log() { printf '\n==> %s\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

for b in gzip sha256sum curl npm make sqlite3 python3; do
  command -v $b >/dev/null || die "$b is required on the build machine"
done
[ -d "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ] && die "$OUT is not empty"
mkdir -p "$STAGE"/{app,python,wheels,models,labelmap,ffmpeg,nginx,systemd,config,bin}

# ---------------------------------------------------------------- stop Frigate
WAS_RUNNING=0
if curl -s -m 2 -o /dev/null http://127.0.0.1:5001/version; then
  WAS_RUNNING=1
  log "Stopping Frigate for a consistent database copy"
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'D:\tools\stop-frigate.ps1' >/dev/null 2>&1 \
    || die "could not stop Frigate - run Stop Frigate.bat and try again"
  sleep 5
fi
restart_frigate() {
  if [ "$WAS_RUNNING" = 1 ]; then
    log "Starting Frigate again"
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'D:\tools\start-frigate.ps1' >/dev/null 2>&1 || true
  fi
}
trap restart_frigate EXIT

# ---------------------------------------------------------------- config + database
log "Config, secrets and database"
for f in config.yml .jwt_secret notifications.pem; do
  [ -f "$CONFIG/$f" ] && cp -a "$CONFIG/$f" "$STAGE/config/"
done
sqlite3 "$CONFIG/frigate.db" ".backup '$STAGE/config/frigate.db'"
sqlite3 "$STAGE/config/frigate.db" "PRAGMA integrity_check;" | grep -qx ok || die "database copy failed integrity check"
# the rest does not need Frigate stopped - keep the downtime to a minute
restart_frigate
WAS_RUNNING=0

# ---------------------------------------------------------------- app + built web UI
log "App: fork working tree (incl. uncommitted changes) + production web build"
( cd "$SRC" && make version >/dev/null )
( cd "$SRC/web" && npm run build )
tar -C "$SRC" \
  --exclude=.git --exclude=web/node_modules --exclude='__pycache__' --exclude='*.pyc' \
  --exclude=.mypy_cache --exclude=.ruff_cache --exclude=debug \
  -cf - . | tar -C "$STAGE/app" -xf -
[ -f "$STAGE/app/web/dist/index.html" ] || die "web build missing (web/dist/index.html)"

# ---------------------------------------------------------------- python
log "Python: standalone CPython $PY_SERIES + offline wheelhouse"
"$VENV/bin/pip" freeze --exclude-editable | sed -E 's/ @ .*//' > "$STAGE/requirements.lock"
"$VENV/bin/pip" wheel --quiet -r "$STAGE/requirements.lock" -w "$STAGE/wheels"
# pip/setuptools/wheel are not in pip freeze but the offline install needs them
"$VENV/bin/pip" download --quiet --only-binary=:all: pip setuptools wheel -d "$STAGE/wheels"

PY_URL=$(curl -fsSL https://api.github.com/repos/astral-sh/python-build-standalone/releases/latest |
  python3 -c "
import json, re, sys
for a in json.load(sys.stdin)['assets']:
    if re.fullmatch(r'cpython-${PY_SERIES//./\\.}\.\d+\+\d+-x86_64-unknown-linux-gnu-install_only\.tar\.gz', a['name']):
        print(a['browser_download_url']); break")
[ -n "$PY_URL" ] || die "standalone Python $PY_SERIES not found in the latest python-build-standalone release"
curl -fsSL "$PY_URL" -o "$OUT/python.tar.gz"
tar -C "$STAGE/python" --strip-components=1 -xzf "$OUT/python.tar.gz" && rm "$OUT/python.tar.gz"
echo "$PY_URL" > "$STAGE/python/SOURCE"

# ---------------------------------------------------------------- models
log "Models: $CONFIG/model_cache + $LABELMAP"
cp -a "$CONFIG/model_cache/." "$STAGE/models/"
cp -a "$LABELMAP/." "$STAGE/labelmap/"

# ---------------------------------------------------------------- ffmpeg (static, NVDEC)
log "ffmpeg: static BtbN build (NVDEC/NVENC)"
FF_URL=$(curl -fsSL https://api.github.com/repos/BtbN/FFmpeg-Builds/releases/tags/latest |
  python3 -c '
import json, re, sys
want = sys.argv[1]
found = {}
for a in json.load(sys.stdin)["assets"]:
    m = re.fullmatch(r"ffmpeg-n(\d+)\.(\d+)-latest-linux64-gpl-\d+\.\d+\.tar\.xz", a["name"])
    if m:
        found[(int(m[1]), int(m[2]))] = a["browser_download_url"]
key = tuple(int(x) for x in want.split("."))
if found:
    print(found.get(key) or found[max(found)])
' "$FFMPEG_SERIES")
[ -n "$FF_URL" ] || die "static ffmpeg asset not found"
curl -fsSL "$FF_URL" -o "$OUT/ffmpeg.tar.xz"
tar -C "$STAGE/ffmpeg" --strip-components=1 -xJf "$OUT/ffmpeg.tar.xz" && rm "$OUT/ffmpeg.tar.xz"
"$STAGE/ffmpeg/bin/ffmpeg" -hide_banner -hwaccels | grep -q cuda || die "bundled ffmpeg has no CUDA hwaccel"
echo "$FF_URL" > "$STAGE/ffmpeg/SOURCE"

# ---------------------------------------------------------------- nginx + system files
log "nginx (VOD build) + systemd units"
# program + config only; *_temp and logs are runtime folders owned by the nginx user
for d in sbin conf html; do [ -d "$NGINX/$d" ] && cp -a "$NGINX/$d" "$STAGE/nginx/"; done
cp /etc/nginx/frigate_auth.conf "$STAGE/nginx/frigate_auth.conf"
cp "$HERE/nginx-web-location.conf" "$STAGE/nginx/"
cp "$SRC/docker/main/build_nginx.sh" "$STAGE/nginx/build_nginx.sh.reference"
cp "$HERE/frigate.service" /etc/systemd/system/frigate-nginx.service "$STAGE/systemd/"
cp "$HERE/run-frigate-server.sh" "$STAGE/bin/"
cp "$HERE/install.sh" "$HERE/README.md" "$STAGE/"

# ---------------------------------------------------------------- manifest
log "Manifest"
{
  echo "Frigate offline bundle  built $(date -Is) on $(hostname)"
  echo "fork: $(git -C "$SRC" remote get-url origin)  commit $(git -C "$SRC" rev-parse --short HEAD)"
  echo "frigate/version.py: $(cat "$SRC/frigate/version.py")"
  echo "uncommitted changes included (git diff --stat):"; git -C "$SRC" diff --stat | sed 's/^/  /'
  echo "python: $("$STAGE/python/bin/python3" --version) ($(cat "$STAGE/python/SOURCE"))"
  echo "ffmpeg: $("$STAGE/ffmpeg/bin/ffmpeg" -hide_banner -version | head -1)"
  echo "nginx:  $("$STAGE/nginx/sbin/nginx" -v 2>&1)"
  echo "wheels: $(ls "$STAGE/wheels" | wc -l) files, $(du -sh "$STAGE/wheels" | cut -f1)"
  echo "active detection model: $(grep -E '^\s+path: /config/model_cache' "$STAGE/config/config.yml" | head -1 | xargs)"
  echo "models:"; (cd "$STAGE/models" && find . -type f -printf '  %p  %s bytes\n' | sort)
  echo "requires on the server: x86_64 Ubuntu 22.04/24.04 or Debian 12, NVIDIA driver >= 525, ~30 GB free (+ media)"
} > "$STAGE/MANIFEST.txt"
git -C "$SRC" diff > "$STAGE/uncommitted-changes.diff"
(cd "$STAGE" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)

# ---------------------------------------------------------------- pack
# gzip, not zstd: every Ubuntu/Debian server can unpack it without installing anything
log "Packing frigate-bundle-$DATE.tar.gz"
tar -C "$STAGE" -cf - . | gzip -6 > "$OUT/frigate-bundle-$DATE.tar.gz"
rm -rf "$STAGE"

if [ "${SKIP_MEDIA:-0}" != 1 ]; then
  log "Media: recordings + clips -> frigate-media-$DATE.tar (uncompressed, video is already compressed)"
  # Frigate keeps recording while this runs: tar exit 1 ("file changed as we read it") is expected
  rc=0
  tar -C "$(dirname "$MEDIA")" --warning=no-file-changed --warning=no-file-removed \
    -cf "$OUT/frigate-media-$DATE.tar" "$(basename "$MEDIA")" || rc=$?
  [ "$rc" -le 1 ] || die "media archive failed (tar exit $rc)"
fi
(cd "$OUT" && sha256sum frigate-*.tar* > SHA256SUMS)
cp "$HERE/install.sh" "$HERE/README.md" "$OUT/"

log "Done"
ls -lh "$OUT"
