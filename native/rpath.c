// Rewrite an ELF64 little-endian dynamic object's DT_RPATH without external
// tools. Existing search entries stay first, followed by the store paths
// offered by the builder. The new string and dynamic tables extend the last
// load segment, shifting later file data (sections) as needed.
#if !defined(__linux__)
int thorn_rpath(const char *path, const char *search_dirs, const char *canon_dirs, const char *keep_prefix) {
    (void)path;
    (void)search_dirs;
    (void)canon_dirs;
    (void)keep_prefix;
    return 0;
}
#else
#include <elf.h>
#include <stdint.h>

struct rp_entry {
    char *text;
};

struct rp_list {
    struct rp_entry *items;
    size_t len, cap;
};

static int rp_add(struct rp_list *list, const char *text, size_t len) {
    if (!len)
        return 0;
    for (size_t i = 0; i < list->len; i++)
        if (strlen(list->items[i].text) == len && !memcmp(list->items[i].text, text, len))
            return 0;
    if (list->len == list->cap) {
        size_t cap = list->cap ? list->cap * 2 : 16;
        struct rp_entry *grown = realloc(list->items, cap * sizeof *grown);
        if (!grown)
            return fail("out of memory");
        list->items = grown;
        list->cap = cap;
    }
    char *copy = malloc(len + 1);
    if (!copy)
        return fail("out of memory");
    memcpy(copy, text, len);
    copy[len] = 0;
    list->items[list->len++].text = copy;
    return 0;
}

static int rp_keep(const char *text, size_t len, const char *prefix, size_t plen) {
    if (len >= 7 && !memcmp(text, "$ORIGIN", 7) && (len == 7 || text[7] == '/'))
        return 1;
    if (len >= 9 && !memcmp(text, "${ORIGIN}", 9) && (len == 9 || text[9] == '/'))
        return 1;
    if (plen && len >= plen && !memcmp(text, prefix, plen))
        return 1;
    return 0;
}

static int rp_host_machine(uint16_t machine) {
#if defined(__x86_64__)
    return machine == EM_X86_64;
#elif defined(__aarch64__)
    return machine == EM_AARCH64;
#else
    (void)machine;
    return 0;
#endif
}

static int rp_split(struct rp_list *list, const char *value, const char *prefix) {
    size_t plen = prefix ? strlen(prefix) : 0;
    const char *start = value;
    for (const char *p = value;; p++) {
        if (*p == ':' || !*p) {
            size_t len = (size_t)(p - start);
            if (!prefix || rp_keep(start, len, prefix, plen)) {
                if (rp_add(list, start, len))
                    return -1;
            }
            if (!*p)
                break;
            start = p + 1;
        }
    }
    return 0;
}

static void rp_free(struct rp_list *list) {
    for (size_t i = 0; i < list->len; i++)
        free(list->items[i].text);
    free(list->items);
}

static size_t rp_align(size_t value) { return (value + 7u) & ~(size_t)7u; }

static int rp_vaddr_to_offset(const Elf64_Ehdr *eh, uint64_t vaddr, uint64_t *off) {
    const Elf64_Phdr *ph = (const Elf64_Phdr *)((const char *)eh + eh->e_phoff);
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type != PT_LOAD)
            continue;
        if (vaddr >= ph[i].p_vaddr && vaddr < ph[i].p_vaddr + ph[i].p_filesz) {
            *off = ph[i].p_offset + (vaddr - ph[i].p_vaddr);
            return 0;
        }
    }
    return -1;
}

