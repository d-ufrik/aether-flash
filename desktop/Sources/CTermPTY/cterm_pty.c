#include "cterm_pty.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <util.h>

pid_t cterm_spawn_pty(
    char *const *argv,
    char *const *envp,
    const char *cwd,
    uint16_t cols,
    uint16_t rows,
    int *out_master_fd
) {
    if (!argv || !argv[0] || !out_master_fd) {
        return -1;
    }

    struct winsize ws;
    ws.ws_col = cols > 0 ? cols : 80;
    ws.ws_row = rows > 0 ? rows : 24;
    ws.ws_xpixel = 0;
    ws.ws_ypixel = 0;

    int master_fd = -1;
    int slave_fd = -1;
    char slave_name[PATH_MAX];
    memset(slave_name, 0, sizeof(slave_name));

    if (openpty(&master_fd, &slave_fd, slave_name, NULL, &ws) != 0) {
        return -1;
    }

    int flags = fcntl(master_fd, F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(master_fd, F_SETFL, flags | O_NONBLOCK);
    }
    (void)fcntl(master_fd, F_SETFD, FD_CLOEXEC);
    (void)fcntl(slave_fd, F_SETFD, FD_CLOEXEC);

    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) {
        close(master_fd);
        return -1;
    }

    if (cwd && cwd[0] != '\0') {
        (void)posix_spawn_file_actions_addchdir(&actions, cwd);
    }
    // Opening slave_name without O_NOCTTY after POSIX_SPAWN_SETSID sets the controlling TTY.
    (void)posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, slave_name, O_RDWR, 0);
    (void)posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO);
    (void)posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO);

    posix_spawnattr_t attr;
    if (posix_spawnattr_init(&attr) != 0) {
        posix_spawn_file_actions_destroy(&actions);
        close(master_fd);
        return -1;
    }

    short spawn_flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF;
    (void)posix_spawnattr_setflags(&attr, spawn_flags);
    sigset_t sigdef;
    sigemptyset(&sigdef);
    sigaddset(&sigdef, SIGPIPE);
    sigaddset(&sigdef, SIGINT);
    sigaddset(&sigdef, SIGQUIT);
    sigaddset(&sigdef, SIGTSTP);
    (void)posix_spawnattr_setsigdefault(&attr, &sigdef);

    pid_t pid = -1;
    int rc = posix_spawn(&pid, argv[0], &actions, &attr, argv, envp);

    // Close parent's slave_fd AFTER posix_spawn so master_fd never sees a spurious POLLHUP.
    close(slave_fd);

    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);

    if (rc != 0 || pid <= 0) {
        close(master_fd);
        return -1;
    }

    *out_master_fd = master_fd;
    return pid;
}

int cterm_resize_pty(int master_fd, uint16_t cols, uint16_t rows) {
    if (master_fd < 0 || cols == 0 || rows == 0) {
        return -1;
    }
    struct winsize ws;
    ws.ws_col = cols;
    ws.ws_row = rows;
    ws.ws_xpixel = 0;
    ws.ws_ypixel = 0;
    return ioctl(master_fd, TIOCSWINSZ, &ws);
}
