// SPDX-License-Identifier: GPL-3.0-or-later

// fdatasync answers as fsync does: 0 for a file, EINVAL for a pipe or a socket, EBADF for a
// descriptor that is not open.
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <unistd.h>

// libsystem_kernel has it; <unistd.h> does not declare it.
int fdatasync(int fd);

int main(void) {
  char path[] = "/tmp/syncfile.XXXXXX";
  int fd = mkstemp(path);
  assert(fd >= 0 && unlink(path) == 0 && write(fd, "x", 1) == 1);
  assert(fdatasync(fd) == 0);
  int fds[2], sock = socket(AF_UNIX, SOCK_STREAM, 0);
  assert(pipe(fds) == 0 && sock >= 0);
  errno = 0;
  assert(fdatasync(fds[1]) == -1 && errno == EINVAL);
  errno = 0;
  assert(fdatasync(sock) == -1 && errno == EINVAL);
  assert(close(fd) == 0);
  errno = 0;
  assert(fdatasync(fd) == -1 && errno == EBADF);

  assert(close(fds[0]) == 0 && close(fds[1]) == 0 && close(sock) == 0);
  puts("done");
}