// Return 0 when nothing needed changing, 1 after a rewrite, -1 on failure.
static int rp_patch(const char *path, const char *auto_rpath, const char *keep_prefix) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return fail("%s: %s", path, strerror(errno));
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode)) {
        close(fd);
        return 0;
    }
    if (st.st_size < (off_t)sizeof(Elf64_Ehdr)) {
        close(fd);
        return 0;
    }
    size_t size = (size_t)st.st_size;
    unsigned char ident[EI_NIDENT];
    if (pread(fd, ident, sizeof ident, 0) != (ssize_t)sizeof ident ||
        memcmp(ident, ELFMAG, SELFMAG) || ident[EI_CLASS] != ELFCLASS64 || ident[EI_DATA] != ELFDATA2LSB ||
        ident[EI_VERSION] != EV_CURRENT) {
        close(fd);
        return 0;
    }
    unsigned char *data = malloc(size);
    if (!data) {
        close(fd);
        return fail("out of memory");
    }
    size_t got = 0;
    while (got < size) {
        ssize_t n = pread(fd, data + got, size - got, (off_t)got);
        if (n <= 0) {
            int err = errno;
            close(fd);
            free(data);
            return fail("%s: %s", path, n ? strerror(err) : "unexpected EOF");
        }
        got += (size_t)n;
    }
    close(fd);
    Elf64_Ehdr *eh = (Elf64_Ehdr *)data;
    if (!rp_host_machine(eh->e_machine) || (eh->e_type != ET_EXEC && eh->e_type != ET_DYN) ||
        eh->e_phentsize != sizeof(Elf64_Phdr) || eh->e_phnum == 0 || eh->e_phoff > size ||
        (uint64_t)eh->e_phnum * sizeof(Elf64_Phdr) > size - eh->e_phoff) {
        free(data);
        return 0;
    }
    Elf64_Phdr *ph = (Elf64_Phdr *)(data + eh->e_phoff);
    int dyn_i = -1, last_i = -1;
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type == PT_DYNAMIC)
            dyn_i = i;
        if (ph[i].p_type == PT_LOAD &&
            (last_i < 0 || ph[i].p_vaddr + ph[i].p_memsz >= ph[last_i].p_vaddr + ph[last_i].p_memsz))
            last_i = i;
    }
    if (dyn_i < 0 || last_i < 0) {
        free(data);
        return 0;
    }
    Elf64_Phdr *dyn = &ph[dyn_i];
    Elf64_Phdr *last = &ph[last_i];
    if (dyn->p_offset > size || dyn->p_filesz > size - dyn->p_offset || last->p_filesz > last->p_memsz ||
        last->p_offset > size || last->p_filesz > size - last->p_offset) {
        free(data);
        return fail("%s: invalid ELF program headers", path);
    }
    uint64_t old_dyn_off = dyn->p_offset, old_dyn_size = dyn->p_filesz;
    uint64_t strtab_addr = 0, strsz = 0;
    uint64_t rpath_off = UINT64_MAX, runpath_off = UINT64_MAX;
    size_t kept = 0, rpath_count = 0, runpath_count = 0;
    for (size_t off = 0; off + sizeof(Elf64_Dyn) <= old_dyn_size; off += sizeof(Elf64_Dyn)) {
        Elf64_Dyn d;
        memcpy(&d, data + old_dyn_off + off, sizeof d);
        if (d.d_tag == DT_NULL)
            break;
        if (d.d_tag == DT_STRTAB)
            strtab_addr = d.d_un.d_ptr;
        else if (d.d_tag == DT_STRSZ)
            strsz = d.d_un.d_val;
        else if (d.d_tag == DT_RPATH) {
            rpath_off = d.d_un.d_val;
            rpath_count++;
        } else if (d.d_tag == DT_RUNPATH) {
            runpath_off = d.d_un.d_val;
            runpath_count++;
        } else
            kept++;
    }
    uint64_t old_str_off = 0;
    if (!strtab_addr || !strsz || rp_vaddr_to_offset(eh, strtab_addr, &old_str_off) || old_str_off > size ||
        strsz > size - old_str_off) {
        free(data);
        // An ELF with no RPATH or RUNPATH needs no patching even if its
        // dynamic table is empty or malformed test data.
        if (rpath_count || runpath_count)
            return fail("%s: invalid ELF dynamic string table", path);
        return 0;
    }
    struct rp_list entries = {0};
    const char *existing_rpath = "";
    const char *existing_runpath = "";
    if (rpath_off != UINT64_MAX && rpath_off < strsz &&
        memchr(data + old_str_off + rpath_off, 0, (size_t)(strsz - rpath_off)))
        existing_rpath = (const char *)data + old_str_off + rpath_off;
    if (runpath_off != UINT64_MAX && runpath_off < strsz &&
        memchr(data + old_str_off + runpath_off, 0, (size_t)(strsz - runpath_off)))
        existing_runpath = (const char *)data + old_str_off + runpath_off;
    if (rp_split(&entries, existing_rpath, keep_prefix) || rp_split(&entries, existing_runpath, keep_prefix) ||
        rp_split(&entries, auto_rpath, NULL)) {
        rp_free(&entries);
        free(data);
        return -1;
    }
    size_t rpath_len = 0;
    for (size_t i = 0; i < entries.len; i++)
        rpath_len += strlen(entries.items[i].text) + (i ? 1 : 0);
    char *new_rpath = malloc(rpath_len + 1);
    if (!new_rpath) {
        rp_free(&entries);
        free(data);
        return fail("out of memory");
    }
    size_t at = 0;
    for (size_t i = 0; i < entries.len; i++) {
        if (i)
            new_rpath[at++] = ':';
        size_t n = strlen(entries.items[i].text);
        memcpy(new_rpath + at, entries.items[i].text, n);
        at += n;
    }
    new_rpath[at] = 0;
    // Keep one non-empty RPATH (never RUNPATH) with the desired entries. Leave
    // a file byte-for-byte untouched when its existing RPATH is already exact
    // or it has no RPATH, RUNPATH or new entries at all.
    if (runpath_count == 0 && rpath_count == 1 && rpath_len > 0 && !strcmp(existing_rpath, new_rpath)) {
        free(new_rpath);
        rp_free(&entries);
        free(data);
        return 0;
    }
    if (runpath_count == 0 && rpath_count == 0 && rpath_len == 0) {
        free(new_rpath);
        rp_free(&entries);
        free(data);
        return 0;
    }
    size_t new_size = size;
    if (rpath_len == 0) {
        // Drop DT_RPATH and DT_RUNPATH in place instead of writing an empty
        // DT_RPATH, which glibc treats as searching the current directory.
        size_t out = (size_t)old_dyn_off;
        size_t end = (size_t)old_dyn_off;
        for (size_t off = 0; off + sizeof(Elf64_Dyn) <= old_dyn_size; off += sizeof(Elf64_Dyn)) {
            Elf64_Dyn d;
            memcpy(&d, data + old_dyn_off + off, sizeof d);
            end = (size_t)(old_dyn_off + off + sizeof d);
            if (d.d_tag == DT_NULL)
                break;
            if (d.d_tag == DT_RPATH || d.d_tag == DT_RUNPATH)
                continue;
            memcpy(data + out, &d, sizeof d);
            out += sizeof d;
        }
        memset(data + out, 0, end - out);
    } else if (rpath_count == 0 && runpath_count == 1 && !strcmp(existing_runpath, new_rpath)) {
        // Convert DT_RUNPATH to DT_RPATH in place when the value is unchanged.
        for (size_t off = 0; off + sizeof(Elf64_Dyn) <= old_dyn_size; off += sizeof(Elf64_Dyn)) {
            Elf64_Dyn d;
            memcpy(&d, data + old_dyn_off + off, sizeof d);
            if (d.d_tag == DT_NULL)
                break;
            if (d.d_tag == DT_RUNPATH) {
                d.d_tag = DT_RPATH;
                memcpy(data + old_dyn_off + off, &d, sizeof d);
                break;
            }
        }
    } else {
        size_t add_len = rpath_len + 1;
        size_t ins = (size_t)(last->p_offset + last->p_filesz);
        size_t gap = (size_t)(last->p_memsz - last->p_filesz);
        size_t new_strsz = (size_t)strsz + add_len;
        if (new_strsz < strsz || ins > SIZE_MAX - gap || new_strsz > SIZE_MAX - (ins + gap) ||
            old_str_off >= ins || old_dyn_off + old_dyn_size > ins) {
            free(new_rpath);
            rp_free(&entries);
            free(data);
            return fail("%s: unsupported ELF layout", path);
        }
        size_t str_off = ins + gap;
        size_t dyn_off = rp_align(str_off + new_strsz);
        size_t new_dyn_count = kept + 4; // DT_STRTAB, DT_STRSZ, DT_RPATH, DT_NULL
        size_t new_dyn_size = new_dyn_count * sizeof(Elf64_Dyn);
        if (new_dyn_size < new_dyn_count || new_dyn_size > SIZE_MAX - dyn_off ||
            dyn_off + new_dyn_size > SIZE_MAX - (size - ins)) {
            free(new_rpath);
            rp_free(&entries);
            free(data);
            return fail("%s: ELF too large", path);
        }
        size_t block_end = dyn_off + new_dyn_size;
        size_t block = block_end - ins;
        new_size = size + block;
        unsigned char *grown = realloc(data, new_size);
        if (!grown) {
            free(new_rpath);
            rp_free(&entries);
            free(data);
            return fail("out of memory");
        }
        data = grown;
        memmove(data + ins + block, data + ins, size - ins);
        // Zero the whole inserted region (both the .bss gap and alignment padding).
        memset(data + ins, 0, block);
        eh = (Elf64_Ehdr *)data;
        ph = (Elf64_Phdr *)(data + eh->e_phoff);
        last = &ph[last_i];
        dyn = &ph[dyn_i];
        for (int i = 0; i < eh->e_phnum; i++) {
            if (i != last_i && ph[i].p_filesz && ph[i].p_offset >= ins)
                ph[i].p_offset += block;
        }
        int have_sections = eh->e_shoff && eh->e_shentsize == sizeof(Elf64_Shdr) && eh->e_shnum &&
                            eh->e_shoff <= size &&
                            (uint64_t)eh->e_shnum * sizeof(Elf64_Shdr) <= size - eh->e_shoff;
        if (have_sections) {
            if (eh->e_shoff >= ins)
                eh->e_shoff += block;
            Elf64_Shdr *sh = (Elf64_Shdr *)(data + eh->e_shoff);
            for (int i = 0; i < eh->e_shnum; i++) {
                if (sh[i].sh_type != SHT_NOBITS && sh[i].sh_offset >= ins)
                    sh[i].sh_offset += block;
                if (sh[i].sh_type == SHT_DYNAMIC && sh[i].sh_offset == old_dyn_off && sh[i].sh_size == old_dyn_size) {
                    sh[i].sh_offset = dyn_off;
                    sh[i].sh_size = new_dyn_size;
                }
                if (sh[i].sh_type == SHT_STRTAB && sh[i].sh_offset == old_str_off && sh[i].sh_size == strsz) {
                    sh[i].sh_offset = str_off;
                    sh[i].sh_size = new_strsz;
                }
            }
        }
        last->p_filesz = (uint64_t)(block_end - last->p_offset);
        last->p_memsz = last->p_filesz;
        dyn->p_offset = dyn_off;
        dyn->p_filesz = new_dyn_size;
        dyn->p_memsz = new_dyn_size;
        uint64_t str_vaddr = last->p_vaddr + (str_off - last->p_offset);
        uint64_t dyn_vaddr = last->p_vaddr + (dyn_off - last->p_offset);
        dyn->p_vaddr = dyn_vaddr;
        dyn->p_paddr = last->p_paddr + (dyn_off - last->p_offset);
        if (have_sections) {
            Elf64_Shdr *sh = (Elf64_Shdr *)(data + eh->e_shoff);
            for (int i = 0; i < eh->e_shnum; i++) {
                if (sh[i].sh_type == SHT_DYNAMIC && sh[i].sh_offset == dyn_off)
                    sh[i].sh_addr = dyn_vaddr;
                if (sh[i].sh_type == SHT_STRTAB && sh[i].sh_offset == str_off)
                    sh[i].sh_addr = str_vaddr;
            }
        }
        memmove(data + str_off, data + old_str_off, (size_t)strsz);
        memcpy(data + str_off + strsz, new_rpath, add_len);
        size_t out = dyn_off;
        for (size_t off = 0; off + sizeof(Elf64_Dyn) <= old_dyn_size; off += sizeof(Elf64_Dyn)) {
            Elf64_Dyn d;
            memcpy(&d, data + old_dyn_off + off, sizeof d);
            if (d.d_tag == DT_NULL)
                break;
            if (d.d_tag == DT_STRTAB || d.d_tag == DT_STRSZ || d.d_tag == DT_RPATH || d.d_tag == DT_RUNPATH)
                continue;
            memcpy(data + out, &d, sizeof d);
            out += sizeof(Elf64_Dyn);
        }
        Elf64_Dyn tag;
        tag.d_tag = DT_STRTAB;
        tag.d_un.d_ptr = str_vaddr;
        memcpy(data + out, &tag, sizeof tag);
        out += sizeof(Elf64_Dyn);
        tag.d_tag = DT_STRSZ;
        tag.d_un.d_val = new_strsz;
        memcpy(data + out, &tag, sizeof tag);
        out += sizeof(Elf64_Dyn);
        tag.d_tag = DT_RPATH;
        tag.d_un.d_val = strsz;
        memcpy(data + out, &tag, sizeof tag);
        out += sizeof(Elf64_Dyn);
        memset(data + out, 0, sizeof(Elf64_Dyn));
    }
    free(new_rpath);
    rp_free(&entries);
    int wfd = open(path, O_WRONLY | O_CLOEXEC);
    mode_t mode = st.st_mode & 07777;
    int chmodded = 0;
    if (wfd < 0 && errno == EACCES && !(mode & 0200)) {
        if (!chmod(path, mode | 0200)) {
            chmodded = 1;
            wfd = open(path, O_WRONLY | O_CLOEXEC);
        }
    }
    if (wfd < 0) {
        int err = errno;
        free(data);
        return fail("%s: %s", path, strerror(err));
    }
    int rc = 0;
    if (ftruncate(wfd, (off_t)new_size)) {
        rc = fail("%s: %s", path, strerror(errno));
    } else {
        size_t written = 0;
        while (written < new_size) {
            ssize_t n = pwrite(wfd, data + written, new_size - written, (off_t)written);
            if (n <= 0) {
                rc = fail("%s: %s", path, n ? strerror(errno) : "short write");
                break;
            }
            written += (size_t)n;
        }
    }
    if (close(wfd) && !rc)
        rc = fail("%s: %s", path, strerror(errno));
    if (chmodded)
        chmod(path, mode);
    free(data);
    return rc ? -1 : 1;
}

#endif
#if defined(__linux__) || defined(__APPLE__)
#include <dirent.h>
#include <sys/stat.h>

struct aud_list {
    char **items;
    size_t len, cap;
};

static void aud_list_free(struct aud_list *list) {
    for (size_t i = 0; i < list->len; i++)
        free(list->items[i]);
    free(list->items);
    list->items = NULL;
    list->len = list->cap = 0;
}

