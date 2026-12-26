// Native library boundaries. Package selection and execution policy live in Blood.
#ifdef _WIN32
#define _CRT_RAND_S
#define _CRT_SECURE_NO_WARNINGS
#ifndef PATH_MAX
#define PATH_MAX 4096
#endif
typedef unsigned int mode_t;
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <winioctl.h>
#include <wchar.h>
#include <io.h>
#include <fcntl.h>
#include <share.h>
#include <process.h>
#include <direct.h>
#include <sys/stat.h>
#else
#define _GNU_SOURCE
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <fts.h>
#include <fcntl.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#else
#include <nss.h>
#endif
#include <signal.h>
#include <unistd.h>
#endif
#include <archive.h>
#include <archive_entry.h>
#include <curl/curl.h>
#include <git2.h>
#ifdef _WIN32
#include <bcrypt.h>
#else
#include <openssl/evp.h>
#endif
#include <errno.h>
#include <limits.h>
#include <locale.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern const unsigned char runtime_start[], runtime_end[];
#ifdef _WIN32
extern const unsigned char shim_start[], shim_end[];
#endif
// Every host gets these, not only the CLI. A systemd NSS plugin built for the
// system's libc crashes the static one on the first download, and libarchive
// can't convert UTF-8 member names in the default C locale.
#ifdef _WIN32
static void thorn_host_init_body(void) { setlocale(LC_CTYPE, ".UTF-8"); }
#pragma section(".CRT$XCU", read)
__attribute__((used)) __declspec(allocate(".CRT$XCU")) void (*thorn_host_init_ctor)(void) = thorn_host_init_body;
#pragma comment(linker, "/include:thorn_host_init_ctor")
#else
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
#endif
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
#ifdef _WIN32
#include "win32.h"
#ifndef strdup
#define strdup _strdup
#endif
#define strndup win_strndup
unsigned int arc4random(void) {
    unsigned int v = 0;
    if (rand_s(&v) != 0) {
        LARGE_INTEGER t;
        QueryPerformanceCounter(&t);
        v = (unsigned int)(t.QuadPart ^ (t.QuadPart >> 32) ^ (unsigned long long)GetCurrentProcessId());
    }
    return v;
}
#endif
// Flags: 1 takes a shared lock, 2 returns -2 instead of waiting for a holder.
int thorn_lock(const char *path, int flags) {
#ifdef _WIN32
    wchar_t *w = win_wide_path(path);
    if (!w)
        return fail("%s: invalid path", path);
    int fd = -1;
    if (_wsopen_s(&fd, w, _O_RDWR | _O_CREAT | _O_BINARY | _O_NOINHERIT, _SH_DENYNO, _S_IREAD | _S_IWRITE) != 0 || fd < 0) {
        free(w);
        return fail("locking %s: %s", path, strerror(errno));
    }
    free(w);
    HANDLE h = (HANDLE)_get_osfhandle(fd);
    if (h == INVALID_HANDLE_VALUE) {
        _close(fd);
        return fail("locking %s: invalid handle", path);
    }
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    DWORD mode = (flags & 1 ? 0 : LOCKFILE_EXCLUSIVE_LOCK) | (flags & 2 ? LOCKFILE_FAIL_IMMEDIATELY : 0);
    if (!LockFileEx(h, mode, 0, 1, 0, &ov)) {
        DWORD e = GetLastError();
        _close(fd);
        if (e == ERROR_LOCK_VIOLATION || e == ERROR_SHARING_VIOLATION)
            return -2;
        return fail("locking %s: Win32 %lu", path, (unsigned long)e);
    }
    return fd;
#else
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
#endif
}
// Make a file or tree durable before publishing it by rename. On Linux small
// trees fsync each entry directly; larger ones fall back to one syncfs.
int thorn_sync(const char *path) {
#ifdef _WIN32
    wchar_t *w = win_wide_path(path);
    if (!w)
        return fail("%s: invalid path", path);
    DWORD attr = GetFileAttributesW(w);
    if (attr == INVALID_FILE_ATTRIBUTES) {
        DWORD e = GetLastError();
        free(w);
        win_set_errno(e);
        return fail("%s: %s", path, strerror(errno));
    }
    if (attr & FILE_ATTRIBUTE_REPARSE_POINT) {
        free(w);
        return 0;
    }
    if ((attr & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        HANDLE h = CreateFileW(w, GENERIC_READ | GENERIC_WRITE,
                               FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                               FILE_ATTRIBUTE_NORMAL, NULL);
        DWORD open_err = h == INVALID_HANDLE_VALUE ? GetLastError() : 0;
        free(w);
        if (h == INVALID_HANDLE_VALUE) {
            // FlushFileBuffers requires GENERIC_WRITE, which Windows denies on read-only files.
            if (open_err == ERROR_ACCESS_DENIED && (attr & FILE_ATTRIBUTE_READONLY))
                return 0;
            return fail("sync %s: Win32 %lu", path, (unsigned long)open_err);
        }
        int ok = FlushFileBuffers(h) != 0;
        DWORD e = GetLastError();
        CloseHandle(h);
        if (!ok)
            return fail("sync %s: Win32 %lu", path, (unsigned long)e);
        return 0;
    }
    size_t len = wcslen(w);
    wchar_t *pattern = (wchar_t *)malloc((len + 3) * sizeof *pattern);
    if (!pattern) {
        free(w);
        return fail("out of memory");
    }
    wmemcpy(pattern, w, len);
    wmemcpy(pattern + len, L"\\*", 3);
    WIN32_FIND_DATAW find;
    HANDLE it = FindFirstFileW(pattern, &find);
    if (it == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        free(pattern);
        free(w);
        if (e == ERROR_FILE_NOT_FOUND)
            return 0;
        return fail("sync %s: Win32 %lu", path, (unsigned long)e);
    }
    int rc = 0;
    size_t plen = strlen(path);
    do {
        if (!wcscmp(find.cFileName, L".") || !wcscmp(find.cFileName, L".."))
            continue;
        if (find.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)
            continue;
        char *name = win_utf8_dup(find.cFileName);
        if (!name) {
            rc = fail("out of memory");
            break;
        }
        size_t nlen = strlen(name);
        char *child = (char *)malloc(plen + 1 + nlen + 1);
        if (!child) {
            free(name);
            rc = fail("out of memory");
            break;
        }
        memcpy(child, path, plen);
        child[plen] = '/';
        memcpy(child + plen + 1, name, nlen + 1);
        free(name);
        rc = thorn_sync(child);
        free(child);
        if (rc)
            break;
    } while (FindNextFileW(it, &find));
    DWORD e = GetLastError();
    FindClose(it);
    free(pattern);
    free(w);
    if (!rc && e != ERROR_NO_MORE_FILES)
        rc = fail("sync %s: Win32 %lu", path, (unsigned long)e);
    return rc;
#else
    struct stat st;
    if (lstat(path, &st))
        return fail("%s: %s", path, strerror(errno));
#ifdef __linux__
    if (!S_ISDIR(st.st_mode)) {
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0)
            return fail("%s: %s", path, strerror(errno));
        int rc = fsync(fd);
        int err = errno;
        close(fd);
        return rc ? fail("sync %s: %s", path, strerror(err)) : 0;
    }
    enum { SYNC_SMALL_LIMIT = 32 };
    char *paths[] = {(char *)path, NULL};
    FTS *tree = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!tree)
        return fail("%s: %s", path, strerror(errno));
    int fds[SYNC_SMALL_LIMIT];
    int n = 0, rc = 0, large = 0;
    FTSENT *p;
    while ((errno = 0, p = fts_read(tree))) {
        if (p->fts_info == FTS_DNR || p->fts_info == FTS_ERR || p->fts_info == FTS_NS) {
            rc = fail("sync %s: %s", p->fts_path, strerror(p->fts_errno));
            break;
        }
        if (p->fts_info != FTS_F && p->fts_info != FTS_DP)
            continue;
        if (n == SYNC_SMALL_LIMIT) {
            large = 1;
            break;
        }
        int fd = open(p->fts_path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) {
            rc = fail("sync %s: %s", p->fts_path, strerror(errno));
            break;
        }
        fds[n++] = fd;
    }
    if (!rc && !large && errno)
        rc = fail("sync %s: %s", path, strerror(errno));
    fts_close(tree);
    if (!rc && large) {
        for (int i = 0; i < n; i++)
            close(fds[i]);
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0)
            return fail("%s: %s", path, strerror(errno));
        rc = syncfs(fd);
        int err = errno;
        close(fd);
        return rc ? fail("sync %s: %s", path, strerror(err)) : 0;
    }
    for (int i = 0; i < n; i++) {
        if (!rc && fsync(fds[i]))
            rc = fail("sync %s: %s", path, strerror(errno));
        close(fds[i]);
    }
    return rc;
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
#endif
}
int thorn_link(const char *src, const char *dst) {
#ifdef _WIN32
    return win_symlink_utf8(src, dst) ? fail("%s: %s", dst, strerror(errno)) : 0;
#else
    return symlink(src, dst) ? fail("%s: %s", dst, strerror(errno)) : 0;
#endif
}
int thorn_exchange(const char *a, const char *b) {
#ifdef _WIN32
    wchar_t *wa = win_wide_path(a), *wb = win_wide_path(b);
    if (!wa || !wb) {
        free(wa);
        free(wb);
        return fail("switching profile: invalid path");
    }
    if (GetFileAttributesW(wa) == INVALID_FILE_ATTRIBUTES || GetFileAttributesW(wb) == INVALID_FILE_ATTRIBUTES) {
        free(wa);
        free(wb);
        return fail("switching profile: path does not exist");
    }
    size_t alen = wcslen(wa);
    wchar_t *tmp = (wchar_t *)malloc((alen + 64) * sizeof *tmp);
    if (!tmp) {
        free(wa);
        free(wb);
        return fail("out of memory");
    }
    _snwprintf(tmp, alen + 64, L"%ls.swap-%lu-%llu", wa, (unsigned long)GetCurrentProcessId(),
               (unsigned long long)GetTickCount64());
    tmp[alen + 63] = 0;
    if (!MoveFileExW(wa, tmp, 0)) {
        DWORD e = GetLastError();
        free(wa);
        free(wb);
        free(tmp);
        return fail("switching profile: Win32 %lu", (unsigned long)e);
    }
    if (!MoveFileExW(wb, wa, 0)) {
        DWORD e = GetLastError();
        MoveFileExW(tmp, wa, 0);
        free(wa);
        free(wb);
        free(tmp);
        return fail("switching profile: Win32 %lu", (unsigned long)e);
    }
    if (!MoveFileExW(tmp, wb, 0)) {
        DWORD e = GetLastError();
        MoveFileExW(wa, wb, 0);
        MoveFileExW(tmp, wa, 0);
        free(wa);
        free(wb);
        free(tmp);
        return fail("switching profile: Win32 %lu", (unsigned long)e);
    }
    free(wa);
    free(wb);
    free(tmp);
    return 0;
#else
#ifdef __APPLE__
    int rc = renamex_np(a, b, RENAME_SWAP);
#else
    int rc = renameat2(AT_FDCWD, a, AT_FDCWD, b, RENAME_EXCHANGE);
#endif
    return rc ? fail("switching profile: %s", strerror(errno)) : 0;
#endif
}
const char *thorn_self(void) {
#ifdef _WIN32
    wchar_t wide[4096];
    DWORD n = GetModuleFileNameW(NULL, wide, (DWORD)(sizeof wide / sizeof wide[0]));
    if (n == 0 || n >= sizeof wide / sizeof wide[0]) {
        fail("cannot locate Thorn executable");
        return NULL;
    }
    char *utf = win_utf8_dup(wide);
    if (!utf) {
        fail("cannot locate Thorn executable");
        return NULL;
    }
    win_slash_inplace(utf);
    size_t len = strlen(utf);
    if (len + 1 > sizeof result) {
        free(utf);
        fail("executable path too long");
        return NULL;
    }
    memcpy(result, utf, len + 1);
    free(utf);
    return result;
#elif defined(__APPLE__)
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
#ifdef _WIN32
    wchar_t *w = win_wide_path(p);
    if (!w) {
        fail("%s: invalid path", p);
        return NULL;
    }
    HANDLE h = CreateFileW(w, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                           FILE_FLAG_BACKUP_SEMANTICS, NULL);
    free(w);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        fail("%s: Win32 %lu", p, (unsigned long)e);
        return NULL;
    }
    wchar_t wide[32768];
    DWORD n = GetFinalPathNameByHandleW(h, wide, (DWORD)(sizeof wide / sizeof wide[0]), FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    DWORD e = GetLastError();
    CloseHandle(h);
    if (n == 0 || n >= sizeof wide / sizeof wide[0]) {
        fail("%s: Win32 %lu", p, (unsigned long)e);
        return NULL;
    }
    const wchar_t *start = wide;
    if (wcsncmp(start, L"\\\\?\\UNC\\", 8) == 0) {
        wchar_t unc[32768];
        unc[0] = L'\\';
        unc[1] = L'\\';
        wcsncpy(unc + 2, start + 8, 32766);
        unc[32767] = 0;
        char *utf = win_utf8_dup(unc);
        if (!utf) {
            fail("%s: cannot encode path", p);
            return NULL;
        }
        win_slash_inplace(utf);
        size_t len = strlen(utf);
        if (len + 1 > sizeof result) {
            free(utf);
            fail("%s: path too long", p);
            return NULL;
        }
        memcpy(result, utf, len + 1);
        free(utf);
        return result;
    }
    if (wcsncmp(start, L"\\\\?\\", 4) == 0)
        start += 4;
    char *utf = win_utf8_dup(start);
    if (!utf) {
        fail("%s: cannot encode path", p);
        return NULL;
    }
    win_slash_inplace(utf);
    size_t len = strlen(utf);
    if (len + 1 > sizeof result) {
        free(utf);
        fail("%s: path too long", p);
        return NULL;
    }
    memcpy(result, utf, len + 1);
    free(utf);
    return result;
#else
    if (realpath(p, result))
        return result;
    fail("%s: %s", p, strerror(errno));
    return NULL;
#endif
}
int thorn_executable(const char *p) {
#ifdef _WIN32
    DWORD attr = win_attrs_utf8(p);
    if (attr == INVALID_FILE_ATTRIBUTES || (attr & FILE_ATTRIBUTE_DIRECTORY))
        return 0;
    const char *dot = strrchr(p, '.');
    if (!dot)
        return 0;
    return !_stricmp(dot, ".exe") || !_stricmp(dot, ".com") || !_stricmp(dot, ".bat") || !_stricmp(dot, ".cmd");
#else
    struct stat st;
    return !stat(p, &st) && S_ISREG(st.st_mode) && !access(p, X_OK);
#endif
}

