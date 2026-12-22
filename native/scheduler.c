#ifdef _WIN32
// Parallel build workers use fork without exec and are Linux-only.
const char *thorn_spool(void) { return NULL; }
int thorn_worker(uint64_t step, const char *events) {
    (void)step;
    (void)events;
    return fail("parallel build workers are not supported on Windows");
}
int64_t thorn_finished(void) { return fail("no build workers"); }
void thorn_drain(void) {}
#else
// Workers fork without exec, so jobs > 1 is only for single-threaded hosts.
// Each scheduling thread tracks and reaps only the children it launched.
#ifdef __linux__
#include <poll.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#endif

static _Thread_local struct {
    pid_t pid;
    int fd;
    uint64_t step;
} workers[16];

// A worker records its progress here for the driver to replay.
static char spool[PATH_MAX];
const char *thorn_spool(void) { return *spool ? spool : NULL; }

int thorn_worker(uint64_t step, const char *events) {
    if (strlen(events) >= sizeof spool) return fail("worker event path too long");
    size_t i = 0;
    while (i < 16 && workers[i].pid) i++;
    if (i == 16) return fail("too many build workers");
#ifdef __linux__
    pid_t parent = getpid();
#endif
    pid_t pid = fork();
    if (pid < 0) return fail("fork: %s", strerror(errno));
    if (!pid) {
        // Don't keep the inherited store lock alive after the driver dies.
#ifdef __linux__
        if (prctl(PR_SET_PDEATHSIG, SIGTERM) || getppid() != parent) _exit(1);
#endif
        strcpy(spool, events);
        return 0;
    }
    workers[i].pid = pid;
    workers[i].step = step;
    workers[i].fd = -1;
#if defined(__linux__) && defined(SYS_pidfd_open)
    workers[i].fd = syscall(SYS_pidfd_open, pid, 0);
#endif
    return 1;
}

static void forget(size_t i) {
    if (workers[i].fd >= 0) close(workers[i].fd);
    workers[i].pid = 0;
}

// Returns the step of the next exited worker. The worker's result files say
// whether it succeeded; the error text describes how it exited.
int64_t thorn_finished(void) {
    for (;;) {
#ifdef __linux__
        struct pollfd fds[16];
        nfds_t n = 0;
#endif
        int timeout = -1, live = 0;
        for (size_t i = 0; i < 16; i++) {
            if (!workers[i].pid) continue;
            int status;
            pid_t pid = waitpid(workers[i].pid, &status, WNOHANG);
            if (pid < 0 && errno == EINTR) pid = 0;
            if (pid < 0 && errno != ECHILD) return fail("waiting for build: %s", strerror(errno));
            if (pid) {
                // ECHILD: the host ignores SIGCHLD and the kernel reaped it.
                if (pid < 0) fail("build worker exited");
                else if (WIFSIGNALED(status)) fail("build worker killed by signal %d", WTERMSIG(status));
                else fail("build worker exited with status %d", WEXITSTATUS(status));
                forget(i);
                return workers[i].step;
            }
            live = 1;
#ifdef __linux__
            if (workers[i].fd >= 0) fds[n++] = (struct pollfd){.fd = workers[i].fd, .events = POLLIN};
            else
#endif
                timeout = 5;
        }
        if (!live) return fail("no build workers");
#ifdef __linux__
        poll(fds, n, timeout);
#else
        usleep(timeout * 1000);
#endif
    }
}

void thorn_drain(void) {
    // SIGTERM is handled as cancellation inside Casket. Wait for cleanup
    // before the driver's defer removes the run directory, then force it.
    for (size_t i = 0; i < 16; i++)
        if (workers[i].pid) kill(workers[i].pid, SIGTERM);
    for (int tick = 0;; tick++) {
        int live = 0;
        for (size_t i = 0; i < 16; i++) {
            if (!workers[i].pid) continue;
            pid_t pid = waitpid(workers[i].pid, NULL, tick < 1000 ? WNOHANG : 0);
            if (pid > 0 || (pid < 0 && errno != EINTR)) forget(i);
            else live = 1;
        }
        if (!live) return;
        if (tick == 999)
            for (size_t i = 0; i < 16; i++)
                if (workers[i].pid) kill(workers[i].pid, SIGKILL);
        usleep(10000);
    }
}

#endif
