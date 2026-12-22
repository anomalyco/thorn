#include <wchar.h>

void thorn_cli_init(void) {
#ifdef _WIN32
    setlocale(LC_CTYPE, ".UTF-8");
#elif defined(__APPLE__)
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
#ifdef _WIN32
static volatile int active;
#else
static volatile sig_atomic_t active;
#endif

#ifdef _WIN32
static void win_stderr_write(const char *s, size_t n) {
    if (!n)
        return;
    HANDLE h = GetStdHandle(STD_ERROR_HANDLE);
    DWORD wrote = 0;
    if (h != INVALID_HANDLE_VALUE && h != NULL)
        WriteFile(h, s, (DWORD)n, &wrote, NULL);
}

static char *win_quote_arg(const char *arg) {
    size_t len = strlen(arg);
    int need = *arg == 0;
    for (size_t i = 0; i < len; i++)
        if (arg[i] == ' ' || arg[i] == '\t' || arg[i] == '"' || arg[i] == '\n' || arg[i] == '\v')
            need = 1;
    if (!need) {
        char *out = (char *)malloc(len + 1);
        if (out)
            memcpy(out, arg, len + 1);
        return out;
    }
    size_t cap = len * 2 + 4;
    char *out = (char *)malloc(cap);
    if (!out)
        return NULL;
    size_t n = 0;
    out[n++] = '"';
    size_t slashes = 0;
    for (size_t i = 0; i < len; i++) {
        char c = arg[i];
        if (c == '\\') {
            slashes++;
            continue;
        }
        if (c == '"') {
            for (size_t j = 0; j < slashes * 2 + 1; j++)
                out[n++] = '\\';
            out[n++] = '"';
            slashes = 0;
            continue;
        }
        for (size_t j = 0; j < slashes; j++)
            out[n++] = '\\';
        slashes = 0;
        out[n++] = c;
    }
    for (size_t j = 0; j < slashes * 2; j++)
        out[n++] = '\\';
    out[n++] = '"';
    out[n] = 0;
    return out;
}

static char *win_build_command(char **argv) {
    size_t cap = 256, len = 0;
    char *line = (char *)malloc(cap);
    if (!line)
        return NULL;
    line[0] = 0;
    for (size_t i = 0; argv[i]; i++) {
        char *quoted = win_quote_arg(argv[i]);
        if (!quoted) {
            free(line);
            return NULL;
        }
        size_t qlen = strlen(quoted);
        if (len + qlen + 2 > cap) {
            while (len + qlen + 2 > cap)
                cap *= 2;
            char *grown = (char *)realloc(line, cap);
            if (!grown) {
                free(quoted);
                free(line);
                return NULL;
            }
            line = grown;
        }
        if (i)
            line[len++] = ' ';
        memcpy(line + len, quoted, qlen);
        len += qlen;
        line[len] = 0;
        free(quoted);
    }
    return line;
}

static int win_set_env(const wchar_t *name, const char *value) {
    wchar_t *v = win_wide(value);
    if (!v)
        return 0;
    BOOL ok = SetEnvironmentVariableW(name, v);
    free(v);
    return ok != 0;
}
#endif

void thorn_status(const char *s, size_t n) {
#ifdef _WIN32
    unsigned cols = 80;
    CONSOLE_SCREEN_BUFFER_INFO info;
    if (GetConsoleScreenBufferInfo(GetStdHandle(STD_ERROR_HANDLE), &info))
        cols = (unsigned)(info.srWindow.Right - info.srWindow.Left + 1);
    if (cols == 0)
        cols = 80;
    if (cols > 28)
        cols -= 13;
    char row[4096];
    size_t len = 0, keep = sizeof row - 16;
    if (active) {
        memcpy(row, "\r\033[K", 4);
        len = 4;
    }
    if (n) {
        size_t take = n < keep - 4 ? n : keep - 4;
        memcpy(row + len, s, take);
        len += take;
        memcpy(row + len, "\033[0m", 4);
        len += 4;
    }
    win_stderr_write(row, len);
    active = n != 0;
#else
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
#endif
}

int thorn_exec(const char *path, const char *prompt, char **argv) {
    if (!argv || !argv[0] || !*argv[0])
        return fail("missing command");
#ifdef _WIN32
    if (!win_set_env(L"PATH", path))
        return fail("cannot set PATH");
    if (*prompt && !win_set_env(L"PS1", prompt))
        return fail("cannot set PS1");
    char *line = win_build_command(argv);
    if (!line)
        return fail("out of memory building command line");
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof si);
    memset(&pi, 0, sizeof pi);
    si.cb = sizeof si;
    wchar_t *wline = win_wide(line);
    free(line);
    if (!wline)
        return fail("%s: invalid command line", argv[0]);
    BOOL ok = CreateProcessW(NULL, wline, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi);
    DWORD err = GetLastError();
    free(wline);
    if (!ok)
        return fail("%s: Win32 %lu", argv[0], (unsigned long)err);
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD code = 1;
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    fflush(NULL);
    ExitProcess(code);
    return fail("%s: exited unexpectedly", argv[0]);
#else
    setenv("PATH", path, 1);
    if (*prompt)
        setenv("PS1", prompt, 1);
    execvp(argv[0], argv);
    return fail("%s: %s", argv[0], strerror(errno));
#endif
}

#ifndef _WIN32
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
#else
void thorn_pulse(int enabled) {
    (void)enabled;
}
#endif
