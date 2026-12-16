// Included by host.c. Only a direct install in a private, user-owned root may swap.
int thorn_upgrade_lock(const char *root) {
    int fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    struct stat dir, receipt, binary, running;
    if (fd < 0 || fstat(fd, &dir) || dir.st_uid != geteuid() || (dir.st_mode & 0022) ||
        flock(fd, LOCK_EX | LOCK_NB) ||
        fstatat(fd, "install.json", &receipt, AT_SYMLINK_NOFOLLOW) || !S_ISREG(receipt.st_mode) ||
        receipt.st_uid != geteuid() || (receipt.st_mode & 0022) ||
        fstatat(fd, "thorn", &binary, AT_SYMLINK_NOFOLLOW) || stat("/proc/self/exe", &running) ||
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

// Pin Thorn's raw Ed25519 public key here before enabling direct releases.
// An unconfigured build must never trust a key from the manifest or environment.
static const unsigned char thorn_release_key[] = "";

int thorn_release_verify(const char *path, const char *sha) {
    if (sizeof thorn_release_key != 33) return fail("this build has no Thorn release key");
    unsigned char signature[64];
    FILE *file = fopen(path, "rb");
    if (!file) return fail("cannot read Thorn signature");
    size_t n = fread(signature, 1, sizeof signature, file);
    fclose(file);
    char message[128];
    int len = snprintf(message, sizeof message, "anomaly.thorn.linux-artifact.v1\n%s\n", sha);
    EVP_PKEY *key = EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, NULL, thorn_release_key, 32);
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    int ok = n == sizeof signature && key && ctx &&
        EVP_DigestVerifyInit(ctx, NULL, NULL, NULL, key) == 1 &&
        EVP_DigestVerify(ctx, signature, n, (unsigned char *)message, len) == 1;
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(key);
    return ok ? 0 : fail("invalid Thorn release signature");
}
