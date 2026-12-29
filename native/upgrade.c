// Included by host.c. Only a direct install in a private, user-owned root may swap.
int thorn_upgrade_lock(const char *root) {
    const char *exe = thorn_self();
    if (!exe) return fail("cannot locate Thorn executable");
#ifdef _WIN32
    char receipt[PATH_MAX], binary[PATH_MAX];
    if (snprintf(receipt, sizeof receipt, "%s/install.json", root) >= (int)sizeof receipt ||
        snprintf(binary, sizeof binary, "%s/thorn.exe", root) >= (int)sizeof binary)
        return fail("unsafe or busy Thorn installation: %s", root);
    DWORD root_attr = win_attrs_utf8(root);
    DWORD self_attr = win_attrs_utf8(exe);
    DWORD bin_attr = win_attrs_utf8(binary);
    DWORD rec_attr = win_attrs_utf8(receipt);
    if (root_attr == INVALID_FILE_ATTRIBUTES || !(root_attr & FILE_ATTRIBUTE_DIRECTORY) ||
        (root_attr & FILE_ATTRIBUTE_REPARSE_POINT) ||
        self_attr == INVALID_FILE_ATTRIBUTES || (self_attr & FILE_ATTRIBUTE_DIRECTORY) ||
        bin_attr == INVALID_FILE_ATTRIBUTES || (bin_attr & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) ||
        rec_attr == INVALID_FILE_ATTRIBUTES || (rec_attr & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)))
        return fail("unsafe or busy Thorn installation: %s", root);
    wchar_t *wexe = win_wide_path(exe), *wbin = win_wide_path(binary);
    HANDLE he = wexe ? CreateFileW(wexe, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                   NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL) : INVALID_HANDLE_VALUE;
    HANDLE hb = wbin ? CreateFileW(wbin, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                   NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL) : INVALID_HANDLE_VALUE;
    free(wexe);
    free(wbin);
    FILE_BASIC_INFO bb;
    FILE_ID_INFO ie, ib;
    FILE_ID_128 zero_id;
    memset(&zero_id, 0, sizeof zero_id);
    int same = he != INVALID_HANDLE_VALUE && hb != INVALID_HANDLE_VALUE &&
               GetFileInformationByHandleEx(hb, FileBasicInfo, &bb, sizeof bb) &&
               (bb.FileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) == 0 &&
               GetFileInformationByHandleEx(he, FileIdInfo, &ie, sizeof ie) &&
               GetFileInformationByHandleEx(hb, FileIdInfo, &ib, sizeof ib) &&
               memcmp(&ie.FileId, &zero_id, sizeof zero_id) != 0 &&
               ie.VolumeSerialNumber == ib.VolumeSerialNumber &&
               memcmp(&ie.FileId, &ib.FileId, sizeof ie.FileId) == 0;
    if (he != INVALID_HANDLE_VALUE) CloseHandle(he);
    if (hb != INVALID_HANDLE_VALUE) CloseHandle(hb);
    if (!same)
        return fail("unsafe or busy Thorn installation: %s", root);
    wchar_t *w = win_wide_path(receipt);
    int fd = -1;
    if (!w || _wsopen_s(&fd, w, _O_RDWR | _O_BINARY | _O_NOINHERIT, _SH_DENYNO, _S_IREAD | _S_IWRITE) != 0)
        fd = -1;
    free(w);
    if (fd < 0)
        return fail("unsafe or busy Thorn installation: %s", root);
    HANDLE h = (HANDLE)_get_osfhandle(fd);
    // Lock a sentinel byte past EOF: Windows byte-range locks are mandatory and
    // locking byte 0 would block reading install.json through another handle.
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    ov.OffsetHigh = 0x7fffffffu;
    if (h == INVALID_HANDLE_VALUE || !LockFileEx(h, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &ov)) {
        if (fd >= 0) _close(fd);
        return fail("unsafe or busy Thorn installation: %s", root);
    }
    return fd;
#else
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
#endif
}

// scripts/release checks that a binary was built from the tagged commit.
#if defined(__APPLE__) || defined(_WIN32)
__attribute__((used))
#else
__attribute__((used, retain))
#endif
// Leading NUL keeps strings(1) from merging this marker with a preceding
// non-NUL-terminated .rdata constant (observed with lld-link on Windows).
const char thorn_commit[] = "\0thorn-commit:" THORN_COMMIT;
#ifdef _WIN32
#pragma comment(linker, "/include:thorn_commit")
#endif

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
// The embedded CA bundle avoids unpacking the runtime.
int thorn_release_get(const char *url, const char *dst, uint64_t limit, uint64_t timeout) {
    struct curl_blob blob = {0};
    int rc = release_ca(&blob) ? -1 : get(url, dst, NULL, &blob, "thorn/stable/" THORN_VERSION, limit, (long)timeout, 0, 3);
    free(blob.data);
    return rc;
}