static int aud_list_push(struct aud_list *list, const char *s, size_t n) {
    if (list->len == list->cap) {
        size_t cap = list->cap ? list->cap * 2 : 8;
        char **grown = realloc(list->items, cap * sizeof *grown);
        if (!grown)
            return fail("out of memory");
        list->items = grown;
        list->cap = cap;
    }
    char *copy = malloc(n + 1);
    if (!copy)
        return fail("out of memory");
    memcpy(copy, s, n);
    copy[n] = 0;
    list->items[list->len++] = copy;
    return 0;
}

static int aud_list_push_str(struct aud_list *list, const char *s) { return aud_list_push(list, s, strlen(s)); }

static int aud_list_contains(const struct aud_list *list, const char *s) {
    for (size_t i = 0; i < list->len; i++)
        if (!strcmp(list->items[i], s))
            return 1;
    return 0;
}

static int aud_split_list(struct aud_list *list, const char *s) {
    if (!s)
        return 0;
    const char *p = s;
    for (;;) {
        const char *q = strchr(p, ':');
        size_t n = q ? (size_t)(q - p) : strlen(p);
        if (n && aud_list_push(list, p, n))
            return -1;
        if (!q)
            break;
        p = q + 1;
    }
    return 0;
}

static int aud_starts(const char *s, const char *prefix) { return !strncmp(s, prefix, strlen(prefix)); }

static int aud_within(const char *root, const char *path) {
    size_t n = strlen(root);
    if (!n || strncmp(root, path, n))
        return 0;
    if (!path[n])
        return 1;
    if (root[n - 1] == '/')
        return 1;
    return path[n] == '/';
}

static char *aud_join(const char *a, const char *b) {
    size_t la = strlen(a), lb = strlen(b);
    size_t n = la + lb + 2;
    char *r = malloc(n);
    if (!r)
        return NULL;
    if (!la)
        snprintf(r, n, "%s", b);
    else if (!lb)
        snprintf(r, n, "%s", a);
    else if (a[la - 1] == '/' && b[0] == '/')
        snprintf(r, n, "%s%s", a, b + 1);
    else if (a[la - 1] == '/' || b[0] == '/')
        snprintf(r, n, "%s%s", a, b);
    else
        snprintf(r, n, "%s/%s", a, b);
    return r;
}

static int aud_normalize(const char *in, char *out, size_t cap) {
    if (cap < 2)
        return -1;
    size_t outlen = 0;
    if (in[0] == '/') {
        out[outlen++] = '/';
    }
    const char *p = in;
    while (*p) {
        while (*p == '/')
            p++;
        if (!*p)
            break;
        const char *start = p;
        while (*p && *p != '/')
            p++;
        size_t len = (size_t)(p - start);
        if (len == 1 && start[0] == '.')
            continue;
        if (len == 2 && start[0] == '.' && start[1] == '.') {
            if (outlen > 1) {
                while (outlen > 0 && out[outlen - 1] != '/')
                    outlen--;
                if (outlen > 1)
                    outlen--;
            }
            continue;
        }
        if (outlen > 0 && out[outlen - 1] != '/') {
            if (outlen + 1 >= cap)
                return -1;
            out[outlen++] = '/';
        }
        if (outlen + len >= cap)
            return -1;
        memcpy(out + outlen, start, len);
        outlen += len;
    }
    if (!outlen) {
        out[outlen++] = '/';
    }
    out[outlen] = 0;
    return 0;
}

static void aud_dirname(const char *path, char *out, size_t cap) {
    size_t n = strlen(path);
    while (n > 1 && path[n - 1] != '/')
        n--;
    if (n > 1)
        n--;
    if (!n) {
        snprintf(out, cap, ".");
        return;
    }
    if (n >= cap)
        n = cap - 1;
    memcpy(out, path, n);
    out[n] = 0;
}

struct aud_ctx {
    char root[PATH_MAX];
    char root_real[PATH_MAX];
    struct aud_list search;
    struct aud_list host;
    struct aud_list seen;
    int libc_tree;
};

static int aud_setup(struct aud_ctx *ctx, const char *out_root, const char *search_dirs, const char *host_libs) {
    memset(ctx, 0, sizeof *ctx);
    if (aud_normalize(out_root, ctx->root, sizeof ctx->root))
        return fail("output root too long: %s", out_root);
    if (!realpath(ctx->root, ctx->root_real))
        snprintf(ctx->root_real, sizeof ctx->root_real, "%s", ctx->root);
    if (aud_split_list(&ctx->search, search_dirs) || aud_split_list(&ctx->host, host_libs))
        return -1;
    ctx->libc_tree = -1;
    return 0;
}

static void aud_teardown(struct aud_ctx *ctx) {
    aud_list_free(&ctx->search);
    aud_list_free(&ctx->host);
    aud_list_free(&ctx->seen);
}

static void aud_display(struct aud_ctx *ctx, const char *path, char *out, size_t cap) {
    char norm[PATH_MAX];
    if (aud_normalize(path, norm, sizeof norm)) {
        snprintf(out, cap, "%s", path);
        return;
    }
    if (aud_within(ctx->root, norm)) {
        size_t n = strlen(ctx->root);
        const char *rel = norm + n;
        if (*rel == '/')
            rel++;
        if (*rel) {
            snprintf(out, cap, "%s", rel);
            return;
        }
    }
    snprintf(out, cap, "%s", norm);
}

static int aud_inside(struct aud_ctx *ctx, const char *cand, char *found, size_t cap) {
    char norm[PATH_MAX];
    if (aud_normalize(cand, norm, sizeof norm))
        return 0;
    if (!aud_within(ctx->root, norm) && !aud_within(ctx->root_real, norm))
        return 0;
    char rp[PATH_MAX];
    if (!realpath(norm, rp))
        return 0;
    if (!aud_within(ctx->root_real, rp))
        return 0;
    struct stat st;
    if (stat(rp, &st) || !S_ISREG(st.st_mode))
        return 0;
    if (found && cap)
        snprintf(found, cap, "%s", norm);
    return 1;
}

static int aud_search_file(struct aud_ctx *ctx, const char *name, char *found, size_t cap) {
    for (size_t i = 0; i < ctx->search.len; i++) {
        char *cand = aud_join(ctx->search.items[i], name);
        if (!cand)
            return fail("out of memory");
        char rp[PATH_MAX];
        int ok = 0;
        if (realpath(cand, rp)) {
            struct stat st;
            if (!stat(rp, &st) && S_ISREG(st.st_mode)) {
                snprintf(found, cap, "%s", rp);
                ok = 1;
            }
        }
        free(cand);
        if (ok)
            return 1;
    }
    return 0;
}

static int aud_peek(const char *path, unsigned char *buf, size_t n, size_t *got_out) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return fail("%s: %s", path, strerror(errno));
    ssize_t got;
    do {
        got = read(fd, buf, n);
    } while (got < 0 && errno == EINTR);
    int err = errno;
    close(fd);
    if (got < 0)
        return fail("%s: %s", path, strerror(err));
    *got_out = (size_t)got;
    return 0;
}

static int aud_readall(const char *path, unsigned char **out, size_t *len) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return fail("%s: %s", path, strerror(errno));
    struct stat st;
    if (fstat(fd, &st)) {
        int err = errno;
        close(fd);
        return fail("%s: %s", path, strerror(err));
    }
    if (!S_ISREG(st.st_mode)) {
        close(fd);
        *out = NULL;
        *len = 0;
        return 0;
    }
    if (st.st_size < 0) {
        close(fd);
        return fail("%s: invalid size", path);
    }
    size_t size = (size_t)st.st_size;
    unsigned char *data = malloc(size ? size : 1);
    if (!data) {
        close(fd);
        return fail("out of memory");
    }
    size_t got = 0;
    while (got < size) {
        ssize_t n = read(fd, data + got, size - got);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0) {
            int err = errno;
            close(fd);
            free(data);
            return fail("%s: %s", path, n ? strerror(err) : "unexpected EOF");
        }
        got += (size_t)n;
    }
    close(fd);
    *out = data;
    *len = size;
    return 0;
}

static int aud_seen_add(struct aud_ctx *ctx, const char *key) {
    if (aud_list_contains(&ctx->seen, key))
        return 0;
    if (aud_list_push_str(&ctx->seen, key))
        return -1;
    return 1;
}

static uint32_t aud_rd32(const unsigned char *p, int big) {
    uint32_t v = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
    return big ? __builtin_bswap32(v) : v;
}

static uint64_t aud_rd64(const unsigned char *p, int big) {
    uint64_t v = 0;
    for (int i = 0; i < 8; i++)
        v |= (uint64_t)p[i] << (big ? (56 - 8 * i) : (8 * i));
    return v;
}
#endif

#ifdef __linux__
#include <elf.h>

static int aud_linux_os_abi(const char *name) {
    static const char *const names[] = {
        "libc.so.6",       "libm.so.6",        "libpthread.so.0", "libdl.so.2",
        "librt.so.1",      "libresolv.so.2",   "libutil.so.1",    "libanl.so.1",
        "libmvec.so.1",    "ld-linux-x86-64.so.2", "ld-linux-aarch64.so.1", "linux-vdso.so.1",
    };
    for (size_t i = 0; i < sizeof names / sizeof names[0]; i++)
        if (!strcmp(name, names[i]))
            return 1;
    return 0;
}

