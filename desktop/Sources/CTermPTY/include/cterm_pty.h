#ifndef CTERM_PTY_H
#define CTERM_PTY_H

#include <stdint.h>
#include <sys/types.h>

/// Spawn `argv[0]` attached to a fresh pseudo-terminal with controlling TTY.
/// Pure async-signal-safe C between forkpty() and execve().
/// Returns the child PID (> 0) on success and writes the master FD to *out_master_fd,
/// or returns -1 on error.
pid_t cterm_spawn_pty(
    char *const *argv,
    char *const *envp,
    const char *cwd,
    uint16_t cols,
    uint16_t rows,
    int *out_master_fd
);

/// Notify the PTY of a terminal resize (sends SIGWINCH to foreground process group).
int cterm_resize_pty(int master_fd, uint16_t cols, uint16_t rows);

#endif
