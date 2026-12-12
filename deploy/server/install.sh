#!/bin/bash
# Fresh install of MindZen VMS (this Frigate fork, native - no Docker) on an Ubuntu/Debian x86_64 server.
# Everything is downloaded, built or generated on the server; nothing is copied from the laptop.
#
#   git clone https://github.com/Manooj72/Frigade_Repo.git ~/frigate && cd ~/frigate
#   cp deploy/server/server.env.example deploy/server/server.env && nano deploy/server/server.env
#   sudo bash deploy/server/install.sh
#
# Safe to run again (for example after git pull): keeps /config/config.yml (writes config.yml.new
# instead; FORCE_CONFIG=1 replaces it), the MQTT password, the built nginx and the exported model.
set -euo pipefail

log() { printf '\n==> %s\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)

[ "$(id -u)" = 0 ] || die "run with sudo: sudo bash deploy/server/install.sh"
APP_USER=${SUDO_USER:-}
[ -n "$APP_USER" ] && [ "$APP_USER" != root ] || die "run it with sudo from your normal user account, not from a root shell"
APP_HOME=$(getent passwd "$APP_USER" | cut -d: -f6)
VENV=$APP_HOME/frigate-venv
as_user() { sudo -u "$APP_USER" -H env "PATH=$APP_HOME/.local/bin:/usr/local/bin:/usr/bin:/bin" "$@"; }

# render <template> <destination> <mode>: replaces {{NAME}} with $T_NAME, stops on any missing value
render() {
  python3 - "$1" "$2" "$3" <<'EOF'
import os, re, sys
src, dst, mode = sys.argv[1], sys.argv[2], int(sys.argv[3], 8)
text = open(src, encoding="utf-8").read()
def value(m):
    v = os.environ.get("T_" + m.group(1))
    if v is None:
        sys.exit(f"render: no value for {m.group(0)} in {src}")
    return v
out = re.sub(r"\{\{([A-Z0-9_]+)\}\}", value, text)
fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    f.write(out)
os.chmod(dst, mode)
EOF
}

# ------------------------------------------------------------------ settings + pre-checks
ENV_FILE=$HERE/server.env
[ -f "$ENV_FILE" ] || die "missing $ENV_FILE - run: cp deploy/server/server.env.example deploy/server/server.env and fill it in"
# shellcheck disable=SC1090
. "$ENV_FILE"
: "${NVR_HOST:?set NVR_HOST in server.env}" "${NVR_USER:?set NVR_USER in server.env}" "${NVR_PASSWORD:?set NVR_PASSWORD in server.env}"
[ "$NVR_PASSWORD" != change-me ] || die "set the real NVR_PASSWORD in server.env"
NVR_PORT=${NVR_PORT:-554}
NOTIFY_EMAIL=${NOTIFY_EMAIL:-}
DETECTOR=${DETECTOR:-auto}
HOME_ASSISTANT=${HOME_ASSISTANT:-no}   # server.env files from before this setting existed: Frigate only
HA_REPO=${HA_REPO:-https://github.com/VictorSam24/hmasst-vms.git}
case "$HOME_ASSISTANT" in yes|no) ;; *) die "HOME_ASSISTANT in server.env must be yes or no" ;; esac

log "Pre-checks"
[ "$(uname -m)" = x86_64 ] || die "x86_64 required"
# shellcheck disable=SC1091
. /etc/os-release
case "$ID" in ubuntu|debian) ;; *) die "Ubuntu or Debian required (found $ID)";; esac
echo "OS: $PRETTY_NAME   user: $APP_USER   repo: $REPO"
[ -d /run/systemd/system ] || die "systemd is not running (in WSL: add [boot] and systemd=true to /etc/wsl.conf, then run wsl --shutdown in Windows)"
# WSL: the NVIDIA tools come from the Windows driver and are not on sudo's PATH
if [ -d /usr/lib/wsl/lib ]; then export PATH=$PATH:/usr/lib/wsl/lib; fi
case "$DETECTOR" in
  auto) if nvidia-smi -L >/dev/null 2>&1; then DETECTOR=gpu; else DETECTOR=cpu; fi ;;
  gpu)  nvidia-smi -L >/dev/null 2>&1 || die "DETECTOR=gpu but nvidia-smi does not work - install the driver first: sudo ubuntu-drivers install && sudo reboot" ;;
  cpu)  ;;
  *)    die "DETECTOR must be auto, gpu or cpu" ;;
esac
if [ "$DETECTOR" = cpu ] && lspci 2>/dev/null | grep -qi nvidia; then
  echo "WARNING: an NVIDIA card is present but its driver is not working - installing for CPU."
  echo "         For the GPU: sudo ubuntu-drivers install && sudo reboot, then run this installer again."
