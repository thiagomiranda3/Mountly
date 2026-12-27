#include <sqlite3.h>
#include <stddef.h>
#include <stdint.h>
typedef struct channel channel;
channel *channel_create(void);
void channel_free(channel *);
void channel_config(channel *, const char *url, const char *user, const char *password,
                    const char *known, const char *key, const char *region, int tls, int64_t rate);
void channel_header(channel *, const char *);
void channel_quote(channel *, const char *);
int channel_run(channel *, const char *method, const char *upload, int64_t offset, int64_t count,
                size_t limit, long *status, unsigned char **output, size_t *size);
const char *channel_error(int);
