# Fresh server install (native, no Docker)

**Windows PC?** Use [deploy/windows](../windows/README.md): it sets up WSL2 and then runs this installer in it.

Installs MindZen VMS (this Frigate fork) on a new Ubuntu/Debian x86_64 server **from scratch**: nothing is
copied from the laptop. Everything is installed, built, downloaded or generated on the server; the only
input is the NVR login in `server.env`, which never goes into Git.

| Part | Where it comes from |
|---|---|
| Code, web UI | this repo (`git clone`), UI built with `npm run build` |
| Python 3.11 + packages | `uv`, exact versions from `deploy/requirements.lock` |
| ffmpeg, mosquitto, Node.js | apt (Node.js 20 from NodeSource if apt's is older) |
| nginx with recording playback | built with `docker/main/build_nginx.sh` |
| go2rtc (live view) | latest release from GitHub |
| Detection model (YOLOv9-m GPU / -s CPU) | exported from the official YOLOv9 weights (`export-yolov9.sh`) |
| Face, OCR, licence plate, semantic search models | downloaded by Frigate on first start |
| Config | `config.template.yml` rendered with `server.env` |
| Users, MQTT password, login secret, push keys | generated fresh |

Not carried over (start fresh on the server): recordings, events, users, face library, the trained
`Door` and `Random Forest` classification models (re-create and train them in the UI).

## Install

Optional, only for an NVIDIA GPU: install the driver first and check `nvidia-smi` works.

```bash
sudo ubuntu-drivers install && sudo reboot
```

```bash
sudo apt update && sudo apt install -y git
git clone https://github.com/Manooj72/Frigade_Repo.git ~/frigate && cd ~/frigate
cp deploy/server/server.env.example deploy/server/server.env
nano deploy/server/server.env           # NVR host, user, password (in single quotes)
sudo bash deploy/server/install.sh
```

Open `http://<server-ip>:8971` and log in as `admin` with the password the installer prints from the log.
Port 5000 is Frigate's internal port, which lets every request in as admin without a login, so it only
listens on 127.0.0.1 (for local tools such as the door bridge). Never open 5000 to the network.

## Home Assistant

`HOME_ASSISTANT='yes'` in `server.env` (set in the example file) also installs Home Assistant: a Docker
container on port 8123 with the official Frigate integration and the VMS Videos page. It comes from its own
repo, [hmasst-vms](https://github.com/VictorSam24/hmasst-vms), which the installer clones to `~/hmasst-vms`.
Its data is in `~/homeassistant/config`. A `server.env` without this line means no Home Assistant; add the
line and run the installer again.

Open `http://<server-ip>:8123` right after the install and create the owner account: until then, anyone on
the network can. Then, under Settings > Devices & services > Add integration:

1. **MQTT**: broker `127.0.0.1`, port `1883`, user `frigate`, password from `sudo cat /config/.mqtt_password`
2. **Frigate**: URL `http://127.0.0.1:5000`, user and password empty

## Update after a `git pull`

```bash
cd ~/frigate && git pull && sudo bash deploy/server/install.sh
```

Re-running keeps `/config/config.yml` (a newly rendered one lands in `config.yml.new`), the MQTT password,
nginx and the exported model. `FORCE_CONFIG=1 sudo bash deploy/server/install.sh` replaces the config
(the old one is kept as `config.yml.bak-<time>`).

## Services

| Service | What |
|---|---|
| `frigate` | backend (`deploy/server/run-frigate.sh`, venv `~/frigate-venv`), API on 127.0.0.1:5001 |
| `frigate-nginx` | UI + API with login on port 8971; no-login port 5000 on 127.0.0.1 only (`/usr/local/nginx/conf/frigate.conf`) |
| `vms-go2rtc` | live view restream, 127.0.0.1 only (`/opt/go2rtc/go2rtc.yaml`); adds an H.264 copy of the H.265 cameras for Linux browsers; log in `/dev/shm/logs/go2rtc/current` |
| `mosquitto` | MQTT, 127.0.0.1 only, user `frigate` |

Logs: `journalctl -u frigate -f` or UI > Settings > Logs.