static int aud_glibc_parse(const char *s, int *major, int *minor) {
    if (strncmp(s, "GLIBC_", 6))
        return 0;
    const char *p = s + 6;
    if (*p < '0' || *p > '9')
        return 0;
    int a = 0;
    while (*p >= '0' && *p <= '9') {
        a = a * 10 + (*p - '0');
        if (a > 10000)
            return 0;
        p++;
    }
    if (*p != '.')
        return 0;
    p++;
    if (*p < '0' || *p > '9')
        return 0;
    int b = 0;
    while (*p >= '0' && *p <= '9') {
        b = b * 10 + (*p - '0');
        if (b > 10000)
            return 0;
        p++;
    }
    while (*p == '.') {
        p++;
        if (*p < '0' || *p > '9')
            return 0;
        while (*p >= '0' && *p <= '9')
            p++;
    }
    if (*p)
        return 0;
    *major = a;
    *minor = b;
    return 1;
}

static int aud_vaddr_off(const unsigned char *data, const Elf64_Ehdr *eh, uint64_t vaddr, uint64_t *off) {
    for (uint16_t i = 0; i < eh->e_phnum; i++) {
        Elf64_Phdr ph;
        memcpy(&ph, data + eh->e_phoff + (size_t)i * sizeof ph, sizeof ph);
        if (ph.p_type != PT_LOAD)
            continue;
        if (vaddr >= ph.p_vaddr && vaddr - ph.p_vaddr < ph.p_filesz) {
            *off = ph.p_offset + (vaddr - ph.p_vaddr);
            return 0;
        }
    }
    return -1;
}

static const char *aud_str_at(const char *strtab, uint64_t strsz, uint64_t off) {
    if (off >= strsz)
        return NULL;
    const char *s = strtab + off;
    if (!memchr(s, 0, (size_t)(strsz - off)))
        return NULL;
    return s;
}

static int aud_dir_has_name(const char *dir, const char *want, int depth) {
    if (depth > 12)
        return 0;
    DIR *d = opendir(dir);
    if (!d)
        return 0;
    int found = 0;
    struct dirent *e;
    while (!found && (e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, ".."))
            continue;
        if (!strcmp(e->d_name, want)) {
            found = 1;
            break;
        }
        char *child = aud_join(dir, e->d_name);
        if (!child) {
            closedir(d);
            return fail("out of memory");
        }
        struct stat st;
        if (!lstat(child, &st) && S_ISDIR(st.st_mode)) {
            found = aud_dir_has_name(child, want, depth + 1);
            if (found < 0) {
                free(child);
                closedir(d);
                return -1;
            }
        }
        free(child);
    }
    closedir(d);
    return found;
}

static int aud_is_libc_tree(struct aud_ctx *ctx) {
    if (ctx->libc_tree >= 0)
        return ctx->libc_tree;
    int found = aud_dir_has_name(ctx->root, "libc.so.6", 0);
    if (found < 0)
        return 0;
    ctx->libc_tree = found;
    return found;
}

static int aud_linux_elf_path(struct aud_ctx *ctx, const char *path, int depth);

static int aud_linux_find_rpath(struct aud_ctx *ctx, const char *path, const char *rpath, const char *soname,
                                char *found, size_t cap) {
    if (!rpath)
        return 0;
    char dir[PATH_MAX];
    aud_dirname(path, dir, sizeof dir);
    const char *p = rpath;
    for (;;) {
        const char *q = strchr(p, ':');
        size_t len = q ? (size_t)(q - p) : strlen(p);
        if (len > 0 && len < PATH_MAX) {
            char entry[PATH_MAX];
            memcpy(entry, p, len);
            entry[len] = 0;
            char expanded[PATH_MAX];
            int ok = 1;
            if (aud_starts(entry, "${ORIGIN}") || aud_starts(entry, "$ORIGIN")) {
                const char *rest = entry[0] == '$' && entry[1] == '{' ? entry + 9 : entry + 7;
                if (*rest && *rest != '/')
                    ok = 0;
                else
                    snprintf(expanded, sizeof expanded, "%s%s", dir, rest);
            } else if (entry[0] == '/') {
                snprintf(expanded, sizeof expanded, "%s", entry);
            } else {
                ok = 0;
            }
            if (ok) {
                char *cand = aud_join(expanded, soname);
                if (!cand)
                    return fail("out of memory");
                int hit = aud_inside(ctx, cand, found, cap);
                free(cand);
                if (hit)
                    return 1;
            }
        }
        if (!q)
            break;
        p = q + 1;
    }
    return 0;
}

static int aud_linux_elf_audit(struct aud_ctx *ctx, const char *path, const char *display,
                               const unsigned char *data, size_t size, int depth) {
    Elf64_Ehdr eh;
    memcpy(&eh, data, sizeof eh);
    if (eh.e_ident[EI_CLASS] != ELFCLASS64 || eh.e_ident[EI_DATA] != ELFDATA2LSB ||
        eh.e_ident[EI_VERSION] != EV_CURRENT)
        return 0;
#if defined(__x86_64__)
    if (eh.e_machine != EM_X86_64)
        return 0;
#elif defined(__aarch64__)
    if (eh.e_machine != EM_AARCH64)
        return 0;
#else
    return 0;
#endif
    if (eh.e_type != ET_EXEC && eh.e_type != ET_DYN)
        return 0;
    if (eh.e_phentsize != sizeof(Elf64_Phdr) || eh.e_phnum == 0 || eh.e_phoff > size ||
        (uint64_t)eh.e_phnum * sizeof(Elf64_Phdr) > size - eh.e_phoff)
        return 0;
    uint64_t dyn_off = 0, dyn_size = 0;
    int have_dyn = 0, have_interp = 0;
    const unsigned char *interp = NULL;
    size_t interp_size = 0;
    for (uint16_t i = 0; i < eh.e_phnum; i++) {
        Elf64_Phdr ph;
        memcpy(&ph, data + eh.e_phoff + (size_t)i * sizeof ph, sizeof ph);
        if (ph.p_type == PT_DYNAMIC) {
            if (ph.p_filesz < sizeof(Elf64_Dyn))
                continue;
            dyn_off = ph.p_offset;
            dyn_size = ph.p_filesz;
            have_dyn = 1;
        } else if (ph.p_type == PT_INTERP) {
            if (ph.p_filesz == 0)
                continue;
            if (ph.p_offset > size || ph.p_filesz > size - ph.p_offset)
                return fail("%s: invalid ELF interpreter", display);
            interp = data + ph.p_offset;
            interp_size = (size_t)ph.p_filesz;
            have_interp = 1;
        }
    }
    if (!have_dyn)
        return 0;
    if (dyn_off > size || dyn_size > size - dyn_off)
        return fail("%s: invalid ELF program headers", display);
    if (have_interp) {
        if (!interp_size || !memchr(interp, 0, interp_size))
            return fail("%s: invalid ELF interpreter", display);
        const char *name = (const char *)interp;
        if (strcmp(name, "/lib64/ld-linux-x86-64.so.2") && strcmp(name, "/lib/ld-linux-aarch64.so.1"))
            return fail("%s: uses dynamic loader '%s' not provided by Thorn", display, name);
    }
    uint64_t strtab_addr = 0, strsz = 0, rpath_off = UINT64_MAX, runpath_off = UINT64_MAX;
    uint64_t verneed_addr = 0, verneednum = 0;
    size_t dyn_count = (size_t)(dyn_size / sizeof(Elf64_Dyn));
    for (size_t i = 0; i < dyn_count; i++) {
        Elf64_Dyn d;
        memcpy(&d, data + dyn_off + i * sizeof d, sizeof d);
        if (d.d_tag == DT_NULL)
            break;
        if (d.d_tag == DT_STRTAB)
            strtab_addr = d.d_un.d_ptr;
        else if (d.d_tag == DT_STRSZ)
            strsz = d.d_un.d_val;
        else if (d.d_tag == DT_RPATH)
            rpath_off = d.d_un.d_val;
        else if (d.d_tag == DT_RUNPATH)
            runpath_off = d.d_un.d_val;
        else if (d.d_tag == DT_VERNEED)
            verneed_addr = d.d_un.d_ptr;
        else if (d.d_tag == DT_VERNEEDNUM)
            verneednum = d.d_un.d_val;
    }
    if (!strtab_addr || !strsz)
        return fail("%s: invalid ELF dynamic string table", display);
    uint64_t strtab_off;
    if (aud_vaddr_off(data, &eh, strtab_addr, &strtab_off) || strtab_off > size || strsz > size - strtab_off)
        return fail("%s: invalid ELF dynamic string table", display);
    const char *strtab = (const char *)(data + strtab_off);
    const char *rpath = rpath_off != UINT64_MAX ? aud_str_at(strtab, strsz, rpath_off) : NULL;
    const char *runpath = runpath_off != UINT64_MAX ? aud_str_at(strtab, strsz, runpath_off) : NULL;
    if (verneed_addr && verneednum) {
        uint64_t voff;
        if (aud_vaddr_off(data, &eh, verneed_addr, &voff) || voff > size)
            return fail("%s: invalid ELF version requirements", display);
        uint64_t vn_off = 0;
        for (uint64_t i = 0; i < verneednum; i++) {
            if (voff + vn_off > size || sizeof(Elf64_Verneed) > size - (voff + vn_off))
                return fail("%s: invalid ELF version requirements", display);
            Elf64_Verneed vn;
            memcpy(&vn, data + voff + vn_off, sizeof vn);
            size_t base = (size_t)(voff + vn_off);
            uint64_t aux_off = vn.vn_aux;
            for (uint32_t j = 0; j < vn.vn_cnt; j++) {
                if (base + aux_off > size || sizeof(Elf64_Vernaux) > size - (base + aux_off))
                    return fail("%s: invalid ELF version requirements", display);
                Elf64_Vernaux va;
                memcpy(&va, data + base + aux_off, sizeof va);
                const char *ver = aud_str_at(strtab, strsz, va.vna_name);
                if (ver) {
                    int maj = 0, min = 0;
                    if (aud_glibc_parse(ver, &maj, &min) && (maj > 2 || (maj == 2 && min > 36))) {
                        if (!aud_is_libc_tree(ctx))
                            return fail("%s: requires %s, newer than GLIBC_2.36", display, ver);
                    }
                }
                if (!va.vna_next)
                    break;
                aux_off += va.vna_next;
            }
            if (!vn.vn_next)
                break;
            vn_off += vn.vn_next;
        }
    }
    for (size_t i = 0; i < dyn_count; i++) {
        Elf64_Dyn d;
        memcpy(&d, data + dyn_off + i * sizeof d, sizeof d);
        if (d.d_tag == DT_NULL)
            break;
        if (d.d_tag != DT_NEEDED)
            continue;
        const char *needed = aud_str_at(strtab, strsz, d.d_un.d_val);
        if (!needed)
            return fail("%s: invalid ELF needed entry", display);
        if (aud_linux_os_abi(needed) || aud_list_contains(&ctx->host, needed))
            continue;
        char found[PATH_MAX];
        int hit = 0;
        if (rpath) {
            int r = aud_linux_find_rpath(ctx, path, rpath, needed, found, sizeof found);
            if (r < 0)
                return -1;
            if (r)
                hit = 1;
        }
        if (!hit && runpath) {
            int r = aud_linux_find_rpath(ctx, path, runpath, needed, found, sizeof found);
            if (r < 0)
                return -1;
            if (r)
                hit = 1;
        }
        if (!hit) {
            int r = aud_search_file(ctx, needed, found, sizeof found);
            if (r < 0)
                return -1;
            if (r)
                hit = 1;
        }
        if (!hit)
            return fail("%s: links host library '%s' not in requires or $out", display, needed);
        int rc = aud_linux_elf_path(ctx, found, depth + 1);
        if (rc)
            return rc;
    }
    return 0;
}

