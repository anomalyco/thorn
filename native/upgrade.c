// Included by host.c. Only a direct install in a private, user-owned root may swap.
int thorn_upgrade_lock(const char *root) {
    const char *exe = thorn_self();
    if (!exe) return fail("cannot locate Thorn executable");
    int fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    struct stat dir, receipt, binary, running;
    if (fd < 0 || fstat(fd, &dir) || dir.st_uid != geteuid() || (dir.st_mode & 0022) ||
        flock(fd, LOCK_EX | LOCK_NB) ||
        fstatat(fd, "install.json", &receipt, AT_SYMLINK_NOFOLLOW) || !S_ISREG(receipt.st_mode) ||
        receipt.st_uid != geteuid() || (receipt.st_mode & 0022) ||
        fstatat(fd, "thorn", &binary, AT_SYMLINK_NOFOLLOW) || stat(exe, &running) ||
        binary.st_dev != running.st_dev || binary.st_ino != running.st_ino) {
        if (fd >= 0) close(fd);
        return fail("unsafe or busy Thorn installation: %s", root);
    }
    return fd;
}

// Release files are immutable origin paths. Never follow redirects or accept a partial response.
int thorn_release_get(const char *url, const char *dst, const char *ca, uint64_t limit, uint64_t timeout) {
    return get(url, dst, ca, "thorn/stable/" THORN_VERSION, limit, (long)timeout, 0, 3);
}
