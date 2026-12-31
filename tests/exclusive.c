#include "../src/exclusive.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

static void check(const char *dir) {
    char source[1024], destination[1024], body[8];
    snprintf(source, sizeof source, "%s/source.mp4", dir);
    snprintf(destination, sizeof destination, "%s/destination.mp4", dir);
    unlink(source);
    unlink(destination);
    int fd = open(source, O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0 && write(fd, "verified", 8) == 8);
    close(fd);
    assert(MoveExclusive(source, destination) == 0);
    assert(access(source, F_OK) != 0);
    struct stat st;
    assert(stat(destination, &st) == 0 && st.st_size == 8);
    fd = open(destination, O_RDONLY);
    assert(fd >= 0 && read(fd, body, 8) == 8);
    close(fd);
    assert(!memcmp(body, "verified", 8));

    fd = open(source, O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0 && write(fd, "second!!", 8) == 8);
    close(fd);
    errno = 0;
    assert(MoveExclusive(source, destination) == -1 && errno == EEXIST);
    assert(access(source, F_OK) == 0);
    assert(stat(destination, &st) == 0 && st.st_size == 8);
    fd = open(destination, O_RDONLY);
    assert(fd >= 0 && read(fd, body, 8) == 8);
    close(fd);
    assert(!memcmp(body, "verified", 8));
    unlink(source);
    unlink(destination);
}

int main(int argc, char **argv) {
    assert(argc > 1);
    for (int i = 1; i < argc; i++) check(argv[i]);
    puts("ok • exclusive move saves to a free name and preserves an existing file");
    return 0;
}
