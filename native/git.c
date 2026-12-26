// The only Git primitives needed by the resolver: read HEAD and export a commit.
// Never run a checkout hook, smudge filter, or credential helper.
static int giterr(const char *op) {
    const git_error *e = git_error_last();
    return fail("%s: %s", op, e ? e->message : "git error");
}
const char *thorn_head(const char *dir) {
    git_libgit2_init();
    git_repository *repo = NULL;
    git_oid oid;
    int ok = !git_repository_open(&repo, dir) && !git_reference_name_to_id(&oid, repo, "HEAD");
    if (ok)
        git_oid_tostr(result, sizeof result, &oid);
    else
        giterr(dir);
    git_repository_free(repo);
    git_libgit2_shutdown();
    return ok ? result : NULL;
}
static int export_tree(git_repository *repo, git_tree *tree, const char *base) {
#ifdef _WIN32
    if (win_mkdir_utf8(base))
#else
    if (mkdir(base, 0755))
#endif
        return fail("mkdir %s: %s", base, strerror(errno));
    for (size_t i = 0; i < git_tree_entrycount(tree); i++) {
        const git_tree_entry *e = git_tree_entry_byindex(tree, i);
        const char *n = git_tree_entry_name(e);
        char dst[PATH_MAX];
        if (!*n || !strcmp(n, ".") || !strcmp(n, "..") || !strcmp(n, ".git") || strchr(n, '/') ||
#ifdef _WIN32
            !_stricmp(n, ".git") || strchr(n, '\\') || strchr(n, ':') ||
#endif
            snprintf(dst, sizeof dst, "%s/%s", base, n) >= (int)sizeof dst)
            return fail("invalid git entry");
        if (git_tree_entry_type(e) == GIT_OBJECT_TREE) {
            git_tree *child = NULL;
            if (git_tree_lookup(&child, repo, git_tree_entry_id(e)))
                return giterr(n);
            int rc = export_tree(repo, child, dst);
            git_tree_free(child);
            if (rc)
                return rc;
        } else if (git_tree_entry_type(e) == GIT_OBJECT_BLOB) {
            git_blob *b = NULL;
            if (git_blob_lookup(&b, repo, git_tree_entry_id(e)))
                return giterr(n);
            size_t len = git_blob_rawsize(b);
            const void *data = git_blob_rawcontent(b);
            int err = 0;
            if (git_tree_entry_filemode(e) == GIT_FILEMODE_LINK) {
                char link[PATH_MAX];
                if (len >= sizeof link || memchr(data, 0, len))
                    err = EINVAL;
                else {
                    memcpy(link, data, len);
                    link[len] = 0;
#ifdef _WIN32
                    err = win_symlink_utf8(link, dst) ? errno : 0;
#else
                    err = symlink(link, dst) ? errno : 0;
#endif
                }
            } else {
#ifdef _WIN32
                wchar_t *wdst = win_wide_path(dst);
                int fd = -1;
                if (!wdst || _wsopen_s(&fd, wdst, _O_CREAT | _O_WRONLY | _O_EXCL | _O_BINARY | _O_NOINHERIT,
                                       _SH_DENYNO, _S_IREAD | _S_IWRITE) != 0)
                    fd = -1;
                free(wdst);
                if (fd < 0)
                    err = errno;
                for (size_t off = 0; !err && off < len;) {
                    unsigned int chunk = len - off > 0x40000000u ? 0x40000000u : (unsigned int)(len - off);
                    int n = _write(fd, (const char *)data + off, chunk);
                    if (n < 0 && errno != EINTR)
                        err = errno;
                    off += n > 0 ? (size_t)n : 0;
                }
                if (fd >= 0 && _close(fd) && !err)
                    err = errno;
#else
                int fd = open(dst, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC,
                              git_tree_entry_filemode(e) == GIT_FILEMODE_BLOB_EXECUTABLE ? 0755 : 0644);
                if (fd < 0)
                    err = errno;
                for (size_t off = 0; !err && off < len;) {
                    ssize_t n = write(fd, (const char *)data + off, len - off);
                    if (n < 0 && errno != EINTR)
                        err = errno;
                    off += n > 0 ? (size_t)n : 0;
                }
                if (fd >= 0 && close(fd) && !err)
                    err = errno;
#endif
            }
            git_blob_free(b);
            if (err)
                return fail("writing %s: %s", dst, strerror(err));
        } else
            return fail("submodules are not supported: %s", dst);
    }
    return 0;
}
const char *thorn_commit_time(const char *dir, const char *rev) {
    git_libgit2_init();
    git_repository *repo = NULL;
    git_commit *commit = NULL;
    git_oid oid;
    int ok = 0;
    if (!git_oid_fromstr(&oid, rev) && !git_repository_open(&repo, dir) &&
        !git_commit_lookup(&commit, repo, &oid)) {
        snprintf(result, sizeof result, "%lld", (long long)git_commit_time(commit));
        ok = 1;
    }
    git_commit_free(commit);
    git_repository_free(repo);
    git_libgit2_shutdown();
    return ok ? result : NULL;
}
const char *thorn_git(const char *url, const char *ref, const char *objects, const char *dest,
                      const char *sub, const char *ca, int offline) {
    git_libgit2_init();
    git_repository *repo = NULL;
    git_remote *remote = NULL;
    git_object *obj = NULL, *commit = NULL;
    git_tree *tree = NULL;
    git_tree_entry *entry = NULL;
    int ok = 0;
    char chosen[1024], tag[1024], branch[1024];
    if (strlen(ref) > 950) {
        fail("ref too long");
        goto done;
    }
    snprintf(tag, sizeof tag, "refs/tags/%s", ref);
    snprintf(branch, sizeof branch, "refs/heads/%s", ref);
    strcpy(chosen, ref);
    git_oid oid;
    int exact = strlen(ref) == 40 && !git_oid_fromstr(&oid, ref);
    if (!*objects || !strncmp(url, "file://", 7)) {
        const char *local = *objects ? url + 7 : url;
#ifdef _WIN32
        if (local[0] == '/' && ((local[1] >= 'a' && local[1] <= 'z') || (local[1] >= 'A' && local[1] <= 'Z')) &&
            local[2] == ':')
            local++;
#endif
        if (git_repository_open(&repo, local)) {
            giterr(url);
            goto done;
        }
        if (!exact && strcmp(ref, "HEAD") && strncmp(ref, "refs/", 5)) {
            git_oid tmp;
            int t = !git_reference_name_to_id(&tmp, repo, tag),
                b = !git_reference_name_to_id(&tmp, repo, branch);
            if (t && b) {
                fail("ambiguous ref %s", ref);
                goto done;
            }
            strcpy(chosen, t ? tag : branch);
        }
        if (!exact && git_reference_name_to_id(&oid, repo, chosen)) {
            giterr(chosen);
            goto done;
        }
    } else {
        if (git_repository_init(&repo, objects, 1)) {
            giterr(objects);
            goto done;
        }
        if (!exact || git_object_lookup(&obj, repo, &oid, GIT_OBJECT_ANY)) {
            if (offline) {
                fail("offline: missing %s", url);
                goto done;
            }
#ifdef _WIN32
            // Windows libgit2 uses the native TLS backend and OS certificate store.
            (void)ca;
#else
            if (git_libgit2_opts(GIT_OPT_SET_SSL_CERT_LOCATIONS, ca, NULL)) {
                giterr(ca);
                goto done;
            }
#endif
            if (git_remote_create_anonymous(&remote, repo, url) ||
                git_remote_connect(remote, GIT_DIRECTION_FETCH, NULL, NULL, NULL)) {
                giterr(url);
                goto done;
            }
            const git_remote_head **heads;
            size_t count;
            if (git_remote_ls(&heads, &count, remote)) {
                giterr("list refs");
                goto done;
            }
            if (!exact) {
                int found = 0;
                for (size_t i = 0; i < count; i++) {
                    const char *n = heads[i]->name;
                    if (!strcmp(n, ref) || (strncmp(ref, "refs/", 5) && strcmp(ref, "HEAD") &&
                                            (!strcmp(n, tag) || !strcmp(n, branch)))) {
                        if (found++) {
                            fail("ambiguous ref %s", ref);
                            goto done;
                        }
                        strcpy(chosen, n);
                        oid = heads[i]->oid;
                    }
                }
                if (!found) {
                    fail("unknown git ref: %s", ref);
                    goto done;
                }
            }
            git_fetch_options opts;
            git_fetch_options_init(&opts, GIT_FETCH_OPTIONS_VERSION);
            opts.depth = 1;
            opts.download_tags = GIT_REMOTE_DOWNLOAD_TAGS_NONE;
            char *want = chosen;
            git_strarray wants = {&want, 1};
            if (git_remote_download(remote, &wants, &opts)) {
                giterr(url);
                goto done;
            }
        }
    }
    if ((!obj && git_object_lookup(&obj, repo, &oid, GIT_OBJECT_ANY)) ||
        git_object_peel(&commit, obj, GIT_OBJECT_COMMIT) || git_commit_tree(&tree, (git_commit *)commit)) {
        giterr("read commit");
        goto done;
    }
    if (*sub) {
        if (git_tree_entry_bypath(&entry, tree, sub)) {
            giterr(sub);
            goto done;
        }
        git_tree_free(tree);
        tree = NULL;
        if (git_tree_lookup(&tree, repo, git_tree_entry_id(entry))) {
            giterr(sub);
            goto done;
        }
    }
    if (export_tree(repo, tree, dest))
        goto done;
    git_oid_tostr(result, 41, git_object_id(commit));
    snprintf(result + 40, sizeof result - 40, " %s", chosen);
    ok = 1;
done:
    git_tree_entry_free(entry);
    git_tree_free(tree);
    git_object_free(commit);
    git_object_free(obj);
    git_remote_free(remote);
    git_repository_free(repo);
    git_libgit2_shutdown();
    return ok ? result : NULL;
}