#ifdef _WIN32
struct sha_ctx {
    BCRYPT_ALG_HANDLE alg;
    BCRYPT_HASH_HANDLE hash;
};
static int sha_init(struct sha_ctx *c) {
    c->alg = NULL;
    c->hash = NULL;
    return BCryptOpenAlgorithmProvider(&c->alg, BCRYPT_SHA256_ALGORITHM, NULL, 0) >= 0 &&
           BCryptCreateHash(c->alg, &c->hash, NULL, 0, NULL, 0, 0) >= 0;
}
static int sha_update(struct sha_ctx *c, const void *buf, size_t len) {
    const unsigned char *p = (const unsigned char *)buf;
    while (len > 0) {
        ULONG chunk = len > 0x40000000u ? 0x40000000u : (ULONG)len;
        if (BCryptHashData(c->hash, (PUCHAR)p, chunk, 0) < 0)
            return 0;
        p += chunk;
        len -= chunk;
    }
    return 1;
}
static int sha_final(struct sha_ctx *c, unsigned char out[32]) {
    return BCryptFinishHash(c->hash, out, 32, 0) >= 0;
}
static void sha_free(struct sha_ctx *c) {
    if (c->hash)
        BCryptDestroyHash(c->hash);
    if (c->alg)
        BCryptCloseAlgorithmProvider(c->alg, 0);
}
#else
struct sha_ctx {
    EVP_MD_CTX *md;
};
static int sha_init(struct sha_ctx *c) {
    c->md = EVP_MD_CTX_new();
    return c->md && EVP_DigestInit_ex(c->md, EVP_sha256(), NULL);
}
static int sha_update(struct sha_ctx *c, const void *buf, size_t len) {
    return EVP_DigestUpdate(c->md, buf, len);
}
static int sha_final(struct sha_ctx *c, unsigned char out[32]) {
    return EVP_DigestFinal_ex(c->md, out, NULL);
}
static void sha_free(struct sha_ctx *c) { EVP_MD_CTX_free(c->md); }
#endif

