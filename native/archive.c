// Use libarchive in process. Archive inputs never select an external filter or program.
static struct archive *reader(void) {
    struct archive *a = archive_read_new();
    archive_read_support_format_tar(a);
    archive_read_support_format_zip(a);
    archive_read_support_format_ar(a);
    archive_read_support_filter_gzip(a);
    archive_read_support_filter_bzip2(a);
    archive_read_support_filter_xz(a);
    archive_read_support_filter_zstd(a);
    return a;
}
static int safe(const char *p) {
#ifdef _WIN32
    if (strchr(p, '\\') || strchr(p, ':'))
        return 0;
#endif
    return *p != '/' && !strchr(p, '\n') && !strchr(p, '\r') && strcmp(p, "..") && strncmp(p, "../", 3) &&
           !strstr(p, "/../") && !(strlen(p) >= 3 && !strcmp(p + strlen(p) - 3, "/.."));
}
// Debian bootstrap archives hold an inner data.tar.*. Fold usr/{bin,lib} and
// {bin,lib} into one prefix, excluding configuration, docs and install scripts.
enum { UNPACK_PLAIN, UNPACK_STRIP, UNPACK_PREFIX, UNPACK_DEB };
static const char *member(const char *p, int mode, const char *prefix) {
    while (!strncmp(p, "./", 2))
        p += 2;
    if (mode == UNPACK_DEB) {
        if (!strncmp(p, "usr/", 4))
            p += 4;
        if (!strncmp(p, "bin/", 4) || !strncmp(p, "lib/", 4) || !strncmp(p, "lib64/", 6) ||
            !strncmp(p, "include/", 8) ||
            (!strncmp(p, "share/", 6) && strncmp(p, "share/doc/", 10) && strncmp(p, "share/man/", 10) &&
             strncmp(p, "share/locale/", 13)))
            return p;
        return NULL;
    }
    if (mode == UNPACK_STRIP) {
        const char *slash = strchr(p, '/');
        return slash ? slash + 1 : NULL;
    }
    if (mode == UNPACK_PLAIN)
        return p;
    size_t len = strlen(prefix);
    return !strncmp(p, prefix, len) && p[len] == '/' ? p + len + 1 : NULL;
}
// Extracted paths of one archive. A path may repeat only as a directory.
struct seen {
    char **keys;
    size_t cap, len;
};
static size_t seen_slot(struct seen *s, const char *key) {
    size_t h = 14695981039346656037ULL;
    for (const char *p = key + 1; *p; p++)
        h = (h ^ (unsigned char)*p) * 1099511628211ULL;
    for (h &= s->cap - 1; s->keys[h] && strcmp(s->keys[h] + 1, key + 1); h = (h + 1) & (s->cap - 1))
        ;
    return h;
}
static int seen_add(struct seen *s, const char *rel, int dir) {
    if (s->len * 2 >= s->cap) {
        struct seen grown = {calloc(s->cap ? s->cap * 2 : 1024, sizeof(char *)), s->cap ? s->cap * 2 : 1024, s->len};
        if (!grown.keys)
            return fail("out of memory");
        for (size_t i = 0; i < s->cap; i++)
            if (s->keys[i])
                grown.keys[seen_slot(&grown, s->keys[i])] = s->keys[i];
        free(s->keys);
        *s = grown;
    }
    char key[PATH_MAX];
    size_t n = strlen(rel);
    while (n > 1 && rel[n - 1] == '/')
        n--;
    snprintf(key, sizeof key, "%c%.*s", dir ? 'd' : 'f', (int)n, rel);
    size_t slot = seen_slot(s, key);
    if (s->keys[slot])
        return dir && s->keys[slot][0] == 'd' ? 0 : fail("duplicate archive entry: %s", key + 1);
    if (!(s->keys[slot] = strdup(key)))
        return fail("out of memory");
    s->len++;
    return 0;
}
static int extract(struct archive *a, const char *dest, int mode, const char *prefix, struct seen *seen, char **top) {
    struct archive_entry *e;
    int rc, count = 0;
    while ((rc = archive_read_next_header(a, &e)) == ARCHIVE_OK) {
        const char *name = archive_entry_pathname(e);
        if (!safe(name))
            return fail("invalid archive path: %s", name);
        const char *rel = member(name, mode, prefix);
        if (!rel || !*rel || !strcmp(rel, "."))
            continue;
        if (!safe(rel))
            return fail("invalid archive path");
        mode_t type = archive_entry_filetype(e);
        if (type != AE_IFREG && type != AE_IFDIR && type != AE_IFLNK && !archive_entry_hardlink(e))
            return fail("unsupported entry: %s", name);
        if (mode == UNPACK_STRIP) {
            const char *p = name;
            while (!strncmp(p, "./", 2))
                p += 2;
            size_t n = strcspn(p, "/");
            if (!*top && !(*top = strndup(p, n)))
                return fail("out of memory");
            if (strlen(*top) != n || strncmp(*top, p, n))
                return fail("archive has more than one top-level directory: %s and %.*s", *top, (int)n, p);
        }
        if (seen_add(seen, rel, type == AE_IFDIR))
            return -1;
        char file[PATH_MAX];
        if (snprintf(file, sizeof file, "%s/%s", dest, rel) >= (int)sizeof file)
            return fail("archive path too long");
        if (archive_entry_hardlink(e)) {
            const char *link = member(archive_entry_hardlink(e), mode, prefix);
            char target[PATH_MAX];
            if (!link || !safe(link) ||
                snprintf(target, sizeof target, "%s/%s", dest, link) >= (int)sizeof target)
                return fail("invalid hardlink");
            archive_entry_set_hardlink(e, target);
        }
        archive_entry_set_pathname(e, file);
        mode_t perm = archive_entry_perm(e) & 0777;
        if (mode != UNPACK_PLAIN)
            perm = type == AE_IFDIR ? 0755 : (perm & 0111 ? 0755 : 0644);
        archive_entry_set_perm(e, perm);
        if (archive_read_extract(a, e,
                                 ARCHIVE_EXTRACT_SECURE_SYMLINKS | ARCHIVE_EXTRACT_SECURE_NODOTDOT |
                                     ARCHIVE_EXTRACT_PERM | ARCHIVE_EXTRACT_NO_OVERWRITE) != ARCHIVE_OK)
            return fail("extracting %s: %s", file, archive_error_string(a));
        count++;
    }
    if (rc != ARCHIVE_EOF)
        return fail("reading archive: %s", archive_error_string(a));
    if (!count && mode == UNPACK_PREFIX)
        return fail("archive has no entries under %s", prefix);
    if (!count && mode != UNPACK_PLAIN)
        return fail("archive has no entries");
    return 0;
}
static int unpack(struct archive *a, const char *dest, int mode, const char *prefix) {
    struct seen seen = {0};
    char *top = NULL;
    int rc = extract(a, dest, mode, prefix, &seen, &top);
    for (size_t i = 0; i < seen.cap; i++)
        free(seen.keys[i]);
    free(seen.keys);
    free(top);
    return rc;
}
// Stream a .deb's data.tar.* straight out of the outer ar archive.
struct inner {
    struct archive *outer;
    char buf[65536];
};
static la_ssize_t inner_read(struct archive *a, void *ctx, const void **buf) {
    struct inner *in = ctx;
    la_ssize_t n = archive_read_data(in->outer, in->buf, sizeof in->buf);
    if (n < 0)
        archive_set_error(a, EIO, "%s", archive_error_string(in->outer));
    *buf = in->buf;
    return n;
}
static int unpack_deb(struct archive *a, const char *path, const char *dest) {
    struct archive_entry *e;
    int rc;
    while ((rc = archive_read_next_header(a, &e)) == ARCHIVE_OK) {
        if (strncmp(archive_entry_pathname(e), "data.tar", 8))
            continue;
        struct inner *in = malloc(sizeof *in);
        if (!in)
            return fail("out of memory");
        in->outer = a;
        struct archive *data = reader();
        rc = archive_read_open(data, in, NULL, inner_read, NULL) != ARCHIVE_OK
                 ? fail("opening data archive in %s: %s", path, archive_error_string(data))
                 : unpack(data, dest, UNPACK_DEB, "");
        archive_read_free(data);
        free(in);
        return rc;
    }
    return rc == ARCHIVE_EOF ? fail("no data archive in %s", path) : fail("reading %s: %s", path, archive_error_string(a));
}
int thorn_unpack(const char *path, const char *dest, int mode, const char *prefix) {
    if (mode < UNPACK_PLAIN || mode > UNPACK_DEB || (mode == UNPACK_PREFIX) != !!*prefix)
        return fail("invalid unpack mode");
    struct archive *a = reader();
    int rc = archive_read_open_filename(a, path, 65536) != ARCHIVE_OK
                 ? fail("opening %s: %s", path, archive_error_string(a))
             : mode == UNPACK_DEB ? unpack_deb(a, path, dest)
                                  : unpack(a, dest, mode, prefix);
    archive_read_free(a);
    return rc;
}
int thorn_unpack_runtime(const char *dest) {
    struct archive *a = reader();
    int rc = archive_read_open_memory(a, runtime_start, runtime_end - runtime_start) != ARCHIVE_OK
                 ? fail("opening embedded runtime: %s", archive_error_string(a))
                 : unpack(a, dest, UNPACK_PLAIN, "");
    archive_read_free(a);
    return rc;
}
#ifdef _WIN32
enum { COPY, MERGE, SEAL, REMOVE, PACK };
#include "archive_win.c"
#else
static int order(const FTSENT **a, const FTSENT **b) { return strcmp((*a)->fts_name, (*b)->fts_name); }
static int file_copy(const char *src, const char *dst, int mode) {
    int in = open(src, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (in < 0)
        return fail("copy %s: %s", src, strerror(errno));
    int out = open(dst, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode), err = out < 0 ? errno : 0;
    char buf[65536];
    while (!err) {
        ssize_t n = read(in, buf, sizeof buf);
        if (!n)
            break;
        if (n < 0 && errno != EINTR)
            err = errno;
        for (ssize_t off = 0, w; n > 0 && off < n && !err; off += w)
            if ((w = write(out, buf + off, n - off)) < 0) {
                if (errno != EINTR)
                    err = errno;
                w = 0;
            }
    }
    close(in);
    if (out >= 0 && close(out) && !err)
        err = errno;
    return err ? fail("copy %s to %s: %s", src, dst, strerror(err)) : 0;
}
// One physical walk for copying, composing a tool prefix, sealing and deleting.
// Do not follow symlinks, including at collisions when joining two tool trees.
enum { COPY, MERGE, SEAL, REMOVE, PACK };
static int walk(const char *src, const char *dst, int op, struct archive *out) {
    char *paths[] = {(char *)src, NULL};
    FTS *tree = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, order);
    if (!tree)
        return fail("%s: %s", src, strerror(errno));
    int rc = 0;
    size_t len = strlen(src);
    FTSENT *p;
    while ((p = fts_read(tree))) {
        const char *path = p->fts_path, *rel = path + len;
        if (*rel == '/')
            rel++;
        char to[PATH_MAX], target[PATH_MAX];
        if (p->fts_info == FTS_ERR || p->fts_info == FTS_DNR || p->fts_info == FTS_NS) {
            rc = fail("reading %s: %s", path, strerror(p->fts_errno));
            break;
        }
        if (op == REMOVE) {
            if (p->fts_info == FTS_D)
                chmod(path, 0700);
            else if (remove(path)) {
                rc = fail("remove %s: %s", path, strerror(errno));
                break;
            }
            continue;
        }
        if (p->fts_info == FTS_DP)
            continue;
        if (op == COPY && !strcmp(rel, ".git")) {
            fts_set(tree, p, FTS_SKIP);
            continue;
        }
        int dir = p->fts_info == FTS_D, sym = p->fts_info == FTS_SL || p->fts_info == FTS_SLNONE;
        if (!dir && !sym && p->fts_info != FTS_F) {
            rc = fail("not a regular file: %s", path);
            break;
        }
        int mode = dir || (p->fts_statp->st_mode & 0111) ? 0755 : 0644;
        if (op == SEAL) {
            if (!sym && chmod(path, mode & 0555)) {
                rc = fail("chmod %s", path);
                break;
            }
            continue;
        }
        if (sym) {
            ssize_t n = readlink(path, target, sizeof target - 1);
            if (n < 0) {
                rc = fail("readlink %s", path);
                break;
            }
            target[n] = 0;
        }
        if (op == PACK) {
            if (!*rel)
                continue;
            struct archive_entry *e = archive_entry_new();
            archive_entry_set_pathname(e, rel);
            archive_entry_set_filetype(e, dir ? AE_IFDIR : sym ? AE_IFLNK : AE_IFREG);
            archive_entry_set_perm(e, sym ? 0777 : p->fts_statp->st_mode & 0777);
            archive_entry_set_mtime(e, 0, 0);
            if (sym)
                archive_entry_set_symlink(e, target);
            if (!sym && !dir)
                archive_entry_set_size(e, p->fts_statp->st_size);
            if (archive_write_header(out, e) != ARCHIVE_OK)
                rc = fail("packing %s: %s", path, archive_error_string(out));
            archive_entry_free(e);
            if (!rc && !dir && !sym) {
                FILE *f = fopen(path, "rb");
                char buf[65536];
                size_t n;
                if (!f) {
                    rc = fail("reading %s", path);
                    break;
                }
                while ((n = fread(buf, 1, sizeof buf, f)))
                    if (archive_write_data(out, buf, n) != (ssize_t)n) {
                        rc = fail("writing archive");
                        break;
                    }
                if (ferror(f))
                    rc = fail("reading %s", path);
                fclose(f);
            }
            if (rc)
                break;
            continue;
        }
        if (snprintf(to, sizeof to, "%s%s%s", dst, *rel ? "/" : "", rel) >= (int)sizeof to) {
            rc = fail("path too long");
            break;
        }
        if (dir) {
            struct stat st;
            if (mkdir(to, 0755) && (errno != EEXIST || lstat(to, &st) || !S_ISDIR(st.st_mode))) {
                rc = fail("directory conflict: %s", to);
                break;
            }
        } else if (sym)
            rc = thorn_link(target, to);
        else if (op == MERGE) {
            if (link(path, to))
                rc = fail("tool file conflict: %s", to);
        } else
            rc = file_copy(path, to, mode);
        if (rc)
            break;
    }
    fts_close(tree);
    return rc;
}
#endif
int thorn_copy(const char *src, const char *dst) { return walk(src, dst, COPY, NULL); }
int thorn_merge(const char *src, const char *dst) { return walk(src, dst, MERGE, NULL); }
int thorn_seal(const char *src) { return walk(src, "", SEAL, NULL); }
int thorn_remove(const char *src) { return walk(src, "", REMOVE, NULL); }
static la_ssize_t hash_write(struct archive *a, void *ctx, const void *buf, size_t len) {
    (void)a;
    return sha_update((struct sha_ctx *)ctx, buf, len) ? (la_ssize_t)len : -1;
}
const char *thorn_pack(const char *src, const char *dst) {
    struct archive *out = archive_write_new();
    struct sha_ctx ctx = {0};
    unsigned char d[32];
    archive_write_set_format_pax_restricted(out);
    archive_write_set_bytes_in_last_block(out, 1);
    int rc = 0;
    if (*dst) {
        if (archive_write_add_filter_zstd(out) || archive_write_open_filename(out, dst))
            rc = fail("opening %s: %s", dst, archive_error_string(out));
    } else if (!sha_init(&ctx) || archive_write_open(out, &ctx, NULL, hash_write, NULL))
        rc = fail("initializing tree digest");
    if (!rc)
        rc = walk(src, "", PACK, out);
    if (archive_write_close(out) != ARCHIVE_OK && !rc)
        rc = fail("closing archive: %s", archive_error_string(out));
    archive_write_free(out);
    if (!*dst && !rc && !sha_final(&ctx, d))
        rc = fail("hashing tree");
    sha_free(&ctx);
    return rc ? NULL : *dst ? thorn_sha(dst) : hex(d);
}
