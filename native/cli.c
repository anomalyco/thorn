#include <wchar.h>

void thorn_cli_init(void) {
#ifdef __APPLE__
    setlocale(LC_CTYPE, "UTF-8");
#else
    setlocale(LC_CTYPE, "C.UTF-8");
#endif
}
// The renderer asks once per event; parsing owns the flags.
static int cli_quiet, cli_run;
void thorn_cli_configure(int quiet, int run) {
    cli_quiet = quiet;
    cli_run = run;
}
int thorn_cli_quiet_enabled(void) { return cli_quiet; }
int thorn_cli_run_mode(void) { return cli_run; }
// One transient line on stderr. Never wrap it: the next update only clears one line.
static volatile sig_atomic_t active;
void thorn_status(const char *s, size_t n) {
    struct winsize size = {0};
    ioctl(2, TIOCGWINSZ, &size);
    unsigned cols = size.ws_col ? size.ws_col : 80;
    if (cols > 28) cols -= 13; // Reserve room for the elapsed time.
    // Compose the row first and write it once with the timer blocked, so the
    // elapsed time never lands inside an escape sequence.
    char row[4096];
    size_t len = 0, keep = sizeof row - 16;
    if (active) { memcpy(row, "\r\033[K", 4); len = 4; }
    if (n) {
        // The only escape sequences emitted by the renderer are SGR.
        unsigned width = 0;
        mbstate_t state = {0};
        for (size_t i = 0; i < n && len < keep;) {
            size_t step = 1;
            if (s[i] == '\033') {
                while (i + step < n && s[i + step - 1] != 'm') step++;
            } else {
                wchar_t wc;
                size_t got = mbrtowc(&wc, s + i, n - i, &state);
                int w = 1;
                if (got == (size_t)-1 || got == (size_t)-2) memset(&state, 0, sizeof state);
                else { step = got ? got : 1; w = wcwidth(wc); }
                if (w > 0 && (width += w) >= cols) break;
            }
            if (len + step > keep) break;
            memcpy(row + len, s + i, step);
            len += step;
            i += step;
        }
        memcpy(row + len, "\033[0m", 4);
        len += 4;
    }
    sigset_t alarm_set, prior;
    sigemptyset(&alarm_set);
    sigaddset(&alarm_set, SIGALRM);
    sigprocmask(SIG_BLOCK, &alarm_set, &prior);
    if (len) (void)write(STDERR_FILENO, row, len);
    active = n != 0;
    sigprocmask(SIG_SETMASK, &prior, NULL);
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
    // Restart interrupted calls such as the store lock's flock.
    struct sigaction action = {.sa_handler = pulse, .sa_flags = SA_RESTART};
    sigemptyset(&action.sa_mask);
    sigaction(SIGALRM, &action, NULL);
    alarm(10);
}
