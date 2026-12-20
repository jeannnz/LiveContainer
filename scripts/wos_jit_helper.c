#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/types.h>
#include <unistd.h>

#ifndef PT_DETACH
#define PT_DETACH 11
#endif
#ifndef PT_ATTACHEXC
#define PT_ATTACHEXC 14
#endif

extern int ptrace(int request, pid_t pid, caddr_t addr, int data);

int main(int argc, char *argv[]) {
    if (argc < 2) {
        return EINVAL;
    }
    char *endptr = NULL;
    long rawPid = strtol(argv[1], &endptr, 10);
    if (!endptr || *endptr != '\0' || rawPid <= 1) {
        return EINVAL;
    }
    pid_t targetPid = (pid_t)rawPid;

    if (ptrace(PT_ATTACHEXC, targetPid, 0, 0) != 0) {
        return errno ? errno : 1;
    }

    // Give XNU a brief moment to stop the target task before detaching so CS_DEBUGGED persists cleanly.
    usleep(10000);
    for (int i = 0; i < 100; i++) {
        if (ptrace(PT_DETACH, targetPid, 0, 0) == 0) {
            return 0;
        }
        if (errno != EBUSY && errno != EAGAIN) {
            break;
        }
        usleep(5000);
    }

    kill(targetPid, SIGCONT);
    return 2;
}
