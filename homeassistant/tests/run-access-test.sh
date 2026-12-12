#!/bin/bash
# Checks vms_access in a throwaway Home Assistant inside the running container (temporary config folder,
# fake cameras and users; the real Home Assistant, its users and its config are not touched).
#   sudo bash tests/run-access-test.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
docker exec homeassistant rm -rf /tmp/vmstest
docker exec homeassistant mkdir -p /tmp/vmstest/custom_components
docker exec homeassistant touch /tmp/vmstest/custom_components/__init__.py
docker cp "$HERE/custom_components/vms_access" homeassistant:/tmp/vmstest/custom_components/
docker cp "$HERE/tests/test_vms_access.py" homeassistant:/tmp/vmstest/t.py
docker exec -w /tmp/vmstest homeassistant python3 t.py 2>&1 | grep -vE "RuntimeWarning|install_as_voluptuous|not been tested|Setup failed for .frigate."
docker exec homeassistant rm -rf /tmp/vmstest
