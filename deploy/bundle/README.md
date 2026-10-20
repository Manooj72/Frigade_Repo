# Frigate offline bundle (native Linux + NVIDIA)

Moves the complete working Frigate setup - this fork's code (with the LPR fixes), Python
environment, every model, nginx with recording playback, ffmpeg, config, users, faces,
known plates and recordings - to a server **without downloading anything on the server**.

## What you get

| File | Contents |
|---|---|
| `frigate-bundle-<date>.tar.gz` | app + built web UI, standalone Python 3.11, offline wheelhouse (onnxruntime-gpu, CUDA 12 / cuDNN 9 libs, OpenCV, OpenVINO, ...), all models (`/config/model_cache`, `/labelmap`), static ffmpeg (NVDEC), nginx with VOD module, systemd units, config + database + secrets, `MANIFEST.txt`, `SHA256SUMS` |
| `frigate-media-<date>.tar` | optional: `/media/frigate` (recordings, snapshots, face library, classification datasets) |
| `install.sh`, `README.md`, `SHA256SUMS` | installer and checksums for the two archives |

## Server requirements

- x86_64 Ubuntu 22.04 / 24.04 or Debian 12
- NVIDIA GPU with the **driver already installed** (`nvidia-smi` works), driver >= 525 (CUDA 12).
  The kernel driver is the one thing that cannot be bundled.
- ~30 GB free on `/` plus the size of the media archive
- Network access to the cameras / NVR (RTSP 554); ports 5000 (UI) and 5001 (backend, local only) free

## Build (on the current WSL machine)

```bash
cd ~/frigate && bash deploy/bundle/make-bundle.sh            # -> /mnt/d/frigate-bundle-<date>/
SKIP_MEDIA=1 bash deploy/bundle/make-bundle.sh               # without recordings
```

Frigate is stopped only while the database is copied (about a minute) and started again right after.
Needs internet once (wheels, standalone Python, static ffmpeg).

## Install (on the server, offline)

```bash
# copy the whole frigate-bundle-<date> folder to the server, then:
cd frigate-bundle-<date>
sudo bash install.sh
```

The installer checks the OS, driver, disk and ports, verifies checksums, creates the `frigate`
service user, installs to `/opt/frigate`, `/usr/local/nginx`, `/config`, `/media/frigate`, `/labelmap`,
enables `frigate-nginx` and `frigate` systemd services and prints a health check.
Existing `/config` files are kept as `*.pre-install-<timestamp>`.

## After install

- UI: `http://<server>:5000` - same users and passwords as before
- Logs: `journalctl -u frigate -f` or UI > Settings > Logs
- Restart: `systemctl restart frigate` (the UI "Restart Frigate" button works too - systemd restarts it)
- Detection model: switch in the `models:` block of `/config/config.yml` (YOLOv9-s/m, YOLO-NAS-S/M are all
  included; `path`, `model_type`, `input_pixel_format`, `input_dtype` must change together), then `systemctl restart frigate`

## Differences from the WSL setup

| WSL laptop | Server |
|---|---|
| `Start/Stop Frigate.bat` | `systemctl start/stop frigate` |
| UI via Vite dev server on 5173 + Windows portproxy 8173 | built UI served by nginx on 5000 |
| `/usr/lib/wsl/lib` GPU driver path | system NVIDIA driver |
| system ffmpeg (`ffmpeg.path: /usr`) | bundled static ffmpeg (`/opt/frigate/ffmpeg`) |
| UI Restart stops Frigate | UI Restart restarts Frigate |

## Troubleshooting

- `nginx libraries missing`: install `libssl3 libpcre2-8-0 zlib1g libzstd1` from the server's local mirror,
  or rebuild nginx with `nginx/build_nginx.sh.reference` (needs internet).
- `onnxruntime ... ['CPUExecutionProvider']` only: driver too old or not loaded - check `nvidia-smi`.
- Detector not on CUDA: `journalctl -u frigate | grep -i cuda`.
