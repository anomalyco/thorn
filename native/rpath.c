// Rewrite an ELF64 little-endian dynamic object's DT_RPATH without external
// tools. Existing search entries stay first, followed by the store paths
// offered by the builder. The new string and dynamic tables extend the last
// load segment, shifting later file data (sections) as needed.
#if !defined(__linux__)
int thorn_rpath(const char *path, const char *auto_rpath, const char *keep_prefix) {
    (void)path;
    (void)auto_rpath;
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
    if (len >= 7 && !memcmp(text, "$ORIGIN", 7))
        return 1;
    if (len >= 9 && !memcmp(text, "${ORIGIN}", 9))
        return 1;
    if (plen && len >= plen && !memcmp(text, prefix, plen))
        return 1;
    return 0;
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
    if ((eh->e_type != ET_EXEC && eh->e_type != ET_DYN) || eh->e_phentsize != sizeof(Elf64_Phdr) ||
        eh->e_phnum == 0 || eh->e_phoff > size ||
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
    size_t kept = 0;
    for (size_t off = 0; off + sizeof(Elf64_Dyn) <= old_dyn_size; off += sizeof(Elf64_Dyn)) {
        Elf64_Dyn d;
        memcpy(&d, data + old_dyn_off + off, sizeof d);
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
        else
            kept++;
    }
    uint64_t old_str_off = 0;
    if (!strtab_addr || !strsz || rp_vaddr_to_offset(eh, strtab_addr, &old_str_off) || old_str_off > size ||
        strsz > size - old_str_off) {
        free(data);
        return fail("%s: invalid ELF dynamic string table", path);
    }
    struct rp_list entries = {0};
    const char *existing_rpath = "";
    const char *existing_runpath = "";
    if (rpath_off != UINT64_MAX && rpath_off < strsz)
        existing_rpath = (const char *)data + old_str_off + rpath_off;
    if (runpath_off != UINT64_MAX && runpath_off < strsz)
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
    // Keep one RPATH (never RUNPATH) with the desired entries.
    if (runpath_off == UINT64_MAX && rpath_off != UINT64_MAX && !strcmp(existing_rpath, new_rpath) &&
        old_dyn_off < (uint64_t)(last->p_offset + last->p_filesz)) {
        free(new_rpath);
        rp_free(&entries);
        free(data);
        return 0;
    }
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
    size_t new_size = size + block;
    unsigned char *grown = realloc(data, new_size);
    if (!grown) {
        free(new_rpath);
        rp_free(&entries);
        free(data);
        return fail("out of memory");
    }
    data = grown;
    memmove(data + ins + block, data + ins, size - ins);
    memset(data + ins, 0, gap);
    eh = (Elf64_Ehdr *)data;
    ph = (Elf64_Phdr *)(data + eh->e_phoff);
    last = &ph[last_i];
    dyn = &ph[dyn_i];
    for (int i = 0; i < eh->e_phnum; i++) {
        if (i != last_i && ph[i].p_filesz && ph[i].p_offset >= ins)
            ph[i].p_offset += block;
    }
    int have_sections = eh->e_shoff && eh->e_shentsize == sizeof(Elf64_Shdr) && eh->e_shnum &&
                        eh->e_shoff <= new_size &&
                        (uint64_t)eh->e_shnum * sizeof(Elf64_Shdr) <= new_size - eh->e_shoff;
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

int thorn_rpath(const char *path, const char *auto_rpath, const char *keep_prefix) {
    return rp_patch(path, auto_rpath, keep_prefix);
}
#endif