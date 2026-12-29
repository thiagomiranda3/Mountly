#include "CMount.h"
#include <errno.h>
#include <sys/file.h>
#include <unistd.h>

// O_EXLOCK belongs to the open file description. Explicitly end ownership
// before close, even if an incidental reference outlives our descriptor.
void claim_unlock_and_close(int fd) {
  while (flock(fd, LOCK_UN) != 0 && errno == EINTR) {}
  close(fd);
}