fi
echo "detection: $DETECTOR"

# ------------------------------------------------------------------ system packages
log "System packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q git curl ca-certificates build-essential ffmpeg sqlite3 gawk \
  mosquitto mosquitto-clients openssl python3 rsync pciutils
# Node.js >= 20 with npm for the web UI build. Ubuntu's own "npm" package clashes with NodeSource's
# nodejs (which brings npm itself), so apt's nodejs/npm are never mixed in here.
node_major() { node -v 2>/dev/null | sed -E 's/^v([0-9]+).*/\1/' || true; }
if [ "$(node_major)" -ge 20 ] 2>/dev/null && command -v npm >/dev/null; then
  echo "Node.js $(node -v) already installed"
else
  echo "Node.js $(node -v 2>/dev/null || echo missing) - installing Node.js 20 from NodeSource"
  apt-get remove -y -q npm >/dev/null 2>&1 || true
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get install -y -q nodejs
  command -v npm >/dev/null || die "npm missing after installing Node.js 20"
fi
echo "ffmpeg: $(ffmpeg -hide_banner -version | head -1)"
echo "node:   $(node -v)"

# ------------------------------------------------------------------ python
log "Python 3.11 (uv) and the Frigate virtualenv $VENV"
[ -x "$APP_HOME/.local/bin/uv" ] || as_user bash -c 'curl -LsSf https://astral.sh/uv/install.sh | sh'
as_user uv python install 3.11
[ -x "$VENV/bin/python" ] || as_user uv venv -q --python 3.11 "$VENV"
# --no-deps: the lock is the laptop's complete frozen environment. Resolving dependencies would pull in
# the CPU-only "onnxruntime" package, which overwrites onnxruntime-gpu (same module name) -> no CUDA.
as_user uv pip install --python "$VENV/bin/python" --no-deps -r "$REPO/deploy/requirements.lock"
# opencv-python-headless and opencv-contrib-python both write the cv2 module. The contrib build has to
# win (cv2.face is needed by face recognition), so it is reinstalled last - as pip happened to do on the laptop.
CONTRIB=$(grep -i '^opencv-contrib-python==' "$REPO/deploy/requirements.lock" || true)
[ -z "$CONTRIB" ] || as_user uv pip install --python "$VENV/bin/python" --no-deps --reinstall "$CONTRIB"
as_user "$VENV/bin/python" -c "import cv2, sys; sys.exit(not hasattr(cv2.face, 'createFacemarkLBF'))" \
  || die "OpenCV contrib (cv2.face.createFacemarkLBF) missing - face recognition would fail"
if [ "$DETECTOR" = gpu ]; then
  as_user "$VENV/bin/python" -c "import onnxruntime as o, sys; p = o.get_available_providers(); print('onnxruntime providers:', p); sys.exit('CUDAExecutionProvider' not in p)" \
    || die "onnxruntime has no CUDA provider - GPU detection would not work"
fi

# ------------------------------------------------------------------ web UI
log "Web UI (production build -> /opt/vms-web)"
as_user bash -c "cd '$REPO' && make version >/dev/null && cd web && npm ci --no-audit --no-fund && npm run build"
mkdir -p /opt/vms-web
rsync -a --delete "$REPO/web/dist/" /opt/vms-web/

# ------------------------------------------------------------------ nginx
log "nginx with the VOD module (recording playback)"
if /usr/local/nginx/sbin/nginx -V 2>&1 | grep -q nginx-vod-module; then
  echo "already built: $(/usr/local/nginx/sbin/nginx -v 2>&1)"
else
  # build_nginx.sh needs source packages (apt build-dep nginx)
  if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
    sed -i -E 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources
  fi
  touch /etc/apt/sources.list
  rm -rf /tmp/nginx /tmp/nginx-vod-module /tmp/nginx-secure-token-module /tmp/ngx_devel_kit /tmp/nginx-set-misc-module
  BUILD=$(mktemp -d)
  echo "building (a few minutes, log: /var/log/frigate-nginx-build.log)"
  (cd "$BUILD" && bash "$REPO/docker/main/build_nginx.sh") >/var/log/frigate-nginx-build.log 2>&1 \
    || die "nginx build failed - see the end of /var/log/frigate-nginx-build.log"
  rm -rf "$BUILD"
fi
install -m 644 "$HERE/nginx/frigate.conf" /usr/local/nginx/conf/frigate.conf
mkdir -p /etc/nginx /usr/local/nginx/logs
install -m 644 "$HERE/nginx/frigate_auth.conf" /etc/nginx/frigate_auth.conf

