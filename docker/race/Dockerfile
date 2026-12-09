# Frigate image for Race Engineering (and any NVIDIA Docker host):
# official Frigate build of this fork's upstream base commit + this fork's changes + all models baked in.
#   build:  bash docker/race/build.sh            (prepares the context, then docker build)
# Config, database and recordings are NOT in the image: they live in /config and /media/frigate
# (on Race: /workspace/frigate-data, see race-entry.sh).
ARG BASE=ghcr.io/blakeblackshear/frigate:01f3369-tensorrt

# small /dev/shm fallback library (see shm-redirect.c); built on the base image's Debian release
FROM debian:trixie-slim AS shm-shim
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev \
    && rm -rf /var/lib/apt/lists/*
COPY shm-redirect.c /src/shm-redirect.c
RUN gcc -O2 -Wall -Wextra -Werror -shared -fPIC -o /src/libshm-redirect.so /src/shm-redirect.c -ldl

FROM ${BASE}

# backend change of the fork: LPR small-plate enlarge, known-plate snapping, cut-off box extension
COPY context/mixin.py /opt/frigate/frigate/data_processing/common/license_plate/mixin.py

# web UI of the fork (POSP branding), built with the same --base=/BASE_PATH/ as the official image
RUN rm -rf /opt/frigate/web && mkdir -p /opt/frigate/web
COPY context/web/ /opt/frigate/web/

# models: detection (YOLOv9-s/m, YOLO-NAS-S/M), plate finder + OCR, face models - copied to
# /config/model_cache on first start so nothing is downloaded on the server
COPY context/models/ /opt/frigate/bundled-models/
COPY context/config.template.yml /opt/frigate/config.template.yml
# /dev/shm fallback: used only when the container's /dev/shm is too small (race-entry.sh decides)
COPY --from=shm-shim /src/libshm-redirect.so /usr/local/lib/libshm-redirect.so
COPY patch-shm-stats.py /tmp/patch-shm-stats.py
RUN python3 /tmp/patch-shm-stats.py && rm /tmp/patch-shm-stats.py

COPY race-entry.sh /usr/local/bin/race-entry.sh
RUN chmod +x /usr/local/bin/race-entry.sh

LABEL org.opencontainers.image.title="frigate-race" \
      org.opencontainers.image.description="Frigate 0.19 fork (Manooj72/Frigade_Repo) with LPR fixes, POSP UI and bundled models"

ENTRYPOINT ["/usr/local/bin/race-entry.sh"]
