#!/bin/bash
# Home Assistant (Docker container) with the Frigate integration and the "VMS Videos" panel.
# The Frigate installer (deploy/server/install.sh) runs this when server.env says HOME_ASSISTANT='yes'; by hand:
#
#   sudo bash install.sh
#
# Safe to run again (for example after git pull): keeps everything in ~/homeassistant/config (users,
# dashboards, history, configuration.yaml) and only refreshes the integration, the panel and the container.
set -euo pipefail

log() { printf '\n==> %s\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

HERE=$(cd "$(dirname "$0")" && pwd)

# Versions that were tested together; change them here and re-run to upgrade every machine from Git.
HA_VERSION=2026.11.3
INTEGRATION_VERSION=5.15.7
HA_IMAGE=homeassistant/home-assistant:$HA_VERSION
NAME=homeassistant

[ "$(id -u)" = 0 ] || die "run with sudo: sudo bash install.sh"
APP_USER=${SUDO_USER:-}
[ -n "$APP_USER" ] && [ "$APP_USER" != root ] || die "run it with sudo from your normal user account, not from a root shell"
CONF=$(getent passwd "$APP_USER" | cut -d: -f6)/homeassistant/config

# ------------------------------------------------------------------ docker
log "Docker (only Home Assistant uses it)"
if ! command -v docker >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  apt-get install -y -q docker.io
fi
docker info >/dev/null 2>&1 || systemctl enable --now docker
docker info >/dev/null 2>&1 || die "Docker is installed but not running - check: systemctl status docker"
docker --version

# Never replace a Home Assistant that somebody set up differently on this machine
if docker inspect "$NAME" >/dev/null 2>&1; then
  OLD_CONF=$(docker inspect "$NAME" --format '{{range .Mounts}}{{if eq .Destination "/config"}}{{.Source}}{{end}}{{end}}')
  [ "$OLD_CONF" = "$CONF" ] || die "a container \"$NAME\" already exists with its config in \"$OLD_CONF\" (expected $CONF) - not touching it"
fi

# ------------------------------------------------------------------ config
log "Config in $CONF"
mkdir -p "$CONF/custom_components" "$CONF/www/vms-videos" "$CONF/themes"
if [ -f "$CONF/configuration.yaml" ]; then
  echo "kept the existing configuration.yaml"
  grep -q 'vms_panel.yaml\|vms-videos-panel' "$CONF/configuration.yaml" \
    || echo "NOTE: for the VMS Videos panel add this line to it: panel_custom: !include vms_panel.yaml"
else
  install -m 644 "$HERE/configuration.yaml" "$CONF/configuration.yaml"
fi
[ -f "$CONF/automations.yaml" ] || echo '[]' > "$CONF/automations.yaml"
[ -f "$CONF/scripts.yaml" ] || touch "$CONF/scripts.yaml"
[ -f "$CONF/scenes.yaml" ] || touch "$CONF/scenes.yaml"

# The panel is served with a long browser cache, so its URL carries a hash that changes with the file
install -m 644 "$HERE/www/vms-videos/vms-videos-panel.js" "$CONF/www/vms-videos/vms-videos-panel.js"
PANEL_HASH=$(sha256sum "$HERE/www/vms-videos/vms-videos-panel.js" | cut -c1-12)
cat > "$CONF/vms_panel.yaml" <<EOF
# Written by install.sh of hmasst-vms on every run: do not edit
- name: vms-videos-panel
  sidebar_title: VMS Videos
  sidebar_icon: mdi:play-box-multiple
  url_path: vms-videos
  module_url: /local/vms-videos/vms-videos-panel.js?v=$PANEL_HASH
  config:
    instance_id: frigate
EOF

log "Frigate integration $INTEGRATION_VERSION"
INTEGRATION=$CONF/custom_components/frigate
if grep -q "\"version\": \"$INTEGRATION_VERSION\"" "$INTEGRATION/manifest.json" 2>/dev/null; then
  echo "already installed"
else
  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT
  curl -fsSL "https://github.com/blakeblackshear/frigate-hass-integration/archive/refs/tags/v$INTEGRATION_VERSION.tar.gz" \
    | tar xz -C "$TMP" --strip-components=1
  [ -f "$TMP/custom_components/frigate/manifest.json" ] || die "unexpected contents in the Frigate integration download"
  rm -rf "$INTEGRATION"
  cp -r "$TMP/custom_components/frigate" "$INTEGRATION"
fi

# Per-user camera access (docs/per-user-camera-access.md). Turned on in every configuration.yaml, also
# existing ones: without it every person who logs in sees every camera.
log "VMS camera access"
rm -rf "$CONF/custom_components/vms_access"
cp -r "$HERE/custom_components/vms_access" "$CONF/custom_components/vms_access"
find "$CONF/custom_components/vms_access" -name __pycache__ -prune -exec rm -rf {} +
if ! grep -q '^vms_access:' "$CONF/configuration.yaml"; then
  printf '\n# Per-user camera access (hmasst-vms): who may see which camera\nvms_access:\n' >> "$CONF/configuration.yaml"
  echo "added vms_access: to configuration.yaml"
fi

# ------------------------------------------------------------------ container
log "Container $HA_IMAGE (about 700 MB download the first time)"
docker pull -q "$HA_IMAGE"
TIMEZONE=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo UTC)
docker rm -f "$NAME" >/dev/null 2>&1 || true
# Host network: Home Assistant reaches Frigate on 127.0.0.1:5000 and Mosquitto on 127.0.0.1:1883,
# which are both closed to the rest of the network.
docker run -d --name "$NAME" --restart unless-stopped --network host \
  -e TZ="$TIMEZONE" -v "$CONF":/config -v /etc/localtime:/etc/localtime:ro "$HA_IMAGE" >/dev/null

log "Waiting for Home Assistant (the first start takes a few minutes)"
ok=0
for _ in $(seq 1 120); do
  if curl -fs -m 2 -o /dev/null http://127.0.0.1:8123/manifest.json; then ok=1; break; fi
  sleep 3
done
[ $ok = 1 ] || die "Home Assistant is not answering on port 8123 - check: sudo docker logs $NAME"

cat <<EOF

Home Assistant $HA_VERSION is running.
  UI:       http://$(hostname -I | awk '{print $1}'):8123
            New machine: open it NOW and create the owner account. Until then, anyone on the network can.
  Connect:  Settings > Devices & services > Add integration (first MQTT, then Frigate)
              MQTT:    broker 127.0.0.1   port 1883   user frigate
                       password: sudo cat /config/.mqtt_password
              Frigate: URL http://127.0.0.1:5000   (leave user and password empty)
  Logs:     sudo docker logs -f $NAME
EOF