static int aud_linux_elf_path(struct aud_ctx *ctx, const char *path, int depth) {
    if (depth > 64)
        return fail("%s: library dependency chain is too deep", path);
    char key[PATH_MAX];
    if (!realpath(path, key))
        snprintf(key, sizeof key, "%s", path);
    int fresh = aud_seen_add(ctx, key);
    if (fresh < 0)
        return -1;
    if (!fresh)
        return 0;
    unsigned char *data = NULL;
    size_t size = 0;
    if (aud_readall(path, &data, &size))
        return -1;
    if (!data || size < sizeof(Elf64_Ehdr) || memcmp(data, ELFMAG, SELFMAG)) {
        free(data);
        return 0;
    }
    char display[PATH_MAX];
    aud_display(ctx, path, display, sizeof display);
    // Resolve $ORIGIN from the symlink-resolved path, matching glibc ld.so.
    int rc = aud_linux_elf_audit(ctx, key, display, data, size, depth);
    free(data);
    return rc;
}

static int aud_check_file(struct aud_ctx *ctx, const char *path, int depth) {
    unsigned char magic[4];
    size_t got = 0;
    if (aud_peek(path, magic, sizeof magic, &got))
        return -1;
    if (got < 4 || memcmp(magic, ELFMAG, SELFMAG))
        return 0;
    return aud_linux_elf_path(ctx, path, depth);
}

struct rp_file {
    char *name;
    const char *dir; // owned by rp_wire.dirs
    int rank;
};

struct rp_wire {
    char root[PATH_MAX];
    char root_real[PATH_MAX];
    struct aud_list dirs;
    struct rp_file *files;
    size_t files_len, files_cap;
    struct aud_list search;
    struct aud_list canon;
    const char *keep_prefix;
};

static int rp_str_cmp(const void *a, const void *b) {
    const char *const *sa = (const char *const *)a;
    const char *const *sb = (const char *const *)b;
    return strcmp(*sa, *sb);
}

static int rp_file_cmp(const void *a, const void *b) {
    const struct rp_file *fa = (const struct rp_file *)a;
    const struct rp_file *fb = (const struct rp_file *)b;
    int c = strcmp(fa->name, fb->name);
    if (c)
        return c;
    if (fa->rank != fb->rank)
        return fa->rank < fb->rank ? -1 : 1;
    return strcmp(fa->dir, fb->dir);
}

static int rp_dir_rank(const char *root, const char *dir) {
    size_t n = strlen(root);
    if (strncmp(root, dir, n))
        return 3;
    const char *rel = dir + n;
    if (*rel == '/')
        rel++;
    if (!strcmp(rel, "lib/x86_64-linux-gnu") || !strcmp(rel, "lib/aarch64-linux-gnu"))
        return 0;
    if (!strcmp(rel, "lib"))
        return 1;
    if (!strcmp(rel, "lib64"))
        return 2;
    return 3;
}

static int rp_wire_add_file(struct rp_wire *w, const char *name, const char *dir, int rank) {
    if (w->files_len == w->files_cap) {
        size_t cap = w->files_cap ? w->files_cap * 2 : 64;
        struct rp_file *grown = realloc(w->files, cap * sizeof *grown);
        if (!grown)
            return fail("out of memory");
        w->files = grown;
        w->files_cap = cap;
    }
    char *copy = strdup(name);
    if (!copy)
        return fail("out of memory");
    w->files[w->files_len].name = copy;
    w->files[w->files_len].dir = dir;
    w->files[w->files_len].rank = rank;
    w->files_len++;
    return 0;
}

static int rp_index_walk(struct rp_wire *w, const char *dir, int depth) {
    const char *base = strrchr(dir, '/');
    base = base ? base + 1 : dir;
    if (depth > 0 && !strcmp(base, "testdata"))
        return 0;
    if (depth > 256)
        return fail("%s: directory tree is too deep", dir);
    if (aud_list_push_str(&w->dirs, dir))
        return -1;
    const char *owned_dir = w->dirs.items[w->dirs.len - 1];
    int rank = rp_dir_rank(w->root, owned_dir);
    DIR *d = opendir(dir);
    if (!d)
        return fail("%s: %s", dir, strerror(errno));
    int rc = 0;
    struct dirent *e;
    while (rc == 0 && (e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, ".."))
            continue;
        unsigned char dt = e->d_type;
        if (dt == DT_UNKNOWN) {
            char *child = aud_join(dir, e->d_name);
            if (!child) {
                rc = fail("out of memory");
                break;
            }
            struct stat st;
            if (!lstat(child, &st)) {
                if (S_ISDIR(st.st_mode))
                    dt = DT_DIR;
                else if (S_ISREG(st.st_mode))
                    dt = DT_REG;
                else if (S_ISLNK(st.st_mode))
                    dt = DT_LNK;
            }
            free(child);
        }
        if (dt == DT_DIR) {
            char *child = aud_join(dir, e->d_name);
            if (!child) {
                rc = fail("out of memory");
                break;
            }
            rc = rp_index_walk(w, child, depth + 1);
            free(child);
        } else if (dt == DT_REG || dt == DT_LNK) {
            rc = rp_wire_add_file(w, e->d_name, owned_dir, rank);
        }
    }
    closedir(d);
    return rc;
}

static int rp_is_reg_inside(const struct rp_wire *w, const char *dir, const char *name) {
    char *cand = aud_join(dir, name);
    if (!cand)
        return 0;
    char norm[PATH_MAX];
    int ok = 0;
    if (!aud_normalize(cand, norm, sizeof norm) &&
        (aud_within(w->root, norm) || aud_within(w->root_real, norm))) {
        char rp[PATH_MAX];
        struct stat st;
        if (realpath(norm, rp) && aud_within(w->root_real, rp) && !stat(rp, &st) && S_ISREG(st.st_mode))
            ok = 1;
    }
    free(cand);
    return ok;
}

static int rp_is_reg_file(const char *dir, const char *name, char *real_out, size_t cap) {
    char *cand = aud_join(dir, name);
    if (!cand)
        return 0;
    char rp[PATH_MAX];
    struct stat st;
    int ok = 0;
    if (realpath(cand, rp) && !stat(rp, &st) && S_ISREG(st.st_mode)) {
        if (real_out && cap)
            snprintf(real_out, cap, "%s", rp);
        ok = 1;
    }
    free(cand);
    return ok;
}

static const char *rp_find_in_slot(const struct rp_wire *w, const char *elf_dir, const char *needed) {
    if (rp_is_reg_inside(w, elf_dir, needed))
        return elf_dir;
    size_t lo = 0, hi = w->files_len;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (strcmp(w->files[mid].name, needed) < 0)
            lo = mid + 1;
        else
            hi = mid;
    }
    for (size_t i = lo; i < w->files_len && !strcmp(w->files[i].name, needed); i++) {
        if (rp_is_reg_inside(w, w->files[i].dir, needed))
            return w->files[i].dir;
    }
    return NULL;
}

