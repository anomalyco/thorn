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

// scripts/release checks that a binary was built from the tagged commit.
#ifdef __APPLE__
__attribute__((used))
#else
__attribute__((used, retain))
#endif
const char thorn_commit[] = "thorn-commit:" THORN_COMMIT;

// Read the embedded CA bundle without unpacking the runtime. curl adds the
// system's /etc/ssl/certs (scripts/native); release files are signed anyway.
static int release_ca(struct curl_blob *ca) {
    struct archive *a = reader();
    struct archive_entry *e;
    int rc = fail("missing embedded CA bundle");
    if (archive_read_open_memory(a, runtime_start, runtime_end - runtime_start) == ARCHIVE_OK)
        while (archive_read_next_header(a, &e) == ARCHIVE_OK) {
            if (strcmp(archive_entry_pathname(e), "./ca.pem")) continue;
            int64_t n = archive_entry_size(e);
            ca->data = n > 0 && n < 4194304 ? malloc(n) : NULL;
            if (ca->data && archive_read_data(a, ca->data, n) == n) {
                ca->len = n;
                ca->flags = CURL_BLOB_NOCOPY;
                rc = 0;
            }
            break;
        }
    archive_read_free(a);
    return rc;
}

// Release files are immutable origin paths. Never follow redirects or accept a partial response.
// Without a CA file, use the embedded bundle.
static int bounded_get(const char *url, const char *dst, const char *ca, uint64_t limit, long timeout) {
    struct curl_blob blob = {0};
    if (!ca && release_ca(&blob)) {
        free(blob.data);
        return -1;
    }
    CURL *c = curl_easy_init();
    FILE *file = c ? fopen(dst, "wbx") : NULL;
    if (!file) {
        int rc = c ? fail("%s: %s", dst, strerror(errno)) : fail("initializing HTTPS");
        curl_easy_cleanup(c);
        free(blob.data);
        return rc;
    }
    curl_easy_setopt(c, CURLOPT_URL, url);
    if (ca) curl_easy_setopt(c, CURLOPT_CAINFO, ca);
    else curl_easy_setopt(c, CURLOPT_CAINFO_BLOB, &blob);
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
    free(blob.data);
    if (fclose(file)) return fail("writing %s", dst);
    if (status) return fail("%s: %s", url, curl_easy_strerror(status));
    return code == 200 ? 0 : fail("%s: HTTP %ld", url, code);
}

int thorn_release_get(const char *url, const char *dst, uint64_t limit) {
    return bounded_get(url, dst, NULL, limit, 180L);
}