static const char *hex(unsigned char *d) {
    for (int i = 0; i < 32; i++)
        sprintf(result + i * 2, "%02x", d[i]);
    return result;
}
const char *thorn_sha(const char *path) {
#ifdef _WIN32
    wchar_t *w = win_wide_path(path);
    FILE *f = w ? _wfopen(w, L"rb") : NULL;
    free(w);
#else
    FILE *f = fopen(path, "rb");
#endif
    if (!f) {
        fail("%s: %s", path, strerror(errno));
        return NULL;
    }
    struct sha_ctx ctx = {0};
    unsigned char buf[65536], d[32];
    size_t n;
    int ok = sha_init(&ctx);
    while (ok && (n = fread(buf, 1, sizeof buf, f)))
        ok = sha_update(&ctx, buf, n);
    ok = ok && !ferror(f) && sha_final(&ctx, d);
    sha_free(&ctx);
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
#ifdef _WIN32
    // Schannel rejects certificates whose CRL distribution point is missing or
    // unreachable unless best-effort revocation is enabled.
    curl_easy_setopt(c, CURLOPT_SSL_OPTIONS, (long)CURLSSLOPT_REVOKE_BEST_EFFORT);
#endif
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
#ifdef _WIN32
            Sleep(1000u << i);
#else
            sleep(1u << i);
#endif
#ifdef _WIN32
        wchar_t *w = win_wide_path(dst);
        int fd = -1;
        if (!w || _wsopen_s(&fd, w, _O_CREAT | _O_TRUNC | _O_WRONLY | _O_BINARY | _O_NOINHERIT, _SH_DENYNO,
                            _S_IREAD | _S_IWRITE) != 0)
            fd = -1;
        free(w);
        FILE *f = fd < 0 ? NULL : _fdopen(fd, "wb");
#else
        int fd = open(dst, O_CREAT | O_TRUNC | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0644);
        FILE *f = fd < 0 ? NULL : fdopen(fd, "wb");
#endif
        if (!f) {
            int err = errno;
            if (fd >= 0)
#ifdef _WIN32
                _close(fd);
#else
                close(fd);
#endif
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
#ifdef _WIN32
            win_unlink_utf8(dst);
#else
            unlink(dst);
#endif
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
#ifdef _WIN32
        win_unlink_utf8(dst);
#else
        unlink(dst);
#endif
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

#ifdef _WIN32
static int win_write_all(HANDLE h, const void *buf, size_t len) {
    const BYTE *p = (const BYTE *)buf;
    while (len > 0) {
        DWORD chunk = len > 0x40000000u ? 0x40000000u : (DWORD)len;
        DWORD wrote = 0;
        if (!WriteFile(h, p, chunk, &wrote, NULL))
            return 0;
        p += wrote;
        len -= wrote;
    }
    return 1;
}

static int win_is_batch_name(const char *path) {
    const char *dot = strrchr(path, '.');
    return dot && (!_stricmp(dot, ".cmd") || !_stricmp(dot, ".bat"));
}

// Install a profile command shim in dst pointing at the profile/bin pointer file
// target. Uses CREATE_NEW so existing files and symlinks are never overwritten.
int thorn_shim(const char *target, const char *dst) {
    size_t tlen = strlen(target);
    if (tlen == 0 || tlen >= PATH_MAX || strchr(target, '\r') || strchr(target, '\n') || strchr(target, '"'))
        return fail("%s: invalid shim target", dst);
    wchar_t *wdst = win_wide_path(dst);
    if (!wdst)
        return fail("%s: invalid path", dst);
    HANDLE h = CreateFileW(wdst, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        free(wdst);
        win_set_errno(e);
        return fail("%s: %s", dst, strerror(errno));
    }
    int ok = 0;
    if (win_is_batch_name(dst)) {
        char win_target[PATH_MAX], win_dir[PATH_MAX];
        memcpy(win_target, target, tlen + 1);
        for (size_t i = 0; i < tlen; i++)
            if (win_target[i] == '/')
                win_target[i] = '\\';
        const char *slash = strrchr(win_target, '\\');
        size_t dlen = slash ? (size_t)(slash - win_target) : 0;
        if (dlen > 0 && dlen < sizeof win_dir) {
            memcpy(win_dir, win_target, dlen);
            win_dir[dlen] = 0;
            char body[PATH_MAX * 3 + 256];
            int n = snprintf(body, sizeof body,
                             "@echo off\r\n"
                             "@rem thorn-shim: %s\r\n"
                             "setlocal\r\n"
                             "set /p \"THORN_TARGET=\"<\"%s\" || exit /b 127\r\n"
                             "set \"THORN_TARGET=%s\\%%THORN_TARGET:/=\\%%\"\r\n"
                             "endlocal & call \"%%THORN_TARGET%%\" %%*\r\n"
                             "exit /b %%ERRORLEVEL%%\r\n",
                             target, win_target, win_dir);
            if (n > 0 && (size_t)n < sizeof body)
                ok = win_write_all(h, body, (size_t)n);
        }
    } else {
        size_t slen = (size_t)(shim_end - shim_start);
        BYTE trailer[12];
        trailer[0] = (BYTE)(tlen & 0xffu);
        trailer[1] = (BYTE)((tlen >> 8) & 0xffu);
        trailer[2] = (BYTE)((tlen >> 16) & 0xffu);
        trailer[3] = (BYTE)((tlen >> 24) & 0xffu);
        memcpy(trailer + 4, "THORNSHM", 8);
        ok = win_write_all(h, shim_start, slen) && win_write_all(h, target, tlen) &&
             win_write_all(h, trailer, sizeof trailer);
    }
    DWORD e = ok ? 0 : GetLastError();
    if (ok && !CloseHandle(h)) {
        e = GetLastError();
        ok = 0;
    } else if (!ok) {
        CloseHandle(h);
    }
    if (!ok) {
        DeleteFileW(wdst);
        free(wdst);
        return fail("writing shim %s: Win32 %lu", dst, (unsigned long)e);
    }
    free(wdst);
    return 0;
}

// Returns 1 when path is a Thorn shim targeting target, 0 when absent or
// owned by someone else, and -1 on an I/O error.
int thorn_shim_owned(const char *path, const char *target) {
    wchar_t *w = win_wide_path(path);
    if (!w)
        return fail("%s: invalid path", path);
    DWORD attr = GetFileAttributesW(w);
    if (attr == INVALID_FILE_ATTRIBUTES) {
        DWORD e = GetLastError();
        free(w);
        if (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND)
            return 0;
        return fail("cannot inspect %s: Win32 %lu", path, (unsigned long)e);
    }
    if (attr & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) {
        free(w);
        return 0;
    }
    HANDLE h = CreateFileW(w, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    DWORD open_err = h == INVALID_HANDLE_VALUE ? GetLastError() : 0;
    free(w);
    if (h == INVALID_HANDLE_VALUE) {
        if (open_err == ERROR_FILE_NOT_FOUND || open_err == ERROR_PATH_NOT_FOUND)
            return 0;
        return fail("cannot read %s: Win32 %lu", path, (unsigned long)open_err);
    }
    size_t tlen = strlen(target);
    int owned = 0;
    if (win_is_batch_name(path)) {
        static const char prefix[] = "@echo off\r\n@rem thorn-shim: ";
        size_t plen = sizeof prefix - 1;
        char buf[PATH_MAX + 64];
        size_t need = plen + tlen + 2;
        DWORD got = 0;
        if (need <= sizeof buf && ReadFile(h, buf, (DWORD)need, &got, NULL) && got == (DWORD)need &&
            memcmp(buf, prefix, plen) == 0 && memcmp(buf + plen, target, tlen) == 0 &&
            buf[plen + tlen] == '\r' && buf[plen + tlen + 1] == '\n')
            owned = 1;
    } else {
        LARGE_INTEGER size;
        BYTE mz[2] = {0};
        DWORD mz_got = 0;
        if (GetFileSizeEx(h, &size) && size.QuadPart >= (LONGLONG)(tlen + 12 + 64) &&
            ReadFile(h, mz, 2, &mz_got, NULL) && mz_got == 2 && mz[0] == 'M' && mz[1] == 'Z') {
            LARGE_INTEGER pos;
            pos.QuadPart = size.QuadPart - 12;
            BYTE trailer[12];
            DWORD got = 0;
            if (SetFilePointerEx(h, pos, NULL, FILE_BEGIN) && ReadFile(h, trailer, 12, &got, NULL) &&
                got == 12 && memcmp(trailer + 4, "THORNSHM", 8) == 0) {
                DWORD plen = (DWORD)trailer[0] | ((DWORD)trailer[1] << 8) | ((DWORD)trailer[2] << 16) |
                             ((DWORD)trailer[3] << 24);
                if (plen == tlen && plen < PATH_MAX) {
                    char buf[PATH_MAX];
                    pos.QuadPart = size.QuadPart - 12 - (LONGLONG)plen;
                    if (SetFilePointerEx(h, pos, NULL, FILE_BEGIN) && ReadFile(h, buf, plen, &got, NULL) &&
                        got == plen && memcmp(buf, target, tlen) == 0)
                        owned = 1;
                }
            }
        }
    }
    CloseHandle(h);
    return owned;
}

// On Windows, Casket's helper starts already inside the LPAC AppContainer and
// duplicates the caller's STD_OUTPUT_HANDLE and STD_ERROR_HANDLE. Redirect
// those handles to build.log around the serial casket.run call and restore them.
static HANDLE win_saved_out, win_saved_err, win_log_handle;
static int win_capturing;

int thorn_capture_begin(const char *path) {
    if (win_capturing)
        return fail("build log capture already active");
    fflush(NULL);
    wchar_t *w = win_wide_path(path);
    if (!w)
        return fail("invalid capture path: %s", path);
    HANDLE h = CreateFileW(w, FILE_APPEND_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                           OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    free(w);
    if (h == INVALID_HANDLE_VALUE)
        return fail("%s: Win32 %lu", path, (unsigned long)GetLastError());
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    HANDLE err = GetStdHandle(STD_ERROR_HANDLE);
    if (!SetStdHandle(STD_OUTPUT_HANDLE, h)) {
        DWORD e = GetLastError();
        CloseHandle(h);
        return fail("capturing build log: Win32 %lu", (unsigned long)e);
    }
    if (!SetStdHandle(STD_ERROR_HANDLE, h)) {
        DWORD e = GetLastError();
        SetStdHandle(STD_OUTPUT_HANDLE, out);
        CloseHandle(h);
        return fail("capturing build log: Win32 %lu", (unsigned long)e);
    }
    win_saved_out = out;
    win_saved_err = err;
    win_log_handle = h;
    win_capturing = 1;
    return 0;
}

void thorn_capture_end(void) {
    if (!win_capturing)
        return;
    fflush(NULL);
    SetStdHandle(STD_OUTPUT_HANDLE, win_saved_out);
    SetStdHandle(STD_ERROR_HANDLE, win_saved_err);
    CloseHandle(win_log_handle);
    win_log_handle = NULL;
    win_capturing = 0;
}
#endif

// Casket starts a fresh helper process with a private work tree. On POSIX only
// the helper's file descriptors change; on Windows the helper inherits the log
// handles set by thorn_capture_begin because it is already inside the LPAC.
int thorn_capture(const char *base) {
#ifdef _WIN32
    (void)base;
    return 0;
#else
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
#endif
}

const char *thorn_log_tail(const char *path) {
#ifdef _WIN32
    wchar_t *w = win_wide_path(path);
    int fd = -1;
    if (!w || _wsopen_s(&fd, w, _O_RDONLY | _O_BINARY | _O_NOINHERIT, _SH_DENYNO, 0) != 0)
        fd = -1;
    free(w);
    if (fd < 0) {
        fail("%s: %s", path, strerror(errno));
        return NULL;
    }
    long long end = _lseeki64(fd, 0, SEEK_END);
    size_t max = sizeof result - 1;
    long long start = end > (long long)max ? end - (long long)max : 0;
    if (_lseeki64(fd, start, SEEK_SET) < 0) {
        _close(fd);
        fail("reading %s", path);
        return NULL;
    }
    int n = _read(fd, result, (unsigned int)max);
    _close(fd);
    if (n <= 0) {
        fail(n ? "reading %s" : "empty log: %s", path);
        return NULL;
    }
    result[n] = 0;
    return result;
#else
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
#endif
}

#ifdef THORN_CLI
#include "cli.c"
#endif