static int rp_rel_origin(const char *from, const char *to, char *out, size_t cap) {
    if (!strcmp(from, to)) {
        if (cap < 8)
            return -1;
        memcpy(out, "$ORIGIN", 8);
        return 0;
    }
    size_t i = 0, common = 0;
    while (from[i] && to[i] && from[i] == to[i]) {
        if (from[i] == '/')
            common = i;
        i++;
    }
    if ((!from[i] && (!to[i] || to[i] == '/')) || (!to[i] && from[i] == '/'))
        common = i;
    size_t ups = 0;
    const char *p = from + common;
    while (*p) {
        while (*p == '/')
            p++;
        if (!*p)
            break;
        ups++;
        while (*p && *p != '/')
            p++;
    }
    const char *rem = to + common;
    while (*rem == '/')
        rem++;
    size_t rlen = strlen(rem);
    size_t need = 7 + ups * 3 + (rlen ? 1 + rlen : 0) + 1;
    if (need > cap)
        return -1;
    size_t at = 0;
    memcpy(out + at, "$ORIGIN", 7);
    at += 7;
    for (size_t u = 0; u < ups; u++) {
        memcpy(out + at, "/..", 3);
        at += 3;
    }
    if (rlen) {
        out[at++] = '/';
        memcpy(out + at, rem, rlen);
        at += rlen;
    }
    out[at] = 0;
    return 0;
}

static int rp_pread_all(int fd, void *buf, size_t len, uint64_t off) {
    unsigned char *p = (unsigned char *)buf;
    size_t got = 0;
    while (got < len) {
        ssize_t n = pread(fd, p + got, len - got, (off_t)(off + got));
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return -1;
        got += (size_t)n;
    }
    return 0;
}

// Read DT_NEEDED, DT_RPATH and DT_RUNPATH from a host-arch ELF64-LE dynamic
// object without loading the entire file. Returns 1 when read, 0 when the file
// is not an applicable dynamic ELF, and -1 on failure.
static int rp_read_dyn(const char *path, struct aud_list *needed, char **rpath_out, char **runpath_out,
                       size_t *rpath_count_out, size_t *runpath_count_out) {
    *rpath_out = NULL;
    *runpath_out = NULL;
    *rpath_count_out = 0;
    *runpath_count_out = 0;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return fail("%s: %s", path, strerror(errno));
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size < (off_t)sizeof(Elf64_Ehdr)) {
        close(fd);
        return 0;
    }
    uint64_t size = (uint64_t)st.st_size;
    Elf64_Ehdr eh;
    if (rp_pread_all(fd, &eh, sizeof eh, 0) || memcmp(eh.e_ident, ELFMAG, SELFMAG) ||
        eh.e_ident[EI_CLASS] != ELFCLASS64 || eh.e_ident[EI_DATA] != ELFDATA2LSB ||
        eh.e_ident[EI_VERSION] != EV_CURRENT || !rp_host_machine(eh.e_machine) ||
        (eh.e_type != ET_EXEC && eh.e_type != ET_DYN) || eh.e_phentsize != sizeof(Elf64_Phdr) ||
        eh.e_phnum == 0 || eh.e_phoff > size ||
        (uint64_t)eh.e_phnum * sizeof(Elf64_Phdr) > size - eh.e_phoff) {
        close(fd);
        return 0;
    }
    size_t ph_bytes = (size_t)eh.e_phnum * sizeof(Elf64_Phdr);
    Elf64_Phdr *ph = malloc(ph_bytes);
    if (!ph) {
        close(fd);
        return fail("out of memory");
    }
    if (rp_pread_all(fd, ph, ph_bytes, eh.e_phoff)) {
        free(ph);
        close(fd);
        return fail("%s: cannot read ELF program headers", path);
    }
    int dyn_i = -1, have_load = 0;
    for (uint16_t i = 0; i < eh.e_phnum; i++) {
        if (ph[i].p_type == PT_DYNAMIC)
            dyn_i = (int)i;
        else if (ph[i].p_type == PT_LOAD)
            have_load = 1;
    }
    if (dyn_i < 0 || !have_load) {
        free(ph);
        close(fd);
        return 0;
    }
    uint64_t dyn_off = ph[dyn_i].p_offset, dyn_size = ph[dyn_i].p_filesz;
    if (dyn_off > size || dyn_size > size - dyn_off) {
        free(ph);
        close(fd);
        return fail("%s: invalid ELF program headers", path);
    }
    if (dyn_size < sizeof(Elf64_Dyn)) {
        free(ph);
        close(fd);
        return 0;
    }
    unsigned char *dyn = malloc((size_t)dyn_size);
    if (!dyn) {
        free(ph);
        close(fd);
        return fail("out of memory");
    }
    if (rp_pread_all(fd, dyn, (size_t)dyn_size, dyn_off)) {
        free(dyn);
        free(ph);
        close(fd);
        return fail("%s: cannot read ELF dynamic table", path);
    }
    uint64_t strtab_addr = 0, strsz = 0, rpath_off = UINT64_MAX, runpath_off = UINT64_MAX;
    size_t rpath_count = 0, runpath_count = 0;
    size_t dyn_count = (size_t)(dyn_size / sizeof(Elf64_Dyn));
    for (size_t i = 0; i < dyn_count; i++) {
        Elf64_Dyn d;
        memcpy(&d, dyn + i * sizeof d, sizeof d);
        if (d.d_tag == DT_NULL)
            break;
        if (d.d_tag == DT_STRTAB)
            strtab_addr = d.d_un.d_ptr;
        else if (d.d_tag == DT_STRSZ)
            strsz = d.d_un.d_val;
        else if (d.d_tag == DT_RPATH) {
            rpath_off = d.d_un.d_val;
            rpath_count++;
        } else if (d.d_tag == DT_RUNPATH) {
            runpath_off = d.d_un.d_val;
            runpath_count++;
        }
    }
    uint64_t str_off = 0;
    int have_str = 0;
    if (strtab_addr && strsz) {
        for (uint16_t i = 0; i < eh.e_phnum; i++) {
            if (ph[i].p_type != PT_LOAD)
                continue;
            if (strtab_addr >= ph[i].p_vaddr && strtab_addr - ph[i].p_vaddr < ph[i].p_filesz) {
                str_off = ph[i].p_offset + (strtab_addr - ph[i].p_vaddr);
                have_str = 1;
                break;
            }
        }
    }
    free(ph);
    if (!have_str || str_off > size || strsz > size - str_off) {
        free(dyn);
        close(fd);
        if (rpath_count || runpath_count)
            return fail("%s: invalid ELF dynamic string table", path);
        return 0;
    }
    char *strtab = malloc((size_t)strsz);
    if (!strtab) {
        free(dyn);
        close(fd);
        return fail("out of memory");
    }
    if (rp_pread_all(fd, strtab, (size_t)strsz, str_off)) {
        free(strtab);
        free(dyn);
        close(fd);
        return fail("%s: cannot read ELF dynamic string table", path);
    }
    close(fd);
    int rc = 1;
    if (rpath_off != UINT64_MAX) {
        const char *s = aud_str_at(strtab, strsz, rpath_off);
        if (s && !(*rpath_out = strdup(s)))
            rc = fail("out of memory");
    }
    if (rc == 1 && runpath_off != UINT64_MAX) {
        const char *s = aud_str_at(strtab, strsz, runpath_off);
        if (s && !(*runpath_out = strdup(s)))
            rc = fail("out of memory");
    }
    for (size_t i = 0; rc == 1 && i < dyn_count; i++) {
        Elf64_Dyn d;
        memcpy(&d, dyn + i * sizeof d, sizeof d);
        if (d.d_tag == DT_NULL)
            break;
        if (d.d_tag != DT_NEEDED)
            continue;
        const char *s = aud_str_at(strtab, strsz, d.d_un.d_val);
        if (s && aud_list_push_str(needed, s))
            rc = -1;
    }
    free(strtab);
    free(dyn);
    if (rc < 0) {
        free(*rpath_out);
        free(*runpath_out);
        *rpath_out = NULL;
        *runpath_out = NULL;
        return -1;
    }
    *rpath_count_out = rpath_count;
    *runpath_count_out = runpath_count;
    return 1;
}

static int rp_expand_origin(const char *entry, const char *dir, char *out, size_t cap) {
    const char *rest = NULL;
    if (aud_starts(entry, "${ORIGIN}"))
        rest = entry + 9;
    else if (aud_starts(entry, "$ORIGIN"))
        rest = entry + 7;
    else
        return 0;
    if (*rest && *rest != '/')
        return 0;
    if ((size_t)snprintf(out, cap, "%s%s", dir, rest) >= cap)
        return 0;
    return 1;
}

static int rp_entry_resolves(const struct rp_wire *w, const char *elf_dir, const char *entry, const char *needed) {
    char expanded[PATH_MAX];
    if (rp_expand_origin(entry, elf_dir, expanded, sizeof expanded))
        return rp_is_reg_inside(w, expanded, needed);
    for (size_t k = 0; k < w->canon.len; k++) {
        if (!strcmp(entry, w->canon.items[k]))
            return rp_is_reg_file(w->search.items[k], needed, NULL, 0);
    }
    return 0;
}

static int rp_lib_self_resolves(const struct rp_wire *w, const char *lib_dir, const char *rpath, const char *needed) {
    if (!rpath || !*rpath)
        return 0;
    const char *p = rpath;
    for (;;) {
        const char *q = strchr(p, ':');
        size_t len = q ? (size_t)(q - p) : strlen(p);
        if (len > 0 && len < PATH_MAX) {
            char entry[PATH_MAX];
            memcpy(entry, p, len);
            entry[len] = 0;
            char expanded[PATH_MAX];
            if (rp_expand_origin(entry, lib_dir, expanded, sizeof expanded)) {
                if (rp_is_reg_file(expanded, needed, NULL, 0))
                    return 1;
            } else if (entry[0] == '/') {
                for (size_t k = 0; k < w->search.len; k++) {
                    if ((!strcmp(entry, w->search.items[k]) || !strcmp(entry, w->canon.items[k])) &&
                        rp_is_reg_file(w->search.items[k], needed, NULL, 0))
                        return 1;
                }
            }
        }
        if (!q)
            break;
        p = q + 1;
    }
    return 0;
}

