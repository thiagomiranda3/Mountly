#include "CMount.h"
#include "ResponseBuffer.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

// Foundation.Process normalizes arguments to decomposed filenames on macOS.
// Remote object names are byte-sensitive, so pass UTF-8 directly to spawn.
int helper_run(char *const argv[], char *const envp[], size_t limit,
               int timeout, unsigned char **output, size_t *size,
               size_t *mapping_length,
               receive_fn reader, void *context, helper_cancel_fn cancelled,
               const void *cancel_context, const uint8_t *input, size_t input_size,
               int working_directory, int input_file) {
  posix_spawn_file_actions_t actions;
  posix_spawnattr_t attr;
  if (posix_spawn_file_actions_init(&actions))
    return -1;
  if (posix_spawnattr_init(&attr)) {
    posix_spawn_file_actions_destroy(&actions);
    return -1;
  }
  int fds[2] = {-1, -1};
  int source[2] = {-1, -1};
  int result = -1;
  pid_t child = -1;
  *output = NULL;
  *mapping_length = 0;
  *size = 0;
  if (pipe(fds) < 0 ||
      posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT))
    goto cleanup;
  // A local vault operates inside an already-open directory. The
  // plaintext source, if any, is inherited read-only at /dev/fd/3.
  // Change directory before FD 3 is reused, then redirect all stdio
  // before installing the source. No other descriptors are inherited.
  if (working_directory >= 0 &&
      (working_directory < 3 ||
       posix_spawn_file_actions_addfchdir(&actions, working_directory)))
    goto cleanup;
  if (input_file >= 0) {
    int flags = fcntl(input_file, F_GETFL);
    if (working_directory < 0 || input_file < 3 || flags < 0 ||
        (flags & O_ACCMODE) != O_RDONLY)
      goto cleanup;
  }
  if (input_size) {
    // Send at most one atomic write to an empty pipe before spawn. Nothing
    // can block on a child that has stopped reading. Close the writer so a
    // password command sees EOF. Keep the key out of argv and the environment.
    if (!input || input_size > _POSIX_PIPE_BUF || pipe(source) < 0 ||
        fcntl(source[0], F_SETFD, FD_CLOEXEC) ||
        fcntl(source[1], F_SETFD, FD_CLOEXEC) ||
        posix_spawn_file_actions_adddup2(&actions, source[0], 0))
      goto cleanup;
    ssize_t sent;
    do {
      sent = write(source[1], input, input_size);
    } while (sent < 0 && errno == EINTR);
    if (sent < 0 || (size_t)sent != input_size)
      goto cleanup;
    close(source[1]);
    source[1] = -1;
  } else if (posix_spawn_file_actions_addopen(&actions, 0, "/dev/null",
                                              O_RDONLY, 0)) {
    goto cleanup;
  }
  if (posix_spawn_file_actions_adddup2(&actions, fds[1], 1) ||
      posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) ||
      (working_directory < 0 &&
       posix_spawn_file_actions_addchdir(&actions, "/")) ||
      (input_file >= 0 &&
       posix_spawn_file_actions_adddup2(&actions, input_file, 3)) ||
      posix_spawn(&child, argv[0], &actions, &attr, argv, envp))
    goto cleanup;
  close(fds[1]);
  fds[1] = -1;
  if (source[0] >= 0) {
    close(source[0]);
    source[0] = -1;
  }
  uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000 +
                      (uint64_t)timeout * 1000;
  size_t capacity = 0;
  int status = 0;
  for (;;) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000;
    if (now >= deadline || (cancelled && cancelled(cancel_context)))
      break;
    if (fds[0] == -1) {
      pid_t done = waitpid(child, &status, WNOHANG);
      if (done == child) {
        child = -1;
        if (WIFEXITED(status) && WEXITSTATUS(status) == 0)
          result = 0;
        break;
      }
      if (done < 0 && errno != EINTR) {
        child = -1;
        break;
      }
      usleep(5000);
      continue;
    }
    struct pollfd file = {.fd = fds[0], .events = POLLIN};
    int wait = (int)(deadline - now);
    if (reader && wait > 1000)
      wait = 1000;
    // Only an in-flight, explicitly cancellable query needs a short poll.
    if (cancelled && wait > 150)
      wait = 150;
    int ready = poll(&file, 1, wait);
    if (reader && !reader(context, NULL, 0))
      break;
    if ((reader || cancelled) && ready == 0)
      continue;
    if (ready < 0 && errno == EINTR)
      continue;
    if (ready <= 0)
      break;
    if (reader) {
      unsigned char buffer[65536];
      ssize_t count = read(fds[0], buffer, sizeof(buffer));
      if (count < 0 && errno == EINTR)
        continue;
      if (count < 0 || (size_t)count > limit - *size)
        break;
      if (!count) {
        close(fds[0]);
        fds[0] = -1;
        continue;
      }
      if (!reader(context, buffer, (size_t)count))
        break;
      *size += (size_t)count;
      deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000 +
                 (uint64_t)timeout * 1000;
      continue;
    }
    // A range read normally fills the entire buffer. Check for EOF with
    // a separate byte instead of reallocating a multi-MiB result for it.
    if (*size == limit) {
      unsigned char extra;
      ssize_t count = read(fds[0], &extra, 1);
      if (count < 0 && errno == EINTR)
        continue;
      if (count != 0)
        break;
      close(fds[0]);
      fds[0] = -1;
      continue;
    }
    if (*size == capacity) {
      // Range reads can use the same bounded pages as native transfers.
      // Larger, variable-size directory listings still grow on demand.
      if (*mapping_length)
        break;
      size_t next = capacity ? capacity * 2 : 65536;
      if (!capacity && limit <= (8 << 20))
        next = limit;
      if (next > limit)
        next = limit;
      unsigned char *data = NULL;
      if (!capacity && next == limit)
        data = mountly_map_response(limit, mapping_length);
      if (!data)
        data = realloc(*output, next);
      if (!data)
        break;
      *output = data;
      capacity = next;
    }
    ssize_t count = read(fds[0], *output + *size, capacity - *size);
    if (count < 0 && errno == EINTR)
      continue;
    if (count < 0)
      break;
    if (count == 0) {
      close(fds[0]);
      fds[0] = -1;
      continue;
    }
    *size += (size_t)count;
    if (*size > limit)
      break;
  }
  if (child > 0) {
    kill(child, SIGKILL);
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {
    }
  }
cleanup:
  if (source[0] >= 0)
    close(source[0]);
  if (source[1] >= 0)
    close(source[1]);
  if (fds[0] >= 0)
    close(fds[0]);
  if (fds[1] >= 0)
    close(fds[1]);
  posix_spawn_file_actions_destroy(&actions);
  posix_spawnattr_destroy(&attr);
  return result;
}