# ------------------------------------------------------------------ folders
log "Folders, labelmap, ffmpeg links"
mkdir -p /config/model_cache /media/frigate /labelmap
cp "$REPO"/docker/main/rootfs/labelmap/*.txt /labelmap/
chown -R "$APP_USER:" /config
chown "$APP_USER:" /media/frigate
# recording cache + Frigate's internal IPC sockets (ipc:///tmp/cache/comms): must belong to the Frigate user
install -d -o "$APP_USER" -g "$APP_USER" -m 755 /tmp/cache
chown -R "$APP_USER:" /tmp/cache
# sqlite-vec (semantic search): Frigate loads it from the Docker image's path /usr/local/lib/vec0
VEC_SO=$(as_user "$VENV/bin/python" -c "import os, sqlite_vec; print(os.path.join(os.path.dirname(sqlite_vec.__file__), 'vec0.so'))")
install -m 755 "$VEC_SO" /usr/local/lib/vec0.so
# Frigate calls /usr/lib/ffmpeg/<version>/bin/ff* (the Docker image's paths) for exports and model training
for d in /usr/lib/ffmpeg/8.0/bin /usr/lib/ffmpeg/bin; do
  mkdir -p "$d"
  ln -sf /usr/bin/ffmpeg "$d/ffmpeg"
  ln -sf /usr/bin/ffprobe "$d/ffprobe"
done
# Frigate reads its images (birdseye logo, camera-error.jpg) from the Docker install dir /opt/frigate
if [ -L /opt/frigate ] || [ ! -e /opt/frigate ]; then
  ln -sfn "$REPO" /opt/frigate
else
  echo "WARNING: /opt/frigate exists and is not a link - Frigate's logo and camera-error images will be missing"
fi

# ------------------------------------------------------------------ mosquitto
log "Mosquitto (127.0.0.1 only, login required)"
MQTT_PW_FILE=/config/.mqtt_password
[ -s "$MQTT_PW_FILE" ] || (umask 077 && openssl rand -hex 16 > "$MQTT_PW_FILE")
chown "$APP_USER:" "$MQTT_PW_FILE" && chmod 600 "$MQTT_PW_FILE"
cat > /etc/mosquitto/conf.d/frigate.conf <<'EOF'
listener 1883 127.0.0.1
allow_anonymous false
password_file /etc/mosquitto/passwd
EOF
rm -f /etc/mosquitto/passwd
mosquitto_passwd -c -b /etc/mosquitto/passwd frigate "$(cat "$MQTT_PW_FILE")"
chown mosquitto:mosquitto /etc/mosquitto/passwd && chmod 600 /etc/mosquitto/passwd

# ------------------------------------------------------------------ rendered files
NVR_URL="rtsp://${NVR_USER}:${NVR_PASSWORD}@${NVR_HOST}:${NVR_PORT}"
export T_NVR=${NVR_URL//\'/\'\'}                       # inside single-quoted YAML: ' -> ''
export T_MQTT_PASSWORD; T_MQTT_PASSWORD=$(cat "$MQTT_PW_FILE")
export T_USER=$APP_USER T_HOME=$APP_HOME T_REPO=$REPO
if [ -n "$NOTIFY_EMAIL" ]; then
  export T_NOTIFICATIONS="notifications:
  enabled: true
  email: '${NOTIFY_EMAIL//\'/\'\'}'"
else
  export T_NOTIFICATIONS="notifications:
  enabled: false"
fi
if [ "$DETECTOR" = gpu ]; then
  export T_HWACCEL=preset-nvidia T_DETECTOR_DEVICE=onnx T_MODEL_SIZE=m T_AI_SIZE=large T_CAM4_FPS=15
  export T_DETECTOR_NOTE="NVIDIA GPU (ONNX Runtime picks CUDA automatically); ffmpeg decodes on the GPU (NVDEC)"
else
  export T_HWACCEL="[]" T_DETECTOR_DEVICE=openvino:CPU T_MODEL_SIZE=s T_AI_SIZE=small T_CAM4_FPS=5
  export T_DETECTOR_NOTE="CPU with OpenVINO (no NVIDIA GPU); YOLOv9-s is about 3x faster than -m on a CPU"
fi

log "go2rtc (live view restream)"
mkdir -p /opt/go2rtc
if [ ! -x /opt/go2rtc/go2rtc ]; then
  curl -fsSL -o /opt/go2rtc/go2rtc https://github.com/AlexxIT/go2rtc/releases/latest/download/go2rtc_linux_amd64
  chmod 755 /opt/go2rtc/go2rtc
fi
render "$HERE/go2rtc.template.yaml" /opt/go2rtc/go2rtc.yaml 600
chown "$APP_USER:" /opt/go2rtc/go2rtc.yaml

log "Frigate config ($DETECTOR)"
if [ -f /config/config.yml ] && [ "${FORCE_CONFIG:-0}" != 1 ]; then
  render "$HERE/config.template.yml" /config/config.yml.new 600
  echo "kept the existing /config/config.yml - a freshly rendered one is in /config/config.yml.new (FORCE_CONFIG=1 replaces it)"
else
  [ -f /config/config.yml ] && cp -a /config/config.yml "/config/config.yml.bak-$(date +%Y%m%d_%H%M%S)"
  render "$HERE/config.template.yml" /config/config.yml 600
fi
chown "$APP_USER:" /config/config.yml*

log "Detection model yolov9-$T_MODEL_SIZE-320.onnx"
if [ -s "/config/model_cache/yolov9-$T_MODEL_SIZE-320.onnx" ]; then
  echo "already present"
else
  echo "exporting from the official YOLOv9 weights (downloads CPU-only torch, a few minutes)"
  as_user bash "$HERE/export-yolov9.sh" "$T_MODEL_SIZE" /config/model_cache || die "model export failed"
fi

# ------------------------------------------------------------------ systemd
log "systemd services"
render "$HERE/systemd/frigate-logs.tmpfiles.conf" /etc/tmpfiles.d/frigate-logs.conf 644
install -m 644 "$HERE/systemd/frigate-nginx.service" /etc/systemd/system/frigate-nginx.service
render "$HERE/systemd/frigate.service" /etc/systemd/system/frigate.service 644
render "$HERE/systemd/vms-go2rtc.service" /etc/systemd/system/vms-go2rtc.service 644
systemd-tmpfiles --create /etc/tmpfiles.d/frigate-logs.conf
systemctl disable --now nginx 2>/dev/null || true
/usr/local/nginx/sbin/nginx -t -q -c /usr/local/nginx/conf/frigate.conf
systemctl daemon-reload
systemctl enable -q mosquitto frigate-nginx vms-go2rtc frigate
systemctl restart mosquitto frigate-nginx vms-go2rtc frigate

# ------------------------------------------------------------------ health check
log "Health check (the first start also downloads the face, OCR, plate and search models)"
ok=0
for _ in $(seq 1 90); do
  if curl -fs -m 2 -o /dev/null http://127.0.0.1:5001/version; then ok=1; break; fi
  sleep 2
done
if [ $ok = 1 ]; then echo "backend version: $(curl -fs -m 2 http://127.0.0.1:5001/version)"
else echo "backend not answering yet - watch: journalctl -u frigate -f"; fi
for s in mosquitto frigate-nginx vms-go2rtc frigate; do printf '  %-14s %s\n' "$s" "$(systemctl is-active $s)"; done
journalctl -u frigate --since "-15 min" --no-pager | grep -iE 'password|Traceback|ERROR' | tail -15 || true

# ------------------------------------------------------------------ home assistant (optional)
if [ "$HOME_ASSISTANT" = yes ]; then
  # Frigate is already running here, so a Home Assistant problem must not fail the whole install
  log "Home Assistant (from $HA_REPO)"
  HA_DIR=$APP_HOME/hmasst-vms
  if [ -d "$HA_DIR/.git" ]; then
    as_user git -C "$HA_DIR" pull -q --ff-only || echo "WARNING: git pull failed in $HA_DIR - using the copy that is there"
  else
    as_user git clone -q "$HA_REPO" "$HA_DIR" || true
  fi
  bash "$HA_DIR/install.sh" \
    || echo "WARNING: Home Assistant was not installed (see above). Try again: sudo bash $HA_DIR/install.sh"
fi

IP=$(hostname -I | awk '{print $1}')
cat <<EOF

MindZen VMS installed ($DETECTOR detection).
  UI:        http://$IP:8971   (login required; port 5000 is only open on the server itself)
             first login: user "admin", password printed once in the log above
             (not there? journalctl -u frigate | grep -i password)
  Logs:      journalctl -u frigate -f      |  UI > Settings > Logs
  Restart:   sudo systemctl restart frigate
  Config:    /config/config.yml            (NVR login: deploy/server/server.env, then FORCE_CONFIG=1 sudo bash deploy/server/install.sh)
  Firewall:  if ufw is on: sudo ufw allow from <your-ip> to any port 8971 proto tcp
EOF