// If a required library (for example from thorn.unpack) lacks its own RPATH to
// another required library, propagate that canonical directory onto the caller's
// DT_RPATH (which glibc searches transitively, unlike DT_RUNPATH).
static int rp_add_transitive_req(const struct rp_wire *w, const char *lib_real, struct rp_list *entries,
                                 struct aud_list *seen, int depth) {
    if (depth > 32 || aud_list_contains(seen, lib_real))
        return 0;
    if (aud_list_push_str(seen, lib_real))
        return -1;
    struct aud_list needed = {0};
    char *rpath = NULL, *runpath = NULL;
    size_t rpath_count = 0, runpath_count = 0;
    int got = rp_read_dyn(lib_real, &needed, &rpath, &runpath, &rpath_count, &runpath_count);
    if (got <= 0) {
        aud_list_free(&needed);
        return 0;
    }
    char lib_dir[PATH_MAX];
    aud_dirname(lib_real, lib_dir, sizeof lib_dir);
    int rc = 0;
    for (size_t i = 0; rc == 0 && i < needed.len; i++) {
        const char *sub = needed.items[i];
        if (aud_linux_os_abi(sub) || strchr(sub, '/'))
            continue;
        if (rp_lib_self_resolves(w, lib_dir, rpath, sub) || rp_lib_self_resolves(w, lib_dir, runpath, sub))
            continue;
        for (size_t k = 0; k < w->search.len; k++) {
            char sub_real[PATH_MAX];
            if (rp_is_reg_file(w->search.items[k], sub, sub_real, sizeof sub_real)) {
                if (rp_add(entries, w->canon.items[k], strlen(w->canon.items[k]))) {
                    rc = -1;
                    break;
                }
                rc = rp_add_transitive_req(w, sub_real, entries, seen, depth + 1);
                break;
            }
        }
    }
    free(rpath);
    free(runpath);
    aud_list_free(&needed);
    return rc;
}

static int rp_wire_file(const struct rp_wire *w, const char *path) {
    struct aud_list needed = {0};
    char *rpath = NULL, *runpath = NULL;
    size_t rpath_count = 0, runpath_count = 0;
    int got = rp_read_dyn(path, &needed, &rpath, &runpath, &rpath_count, &runpath_count);
    if (got <= 0) {
        aud_list_free(&needed);
        return got;
    }
    struct rp_list entries = {0};
    struct aud_list seen = {0};
    int rc = 0;
    if ((rpath && rp_split(&entries, rpath, w->keep_prefix)) ||
        (runpath && rp_split(&entries, runpath, w->keep_prefix)))
        rc = -1;
    char elf_dir[PATH_MAX];
    aud_dirname(path, elf_dir, sizeof elf_dir);
    for (size_t i = 0; rc == 0 && i < needed.len; i++) {
        const char *dep = needed.items[i];
        if (aud_linux_os_abi(dep) || strchr(dep, '/'))
            continue;
        int resolved = 0;
        for (size_t j = 0; j < entries.len; j++) {
            if (rp_entry_resolves(w, elf_dir, entries.items[j].text, dep)) {
                resolved = 1;
                break;
            }
        }
        if (resolved)
            continue;
        const char *slot_dir = rp_find_in_slot(w, elf_dir, dep);
        if (slot_dir) {
            char rel[PATH_MAX];
            if (rp_rel_origin(elf_dir, slot_dir, rel, sizeof rel)) {
                rc = fail("%s: relative RPATH too long", path);
                break;
            }
            if (rp_add(&entries, rel, strlen(rel)))
                rc = -1;
            continue;
        }
        for (size_t k = 0; k < w->search.len; k++) {
            char lib_real[PATH_MAX];
            if (rp_is_reg_file(w->search.items[k], dep, lib_real, sizeof lib_real)) {
                if (rp_add(&entries, w->canon.items[k], strlen(w->canon.items[k]))) {
                    rc = -1;
                    break;
                }
                rc = rp_add_transitive_req(w, lib_real, &entries, &seen, 0);
                break;
            }
        }
    }
    if (rc == 0) {
        size_t len = 0;
        for (size_t i = 0; i < entries.len; i++)
            len += strlen(entries.items[i].text) + (i ? 1 : 0);
        char *desired = malloc(len + 1);
        if (!desired) {
            rc = fail("out of memory");
        } else {
            size_t at = 0;
            for (size_t i = 0; i < entries.len; i++) {
                if (i)
                    desired[at++] = ':';
                size_t n = strlen(entries.items[i].text);
                memcpy(desired + at, entries.items[i].text, n);
                at += n;
            }
            desired[at] = 0;
            int unchanged = (runpath_count == 0 && rpath_count == 0 && len == 0) ||
                            (runpath_count == 0 && rpath_count == 1 && len > 0 && rpath && !strcmp(rpath, desired));
            if (!unchanged && rp_patch(path, desired, w->keep_prefix) < 0)
                rc = -1;
            free(desired);
        }
    }
    aud_list_free(&seen);
    rp_free(&entries);
    free(rpath);
    free(runpath);
    aud_list_free(&needed);
    return rc;
}

static int rp_wire_walk(const struct rp_wire *w, const char *dir, int depth) {
    const char *base = strrchr(dir, '/');
    base = base ? base + 1 : dir;
    if (depth > 0 && !strcmp(base, "testdata"))
        return 0;
    if (depth > 256)
        return fail("%s: directory tree is too deep", dir);
    DIR *d = opendir(dir);
    if (!d)
        return fail("%s: %s", dir, strerror(errno));
    struct aud_list names = {0};
    struct dirent *e;
    int rc = 0;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, ".."))
            continue;
        if (aud_list_push_str(&names, e->d_name)) {
            rc = -1;
            break;
        }
    }
    closedir(d);
    if (rc == 0 && names.len > 1)
        qsort(names.items, names.len, sizeof *names.items, rp_str_cmp);
    for (size_t i = 0; rc == 0 && i < names.len; i++) {
        char *child = aud_join(dir, names.items[i]);
        if (!child) {
            rc = fail("out of memory");
            break;
        }
        struct stat st;
        if (lstat(child, &st)) {
            rc = fail("%s: %s", child, strerror(errno));
        } else if (S_ISDIR(st.st_mode)) {
            rc = rp_wire_walk(w, child, depth + 1);
        } else if (S_ISREG(st.st_mode)) {
            rc = rp_wire_file(w, child);
        }
        free(child);
    }
    aud_list_free(&names);
    return rc;
}

int thorn_rpath(const char *path, const char *search_dirs, const char *canon_dirs, const char *keep_prefix) {
    struct rp_wire w;
    memset(&w, 0, sizeof w);
    w.keep_prefix = keep_prefix;
    int rc = 0;
    if (aud_normalize(path, w.root, sizeof w.root))
        return fail("output root too long: %s", path);
    if (!realpath(w.root, w.root_real))
        snprintf(w.root_real, sizeof w.root_real, "%s", w.root);
    if (aud_split_list(&w.search, search_dirs) || aud_split_list(&w.canon, canon_dirs))
        rc = -1;
    else if (w.search.len != w.canon.len)
        rc = fail("mismatched library search and canonical directories");
    if (rc == 0)
        rc = rp_index_walk(&w, w.root, 0);
    if (rc == 0 && w.files_len > 1)
        qsort(w.files, w.files_len, sizeof *w.files, rp_file_cmp);
    if (rc == 0)
        rc = rp_wire_walk(&w, w.root, 0);
    for (size_t i = 0; i < w.files_len; i++)
        free(w.files[i].name);
    free(w.files);
    aud_list_free(&w.dirs);
    aud_list_free(&w.search);
    aud_list_free(&w.canon);
    return rc;
}
#endif

#ifdef __APPLE__
static int aud_apple_system_dylib(const char *name) {
    if (name[0] != '/')
        return 0;
    char norm[PATH_MAX];
    if (aud_normalize(name, norm, sizeof norm))
        return 0;
    return aud_starts(norm, "/usr/lib/") || aud_starts(norm, "/System/Library/Frameworks/");
}

static int aud_macho_cmd_string(const unsigned char *cmd, uint32_t cmdsize, int big, uint32_t field_off,
                                char *out, size_t cap) {
    if (field_off + 4 > cmdsize)
        return -1;
    uint32_t off = aud_rd32(cmd + field_off, big);
    if (off < 8 || off >= cmdsize)
        return -1;
    size_t max = cmdsize - off;
    const char *s = (const char *)cmd + off;
    const char *z = memchr(s, 0, max);
    size_t len = z ? (size_t)(z - s) : max;
    if (len >= cap)
        len = cap - 1;
    memcpy(out, s, len);
    out[len] = 0;
    return 0;
}

