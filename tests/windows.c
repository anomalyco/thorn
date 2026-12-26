// Standalone helper executable for tests/windows.ps1.
// Acts both as a sandboxed build tool (inside Casket LPAC) and as a built
// package command (reading a sibling data file next to its own executable).
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int write_file(const char *path, const char *text) {
    FILE *f = fopen(path, "wb");
    if (!f)
        return 0;
    size_t n = strlen(text);
    int ok = fwrite(text, 1, n, f) == n;
    if (fclose(f) != 0)
        ok = 0;
    return ok;
}

static int read_file(const char *path, char *buf, size_t cap) {
    FILE *f = fopen(path, "rb");
    if (!f)
        return 0;
    size_t n = fread(buf, 1, cap - 1, f);
    fclose(f);
    buf[n] = 0;
    return 1;
}

static int copy_self(const char *dst) {
    char self[MAX_PATH * 4];
    DWORD n = GetModuleFileNameA(NULL, self, sizeof self);
    if (n == 0 || n >= sizeof self)
        return 0;
    return CopyFileA(self, dst, FALSE) != 0;
}

static int check_no_network(int port) {
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0)
        return 1;
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    int blocked = 1;
    if (s != INVALID_SOCKET) {
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof addr);
        addr.sin_family = AF_INET;
        addr.sin_port = htons((u_short)port);
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(s, (struct sockaddr *)&addr, sizeof addr) == 0)
            blocked = 0;
        closesocket(s);
    }
    WSACleanup();
    return blocked;
}

static int cmd_emit(int argc, char **argv) {
    const char *out = getenv("out");
    const char *name = argc > 2 ? argv[2] : "probe";
    const char *msg = argc > 3 ? argv[3] : "ok";
    if (!out || !*out) {
        fprintf(stderr, "missing out env\n");
        return 2;
    }
    // Verify clean sandbox environment and optional isolation checks.
    if (getenv("THORN_HOST_LEAK")) {
        fprintf(stderr, "host env leaked into sandbox\n");
        return 3;
    }
    const char *port_env = getenv("CHECK_PORT");
    if (port_env && *port_env && !check_no_network(atoi(port_env))) {
        fprintf(stderr, "loopback network was reachable inside sandbox\n");
        return 4;
    }
    const char *hidden = getenv("CHECK_HIDDEN");
    if (hidden && *hidden) {
        FILE *f = fopen(hidden, "rb");
        if (f) {
            fclose(f);
            fprintf(stderr, "host file was readable inside sandbox: %s\n", hidden);
            return 5;
        }
    }
    char bin[4096], exe[4096], tag[4096];
    snprintf(bin, sizeof bin, "%s\\bin", out);
    if (!CreateDirectoryA(bin, NULL) && GetLastError() != ERROR_ALREADY_EXISTS) {
        fprintf(stderr, "mkdir %s failed (%lu)\n", bin, (unsigned long)GetLastError());
        return 6;
    }
    snprintf(exe, sizeof exe, "%s\\%s.exe", bin, name);
    if (!copy_self(exe)) {
        fprintf(stderr, "copy self to %s failed\n", exe);
        return 7;
    }
    // Optional source file and $deps file are appended to the sibling tag file.
    char payload[4096];
    snprintf(payload, sizeof payload, "%s", msg);
    const char *src_file = getenv("READ_SRC");
    if (src_file && *src_file) {
        char extra[1024];
        if (!read_file(src_file, extra, sizeof extra)) {
            fprintf(stderr, "cannot read source %s\n", src_file);
            return 8;
        }
        size_t len = strlen(payload);
        snprintf(payload + len, sizeof payload - len, ":%s", extra);
    }
    const char *dep_file = getenv("READ_DEP");
    if (dep_file && *dep_file) {
        const char *deps = getenv("deps");
        char dp[4096], extra[1024];
        if (!deps || !*deps) {
            fprintf(stderr, "missing deps env\n");
            return 9;
        }
        snprintf(dp, sizeof dp, "%s\\%s", deps, dep_file);
        if (!read_file(dp, extra, sizeof extra)) {
            fprintf(stderr, "cannot read dep %s\n", dp);
            return 10;
        }
        size_t len = strlen(payload);
        snprintf(payload + len, sizeof payload - len, ":%s", extra);
    }
    snprintf(tag, sizeof tag, "%s\\%s.txt", bin, name);
    if (!write_file(tag, payload)) {
        fprintf(stderr, "cannot write %s\n", tag);
        return 11;
    }
    const char *extra_cmd = getenv("EXTRA_CMD");
    if (extra_cmd && *extra_cmd) {
        snprintf(exe, sizeof exe, "%s\\%s.exe", bin, extra_cmd);
        snprintf(tag, sizeof tag, "%s\\%s.txt", bin, extra_cmd);
        if (!copy_self(exe) || !write_file(tag, payload))
            return 12;
    }
    const char *batch_cmd = getenv("BATCH_CMD");
    if (batch_cmd && *batch_cmd) {
        char bat[4096], body[512];
        snprintf(bat, sizeof bat, "%s\\%s.cmd", bin, batch_cmd);
        snprintf(body, sizeof body, "@echo off\r\necho batch:%s:%%1\r\n", payload);
        if (!write_file(bat, body))
            return 13;
    }
    const char *dev = getenv("dev");
    if (dev && *dev) {
        char inc[4096], hdr[4096];
        snprintf(inc, sizeof inc, "%s\\include", dev);
        CreateDirectoryA(inc, NULL);
        snprintf(hdr, sizeof hdr, "%s\\info.txt", inc);
        if (!write_file(hdr, payload))
            return 14;
    }
    // Emit noise to stdout/stderr to prove Thorn captures build logs cleanly.
    printf("build-stdout-noise\n");
    fprintf(stderr, "build-stderr-noise\n");
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--emit") == 0)
        return cmd_emit(argc, argv);
    if (argc > 1 && strcmp(argv[1], "--fail") == 0) {
        fprintf(stderr, "fixture-diagnostic-marker\n");
        return 17;
    }
    if (argc > 1 && strcmp(argv[1], "--leak-out") == 0) {
        const char *out = getenv("out");
        char p[4096];
        snprintf(p, sizeof p, "%s\\leak.txt", out ? out : ".");
        return write_file(p, out ? out : "") ? 0 : 1;
    }
    if (argc > 1 && strcmp(argv[1], "--echo-args") == 0) {
        for (int i = 2; i < argc; i++)
            printf("[%s]\n", argv[i]);
        return 0;
    }
    if (argc > 2 && strcmp(argv[1], "--exit") == 0)
        return atoi(argv[2]);

    // Default mode: read sibling <exe-stem>.txt next to our real executable path
    // so tests verify that profile shims preserve the target's own directory.
    char self[MAX_PATH * 4];
    DWORD n = GetModuleFileNameA(NULL, self, sizeof self);
    if (n == 0 || n >= sizeof self)
        return 20;
    char *dot = strrchr(self, '.');
    if (!dot)
        return 21;
    strcpy(dot, ".txt");
    char msg[4096];
    if (!read_file(self, msg, sizeof msg)) {
        fprintf(stderr, "missing sibling data: %s\n", self);
        return 22;
    }
    printf("%s\n", msg);
    return 0;
}
