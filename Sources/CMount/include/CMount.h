#include <sqlite3.h>
#include <stddef.h>
#include <stdint.h>
void claim_unlock_and_close(int fd);
typedef struct channel channel;
channel *channel_create(void);
void channel_free(channel *);
void channel_config(channel *, const char *url, const char *user,
                    const char *password, const char *known, const char *key,
                    const char *region, int tls, int64_t rate);
// Observation is private to one editor check. The callback cannot
// authorize a connection, replace a key or change the trust file.
typedef enum {
  SSH_HOST_UNVERIFIED,
  SSH_HOST_MATCH,
  SSH_HOST_MISSING,
  SSH_HOST_MISMATCH
} ssh_host_result;
typedef int (*host_review_fn)(void *, ssh_host_result, const uint8_t *, size_t,
                              int encoded);
void channel_review_host(channel *, host_review_fn, void *);
typedef enum { DAV_RESOURCE_TYPE, DAV_ENTRY_METADATA, DAV_FILE_LOCK } dav_properties;
void channel_propfind(channel *, dav_properties);
void channel_header(channel *, const char *);
/* Copy the bounded request body. No files or helper processes are involved. */
void channel_post_body(channel *, const void *, size_t);
/* The value is borrowed until the next header query or channel reset. */
const char *channel_unique_header(channel *, const char *);
int channel_identity_coding(channel *);
void channel_quote(channel *, const char *);
typedef void (*progress_fn)(void *, int64_t);
void channel_progress(channel *, progress_fn, void *);
/* Checked only during synchronous buffered transfers. Nonzero aborts. */
typedef int (*stop_fn)(void *);
void channel_stop_when(channel *, stop_fn, void *);
/* Only while running. Wakes the owner, never runs or frees a transfer. */
void channel_wake(channel *);
typedef int (*receive_fn)(void *, const unsigned char *, size_t);
void channel_reader(channel *, receive_fn, void *, int64_t);
int channel_interrupted(int);
int channel_short_sftp_stream(int, int64_t, int64_t);
int channel_ftps_control_loss(int, long, long, int64_t, int64_t);
int channel_implicit_ftps_reset(channel *, int);
int channel_ftp_incomplete_list(int, long, size_t);
void channel_request_file_time(channel *);
int channel_file_details(channel *, int64_t *size, int64_t *modified);
void channel_expected_etag(channel *, const char *, int required);
// Ownership passes to the caller even on a short read or transport error.
// Use free() when mapping_length is zero, otherwise munmap the entire
// mapping_length, which may exceed the number of received bytes.
int channel_run(channel *, const char *method, const char *upload,
                int snapshot_fd, int64_t offset, int64_t count,
                int ftp_to_end, int64_t upload_offset, int64_t upload_count,
                size_t limit, long *status, unsigned char **output,
                size_t *size, size_t *mapping_length);
const char *channel_error(int);
const char *channel_etag(channel *);
typedef int (*helper_cancel_fn)(const void *);
// Same output ownership as channel_run, including on error.
int helper_run(char *const argv[], char *const envp[], size_t limit,
               int timeout, unsigned char **output, size_t *size,
               size_t *mapping_length,
               receive_fn reader, void *context, helper_cancel_fn cancelled,
               const void *cancel_context, const uint8_t *input, size_t input_size,
               int working_directory, int input_file);
typedef struct {
  int64_t first_byte_us, uploaded, downloaded;
  int64_t lookup_us, connect_us, ready_us;
  long connections;
  int64_t upload_length;
} channel_metrics;
channel_metrics channel_last_metrics(channel *);
typedef int (*response_header_fn)(void *, const char *, const char *);
int channel_visit_response_headers(channel *, response_header_fn, void *);
int channel_has_version(channel *, const char *);
int channel_no_content_range(channel *);
int channel_lacks_header(channel *, const char *);
