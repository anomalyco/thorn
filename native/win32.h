// Win32 helpers shared by host.c and the C sources it includes.
#ifndef THORN_WIN32_H
#define THORN_WIN32_H

#ifndef PATH_MAX
#define PATH_MAX 4096
#endif
#ifndef SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE
#define SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE 0x2
#endif
#ifndef IO_REPARSE_TAG_SYMLINK
#define IO_REPARSE_TAG_SYMLINK 0xA000000CL
#endif
#ifndef IO_REPARSE_TAG_MOUNT_POINT
#define IO_REPARSE_TAG_MOUNT_POINT 0xA0000003L
#endif

static wchar_t *win_wide(const char *s) {
    if (!s)
        return NULL;
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    if (n <= 0)
        n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    if (n <= 0)
        return NULL;
    wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof *w);
    if (!w)
        return NULL;
    if (!MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n)) {
        free(w);
        return NULL;
    }
    return w;
}

static wchar_t *win_wide_path(const char *s) {
    wchar_t *w = win_wide(s);
    if (!w)
        return NULL;
    size_t n = wcslen(w);
    int drive = n >= 3 && ((w[0] >= L'a' && w[0] <= L'z') || (w[0] >= L'A' && w[0] <= L'Z')) &&
                w[1] == L':' && (w[2] == L'\\' || w[2] == L'/');
    if (drive && (n >= 248 || wcschr(w, L'/') != NULL)) {
        for (size_t i = 0; i < n; i++)
            if (w[i] == L'/')
                w[i] = L'\\';
        if (n >= 248) {
            wchar_t *p = (wchar_t *)malloc((n + 5) * sizeof *p);
            if (!p) {
                free(w);
                return NULL;
            }
            wmemcpy(p, L"\\\\?\\", 4);
            wmemcpy(p + 4, w, n + 1);
            free(w);
            return p;
        }
    }
    return w;
}

static char *win_utf8_dup(const wchar_t *w) {
    if (!w)
        return NULL;
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    if (n <= 0)
        return NULL;
    char *s = (char *)malloc((size_t)n);
    if (!s)
        return NULL;
    if (!WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, NULL, NULL)) {
        free(s);
        return NULL;
    }
    return s;
}

static void win_slash_inplace(char *s) {
    for (; s && *s; s++)
        if (*s == '\\')
            *s = '/';
}

static char *win_strndup(const char *s, size_t n) {
    char *p = (char *)malloc(n + 1);
    if (!p)
        return NULL;
    memcpy(p, s, n);
    p[n] = 0;
    return p;
}

#ifdef _WIN32
static void win_set_errno(DWORD e) {
    switch (e) {
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
    case ERROR_INVALID_NAME:
        errno = ENOENT;
        break;
    case ERROR_ACCESS_DENIED:
        errno = EACCES;
        break;
    case ERROR_ALREADY_EXISTS:
    case ERROR_FILE_EXISTS:
        errno = EEXIST;
        break;
    case ERROR_DIR_NOT_EMPTY:
        errno = ENOTEMPTY;
        break;
    case ERROR_DIRECTORY:
        errno = ENOTDIR;
        break;
    case ERROR_NOT_SAME_DEVICE:
        errno = EXDEV;
        break;
    case ERROR_DISK_FULL:
        errno = ENOSPC;
        break;
    default:
        errno = EIO;
        break;
    }
}

static int win_unlink_utf8(const char *path) {
    wchar_t *w = win_wide_path(path);
    if (!w) {
        errno = EINVAL;
        return -1;
    }
    int rc = DeleteFileW(w) ? 0 : -1;
    if (rc)
        win_set_errno(GetLastError());
    free(w);
    return rc;
}

static int win_mkdir_utf8(const char *path) {
    wchar_t *w = win_wide_path(path);
    if (!w) {
        errno = EINVAL;
        return -1;
    }
    int rc = CreateDirectoryW(w, NULL) ? 0 : -1;
    if (rc)
        win_set_errno(GetLastError());
    free(w);
    return rc;
}

static DWORD win_attrs_utf8(const char *path) {
    wchar_t *w = win_wide_path(path);
    if (!w)
        return INVALID_FILE_ATTRIBUTES;
    DWORD a = GetFileAttributesW(w);
    free(w);
    return a;
}

static int win_is_dir(const char *path) {
    DWORD a = win_attrs_utf8(path);
    return a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY) != 0 &&
           (a & FILE_ATTRIBUTE_REPARSE_POINT) == 0;
}

