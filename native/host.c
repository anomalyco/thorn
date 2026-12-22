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
// Every host gets these, not only the CLI. A systemd NSS plugin built for the
// system's libc crashes the static one on the first download, and libarchive
// can't convert UTF-8 member names in the default C locale.
__attribute__((constructor)) static void thorn_host_init(void) {
#ifndef __APPLE__
    __nss_configure_lookup("hosts", "files dns");
#endif
    const char *ctype = setlocale(LC_CTYPE, NULL);
    if (ctype && (!strcmp(ctype, "C") || !strcmp(ctype, "POSIX")))
#ifdef __APPLE__
        setlocale(LC_CTYPE, "UTF-8");
#else
        setlocale(LC_CTYPE, "C.UTF-8");
#endif
}
const char *thorn_version(void) { return THORN_VERSION; }
const char *thorn_assets(void) { return THORN_ASSETS; }
// Returned strings live in one per-thread buffer, valid until the next call on that thread.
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
    if (_NSGetExecutablePath(path, &size) || !realpath(path, result)) {
        fail("cannot locate Thorn executable");
        return NULL;
    }
    return result;
#else
    return "/proc/self/exe";
#endif
}
const char *thorn_resolve(const char *p) {
    if (realpath(p, result))
        return result;
    fail("%s: %s", p, strerror(errno));
    return NULL;
}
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
// One HTTPS GET policy. Retry only connection, timeout and server-side failures.
static int transient(CURLcode status, long code) {
    return status == CURLE_COULDNT_RESOLVE_HOST || status == CURLE_COULDNT_CONNECT ||
           status == CURLE_OPERATION_TIMEDOUT || status == CURLE_SEND_ERROR || status == CURLE_RECV_ERROR ||
           status == CURLE_GOT_NOTHING || status == CURLE_PARTIAL_FILE || status == CURLE_HTTP2 ||
           status == CURLE_HTTP2_STREAM ||
           (status == CURLE_HTTP_RETURNED_ERROR && (code >= 500 || code == 429));
}
// Trust either a CA file or an in-memory bundle.
static int get(const char *url, const char *dst, const char *ca, struct curl_blob *bundle, const char *agent,
               uint64_t limit, long timeout, int follow, int attempts) {
    CURL *c = curl_easy_init();
    if (!c)
        return fail("initializing HTTPS");
    curl_easy_setopt(c, CURLOPT_URL, url);
    if (bundle)
        curl_easy_setopt(c, CURLOPT_CAINFO_BLOB, bundle);
    else
        curl_easy_setopt(c, CURLOPT_CAINFO, ca);
    curl_easy_setopt(c, CURLOPT_USERAGENT, agent);
    curl_easy_setopt(c, CURLOPT_PROTOCOLS_STR, "https");
    curl_easy_setopt(c, CURLOPT_REDIR_PROTOCOLS_STR, "https");
    curl_easy_setopt(c, CURLOPT_FOLLOWLOCATION, (long)!!follow);
    curl_easy_setopt(c, CURLOPT_MAXREDIRS, 8L);
    curl_easy_setopt(c, CURLOPT_FAILONERROR, 1L);
    curl_easy_setopt(c, CURLOPT_CONNECTTIMEOUT, 15L);
    curl_easy_setopt(c, CURLOPT_TIMEOUT, timeout);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_LIMIT, 1024L);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_TIME, 60L);
    curl_easy_setopt(c, CURLOPT_MAXFILESIZE_LARGE, (curl_off_t)limit);
    CURLcode status = CURLE_FAILED_INIT;
    long code = 0;
    for (int i = 0; i < attempts; i++) {
        if (i)
            sleep(1u << i);
        int fd = open(dst, O_CREAT | O_TRUNC | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0644);
        FILE *f = fd < 0 ? NULL : fdopen(fd, "wb");
        if (!f) {
            int err = errno;
            if (fd >= 0)
                close(fd);
            curl_easy_cleanup(c);
            return fail("%s: %s", dst, strerror(err));
        }
        curl_easy_setopt(c, CURLOPT_WRITEDATA, f);
        status = curl_easy_perform(c);
        code = 0;
        curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &code);
        if (fclose(f)) {
            curl_easy_cleanup(c);
            int rc = fail("writing %s: %s", dst, strerror(errno));
            unlink(dst);
            return rc;
        }
        if (!transient(status, code))
            break;
    }
    curl_easy_cleanup(c);
    int rc = status == CURLE_HTTP_RETURNED_ERROR ? fail("%s: HTTP %ld", url, code)
             : status                            ? fail("%s: %s", url, curl_easy_strerror(status))
             : code != 200                       ? fail("%s: HTTP %ld", url, code)
                                                 : 0;
    if (rc)
        unlink(dst);
    return rc;
}
int thorn_download(const char *url, const char *dst, const char *ca, uint64_t limit, uint64_t timeout, int follow,
                   int attempts) {
    return get(url, dst, ca, NULL, "thorn/" THORN_VERSION, limit, (long)timeout, follow, attempts);
}
#include "archive.c"
#include "rpath.c"
#include "git.c"
#include "scheduler.c"
#include "upgrade.c"

// Casket starts a fresh helper process with a private work tree. Only the
// helper's file descriptors change; an embedding application's never do.
int thorn_capture(const char *base) {
    char path[PATH_MAX];
    const char *name = strrchr(base, '/');
    if (!name || strncmp(name, "/result.casket-", 15) || name - base > PATH_MAX - 12)
        return fail("invalid capture path: %s", base);
    snprintf(path, sizeof path, "%.*s/build.log", (int)(name - base), base);
#ifdef __APPLE__
    // The runner creates the log so the sandbox can let tools stat their output.
    int fd = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC);
#else
    int fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
#endif
    if (fd < 0) return fail("%s: %s", path, strerror(errno));
    int ok = dup2(fd, 1) >= 0 && dup2(fd, 2) >= 0, err = errno;
    if (fd > 2) close(fd);
    return ok ? 0 : fail("capturing build log: %s", strerror(err));
}

const char *thorn_log_tail(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        fail("%s: %s", path, strerror(errno));
        return NULL;
    }
    off_t end = lseek(fd, 0, SEEK_END);
    size_t max = sizeof result - 1;
    ssize_t n = pread(fd, result, max, end > (off_t)max ? end - max : 0);
    close(fd);
    if (n <= 0) {
        fail(n ? "reading %s" : "empty log: %s", path);
        return NULL;
    }
    result[n] = 0;
    return result;
}

#ifdef THORN_CLI
#include "cli.c"
#endif
