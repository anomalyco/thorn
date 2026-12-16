// Native library boundaries. Package selection and execution policy live in Blood.
#define _GNU_SOURCE
#include <archive.h>
#include <archive_entry.h>
#include <curl/curl.h>
#include <git2.h>
#include <openssl/evp.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <fts.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <locale.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#else
#include <nss.h>
#endif
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern const unsigned char runtime_start[], runtime_end[];
const char *thorn_version(void) { return THORN_VERSION; }
const char *thorn_assets(void) { return THORN_ASSETS; }
static _Thread_local char error[4096], result[PATH_MAX];
static int fail(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(error, sizeof error, fmt, ap);
    va_end(ap);
    return -1;
}
const char *thorn_error(void) { return error; }
// Flags: 1 takes a shared lock, 2 returns -2 instead of waiting for a holder.
int thorn_lock(const char *path, int flags) {
    int fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0)
        return fail("%s: %s", path, strerror(errno));
    int op = (flags & 1 ? LOCK_SH : LOCK_EX) | (flags & 2 ? LOCK_NB : 0);
    while (flock(fd, op)) {
        if (errno == EINTR)
            continue;
        int busy = errno == EWOULDBLOCK;
        close(fd);
        return busy ? -2 : fail("locking %s: %s", path, strerror(errno));
    }
    return fd;
}
// Make a file or tree durable before publishing it by rename. On Linux one
// syncfs flushes a large tree cheaper than an fsync per file.
int thorn_sync(const char *path) {
    struct stat st;
    if (lstat(path, &st))
        return fail("%s: %s", path, strerror(errno));
#ifdef __linux__
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return fail("%s: %s", path, strerror(errno));
    int rc = S_ISDIR(st.st_mode) ? syncfs(fd) : fsync(fd);
    close(fd);
    return rc ? fail("sync %s: %s", path, strerror(errno)) : 0;
#else
    char *paths[] = {(char *)path, NULL};
    FTS *tree = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!tree)
        return fail("%s: %s", path, strerror(errno));
    int rc = 0;
    FTSENT *p;
    while (!rc && (p = fts_read(tree))) {
        if (p->fts_info != FTS_F && p->fts_info != FTS_D)
            continue;
        int fd = open(p->fts_path, O_RDONLY | O_CLOEXEC);
        if (fd < 0 || fsync(fd))
            rc = fail("sync %s: %s", p->fts_path, strerror(errno));
        if (fd >= 0)
            close(fd);
    }
    fts_close(tree);
    return rc;
#endif
}
int thorn_link(const char *src, const char *dst) {
    return symlink(src, dst) ? fail("%s: %s", dst, strerror(errno)) : 0;
}
int thorn_exchange(const char *a, const char *b) {
#ifdef __APPLE__
    int rc = renamex_np(a, b, RENAME_SWAP);
#else
    int rc = renameat2(AT_FDCWD, a, AT_FDCWD, b, RENAME_EXCHANGE);
#endif
    return rc ? fail("switching profile: %s", strerror(errno)) : 0;
}
const char *thorn_self(void) {
#ifdef __APPLE__
    char path[PATH_MAX];
    uint32_t size = sizeof path;
    return _NSGetExecutablePath(path, &size) ? NULL : realpath(path, result);
#else
    return "/proc/self/exe";
#endif
}
const char *thorn_resolve(const char *p) { return realpath(p, result); }
int thorn_executable(const char *p) {
    struct stat st;
    return !stat(p, &st) && S_ISREG(st.st_mode) && !access(p, X_OK);
}

static const char *hex(unsigned char *d) {
    for (int i = 0; i < 32; i++)
        sprintf(result + i * 2, "%02x", d[i]);
    return result;
}
const char *thorn_sha(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        fail("%s: %s", path, strerror(errno));
        return NULL;
    }
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    unsigned char buf[65536], d[32];
    size_t n;
    int ok = ctx && EVP_DigestInit_ex(ctx, EVP_sha256(), NULL);
    while (ok && (n = fread(buf, 1, sizeof buf, f)))
        ok = EVP_DigestUpdate(ctx, buf, n);
    ok = ok && !ferror(f) && EVP_DigestFinal_ex(ctx, d, NULL);
    EVP_MD_CTX_free(ctx);
    fclose(f);
    if (!ok) {
        fail("hashing %s", path);
        return NULL;
    }
    return hex(d);
}
int thorn_download(const char *url, const char *dst, const char *ca) {
    CURL *c = curl_easy_init();
    if (!c)
        return fail("initializing HTTPS");
    curl_easy_setopt(c, CURLOPT_URL, url);
    curl_easy_setopt(c, CURLOPT_CAINFO, ca);
    curl_easy_setopt(c, CURLOPT_USERAGENT, "thorn");
    curl_easy_setopt(c, CURLOPT_PROTOCOLS_STR, "https");
    curl_easy_setopt(c, CURLOPT_REDIR_PROTOCOLS_STR, "https");
    curl_easy_setopt(c, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(c, CURLOPT_MAXREDIRS, 8L);
    curl_easy_setopt(c, CURLOPT_FAILONERROR, 1L);
    curl_easy_setopt(c, CURLOPT_CONNECTTIMEOUT, 30L);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_LIMIT, 32L);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_TIME, 60L);
    CURLcode status = CURLE_FAILED_INIT;
    long code = 0;
    for (int i = 0; i < 3; i++) {
        FILE *f = fopen(dst, "wb");
        if (!f) {
            curl_easy_cleanup(c);
            return fail("%s: %s", dst, strerror(errno));
        }
        curl_easy_setopt(c, CURLOPT_WRITEDATA, f);
        status = curl_easy_perform(c);
        if (fclose(f))
            status = CURLE_WRITE_ERROR;
        curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &code);
        if (!status || (code >= 400 && code < 500))
            break;
    }
    curl_easy_cleanup(c);
    return status ? fail("%s: %s (HTTP %ld)", url, curl_easy_strerror(status), code) : 0;
}
#include "archive.c"
#include "git.c"
#include "scheduler.c"
#include "upgrade.c"
#include "cache.c"

// Casket starts a fresh helper process with a private work tree. Only the
// helper's file descriptors change; an embedding application's never do.
int thorn_capture(const char *base) {
    char path[PATH_MAX];
    const char *name = strrchr(base, '/');
    if (!name || strncmp(name, "/result.casket-", 15) || name - base > PATH_MAX - 12)
        return -1;
    snprintf(path, sizeof path, "%.*s/build.log", (int)(name - base), base);
    int fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    int ok = dup2(fd, 1) >= 0 && dup2(fd, 2) >= 0;
    if (fd > 2) close(fd);
    return ok ? 0 : -1;
}

const char *thorn_log_tail(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NULL;
    off_t end = lseek(fd, 0, SEEK_END);
    size_t max = sizeof result - 1;
    ssize_t n = pread(fd, result, max, end > (off_t)max ? end - max : 0);
    close(fd);
    if (n <= 0) return NULL;
    result[n] = 0;
    return result;
}

#ifdef THORN_CLI
#include "cli.c"
#endif
