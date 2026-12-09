/*
 * shm-redirect: fallback for containers whose /dev/shm is too small (e.g. Race pods, fixed 64 MB).
 *
 * Loaded with LD_PRELOAD only when race-entry.sh finds /dev/shm smaller than needed.
 * Redirects POSIX shared memory (shm_open / shm_unlink - what Python's
 * multiprocessing.shared_memory and so Frigate's camera frame buffers use) from /dev/shm
 * to the folder in $FRIGATE_SHM_DIR. Processes still share the same pages through mmap of
 * the same file, so Frigate works unchanged - the buffers simply live in a normal folder
 * (page cache, written back to disk by the kernel) instead of the size-limited tmpfs.
 *
 * If FRIGATE_SHM_DIR is not set, every call goes to the real libc functions.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

/* Build "<dir>/<name>" the way glibc builds "/dev/shm/<name>": one leading '/' allowed,
 * no other '/' and not empty, "." or "..". Returns 0 or -1 with errno set. */
static int shm_path(const char *dir, const char *name, char *out, size_t len) {
    while (*name == '/') name++;
    if (*name == '\0' || strchr(name, '/') || !strcmp(name, ".") || !strcmp(name, "..")) {
        errno = EINVAL;
        return -1;
    }
    if ((size_t)snprintf(out, len, "%s/%s", dir, name) >= len) {
        errno = ENAMETOOLONG;
        return -1;
    }
    return 0;
}

int shm_open(const char *name, int oflag, mode_t mode) {
    const char *dir = getenv("FRIGATE_SHM_DIR");
    if (!dir || !*dir) {
        int (*real)(const char *, int, mode_t) = (int (*)(const char *, int, mode_t))dlsym(RTLD_NEXT, "shm_open");
        if (!real) { errno = ENOSYS; return -1; }
        return real(name, oflag, mode);
    }
    char path[PATH_MAX];
    if (shm_path(dir, name, path, sizeof path) < 0) return -1;
    return open(path, oflag | O_NOFOLLOW | O_CLOEXEC, mode);
}

int shm_unlink(const char *name) {
    const char *dir = getenv("FRIGATE_SHM_DIR");
    if (!dir || !*dir) {
        int (*real)(const char *) = (int (*)(const char *))dlsym(RTLD_NEXT, "shm_unlink");
        if (!real) { errno = ENOSYS; return -1; }
        return real(name);
    }
    char path[PATH_MAX];
    if (shm_path(dir, name, path, sizeof path) < 0) return -1;
    return unlink(path);
}
