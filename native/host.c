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
__attribute__((constructor)) static void resolver(void) {
#ifdef __APPLE__
    setlocale(LC_CTYPE, "UTF-8");
#else
    // Keep name resolution inside static libc, even with systemd NSS plugins installed.
    __nss_configure_lookup("hosts", "files dns");
    setlocale(LC_CTYPE, "C.UTF-8");
#endif
}
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern const unsigned char runtime_start[], runtime_end[];
const char *thorn_version(void) { return THORN_VERSION; }
const char *thorn_assets(void) { return THORN_ASSETS; }
static char error[4096], result[PATH_MAX];
static int fail(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(error, sizeof error, fmt, ap);
    va_end(ap);
    return -1;
}
const char *thorn_error(void) { return error; }
// One transient line on stderr. Never wrap it: the next update only clears one line.
static volatile sig_atomic_t active;
void thorn_status(const char *s, size_t n) {
    if (active)
        fputs("\r\033[K", stderr);
    active = n != 0;
    if (!active) return;
    struct winsize size = {0};
    ioctl(2, TIOCGWINSZ, &size);
    unsigned cols = size.ws_col ? size.ws_col : 80;
    if (cols > 28) cols -= 13; // Reserve room for the elapsed time.
    // The only escape sequences emitted by the renderer are SGR.
    unsigned width = 0;
    for (size_t i = 0; i < n; i++) {
        if (s[i] == '\033') {
            size_t start = i;
            while (i < n && s[i] != 'm') i++;
            if (i < n) fwrite(s + start, 1, i - start + 1, stderr);
        } else {
            if ((s[i] & 0xc0) != 0x80 && ++width >= cols) break;
            fputc(s[i], stderr);
        }
    }
    fputs("\033[0m", stderr);
}
int thorn_lock(const char *path) {
    int fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0)
        return fail("%s: %s", path, strerror(errno));
    if (flock(fd, LOCK_EX | LOCK_NB)) {
        fputs("…  waiting    another Thorn process is using the store\n", stderr);
        if (flock(fd, LOCK_EX)) {
            close(fd);
            return fail("locking %s", path);
        }
    }
    return fd;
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
int thorn_exec(const char *path, const char *prompt, char **argv) {
    if (!argv || !argv[0] || !*argv[0])
        return fail("missing command");
    setenv("PATH", path, 1);
    if (*prompt)
        setenv("PS1", prompt, 1);
    execvp(argv[0], argv);
    return fail("%s: %s", argv[0], strerror(errno));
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

// Casket inherits stdout and stderr. Keep the command's stdout machine-readable,
// and retain the tail of a failed build without buffering compiler output in RAM.
static int console[2] = {-1, -1};
static volatile sig_atomic_t elapsed;
static void pulse(int signum) {
    int saved = errno;
    elapsed += 10;
    char msg[] = "…  building   000000s elapsed\n";
    char *p = msg + sizeof(msg) - sizeof("s elapsed\n");
    unsigned value = elapsed;
    for (int i = 0; i < 6; i++) {
        *--p = value ? '0' + value % 10 : ' ';
        value /= 10;
    }
    if (console[1] >= 0) {
        if (active) {
            while (*p == ' ') p++;
            (void)write(console[1], "\033[s  ·  ", sizeof("\033[s  ·  ") - 1);
            (void)write(console[1], p, msg + sizeof(msg) - sizeof(" elapsed\n") - p);
            (void)write(console[1], "\033[u", 3);
        } else {
            (void)write(console[1], msg, sizeof msg - 1);
        }
    }
    alarm(10);
    errno = saved;
}
int thorn_log(const char *path) {
    int fd = open(path, O_CREAT | O_TRUNC | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0)
        return fail("%s: %s", path, strerror(errno));
    console[0] = dup(1);
    console[1] = dup(2);
    dup2(fd, 1);
    dup2(fd, 2);
    close(fd);
    elapsed = 0;
    signal(SIGALRM, pulse);
    alarm(10);
    return 0;
}
int thorn_endlog(int failed) {
    alarm(0);
    if (failed) {
        if (active) { (void)write(console[1], "\r\033[K", 4); active = 0; }
        off_t end = lseek(2, 0, SEEK_END);
        char buf[4096];
        ssize_t n = pread(2, buf, sizeof buf, end > 4096 ? end - 4096 : 0);
        if (n > 0)
            (void)write(console[1], buf, n);
    }
    for (int i = 0; i < 2; i++) {
        dup2(console[i], i + 1);
        close(console[i]);
        console[i] = -1;
    }
    return 0;
}
