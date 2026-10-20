#!/bin/bash
# Installs the offline Frigate bundle on a native Ubuntu/Debian + NVIDIA server. No internet needed.
#
#   sudo bash install.sh            run in the folder with frigate-bundle-<date>.tar.gz
#                                   (+ optional frigate-media-<date>.tar)
#
# Installs to: /opt/frigate (app, python, venv, ffmpeg), /usr/local/nginx, /config,
# /media/frigate, /labelmap. Existing /config files are backed up, never silently replaced.
set -euo pipefail

BUNDLE_DIR=$(cd "$(dirname "$0")" && pwd)
OPT=/opt/frigate
FRIGATE_USER=frigate
MIN_DRIVER=525
MIN_FREE_GB=30
TS=$(date +%Y%m%d_%H%M%S)

log() { printf '\n==> %s\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root (sudo bash install.sh)"
BUNDLE=$(ls "$BUNDLE_DIR"/frigate-bundle-*.tar.gz 2>/dev/null | tail -1)
MEDIA_TAR=$(ls "$BUNDLE_DIR"/frigate-media-*.tar 2>/dev/null | tail -1 || true)
[ -n "$BUNDLE" ] || die "frigate-bundle-*.tar.gz not found next to install.sh"

# ---------------------------------------------------------------- pre-checks
log "Pre-checks"
[ "$(uname -m)" = x86_64 ] || die "x86_64 required"
. /etc/os-release
case "$ID" in ubuntu|debian) ;; *) die "Ubuntu or Debian required (found $ID)";; esac
echo "OS: $PRETTY_NAME"
command -v nvidia-smi >/dev/null || die "NVIDIA driver not installed (nvidia-smi missing)"
DRIVER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1)
[ "${DRIVER%%.*}" -ge $MIN_DRIVER ] || die "NVIDIA driver $DRIVER too old, need >= $MIN_DRIVER (CUDA 12)"
echo "GPU: $(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader | head -1), driver $DRIVER"
for b in tar gzip sha256sum systemctl ss python3; do command -v $b >/dev/null || die "$b missing on this server"; done
FREE_GB=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
NEED_GB=$MIN_FREE_GB
[ -n "$MEDIA_TAR" ] && NEED_GB=$((NEED_GB + $(du -BG "$MEDIA_TAR" | cut -f1 | tr -dc 0-9)))
[ "$FREE_GB" -ge "$NEED_GB" ] || die "need ${NEED_GB} GB free on /, have ${FREE_GB} GB"
for p in 5000 5001; do
  if ss -ltn "sport = :$p" | grep -q LISTEN && ! systemctl is-active -q frigate frigate-nginx; then
    die "port $p is already in use (stock nginx? -> systemctl disable --now nginx)"
  fi
done
if [ -f "$BUNDLE_DIR/SHA256SUMS" ]; then
  (cd "$BUNDLE_DIR" && sha256sum -c --ignore-missing SHA256SUMS) || die "checksum mismatch - copy the bundle again"
fi

# ---------------------------------------------------------------- unpack
log "Unpacking bundle"
WORK=$(mktemp -d /var/tmp/frigate-bundle.XXXX)
trap 'rm -rf "$WORK"' EXIT
tar -C "$WORK" -xzf "$BUNDLE"
(cd "$WORK" && sha256sum --quiet -c SHA256SUMS) || die "bundle content checksum mismatch"
cat "$WORK/MANIFEST.txt" | head -8

systemctl stop frigate frigate-nginx 2>/dev/null || true

# ---------------------------------------------------------------- user + folders
log "User '$FRIGATE_USER' and folders"
id $FRIGATE_USER >/dev/null 2>&1 || useradd --system --home-dir $OPT --shell /usr/sbin/nologin $FRIGATE_USER
for g in video render; do getent group $g >/dev/null && usermod -aG $g $FRIGATE_USER; done
mkdir -p $OPT /config /media/frigate /labelmap /tmp/cache

