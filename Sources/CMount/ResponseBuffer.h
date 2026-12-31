#ifndef MOUNTLY_RESPONSE_BUFFER_H
#define MOUNTLY_RESPONSE_BUFFER_H

#include <stddef.h>
#include <sys/mman.h>

// Only for a caller-bounded range. Map anonymous pages so that the last
// slice can return them to the OS without retaining large allocator regions.
// NULL means the caller should fall back to its ordinary heap allocation.
static inline void *mountly_map_response(size_t limit, size_t *mapping_length) {
  if (limit < (1 << 20) || limit > (16 << 20))
    return NULL;
  void *region = mmap(NULL, limit, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE,
                      -1, 0);
  if (region == MAP_FAILED)
    return NULL;
  if (region == NULL) {
    // NULL indicates "no body" at the Swift boundary.
    munmap(region, limit);
    return NULL;
  }
  *mapping_length = limit;
  return region;
}

#endif
