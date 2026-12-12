# Home Assistant for MindZen VMS

Installs Home Assistant next to the MindZen VMS (Frigate) on the same machine:

| File | What |
|---|---|
| `install.sh` | Home Assistant in Docker on port 8123, the official Frigate integration, and the VMS Videos page |
| `configuration.yaml` | starting config for a new machine |
| `www/vms-videos/` | the VMS Videos page in the sidebar (camera events shown as videos) |

## Install

Normally you do not need this repo by hand: the
[Frigate installer](https://github.com/Manooj72/Frigade_Repo/blob/main/deploy/windows/README.md) downloads and
runs it when `server.env` says `HOME_ASSISTANT='yes'`.

By hand, in Ubuntu 24.04 (on Windows: in the WSL Ubuntu window):

```bash
git clone https://github.com/VictorSam24/hmasst-vms.git ~/hmasst-vms
cd ~/hmasst-vms && sudo bash install.sh
```

## Connect it to Frigate (once per machine)

1. Open `http://localhost:8123` (or `http://<server-ip>:8123`) right after the install and create the owner
   account. Until then, anyone on the network can.
2. Show the MQTT password in Ubuntu: `sudo cat /config/.mqtt_password`
3. Settings > Devices & services > Add integration > **MQTT**: broker `127.0.0.1`, port `1883`, user
   `frigate`, and that password.
4. Add integration > **Frigate**: URL `http://127.0.0.1:5000`, user and password empty.
5. Reload the page: **VMS Videos** is in the sidebar.

## Update

```bash
cd ~/hmasst-vms && git pull && sudo bash install.sh
```

Users, dashboards, history and `configuration.yaml` are kept (in `~/homeassistant/config`). To move every
machine to a newer Home Assistant, change the versions at the top of `install.sh`.

## Passwords

This repo is public. Never add `secrets.yaml`, `.storage` or the database from a running Home Assistant:
they hold logins.
