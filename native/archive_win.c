// Win32 filesystem walk for copy, merge, seal, remove and pack.
struct win_names {
    char **items;
    size_t len, cap;
};

static int win_name_cmp(const void *a, const void *b) {
    return strcmp(*(const char *const *)a, *(const char *const *)b);
}

static void win_names_free(struct win_names *n) {
    for (size_t i = 0; i < n->len; i++)
        free(n->items[i]);
    free(n->items);
    n->items = NULL;
    n->len = n->cap = 0;
}

static int win_names_push(struct win_names *n, char *name) {
    if (!name)
        return fail("out of memory");
    if (n->len == n->cap) {
        size_t cap = n->cap ? n->cap * 2 : 16;
        char **grown = (char **)realloc(n->items, cap * sizeof *grown);
        if (!grown) {
            free(name);
            return fail("out of memory");
        }
        n->items = grown;
        n->cap = cap;
    }
    n->items[n->len++] = name;
    return 0;
}

static int win_list_children(const char *path, struct win_names *names) {
    wchar_t *w = win_wide_path(path);
    if (!w) {
        errno = EINVAL;
        return fail("reading %s: invalid path", path);
    }
    size_t len = wcslen(w);
    wchar_t *pattern = (wchar_t *)malloc((len + 3) * sizeof *pattern);
    if (!pattern) {
        free(w);
        return fail("out of memory");
    }
    wmemcpy(pattern, w, len);
    pattern[len] = L'\\';
    pattern[len + 1] = L'*';
    pattern[len + 2] = 0;
    free(w);
    WIN32_FIND_DATAW find;
    HANDLE it = FindFirstFileW(pattern, &find);
    if (it == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        free(pattern);
        if (e == ERROR_FILE_NOT_FOUND)
            return 0;
        return fail("reading %s: Win32 %lu", path, (unsigned long)e);
    }
    int rc = 0;
    do {
        if (!wcscmp(find.cFileName, L".") || !wcscmp(find.cFileName, L".."))
            continue;
        char *name = win_utf8_dup(find.cFileName);
        if (!name || strchr(name, '/') || !strcmp(name, ".") || !strcmp(name, "..")) {
            free(name);
            rc = fail("invalid path component in %s", path);
            break;
        }
        if (win_names_push(names, name)) {
            rc = -1;
            break;
        }
    } while (FindNextFileW(it, &find));
    DWORD e = GetLastError();
    FindClose(it);
    free(pattern);
    if (!rc && e != ERROR_NO_MORE_FILES)
        rc = fail("reading %s: Win32 %lu", path, (unsigned long)e);
    if (rc) {
        win_names_free(names);
        return rc;
    }
    if (names->len > 1)
        qsort(names->items, names->len, sizeof names->items[0], win_name_cmp);
    return 0;
}

