#!/bin/bash
# Entry point of the frigate-race image. Runs before Frigate's normal startup (/init, s6 supervisor).
# 1. On Race pods (only /workspace survives pause/resume) put /config and /media/frigate into
#    /workspace/frigate-data - unless they are already mounted volumes (normal Docker use).
# 2. Copy the bundled models into /config/model_cache (never overwrites existing files).
# 3. Create /config/config.yml from the template ONLY if there is none - an existing config is never touched.
set -u
DATA=${FRIGATE_DATA_DIR:-}
if [ -z "$DATA" ] && [ -d /workspace ] && [ -w /workspace ]; then DATA=/workspace/frigate-data; fi

if [ -n "$DATA" ]; then
  echo "[race-entry] persistent data in $DATA"
  mkdir -p "$DATA/config" "$DATA/media"
  for pair in "/config:$DATA/config" "/media/frigate:$DATA/media"; do
    dst=${pair%%:*}; src=${pair#*:}
    if mountpoint -q "$dst"; then echo "[race-entry] $dst is a mounted volume - left as is"; continue; fi
    mkdir -p "$(dirname "$dst")"
    [ -L "$dst" ] || rm -rf "$dst"
    ln -sfn "$src" "$dst"
  done
fi

mkdir -p /config/model_cache /media/frigate
cp -an /opt/frigate/bundled-models/. /config/model_cache/
echo "[race-entry] models ready in /config/model_cache"

if [ ! -f /config/config.yml ] && [ ! -f /config/config.yaml ]; then
  cp /opt/frigate/config.template.yml /config/config.yml
  # GPU video decoding only when the container has NVIDIA's decoder (NVDEC); else CPU decoding
  if ls /usr/lib/x86_64-linux-gnu/libnvcuvid.so* >/dev/null 2>&1; then
    sed -i 's/^  hwaccel_args: .*$/  hwaccel_args: preset-nvidia/' /config/config.yml
    echo "[race-entry] new config.yml created (GPU video decoding)"
  else
    sed -i 's/^  hwaccel_args: .*$/  # hwaccel_args: preset-nvidia  # no NVDEC in this container -> CPU decoding/' /config/config.yml
    echo "[race-entry] new config.yml created (no NVDEC: CPU video decoding)"
  fi
else
  echo "[race-entry] existing config.yml kept unchanged"
fi

# Frigate runs as the unprivileged user 'frigate' (PUID/PGID, default 1000). The image's own ownership
# sweep only reaches real /config and /media/frigate folders, not the targets of our links into
# /workspace, so align those here with the image's own tool (once per PUID/schema, via its sentinel).
if [ -n "$DATA" ] && [ "$(id -u)" -eq 0 ] && [ "${FRIGATE_RUN_AS_ROOT:-false}" != "true" ]; then
  /usr/local/bin/fix-ownership --sentinel "$DATA/.race_permissions_version" \
    "${PUID:-1000}" "${PGID:-1000}" "$DATA/config" "$DATA/media" \
    && echo "[race-entry] ownership of $DATA aligned with uid ${PUID:-1000}" \
    || echo "[race-entry] WARNING: fix-ownership failed for $DATA"
  chown "${PUID:-1000}:${PGID:-1000}" "$DATA"
fi

# Shared memory. Normal case: the container was started with --shm-size=1g -> nothing to do.
# Fallback (e.g. Race pods, fixed 64 MB): keep Frigate's camera frame buffers in a normal folder
# instead of /dev/shm (libshm-redirect.so). Slower than real shared memory, but works.
#   FRIGATE_SHM_FALLBACK = auto (default: on when /dev/shm < FRIGATE_SHM_MIN_MB, default 512) | on | off
shm=$(df -m /dev/shm 2>/dev/null | awk 'NR==2{print $2}')
mode=${FRIGATE_SHM_FALLBACK:-auto}
if [ "$mode" = on ] || { [ "$mode" = auto ] && [ -n "$shm" ] && [ "$shm" -lt "${FRIGATE_SHM_MIN_MB:-512}" ]; }; then
  dir=${FRIGATE_SHM_DIR:-/tmp/frigate-shm}
  mkdir -p "$dir" && find "$dir" -mindepth 1 -delete && chmod 1777 "$dir"
  export FRIGATE_SHM_DIR="$dir"
  export LD_PRELOAD="/usr/local/lib/libshm-redirect.so${LD_PRELOAD:+:$LD_PRELOAD}"
  export SHM_MAX_FRAMES="${SHM_MAX_FRAMES:-20}"
  echo "[race-entry] /dev/shm is ${shm:-?} MB -> FALLBACK ON: camera frames kept in $dir ($SHM_MAX_FRAMES frames/camera)"
else
  unset FRIGATE_SHM_DIR
  echo "[race-entry] /dev/shm is ${shm:-?} MB -> normal shared memory (fallback off)"
fi

exec /init "$@"
