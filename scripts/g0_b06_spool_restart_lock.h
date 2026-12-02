#ifndef B06_SPOOL_RESTART_LOCK_H
#define B06_SPOOL_RESTART_LOCK_H
#include <sys/file.h>
// C shim avoids Swift's Darwin.flock structure/function name collision.
static inline int b06_spool_try_exclusive_lock(int fd) {
    return flock(fd, LOCK_EX | LOCK_NB);
}
#endif