static int win_file_copy(const char *src, const char *dst) {
    wchar_t *s = win_wide_path(src), *d = win_wide_path(dst);
    if (!s || !d) {
        free(s);
        free(d);
        return fail("copy %s: invalid path", src);
    }
    HANDLE in = CreateFileW(s, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (in == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        free(s);
        free(d);
        return fail("copy %s: Win32 %lu", src, (unsigned long)e);
    }
    HANDLE out = CreateFileW(d, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    DWORD e = GetLastError();
    free(s);
    free(d);
    if (out == INVALID_HANDLE_VALUE) {
        CloseHandle(in);
        return fail("copy %s to %s: Win32 %lu", src, dst, (unsigned long)e);
    }
    char buf[65536];
    int rc = 0;
    for (;;) {
        DWORD got = 0;
        if (!ReadFile(in, buf, sizeof buf, &got, NULL)) {
            rc = fail("copy %s: Win32 %lu", src, (unsigned long)GetLastError());
            break;
        }
        if (!got)
            break;
        DWORD off = 0;
        while (off < got) {
            DWORD wrote = 0;
            if (!WriteFile(out, buf + off, got - off, &wrote, NULL)) {
                rc = fail("copy %s to %s: Win32 %lu", src, dst, (unsigned long)GetLastError());
                break;
            }
            off += wrote;
        }
        if (rc)
            break;
    }
    CloseHandle(in);
    if (!rc && !CloseHandle(out))
        rc = fail("copy %s to %s: Win32 %lu", src, dst, (unsigned long)GetLastError());
    else if (rc)
        CloseHandle(out);
    if (rc) {
        wchar_t *del = win_wide_path(dst);
        if (del) {
            DeleteFileW(del);
            free(del);
        }
    }
    return rc;
}

static int win_hardlink(const char *src, const char *dst) {
    wchar_t *s = win_wide_path(src), *d = win_wide_path(dst);
    if (!s || !d) {
        free(s);
        free(d);
        return fail("tool file conflict: %s", dst);
    }
    BOOL ok = CreateHardLinkW(d, s, NULL);
    DWORD e = GetLastError();
    free(s);
    free(d);
    return ok ? 0 : fail("tool file conflict: %s (Win32 %lu)", dst, (unsigned long)e);
}

static int win_walk_entry(const char *src, const char *dst, const char *rel, int op, struct archive *out) {
    DWORD attr = win_attrs_utf8(src);
    if (attr == INVALID_FILE_ATTRIBUTES) {
        DWORD e = GetLastError();
        return fail("reading %s: Win32 %lu", src, (unsigned long)e);
    }
    int sym = 0;
    char target[PATH_MAX];
    if (attr & FILE_ATTRIBUTE_REPARSE_POINT) {
        if (win_readlink_utf8(src, target, sizeof target) < 0)
            return fail("readlink %s: %s", src, strerror(errno));
        sym = 1;
    }
    int dir = !sym && (attr & FILE_ATTRIBUTE_DIRECTORY) != 0;
    if (op == SEAL) {
        return 0;
    }
    if (op == REMOVE) {
        if (dir) {
            struct win_names names = {0};
            if (win_list_children(src, &names))
                return -1;
            int rc = 0;
            for (size_t i = 0; i < names.len && !rc; i++) {
                char child[PATH_MAX];
                if (snprintf(child, sizeof child, "%s/%s", src, names.items[i]) >= (int)sizeof child) {
                    rc = fail("path too long");
                    break;
                }
                rc = win_walk_entry(child, "", "", REMOVE, out);
            }
            win_names_free(&names);
            if (rc)
                return rc;
        }
        wchar_t *w = win_wide_path(src);
        if (!w)
            return fail("remove %s: invalid path", src);
        if (!sym && (attr & FILE_ATTRIBUTE_READONLY))
            SetFileAttributesW(w, attr & ~FILE_ATTRIBUTE_READONLY);
        BOOL ok = (attr & FILE_ATTRIBUTE_DIRECTORY) != 0 ? RemoveDirectoryW(w) : DeleteFileW(w);
        DWORD e = GetLastError();
        free(w);
        return ok ? 0 : fail("remove %s: Win32 %lu", src, (unsigned long)e);
    }
    if (op == PACK) {
        if (*rel) {
            struct archive_entry *e = archive_entry_new();
            archive_entry_set_pathname(e, rel);
            archive_entry_set_filetype(e, dir ? AE_IFDIR : sym ? AE_IFLNK : AE_IFREG);
            archive_entry_set_perm(e, sym ? 0777 : dir ? 0755 : 0644);
            archive_entry_set_mtime(e, 0, 0);
            if (sym) {
                archive_entry_set_symlink(e, target);
            } else if (dir) {
                archive_entry_set_size(e, 0);
            } else {
                wchar_t *w = win_wide_path(src);
                WIN32_FILE_ATTRIBUTE_DATA data;
                if (!w || !GetFileAttributesExW(w, GetFileExInfoStandard, &data)) {
                    DWORD err = GetLastError();
                    free(w);
                    archive_entry_free(e);
                    return fail("stat %s: Win32 %lu", src, (unsigned long)err);
                }
                free(w);
                unsigned long long size = ((unsigned long long)data.nFileSizeHigh << 32) | data.nFileSizeLow;
                archive_entry_set_size(e, (la_int64_t)size);
            }
            if (archive_write_header(out, e) != ARCHIVE_OK) {
                int rc = fail("packing %s: %s", src, archive_error_string(out));
                archive_entry_free(e);
                return rc;
            }
            archive_entry_free(e);
            if (!sym && !dir) {
                wchar_t *w = win_wide_path(src);
                FILE *f = w ? _wfopen(w, L"rb") : NULL;
                free(w);
                if (!f)
                    return fail("reading %s", src);
                char buf[65536];
                size_t n;
                while ((n = fread(buf, 1, sizeof buf, f)))
                    if (archive_write_data(out, buf, n) != (la_ssize_t)n) {
                        fclose(f);
                        return fail("writing archive");
                    }
                if (ferror(f)) {
                    fclose(f);
                    return fail("reading %s", src);
                }
                fclose(f);
            }
        }
        if (dir) {
            struct win_names names = {0};
            if (win_list_children(src, &names))
                return -1;
            int rc = 0;
            for (size_t i = 0; i < names.len && !rc; i++) {
                char child_src[PATH_MAX], child_rel[PATH_MAX];
                int n1 = snprintf(child_src, sizeof child_src, "%s/%s", src, names.items[i]);
                int n2 = *rel ? snprintf(child_rel, sizeof child_rel, "%s/%s", rel, names.items[i])
                              : snprintf(child_rel, sizeof child_rel, "%s", names.items[i]);
                if (n1 >= (int)sizeof child_src || n2 >= (int)sizeof child_rel) {
                    rc = fail("path too long");
                    break;
                }
                rc = win_walk_entry(child_src, dst, child_rel, op, out);
            }
            win_names_free(&names);
            return rc;
        }
        return 0;
    }
    if (op == COPY && !strcmp(rel, ".git"))
        return 0;
    char to[PATH_MAX];
    if (*rel) {
        if (snprintf(to, sizeof to, "%s/%s", dst, rel) >= (int)sizeof to)
            return fail("path too long");
    } else {
        if (strlen(dst) + 1 > sizeof to)
            return fail("path too long");
        strcpy(to, dst);
    }
    if (dir) {
        if (win_mkdir_utf8(to) && (errno != EEXIST || !win_is_dir(to)))
            return fail("directory conflict: %s", to);
        struct win_names names = {0};
        if (win_list_children(src, &names))
            return -1;
        int rc = 0;
        for (size_t i = 0; i < names.len && !rc; i++) {
            char child_src[PATH_MAX], child_rel[PATH_MAX];
            int n1 = snprintf(child_src, sizeof child_src, "%s/%s", src, names.items[i]);
            int n2 = *rel ? snprintf(child_rel, sizeof child_rel, "%s/%s", rel, names.items[i])
                          : snprintf(child_rel, sizeof child_rel, "%s", names.items[i]);
            if (n1 >= (int)sizeof child_src || n2 >= (int)sizeof child_rel) {
                rc = fail("path too long");
                break;
            }
            rc = win_walk_entry(child_src, dst, child_rel, op, out);
        }
        win_names_free(&names);
        return rc;
    }
    if (sym) {
        if (win_symlink_utf8(target, to))
            return fail("symlink %s: %s", to, strerror(errno));
        return 0;
    }
    if (op == MERGE)
        return win_hardlink(src, to);
    return win_file_copy(src, to);
}

static int walk(const char *src, const char *dst, int op, struct archive *out) {
    return win_walk_entry(src, dst, "", op, out);
}
