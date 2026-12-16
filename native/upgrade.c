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
static int bounded_get(const char *url, const char *dst, const char *ca, uint64_t limit, long timeout) {
    CURL *c = curl_easy_init();
    if (!c) return fail("initializing HTTPS");
    FILE *file = fopen(dst, "wbx");
    if (!file) {
        curl_easy_cleanup(c);
        return fail("%s: %s", dst, strerror(errno));
    }
    curl_easy_setopt(c, CURLOPT_URL, url);
    curl_easy_setopt(c, CURLOPT_CAINFO, ca);
    curl_easy_setopt(c, CURLOPT_USERAGENT, "thorn/stable/" THORN_VERSION);
    curl_easy_setopt(c, CURLOPT_PROTOCOLS_STR, "https");
    curl_easy_setopt(c, CURLOPT_CONNECTTIMEOUT, 15L);
    curl_easy_setopt(c, CURLOPT_TIMEOUT, timeout);
    curl_easy_setopt(c, CURLOPT_MAXFILESIZE_LARGE, (curl_off_t)limit);
    curl_easy_setopt(c, CURLOPT_WRITEDATA, file);
    CURLcode status = curl_easy_perform(c);
    long code = 0;
    curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &code);
    curl_easy_cleanup(c);
    if (fclose(file)) return fail("writing %s", dst);
    if (status) return fail("%s: %s", url, curl_easy_strerror(status));
    return code == 200 ? 0 : fail("%s: HTTP %ld", url, code);
}

int thorn_release_get(const char *url, const char *dst, const char *ca, uint64_t limit) {
    return bounded_get(url, dst, ca, limit, 180L);
}
