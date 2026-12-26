// Minimal CRT-free Windows command shim for user profile installs.
// Reads the appended THORNSHM trailer to find the profile pointer file,
// resolves its relative target, and forwards the raw command-line tail.
// Requires no Developer Mode or administrator privileges and keeps the
// target's own directory for sibling DLL and data lookup.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#define SHIM_MAX_PATH 4096
#define SHIM_MAGIC "THORNSHM"
#define SHIM_TRAILER 12

// Static buffers avoid stack probes (__chkstk) under /nodefaultlib.
static wchar_t g_self[SHIM_MAX_PATH];
static wchar_t g_pointer[SHIM_MAX_PATH];
static wchar_t g_rel[SHIM_MAX_PATH];
static wchar_t g_joined[SHIM_MAX_PATH * 2];
static wchar_t g_target[SHIM_MAX_PATH];
static char g_buf[SHIM_MAX_PATH];

static void die(const char *msg) {
    HANDLE err = GetStdHandle(STD_ERROR_HANDLE);
    if (err && err != INVALID_HANDLE_VALUE) {
        DWORD len = 0, wrote = 0;
        while (msg[len])
            len++;
        WriteFile(err, msg, len, &wrote, NULL);
    }
    ExitProcess(127);
}

static BOOL WINAPI ignore_ctrl(DWORD type) {
    return type == CTRL_C_EVENT || type == CTRL_BREAK_EVENT;
}

static int read_exact(HANDLE h, void *dst, DWORD need) {
    BYTE *p = (BYTE *)dst;
    DWORD off = 0;
    while (off < need) {
        DWORD got = 0;
        if (!ReadFile(h, p + off, need - off, &got, NULL) || got == 0)
            return 0;
        off += got;
    }
    return 1;
}

static DWORD wlen(const wchar_t *s) {
    DWORD n = 0;
    while (s[n])
        n++;
    return n;
}

static void wcopy(wchar_t *dst, const wchar_t *src, DWORD n) {
    volatile wchar_t *d = dst;
    for (DWORD i = 0; i < n; i++)
        d[i] = src[i];
}

// Skip argv[0] in the raw Windows command line, preserving all remaining
// whitespace and quoting verbatim for the target executable.
static const wchar_t *arg_tail(const wchar_t *cmd) {
    const wchar_t *p = cmd;
    while (*p == L' ' || *p == L'\t')
        p++;
    if (*p == L'"') {
        p++;
        while (*p && *p != L'"')
            p++;
        if (*p == L'"')
            p++;
    } else {
        while (*p && *p != L' ' && *p != L'\t')
            p++;
    }
    return p;
}

static int load_pointer_path(void) {
    DWORD n = GetModuleFileNameW(NULL, g_self, SHIM_MAX_PATH);
    if (n == 0 || n >= SHIM_MAX_PATH)
        return 0;
    HANDLE h = CreateFileW(g_self, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE)
        return 0;
    LARGE_INTEGER size;
    if (!GetFileSizeEx(h, &size) || size.QuadPart < SHIM_TRAILER) {
        CloseHandle(h);
        return 0;
    }
    LARGE_INTEGER pos;
    pos.QuadPart = size.QuadPart - SHIM_TRAILER;
    BYTE tail[SHIM_TRAILER];
    if (!SetFilePointerEx(h, pos, NULL, FILE_BEGIN) || !read_exact(h, tail, SHIM_TRAILER)) {
        CloseHandle(h);
        return 0;
    }
    const char *magic = SHIM_MAGIC;
    for (int i = 0; i < 8; i++) {
        if (tail[4 + i] != (BYTE)magic[i]) {
            CloseHandle(h);
            return 0;
        }
    }
    DWORD plen = (DWORD)tail[0] | ((DWORD)tail[1] << 8) | ((DWORD)tail[2] << 16) | ((DWORD)tail[3] << 24);
    if (plen == 0 || plen >= SHIM_MAX_PATH || (LONGLONG)plen + SHIM_TRAILER > size.QuadPart) {
        CloseHandle(h);
        return 0;
    }
    pos.QuadPart = size.QuadPart - SHIM_TRAILER - (LONGLONG)plen;
    if (!SetFilePointerEx(h, pos, NULL, FILE_BEGIN) || !read_exact(h, g_buf, plen)) {
        CloseHandle(h);
        return 0;
    }
    CloseHandle(h);
    g_buf[plen] = 0;
    int wn = MultiByteToWideChar(CP_UTF8, 0, g_buf, (int)plen, g_pointer, SHIM_MAX_PATH - 1);
    if (wn <= 0)
        return 0;
    g_pointer[wn] = 0;
    for (int i = 0; i < wn; i++)
        if (g_pointer[i] == L'/')
            g_pointer[i] = L'\\';
    return 1;
}

static int resolve_target(void) {
    HANDLE h = CreateFileW(g_pointer, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE)
        return 0;
    DWORD got = 0;
    BOOL ok = ReadFile(h, g_buf, SHIM_MAX_PATH - 1, &got, NULL);
    CloseHandle(h);
    if (!ok || got == 0)
        return 0;
    while (got > 0 && (g_buf[got - 1] == '\n' || g_buf[got - 1] == '\r'))
        got--;
    if (got == 0)
        return 0;
    int rn = MultiByteToWideChar(CP_UTF8, 0, g_buf, (int)got, g_rel, SHIM_MAX_PATH - 1);
    if (rn <= 0)
        return 0;
    g_rel[rn] = 0;
    for (int i = 0; i < rn; i++)
        if (g_rel[i] == L'/')
            g_rel[i] = L'\\';
    DWORD plen = wlen(g_pointer);
    DWORD dir_end = 0;
    for (DWORD i = 0; i < plen; i++)
        if (g_pointer[i] == L'\\')
            dir_end = i;
    if (dir_end == 0 || dir_end + 1 + (DWORD)rn + 1 > SHIM_MAX_PATH * 2)
        return 0;
    wcopy(g_joined, g_pointer, dir_end);
    g_joined[dir_end] = L'\\';
    wcopy(g_joined + dir_end + 1, g_rel, (DWORD)rn + 1);
    DWORD fn = GetFullPathNameW(g_joined, SHIM_MAX_PATH, g_target, NULL);
    return fn > 0 && fn < SHIM_MAX_PATH;
}

void shim_main(void) {
    if (!load_pointer_path())
        die("thorn: broken command shim\r\n");
    if (!resolve_target())
        die("thorn: installed command is missing from the active profile\r\n");
    const wchar_t *tail = arg_tail(GetCommandLineW());
    DWORD tlen = wlen(g_target);
    DWORD alen = wlen(tail);
    DWORD total = tlen + alen + 3;
    wchar_t *line = (wchar_t *)HeapAlloc(GetProcessHeap(), 0, (SIZE_T)total * sizeof(wchar_t));
    if (!line)
        die("thorn: out of memory\r\n");
    line[0] = L'"';
    wcopy(line + 1, g_target, tlen);
    line[1 + tlen] = L'"';
    wcopy(line + 2 + tlen, tail, alen + 1);

    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    SecureZeroMemory(&si, sizeof si);
    SecureZeroMemory(&pi, sizeof pi);
    si.cb = sizeof si;

    SetConsoleCtrlHandler(ignore_ctrl, TRUE);
    if (!CreateProcessW(g_target, line, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) {
        HeapFree(GetProcessHeap(), 0, line);
        die("thorn: cannot start installed command\r\n");
    }
    HeapFree(GetProcessHeap(), 0, line);
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD code = 1;
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    ExitProcess(code);
}
