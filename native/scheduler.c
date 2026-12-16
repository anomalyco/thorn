// Parallelism is opt-in for single-threaded hosts. Each scheduling thread
// tracks only the children it launched.
#ifdef __linux__
#include <sys/prctl.h>
#endif

static _Thread_local struct {
    pid_t pid;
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
    return 1;
}

// Never reap the host's unrelated children.
int64_t thorn_finished(void) {
    for (;;) {
        int status;
        for (size_t i = 0; i < 16; i++) {
            if (!workers[i].pid) continue;
            pid_t pid = waitpid(workers[i].pid, &status, WNOHANG);
            if (!pid || (pid < 0 && errno == EINTR)) continue;
            if (pid < 0) return fail("waiting for build: %s", strerror(errno));
            workers[i].pid = 0;
            if (WIFSIGNALED(status)) return fail("build worker killed by signal %d", WTERMSIG(status));
            if (!WIFEXITED(status) || WEXITSTATUS(status)) return fail("build worker failed");
            return workers[i].step;
        }
        usleep(5000);
    }
}

void thorn_drain(void) {
    // SIGTERM is handled as cancellation inside Casket. Wait for cleanup
    // before the driver's defer removes the run directory.
    for (size_t i = 0; i < 16; i++)
        if (workers[i].pid) kill(workers[i].pid, SIGTERM);
    for (size_t i = 0; i < 16; i++) {
        if (!workers[i].pid) continue;
        while (waitpid(workers[i].pid, NULL, 0) < 0 && errno == EINTR) {}
        workers[i].pid = 0;
    }
}

int thorn_step_lock(const char *path) {
    int fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) return fail("%s: %s", path, strerror(errno));
    while (flock(fd, LOCK_EX)) {
        if (errno == EINTR) continue;
        close(fd);
        return fail("locking %s", path);
    }
    return fd;
}
