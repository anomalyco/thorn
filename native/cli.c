void thorn_cli_init(void) {
#ifdef __APPLE__
    setlocale(LC_CTYPE, "UTF-8");
#else
    // Keep name resolution inside static libc, even with systemd NSS plugins installed.
    __nss_configure_lookup("hosts", "files dns");
    setlocale(LC_CTYPE, "C.UTF-8");
#endif
}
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
int thorn_exec(const char *path, const char *prompt, char **argv) {
    if (!argv || !argv[0] || !*argv[0])
        return fail("missing command");
    setenv("PATH", path, 1);
    if (*prompt)
        setenv("PS1", prompt, 1);
    execvp(argv[0], argv);
    return fail("%s: %s", argv[0], strerror(errno));
}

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
    if (active) {
        while (*p == ' ') p++;
        (void)write(STDERR_FILENO, "\033[s  ·  ", sizeof("\033[s  ·  ") - 1);
        (void)write(STDERR_FILENO, p, msg + sizeof(msg) - sizeof(" elapsed\n") - p);
        (void)write(STDERR_FILENO, "\033[u", 3);
    } else {
        (void)write(STDERR_FILENO, msg, sizeof msg - 1);
    }
    alarm(10);
    errno = saved;
}
void thorn_pulse(int enabled) {
    if (!enabled) { alarm(0); return; }
    elapsed = 0;
    signal(SIGALRM, pulse);
    alarm(10);
}
