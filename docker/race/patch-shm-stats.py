"""Build-time patch: let Frigate size its frame buffers from $FRIGATE_SHM_DIR when the
shm-redirect fallback is active (otherwise it would measure the tiny /dev/shm and
keep too few frames). Without FRIGATE_SHM_DIR the behaviour is exactly upstream's."""
p = "/opt/frigate/frigate/util/services.py"
s = open(p).read()
for old in ('shutil.disk_usage("/dev/shm")', 'get_fs_type("/dev/shm")'):
    assert s.count(old) == 1, f"patch target not found exactly once: {old}"
    s = s.replace(old, old.replace('"/dev/shm"', '(os.environ.get("FRIGATE_SHM_DIR") or "/dev/shm")'))
assert "\nimport os\n" in s, "services.py no longer imports os"
open(p, "w").write(s)
print("patched", p)