# ---------------------------------------------------------------- app, python, venv
log "App, Python and virtualenv (offline wheels)"
rm -rf $OPT/app $OPT/python $OPT/ffmpeg $OPT/bin
cp -a "$WORK/app" $OPT/app
cp -a "$WORK/python" $OPT/python
cp -a "$WORK/ffmpeg" $OPT/ffmpeg
cp -a "$WORK/bin" $OPT/bin && chmod +x $OPT/bin/*.sh
[ -d $OPT/venv ] && mv $OPT/venv $OPT/venv.old-$TS
$OPT/python/bin/python3 -m venv $OPT/venv
$OPT/venv/bin/pip install --no-index --find-links "$WORK/wheels" --upgrade pip setuptools wheel -q
# --no-deps: the lock is the complete frozen environment. Resolving dependencies would pull in the
# CPU-only "onnxruntime" package, which overwrites onnxruntime-gpu (same module name) -> no CUDA.
$OPT/venv/bin/pip install --no-index --no-deps --find-links "$WORK/wheels" -r "$WORK/requirements.lock" -q
$OPT/venv/bin/python -c "import onnxruntime as o; print('onnxruntime', o.__version__, o.get_available_providers())"
$OPT/venv/bin/python -c "import onnxruntime as o; assert 'CUDAExecutionProvider' in o.get_available_providers()" \
  || die "onnxruntime has no CUDA provider - GPU detection would not work"

# ---------------------------------------------------------------- models + config + data
log "Models, labelmap, config and database"
mkdir -p /config/model_cache
cp -a "$WORK/models/." /config/model_cache/
cp -a "$WORK/labelmap/." /labelmap/
for f in config.yml frigate.db .jwt_secret notifications.pem; do
  [ -f "$WORK/config/$f" ] || continue
  [ -f "/config/$f" ] && cp -a "/config/$f" "/config/$f.pre-install-$TS" && echo "backed up /config/$f"
  cp -a "$WORK/config/$f" "/config/$f"
done
rm -f /config/frigate.db-wal /config/frigate.db-shm
# only machine-specific path: bundled ffmpeg (config keeps cameras, LPR rules, known plates as-is)
$OPT/venv/bin/python - <<'EOF'
import re
p = "/config/config.yml"
t = open(p).read()
t2, n = re.subn(r"(?m)^(ffmpeg:\n(?:[ \t]+#.*\n)*?[ \t]+path:)[ \t]*\S+", r"\1 /opt/frigate/ffmpeg", t, count=1)
if n == 0:
    t2 = re.sub(r"(?m)^ffmpeg:\n", "ffmpeg:\n  path: /opt/frigate/ffmpeg\n", t, count=1)
open(p, "w").write(t2)
print("config ffmpeg.path -> /opt/frigate/ffmpeg")
EOF

if [ -n "$MEDIA_TAR" ]; then
  log "Media: extracting $(basename "$MEDIA_TAR") to /media/frigate"
  tar -C /media -xf "$MEDIA_TAR"
else
  echo "no frigate-media-*.tar next to install.sh - starting with empty recordings"
fi
chown -R $FRIGATE_USER:$FRIGATE_USER /config /media/frigate /tmp/cache $OPT/app
chmod 600 /config/.jwt_secret 2>/dev/null || true

# ---------------------------------------------------------------- nginx
log "nginx (VOD build)"
[ -d /usr/local/nginx ] && [ ! -L /usr/local/nginx ] && mv /usr/local/nginx /usr/local/nginx.old-$TS
cp -a "$WORK/nginx" /usr/local/nginx
mkdir -p /etc/nginx
cp "$WORK/nginx/frigate_auth.conf" /etc/nginx/frigate_auth.conf
# serve the built web UI (in WSL it was a separate Vite dev server)
if ! grep -q 'frigate-web-location' /usr/local/nginx/conf/frigate.conf; then
  python3 - "$WORK/nginx/nginx-web-location.conf" <<'EOF'
import sys
conf = "/usr/local/nginx/conf/frigate.conf"
t = open(conf).read()
block = open(sys.argv[1]).read()
i = t.rstrip().rfind("}", 0, t.rstrip().rfind("}"))  # closing brace of server {}
open(conf, "w").write(t[:i] + block + "    " + t[i:])
EOF
fi
sed -i 's/smaller to save WSL RAM/bundle default/' /usr/local/nginx/conf/frigate.conf
missing=$(ldd /usr/local/nginx/sbin/nginx | grep 'not found' || true)
[ -z "$missing" ] || die "nginx libraries missing on this OS:
$missing
Install them (e.g. apt install libssl3 libpcre2-8-0 zlib1g libzstd1) or rebuild nginx with nginx/build_nginx.sh.reference"
mkdir -p /usr/local/nginx/logs

# log folders first: nginx -t opens /dev/shm/logs/nginx/current
cat > /etc/tmpfiles.d/frigate-logs.conf <<EOF
# Log folders the Frigate UI "Logs" page reads (in Docker these are created by s6)
d /dev/shm/logs           0755 root       root       -
d /dev/shm/logs/frigate   0755 $FRIGATE_USER $FRIGATE_USER -
d /dev/shm/logs/nginx     0755 root       root       -
d /dev/shm/logs/go2rtc    0755 root       root       -
f /dev/shm/logs/go2rtc/current 0644 root root - go2rtc is not installed in this setup. Live view uses Frigate's jsmpeg stream.\n
EOF
systemd-tmpfiles --create /etc/tmpfiles.d/frigate-logs.conf
/usr/local/nginx/sbin/nginx -t -q -c /usr/local/nginx/conf/frigate.conf

# ---------------------------------------------------------------- systemd
log "systemd services"
cp "$WORK/systemd/frigate-nginx.service" "$WORK/systemd/frigate.service" /etc/systemd/system/
systemctl disable --now nginx 2>/dev/null || true
systemctl daemon-reload
systemctl enable --now frigate-nginx frigate

# ---------------------------------------------------------------- health check
log "Health check"
get() { python3 -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=3).read().decode())" "$1" 2>/dev/null; }
for i in $(seq 1 90); do get http://127.0.0.1:5001/version >/dev/null && break; sleep 2; done
echo "version: $(get http://127.0.0.1:5000/api/version || echo 'NOT RESPONDING')"
sleep 10
journalctl -u frigate --since "-5 min" --no-pager | grep -E 'Starting Frigate|on CUDA|loaded|Traceback|ERROR' | grep -v sqlite-vec | tail -12 || true
IP=$(hostname -I | awk '{print $1}')
cat <<EOF

Frigate installed.
  UI:        http://$IP:5000   (log in with the same users as before)
  Logs:      journalctl -u frigate -f      |  UI > Settings > Logs
  Restart:   systemctl restart frigate     (the UI Restart button also works now)
  Config:    /config/config.yml            (previous files kept as *.pre-install-$TS)
  Rollback:  systemctl disable --now frigate frigate-nginx; restore /usr/local/nginx.old-$TS and /config/*.pre-install-$TS
EOF
