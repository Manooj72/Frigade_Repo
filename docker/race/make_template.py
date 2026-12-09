#!/usr/bin/env python3
"""Make the image's config.template.yml from the laptop's /config/config.yml (comments kept):
- camera credentials/host/port -> environment variables (no passwords in the image)
  FRIGATE_RTSP_USER, FRIGATE_RTSP_PASSWORD, FRIGATE_NVR_HOST, FRIGATE_NVR_PORT
- laptop-only parts removed: webcam + test cameras, ffmpeg.path, MQTT (no broker in the image)
- tls off (Race's proxy provides HTTPS); a placeholder hwaccel line race-entry.sh fills in
usage: make_template.py <in config.yml> <out template>
"""
import re, sys
from ruamel.yaml import YAML

src, dst = sys.argv[1], sys.argv[2]
y = YAML(); y.preserve_quotes = True; y.width = 4096
cfg = y.load(open(src))

for cam in [c for c in cfg["cameras"] if not c.startswith("cpplus_")]:
    del cfg["cameras"][cam]
cfg["camera_groups"] = {g: v for g, v in cfg.get("camera_groups", {}).items()
                        if all(c in cfg["cameras"] for c in v["cameras"])}
for name, cam in cfg["cameras"].items():
    for inp in cam["ffmpeg"]["inputs"]:
        inp["path"] = re.sub(r"rtsp://[^/]+/",
                             "rtsp://{FRIGATE_RTSP_USER}:{FRIGATE_RTSP_PASSWORD}@{FRIGATE_NVR_HOST}:{FRIGATE_NVR_PORT}/",
                             str(inp["path"]))
cfg["ffmpeg"].pop("path", None)
cfg["ffmpeg"]["hwaccel_args"] = "preset-nvidia"
cfg["mqtt"] = {"enabled": False}
cfg["tls"] = {"enabled": False}
# the body-based 'SVM' classifier guesses names from clothes; off by default on a new server
if "classification" in cfg:
    for c in cfg["classification"].get("custom", {}).values():
        c["enabled"] = False

with open(dst, "w") as f:
    f.write("# Frigate config for the frigate-race image (created on first start only; edit freely afterwards).\n"
            "# Camera login comes from environment variables FRIGATE_RTSP_USER / FRIGATE_RTSP_PASSWORD /\n"
            "# FRIGATE_NVR_HOST / FRIGATE_NVR_PORT (set them in the Race template).\n")
    y.dump(cfg, f)
text = open(dst).read()
# credentials also appear in commented-out URLs: keep host/port, mask user and password
text = re.sub(r"rtsp://[^\s/]*@([^@\s/]+)/", r"rtsp://<user>:<password>@\1/", text)
text = text.replace("rtsp://<user>:<password>@{FRIGATE_NVR_HOST}", "rtsp://{FRIGATE_RTSP_USER}:{FRIGATE_RTSP_PASSWORD}@{FRIGATE_NVR_HOST}")
open(dst, "w").write(text)
assert "Mindzen" not in text and "admin:" not in text, "credentials left in template"
print("template written:", dst, "| cameras:", list(cfg["cameras"]))
