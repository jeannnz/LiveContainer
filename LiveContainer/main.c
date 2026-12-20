#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <signal.h>
#include <sys/types.h>
#include <unistd.h>

#ifndef PT_DETACH
#define PT_DETACH 11
#endif
#ifndef PT_ATTACHEXC
#define PT_ATTACHEXC 14
#endif

extern int ptrace(int request, pid_t pid, caddr_t addr, int data);

void* lcShared = 0;

int LiveContainerMainC(int argc, char *argv[], char *envp[]) {
    if (argc >= 2 && strcmp(argv[1], "--lc-enable-jit") == 0) {
        pid_t ppid = getppid();
        if (ptrace(PT_ATTACHEXC, ppid, 0, 0) != 0) {
            _exit(errno ? errno : 1);
        }
        for (int i = 0; i < 100; i++) {
            if (ptrace(PT_DETACH, ppid, (caddr_t)1, 0) == 0) {
                _exit(0);
            }
            if (errno != EBUSY && errno != EAGAIN) {
                break;
            }
            usleep(5000);
        }
        kill(ppid, SIGCONT);
        _exit(2);
    }

    const char *home = getenv("HOME");

    int (*lcMain)(int argc, char *argv[], char *envp[]) = 0;
    
    if (!home) {
        abort();
    }
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/Library/preloadLibraries.txt", home);
    FILE *file = fopen(path, "r");
    if (!file) {
        goto loadlc;
    }
    char line[PATH_MAX];
    while (fgets(line, sizeof(line), file)) {
        // Remove trailing newline if present
        size_t len = strlen(line);
        if (len > 0 && line[len - 1] == '\n') {
            line[len - 1] = '\0';
        }
        dlopen(line, RTLD_LAZY|RTLD_GLOBAL);
    }
    
    fclose(file);
    remove(path);
    
loadlc:
    lcShared = dlopen("@executable_path/Frameworks/LiveContainerShared.framework/LiveContainerShared", RTLD_LAZY|RTLD_GLOBAL);
    lcMain = dlsym(lcShared, "LiveContainerMain");
    __attribute__((musttail)) return lcMain(argc, argv, envp);
}
