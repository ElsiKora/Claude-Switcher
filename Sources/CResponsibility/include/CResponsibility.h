#ifndef CRESPONSIBILITY_H
#define CRESPONSIBILITY_H

#include <spawn.h>
#include <sys/types.h>

// macOS asks the app responsible for a process about that process's privacy
// checks, and a spawned child is its parent's to answer for unless the spawn
// disclaims it. libSystem has had both of these since macOS 10.14; its
// headers don't declare them.

/// With `disclaim` 1, the process spawned with `attrs` answers for itself.
int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t *attrs, int disclaim);

/// The process that answers for `pid`.
pid_t responsibility_get_pid_responsible_for_pid(pid_t pid);

#endif
