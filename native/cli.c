#include <wchar.h>

void thorn_cli_init(void) {
#ifdef _WIN32
    setlocale(LC_CTYPE, ".UTF-8");
    const DWORD streams[2] = {STD_OUTPUT_HANDLE, STD_ERROR_HANDLE};
    for (int i = 0; i < 2; i++) {
        HANDLE h = GetStdHandle(streams[i]);
        DWORD mode = 0;
        if (h && h != INVALID_HANDLE_VALUE && GetConsoleMode(h, &mode))
            SetConsoleMode(h, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
    }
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
    if (!h || h == INVALID_HANDLE_VALUE)
        return;
    DWORD mode = 0, wrote = 0;
    if (GetConsoleMode(h, &mode)) {
        int wn = MultiByteToWideChar(CP_UTF8, 0, s, (int)n, NULL, 0);
        if (wn > 0) {
            wchar_t *w = (wchar_t *)malloc((size_t)wn * sizeof *w);
            if (w) {
                MultiByteToWideChar(CP_UTF8, 0, s, (int)n, w, wn);
                WriteConsoleW(h, w, (DWORD)wn, &wrote, NULL);
                free(w);
                return;
            }
        }
    }
    WriteFile(h, s, (DWORD)n, &wrote, NULL);
}

static BOOL WINAPI win_ignore_ctrl(DWORD type) {
    return type == CTRL_C_EVENT || type == CTRL_BREAK_EVENT;
}

static int win_has_exec_ext(const char *name) {
    const char *dot = strrchr(name, '.');
    return dot && (!_stricmp(dot, ".exe") || !_stricmp(dot, ".com") ||
                   !_stricmp(dot, ".cmd") || !_stricmp(dot, ".bat"));
}

static int win_system_cmd(char *out, size_t cap) {
    wchar_t sys[MAX_PATH];
    UINT n = GetSystemDirectoryW(sys, MAX_PATH);
    if (n == 0 || n >= MAX_PATH)
        return 0;
    char *utf = win_utf8_dup(sys);
    if (!utf)
        return 0;
    int len = snprintf(out, cap, "%s\\cmd.exe", utf);
    free(utf);
    return len > 0 && (size_t)len < cap;
}

// Search only the provided PATH entries in order so cwd, the directory holding
// thorn.exe, and System32 cannot shadow a selected package command.
static int win_find_command(const char *path, const char *cmd, int allow_shell, char *out, size_t cap) {
    static const char *const exts[] = {".exe", ".com", ".cmd", ".bat"};
    if (strchr(cmd, '/') || strchr(cmd, '\\') || strchr(cmd, ':')) {
        if (thorn_executable(cmd) && snprintf(out, cap, "%s", cmd) < (int)cap)
            return 1;
        if (!win_has_exec_ext(cmd)) {
            for (size_t e = 0; e < 4; e++) {
                if (snprintf(out, cap, "%s%s", cmd, exts[e]) < (int)cap && thorn_executable(out))
                    return 1;
            }
        }
        return 0;
    }
    int has_ext = win_has_exec_ext(cmd);
    const char *p = path;
    while (*p) {
        const char *semi = strchr(p, ';');
        size_t dlen = semi ? (size_t)(semi - p) : strlen(p);
        int is_abs = (dlen >= 3 && ((p[0] >= 'a' && p[0] <= 'z') || (p[0] >= 'A' && p[0] <= 'Z')) &&
                      p[1] == ':' && (p[2] == '\\' || p[2] == '/')) ||
                     (dlen >= 3 && p[0] == '\\' && p[1] == '\\' && p[2] != '\\' && p[2] != '/');
        while (dlen > 0 && (p[dlen - 1] == '/' || p[dlen - 1] == '\\'))
            dlen--;
        if (is_abs && dlen > 0) {
            if (has_ext) {
                if (snprintf(out, cap, "%.*s\\%s", (int)dlen, p, cmd) < (int)cap && thorn_executable(out))
                    return 1;
            } else {
                for (size_t e = 0; e < 4; e++) {
                    if (snprintf(out, cap, "%.*s\\%s%s", (int)dlen, p, cmd, exts[e]) < (int)cap &&
                        thorn_executable(out))
                        return 1;
                }
            }
        }
        if (!semi)
            break;
        p = semi + 1;
    }
    if (allow_shell && !_stricmp(cmd, "cmd.exe"))
        return win_system_cmd(out, cap);
    return 0;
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

// Quote one token for `cmd.exe /d /v:off /s /c "<inner>"`. Inside double quotes
// cmd.exe treats whitespace and & | < > ^ ( ) ; , = literally, but it does not
// recognize \" as an escape and still expands %VAR% and splits on CR/LF. Fail
// closed on those characters instead of risking command injection.
static char *win_quote_cmd_arg(const char *arg, int always_quote, const char *cmd_name) {
    size_t len = strlen(arg);
    int need = always_quote || len == 0;
    for (size_t i = 0; i < len; i++) {
        char c = arg[i];
        if (c == '"' || c == '%' || c == '\r' || c == '\n') {
            fail("%s: cannot safely pass argument containing '\"', '%%', or newline to batch file", cmd_name);
            return NULL;
        }
        if (c == ' ' || c == '\t' || c == '\v' || c == '\f' ||
            c == '&' || c == '|' || c == '<' || c == '>' || c == '^' ||
            c == '(' || c == ')' || c == ';' || c == ',' || c == '=')
            need = 1;
    }
    char *out = (char *)malloc(len + (need ? 3 : 1));
    if (!out) {
        fail("out of memory building command line");
        return NULL;
    }
    if (need) {
        out[0] = '"';
        memcpy(out + 1, arg, len);
        out[len + 1] = '"';
        out[len + 2] = 0;
    } else {
        memcpy(out, arg, len + 1);
    }
    return out;
}

static char *win_build_cmd_command(const char *resolved, char **argv) {
    static const char prefix[] = "cmd.exe /d /v:off /s /c \"";
    size_t cap = 256, len = sizeof prefix - 1;
    char *line = (char *)malloc(cap);
    if (!line) {
        fail("out of memory building command line");
        return NULL;
    }
    memcpy(line, prefix, len);
    line[len] = 0;
    for (size_t i = 0; argv[i]; i++) {
        const char *tok = i == 0 ? resolved : argv[i];
        char *quoted = win_quote_cmd_arg(tok, i == 0, argv[0]);
        if (!quoted) {
            free(line);
            return NULL;
        }
        size_t qlen = strlen(quoted);
        if (len + qlen + 3 > cap) {
            while (len + qlen + 3 > cap)
                cap *= 2;
            char *grown = (char *)realloc(line, cap);
            if (!grown) {
                free(quoted);
                free(line);
                fail("out of memory building command line");
                return NULL;
            }
            line = grown;
        }
        if (i)
            line[len++] = ' ';
        memcpy(line + len, quoted, qlen);
        len += qlen;
        free(quoted);
    }
    line[len++] = '"';
    line[len] = 0;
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
        unsigned width = 0;
        for (size_t i = 0; i < n && len < keep;) {
            size_t step = 1;
            if (s[i] == '\033') {
                while (i + step < n && s[i + step - 1] != 'm')
                    step++;
            } else {
                unsigned char b = (unsigned char)s[i];
                if ((b & 0xe0u) == 0xc0u)
                    step = 2;
                else if ((b & 0xf0u) == 0xe0u)
                    step = 3;
                else if ((b & 0xf8u) == 0xf0u)
                    step = 4;
                if (i + step > n)
                    break;
                if (++width >= cols)
                    break;
            }
            if (len + step > keep)
                break;
            memcpy(row + len, s + i, step);
            len += step;
            i += step;
        }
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
    char *native_path = _strdup(path);
    if (!native_path)
        return fail("out of memory");
    for (char *p = native_path; *p; p++)
        if (*p == '/')
            *p = '\\';
    char resolved[PATH_MAX];
    if (!win_find_command(native_path, argv[0], *prompt != 0, resolved, sizeof resolved)) {
        free(native_path);
        return fail("%s: command not found", argv[0]);
    }
    for (char *p = resolved; *p; p++)
        if (*p == '/')
            *p = '\\';
    int set_ok = win_set_env(L"PATH", native_path);
    free(native_path);
    if (!set_ok)
        return fail("cannot set PATH");
    if (*prompt && !win_set_env(L"PROMPT", prompt))
        return fail("cannot set PROMPT");
    char app[PATH_MAX];
    char *line = NULL;
    if (win_is_batch_name(resolved)) {
        if (!win_system_cmd(app, sizeof app))
            return fail("cannot locate cmd.exe");
        line = win_build_cmd_command(resolved, argv);
        if (!line)
            return -1;
    } else {
        snprintf(app, sizeof app, "%s", resolved);
        char *saved0 = argv[0];
        argv[0] = resolved;
        line = win_build_command(argv);
        argv[0] = saved0;
    }
    if (!line)
        return fail("out of memory building command line");
    wchar_t *wapp = win_wide_path(app);
    wchar_t *wline = win_wide(line);
    free(line);
    if (!wapp || !wline) {
        free(wapp);
        free(wline);
        return fail("%s: invalid command line", argv[0]);
    }
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof si);
    memset(&pi, 0, sizeof pi);
    si.cb = sizeof si;
    fflush(NULL);
    SetConsoleCtrlHandler(win_ignore_ctrl, TRUE);
    BOOL ok = CreateProcessW(wapp, wline, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi);
    DWORD err = GetLastError();
    free(wapp);
    free(wline);
    if (!ok) {
        SetConsoleCtrlHandler(win_ignore_ctrl, FALSE);
        return fail("%s: Win32 %lu", argv[0], (unsigned long)err);
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD code = 1;
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    fflush(NULL);
    ExitProcess(code);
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