// Create an NTFS directory junction so directory links work without Developer
// Mode or administrator privileges. Target must be a local drive path.
static int win_junction_wide(const wchar_t *target, const wchar_t *link) {
    const wchar_t *clean = target;
    if (wcsncmp(clean, L"\\\\?\\", 4) == 0)
        clean += 4;
    wchar_t full[PATH_MAX * 2];
    DWORD fn = GetFullPathNameW(clean, PATH_MAX * 2, full, NULL);
    if (fn < 3 || fn >= PATH_MAX * 2 || full[1] != L':' || full[2] != L'\\') {
        errno = EINVAL;
        return -1;
    }
    size_t prt_bytes = (size_t)fn * sizeof(wchar_t);
    size_t sub_bytes = (4 + (size_t)fn) * sizeof(wchar_t);
    size_t data_len = 8 + sub_bytes + sizeof(wchar_t) + prt_bytes + sizeof(wchar_t);
    if (8 + data_len > 16384) {
        errno = ENAMETOOLONG;
        return -1;
    }
    BYTE *buf = (BYTE *)calloc(1, 8 + data_len);
    if (!buf) {
        errno = ENOMEM;
        return -1;
    }
    DWORD tag = IO_REPARSE_TAG_MOUNT_POINT;
    USHORT rlen = (USHORT)data_len;
    USHORT sub_off = 0, sub_len = (USHORT)sub_bytes;
    USHORT prt_off = (USHORT)(sub_bytes + sizeof(wchar_t)), prt_len = (USHORT)prt_bytes;
    memcpy(buf, &tag, 4);
    memcpy(buf + 4, &rlen, 2);
    memcpy(buf + 8, &sub_off, 2);
    memcpy(buf + 10, &sub_len, 2);
    memcpy(buf + 12, &prt_off, 2);
    memcpy(buf + 14, &prt_len, 2);
    memcpy(buf + 16, L"\\??\\", 4 * sizeof(wchar_t));
    memcpy(buf + 16 + 4 * sizeof(wchar_t), full, prt_bytes);
    memcpy(buf + 16 + prt_off, full, prt_bytes);
    if (!CreateDirectoryW(link, NULL)) {
        DWORD e = GetLastError();
        free(buf);
        win_set_errno(e);
        return -1;
    }
    HANDLE h = CreateFileW(link, GENERIC_WRITE, 0, NULL, OPEN_EXISTING,
                           FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        RemoveDirectoryW(link);
        free(buf);
        win_set_errno(e);
        return -1;
    }
    DWORD out = 0;
    BOOL ok = DeviceIoControl(h, FSCTL_SET_REPARSE_POINT, buf, (DWORD)(8 + data_len), NULL, 0, &out, NULL);
    DWORD e = ok ? 0 : GetLastError();
    CloseHandle(h);
    free(buf);
    if (!ok) {
        RemoveDirectoryW(link);
        win_set_errno(e);
        return -1;
    }
    return 0;
}