static int aud_apple_resolve(struct aud_ctx *ctx, const char *file_path, const struct aud_list *rpaths,
                             const char *name) {
    char dir[PATH_MAX];
    aud_dirname(file_path, dir, sizeof dir);
    if (aud_starts(name, "@loader_path/") || aud_starts(name, "@executable_path/")) {
        const char *prefix = name[1] == 'l' ? "@loader_path/" : "@executable_path/";
        const char *suffix = name + strlen(prefix);
        char *cand = aud_join(dir, suffix);
        if (!cand)
            return -1;
        int hit = aud_inside(ctx, cand, NULL, 0);
        free(cand);
        return hit;
    }
    if (aud_starts(name, "@rpath/")) {
        const char *suffix = name + 7;
        for (size_t i = 0; i < rpaths->len; i++) {
            const char *rp = rpaths->items[i];
            char base[PATH_MAX];
            if (aud_starts(rp, "@loader_path") && (rp[12] == 0 || rp[12] == '/')) {
                snprintf(base, sizeof base, "%s%s", dir, rp + 12);
            } else if (aud_starts(rp, "@executable_path") && (rp[16] == 0 || rp[16] == '/')) {
                snprintf(base, sizeof base, "%s%s", dir, rp + 16);
            } else if (rp[0] == '/') {
                snprintf(base, sizeof base, "%s", rp);
            } else {
                continue;
            }
            char *cand = aud_join(base, suffix);
            if (!cand)
                return -1;
            int hit = aud_inside(ctx, cand, NULL, 0);
            free(cand);
            if (hit)
                return 1;
        }
    }
    return 0;
}

static int aud_macho_slice(struct aud_ctx *ctx, const char *file_path, const char *display,
                           const unsigned char *slice, size_t len, int big, int depth) {
    (void)depth;
    if (len < 32 || aud_rd32(slice, big) != 0xfeedfacfu)
        return 0;
    uint32_t ncmds = aud_rd32(slice + 16, big);
    uint32_t sizeofcmds = aud_rd32(slice + 20, big);
    if ((uint64_t)sizeofcmds > len - 32)
        return fail("%s: invalid Mach-O header", display);
    size_t end = 32 + (size_t)sizeofcmds;
    struct aud_list rpaths = {0};
    int rc = 0;
    uint32_t cmd_count = 0;
    size_t off = 32;
    while (off < end) {
        if (end - off < 8) {
            rc = fail("%s: invalid Mach-O load command", display);
            goto done;
        }
        uint32_t cmd = aud_rd32(slice + off, big);
        uint32_t cmdsize = aud_rd32(slice + off + 4, big);
        if (cmdsize < 8 || cmdsize > end - off) {
            rc = fail("%s: invalid Mach-O load command", display);
            goto done;
        }
        if (cmd == 0x8000001cu) {
            char rp[PATH_MAX];
            if (aud_macho_cmd_string(slice + off, cmdsize, big, 8, rp, sizeof rp)) {
                rc = fail("%s: invalid Mach-O rpath command", display);
                goto done;
            }
            if (aud_list_push_str(&rpaths, rp)) {
                rc = -1;
                goto done;
            }
        }
        cmd_count++;
        off += cmdsize;
    }
    if (cmd_count != ncmds) {
        rc = fail("%s: invalid Mach-O load commands", display);
        goto done;
    }
    off = 32;
    while (off < end) {
        uint32_t cmd = aud_rd32(slice + off, big);
        uint32_t cmdsize = aud_rd32(slice + off + 4, big);
        const unsigned char *command = slice + off;
        if (cmd == 0xdu) {
            char name[PATH_MAX];
            if (aud_macho_cmd_string(command, cmdsize, big, 8, name, sizeof name)) {
                rc = fail("%s: invalid Mach-O dylib id", display);
                goto done;
            }
            if (aud_starts(name, "/usr/local/") || aud_starts(name, "/opt/homebrew/") ||
                aud_starts(name, "/opt/local/")) {
                rc = fail("%s: has non-system install name '%s'", display, name);
                goto done;
            }
        } else if (cmd == 0xcu || cmd == 0x80000018u || cmd == 0x8000001fu || cmd == 0x80000023u) {
            char name[PATH_MAX];
            if (aud_macho_cmd_string(command, cmdsize, big, 8, name, sizeof name)) {
                rc = fail("%s: invalid Mach-O dylib command", display);
                goto done;
            }
            if (aud_apple_system_dylib(name))
                goto next;
            if (aud_starts(name, "@loader_path/") || aud_starts(name, "@executable_path/") ||
                aud_starts(name, "@rpath/")) {
                int hit = aud_apple_resolve(ctx, file_path, &rpaths, name);
                if (hit < 0) {
                    rc = -1;
                    goto done;
                }
                if (hit)
                    goto next;
            }
            rc = fail("%s: links non-system dylib '%s'", display, name);
            goto done;
        }
    next:
        off += cmdsize;
    }
done:
    aud_list_free(&rpaths);
    return rc;
}

static int aud_apple_file(struct aud_ctx *ctx, const char *path, int depth) {
    unsigned char *data = NULL;
    size_t len = 0;
    if (aud_readall(path, &data, &len))
        return -1;
    if (!data || len < 8) {
        free(data);
        return 0;
    }
    char display[PATH_MAX];
    aud_display(ctx, path, display, sizeof display);
    int rc = 0;
    uint32_t le = aud_rd32(data, 0);
    if (le == 0xfeedfacfu) {
        rc = aud_macho_slice(ctx, path, display, data, len, 0, depth);
    } else if (le == 0xcffaedfeu) {
        rc = aud_macho_slice(ctx, path, display, data, len, 1, depth);
    } else {
        uint32_t be = aud_rd32(data, 1);
        int is_fat = 0, fat64 = 0, fat_big = 1;
        if (be == 0xcafebabeu) {
            is_fat = 1;
        } else if (be == 0xcafebabfu) {
            is_fat = 1;
            fat64 = 1;
        } else if (be == 0xbebafecau) {
            is_fat = 1;
            fat_big = 0;
        } else if (be == 0xbfbafecau) {
            is_fat = 1;
            fat64 = 1;
            fat_big = 0;
        }
        if (is_fat) {
            uint32_t nfat = aud_rd32(data + 4, fat_big);
            size_t entsize = fat64 ? 32 : 20;
            if ((uint64_t)nfat * entsize + 8 > len) {
                rc = fail("%s: invalid Mach-O fat header", display);
            } else {
                for (uint32_t i = 0; i < nfat && rc == 0; i++) {
                    const unsigned char *e = data + 8 + (size_t)i * entsize;
                    uint64_t off, sz;
                    if (fat64) {
                        off = aud_rd64(e + 8, fat_big);
                        sz = aud_rd64(e + 16, fat_big);
                    } else {
                        off = aud_rd32(e + 8, fat_big);
                        sz = aud_rd32(e + 12, fat_big);
                    }
                    if (off > len || sz > len - off) {
                        rc = fail("%s: invalid Mach-O fat slice", display);
                        break;
                    }
                    if (sz >= 4) {
                        uint32_t sm = aud_rd32(data + off, 0);
                        int sbig;
                        if (sm == 0xfeedfacfu)
                            sbig = 0;
                        else if (sm == 0xcffaedfeu)
                            sbig = 1;
                        else
                            continue;
                        rc = aud_macho_slice(ctx, path, display, data + off, (size_t)sz, sbig, depth);
                    }
                }
            }
        }
    }
    free(data);
    return rc;
}

static int aud_check_file(struct aud_ctx *ctx, const char *path, int depth) {
    unsigned char magic[4];
    size_t got = 0;
    if (aud_peek(path, magic, sizeof magic, &got))
        return -1;
    if (got < 4)
        return 0;
    uint32_t le = aud_rd32(magic, 0), be = aud_rd32(magic, 1);
    if (le == 0xfeedfacfu || le == 0xcffaedfeu || be == 0xcafebabeu || be == 0xcafebabfu ||
        be == 0xbebafecau || be == 0xbfbafecau)
        return aud_apple_file(ctx, path, depth);
    return 0;
}
#endif

#if defined(__linux__) || defined(__APPLE__)
static int aud_walk(struct aud_ctx *ctx, const char *path, int depth) {
    struct stat st;
    if (lstat(path, &st))
        return fail("%s: %s", path, strerror(errno));
    if (S_ISLNK(st.st_mode))
        return 0;
    if (S_ISDIR(st.st_mode)) {
        // Source trees ship compiler and ELF fixtures for their own test suites
        // under testdata; they are data, not runnable package binaries.
        const char *base = strrchr(path, '/');
        base = base ? base + 1 : path;
        if (!strcmp(base, "testdata"))
            return 0;
        if (depth > 256)
            return fail("%s: directory tree is too deep", path);
        DIR *d = opendir(path);
        if (!d)
            return fail("%s: %s", path, strerror(errno));
        int rc = 0;
        struct dirent *e;
        while (rc == 0 && (e = readdir(d))) {
            if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, ".."))
                continue;
            char *child = aud_join(path, e->d_name);
            if (!child) {
                rc = fail("out of memory");
                break;
            }
            rc = aud_walk(ctx, child, depth + 1);
            free(child);
        }
        closedir(d);
        return rc;
    }
    if (S_ISREG(st.st_mode))
        return aud_check_file(ctx, path, 0);
    return 0;
}

int thorn_audit_libs(const char *path, const char *out_root, const char *search_dirs, const char *host_libs) {
    struct aud_ctx ctx;
    if (aud_setup(&ctx, out_root, search_dirs, host_libs)) {
        aud_teardown(&ctx);
        return -1;
    }
    int rc = aud_walk(&ctx, path, 0);
    aud_teardown(&ctx);
    return rc;
}
#else
int thorn_audit_libs(const char *path, const char *out_root, const char *search_dirs, const char *host_libs) {
    (void)path;
    (void)out_root;
    (void)search_dirs;
    (void)host_libs;
    return 0;
}
#endif
