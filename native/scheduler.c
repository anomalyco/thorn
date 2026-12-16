// The CLI is single-threaded. Fork before entering build_step so Casket's
// signal mask, build log descriptors and native library state are per worker.
#ifdef __linux__
#include <sys/prctl.h>
#endif

static struct {
    pid_t pid;
    uint64_t step;
} workers[16];

int thorn_worker(uint64_t step) {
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
        return 0;
    }
    workers[i].pid = pid;
    workers[i].step = step;
    return 1;
}

// Only workers are direct children of the driver. A result file alone is
// insufficient: a crash during the write must never release a dependent.
int64_t thorn_finished(void) {
    int status;
    pid_t pid;
    do pid = waitpid(-1, &status, 0); while (pid < 0 && errno == EINTR);
    if (pid < 0) return fail("waiting for build: %s", strerror(errno));
    for (size_t i = 0; i < 16; i++) {
        if (workers[i].pid != pid) continue;
        workers[i].pid = 0;
        if (WIFSIGNALED(status))
            return fail("build worker killed by signal %d", WTERMSIG(status));
        if (!WIFEXITED(status) || WEXITSTATUS(status)) return fail("build worker failed");
        return workers[i].step;
    }
    return fail("unexpected child process");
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
