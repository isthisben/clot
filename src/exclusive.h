#pragma once
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

// exFAT and FAT32 reject renamex_np(RENAME_EXCL) with ENOTSUP. Reserve the
// destination exclusively there, then replace the placeholder with the take.
static inline int MoveExclusive(const char *source, const char *destination) {
    if (!renamex_np(source, destination, RENAME_EXCL)) return 0;
    if (errno != ENOTSUP && errno != EINVAL && errno != ENOSYS) return -1;
    int fd = open(destination, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return -1;
    close(fd);
    if (!rename(source, destination)) return 0;
    int error = errno;
    unlink(destination);
    errno = error;
    return -1;
}