static int win_readlink_utf8(const char *path, char *out, size_t cap) {
    if (cap == 0) {
        errno = EINVAL;
        return -1;
    }
    wchar_t *w = win_wide_path(path);
    if (!w) {
        errno = EINVAL;
        return -1;
    }
    HANDLE h = CreateFileW(w, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                           OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    free(w);
    if (h == INVALID_HANDLE_VALUE) {
        win_set_errno(GetLastError());
        return -1;
    }
    union {
        BYTE raw[16384];
        ULONGLONG align;
    } data;
    memset(&data, 0, sizeof data);
    DWORD got = 0;
    BOOL ok = DeviceIoControl(h, FSCTL_GET_REPARSE_POINT, NULL, 0, data.raw, sizeof data.raw, &got, NULL);
    DWORD gle = ok ? 0 : GetLastError();
    CloseHandle(h);
    if (!ok) {
        errno = gle == ERROR_NOT_A_REPARSE_POINT ? EINVAL : EIO;
        if (gle == ERROR_NOT_A_REPARSE_POINT)
            return -1;
        win_set_errno(gle);
        return -1;
    }
    if (got < 16) {
        errno = EINVAL;
        return -1;
    }
    DWORD tag = *(DWORD *)data.raw;
    size_t path_base = tag == IO_REPARSE_TAG_SYMLINK ? 20u : tag == IO_REPARSE_TAG_MOUNT_POINT ? 16u : 0u;
    if (!path_base || got < path_base) {
        errno = EINVAL;
        return -1;
    }
    USHORT sub_off = *(USHORT *)(data.raw + 8);
    USHORT sub_len = *(USHORT *)(data.raw + 10);
    USHORT prt_off = *(USHORT *)(data.raw + 12);
    USHORT prt_len = *(USHORT *)(data.raw + 14);
    size_t off = prt_len ? prt_off : sub_off;
    size_t len = prt_len ? prt_len : sub_len;
    if ((off | len) & 1u || off > got - path_base || len > got - path_base - off) {
        errno = EINVAL;
        return -1;
    }
    size_t units = len / 2;
    wchar_t stack[1024];
    wchar_t *tmp = units + 1 <= 1024 ? stack : (wchar_t *)malloc((units + 1) * sizeof *tmp);
    if (!tmp) {
        errno = ENOMEM;
        return -1;
    }
    memcpy(tmp, data.raw + path_base + off, units * 2);
    tmp[units] = 0;
    char *utf = win_utf8_dup(tmp);
    if (tmp != stack)
        free(tmp);
    if (!utf) {
        errno = EINVAL;
        return -1;
    }
    const char *target = utf;
    if (strncmp(target, "\\\\?\\", 4) == 0 || strncmp(target, "\\??\\", 4) == 0) {
        const char *p = target + 4;
        if (strlen(p) >= 3 && ((p[0] >= 'A' && p[0] <= 'Z') || (p[0] >= 'a' && p[0] <= 'z')) && p[1] == ':' &&
            (p[2] == '\\' || p[2] == '/'))
            target = p;
        else if (strncmp(p, "UNC\\", 4) == 0) {
            size_t n = strlen(p + 4);
            if (n + 3 > cap) {
                free(utf);
                errno = ENAMETOOLONG;
                return -1;
            }
            out[0] = '\\';
            out[1] = '\\';
            memcpy(out + 2, p + 4, n + 1);
            win_slash_inplace(out);
            free(utf);
            return (int)strlen(out);
        }
    }
    size_t n = strlen(target);
    if (n + 1 > cap) {
        free(utf);
        errno = ENAMETOOLONG;
        return -1;
    }
    memcpy(out, target, n + 1);
    win_slash_inplace(out);
    free(utf);
    return (int)n;
}

static int win_symlink_utf8(const char *target, const char *link) {
    wchar_t *tw = win_wide(target);
    wchar_t *lw = win_wide_path(link);
    if (!tw || !lw) {
        free(tw);
        free(lw);
        errno = EINVAL;
        return -1;
    }
    int is_dir = 0;
    wchar_t resolved[PATH_MAX * 2];
    if ((target[0] == '/' || target[0] == '\\') ||
        (strlen(target) >= 2 && target[1] == ':') ||
        (target[0] != '\\' && target[0] != '/' && wcslen(lw) > 0)) {
        if (target[0] == '/' || target[0] == '\\' ||
            (strlen(target) >= 2 && target[1] == ':')) {
            wcsncpy(resolved, tw, PATH_MAX * 2 - 1);
            resolved[PATH_MAX * 2 - 1] = 0;
        } else {
            wchar_t base[PATH_MAX * 2];
            wcsncpy(base, lw, PATH_MAX * 2 - 1);
            base[PATH_MAX * 2 - 1] = 0;
            wchar_t *slash = wcsrchr(base, L'\\');
            if (!slash)
                slash = wcsrchr(base, L'/');
            if (slash) {
                *slash = 0;
                _snwprintf(resolved, PATH_MAX * 2, L"%ls\\%ls", base, tw);
                resolved[PATH_MAX * 2 - 1] = 0;
            } else {
                wcsncpy(resolved, tw, PATH_MAX * 2 - 1);
                resolved[PATH_MAX * 2 - 1] = 0;
            }
        }
        for (wchar_t *p = resolved; *p; p++)
            if (*p == L'/')
                *p = L'\\';
        DWORD a = GetFileAttributesW(resolved);
        if (a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY))
            is_dir = 1;
    }
    for (wchar_t *p = tw; *p; p++)
        if (*p == L'/')
            *p = L'\\';
    int abs_drive = strlen(target) >= 3 &&
                    ((target[0] >= 'a' && target[0] <= 'z') || (target[0] >= 'A' && target[0] <= 'Z')) &&
                    target[1] == ':' && (target[2] == '/' || target[2] == '\\');
    if (is_dir && abs_drive) {
        int rc = win_junction_wide(resolved, lw);
        free(tw);
        free(lw);
        return rc;
    }
    DWORD flags = (is_dir ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0) | SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE;
    int ok = CreateSymbolicLinkW(lw, tw, flags) != 0;
    DWORD err = ok ? 0 : GetLastError();
    if (!ok && err == ERROR_INVALID_PARAMETER) {
        ok = CreateSymbolicLinkW(lw, tw, is_dir ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0) != 0;
        err = ok ? 0 : GetLastError();
    }
    if (!ok && is_dir && err == ERROR_PRIVILEGE_NOT_HELD) {
        int rc = win_junction_wide(resolved, lw);
        free(tw);
        free(lw);
        return rc;
    }
    if (!ok)
        win_set_errno(err);
    free(tw);
    free(lw);
    return ok ? 0 : -1;
}
#endif

#endif
