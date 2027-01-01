#include "CMount.h"
#include "ResponseBuffer.h"
#include <curl/curl.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>

struct ssh_socket {
  curl_socket_t fd;
  struct ssh_socket *next;
};

struct channel {
  CURL *easy;
  CURLM *multi;
  struct ssh_socket *ssh;
  host_review_fn review;
  void *review_context;
  struct curl_slist *headers, *quote;
  unsigned char *data;
  size_t size, cap, limit, mapping_length;
  receive_fn reader;
  void *reader_context;
  int64_t full, first, length;
  stop_fn stop;
  void *stop_context;
  progress_fn progress;
  void *context;
  int64_t upload_offset, upload_length;
  char *expected_etag;
  int require_etag;
  int sftp, http, attempts;
  int invalid;
};
// A channel is serial and has exactly one peer. Track its SFTP connections
// from creation, including address races and reuse across easy resets.
// Only the owner touches the sockets. libcurl still decides when to close.
static int remember_ssh(void *ctx, curl_socket_t fd, curlsocktype purpose) {
  if (purpose != CURLSOCKTYPE_IPCXN)
    return CURL_SOCKOPT_OK;
  channel *c = ctx;
  struct ssh_socket *s = malloc(sizeof(*s));
  if (!s)
    return CURL_SOCKOPT_ERROR;
  *s = (struct ssh_socket){fd, c->ssh};
  c->ssh = s;
  return CURL_SOCKOPT_OK;
}
static int close_ssh(void *ctx, curl_socket_t fd) {
  channel *c = ctx;
  for (struct ssh_socket **p = &c->ssh; *p; p = &(*p)->next) {
    struct ssh_socket *s = *p;
    if (s->fd == fd) {
      *p = s->next;
      free(s);
      break;
    }
  }
  return close(fd) != 0;
}
static int stopped(channel *c) {
  if (!c->stop || !c->stop(c->stop_context))
    return 0;
  // Removing a stalled SFTP transfer can itself wait for replies during
  // SSH shutdown. End input on this retired read channel before removal.
  for (struct ssh_socket *s = c->ssh; s; s = s->next)
    shutdown(s->fd, SHUT_RD);
  return 1;
}
static pthread_once_t once = PTHREAD_ONCE_INIT;
static void initialize(void) { curl_global_init(CURL_GLOBAL_DEFAULT); }
channel *channel_create(void) {
  pthread_once(&once, initialize);
  channel *c = calloc(1, sizeof(channel));
  if (c && !(c->easy = curl_easy_init())) {
    free(c);
    return NULL;
  }
  // Keep one pool per serial channel for all requests. Switching between
  // easy_perform and multi_perform would strand reusable connections.
  if (c && !(c->multi = curl_multi_init())) {
    curl_easy_cleanup(c->easy);
    free(c);
    return NULL;
  }
  return c;
}
void channel_free(channel *c) {
  if (!c)
    return;
  c->review = NULL;
  c->review_context = NULL;
  curl_easy_cleanup(c->easy);
  curl_multi_cleanup(c->multi);
  curl_slist_free_all(c->headers);
  curl_slist_free_all(c->quote);
  free(c->expected_etag);
  free(c);
}
void channel_reader(channel *c, receive_fn reader, void *context,
                    int64_t full) {
  c->reader = reader;
  c->reader_context = context;
  c->full = full;
}

int channel_interrupted(int error) {
  switch (error) {
  case CURLE_PARTIAL_FILE:
  case CURLE_RECV_ERROR:
  case CURLE_GOT_NOTHING:
  case CURLE_HTTP2_STREAM:
  case CURLE_SEND_ERROR:
    return 1;
  default:
    return 0;
  }
}
// CURLE_SSH covers more than dropped connections. Only classify a
// live download that already handed bytes to the reader and fell short.
int channel_short_sftp_stream(int error, int64_t received, int64_t requested) {
  return error == CURLE_SSH && received > 0 && received < requested;
}

// A reset can reach libcurl while TCP is still connecting or at the
// start of TLS. Never retry a generic handshake or certificate failure.
// Swift additionally requires a buffered, command-free directory read.
int channel_ftps_control_loss(int error, long os, long sent,
                              int64_t ready, int64_t first) {
  if (sent != 0 || ready != 0 || first != 0)
    return 0;
  int reset = os == EPIPE || os == ECONNRESET || os == ECONNABORTED;
  if (error == CURLE_COULDNT_CONNECT)
    return reset || os == ECONNREFUSED || os == 0;
  return error == CURLE_SSL_CONNECT_ERROR && reset;
}

int channel_implicit_ftps_reset(channel *c, int error) {
  if (!c || !c->easy ||
      (error != CURLE_SSL_CONNECT_ERROR && error != CURLE_COULDNT_CONNECT))
    return 0;
  long os = 0, sent = 0;
  curl_off_t ready = 0, first = 0;
  return curl_easy_getinfo(c->easy, CURLINFO_OS_ERRNO, &os) == CURLE_OK &&
         curl_easy_getinfo(c->easy, CURLINFO_REQUEST_SIZE, &sent) == CURLE_OK &&
         curl_easy_getinfo(c->easy, CURLINFO_APPCONNECT_TIME_T, &ready) == CURLE_OK &&
         curl_easy_getinfo(c->easy, CURLINFO_STARTTRANSFER_TIME_T, &first) == CURLE_OK &&
         channel_ftps_control_loss(error, os, sent, ready, first);
}

// Only for a buffered directory LIST. A generic RETR failure also
// covers denials (550). A late abort can follow complete, valid rows.
// On a data connection reset, FTPS can lose the final control reply
// after seeing only a preliminary 125 or 150 and no listing bytes.
int channel_ftp_incomplete_list(int error, long status, size_t received) {
  return (error == CURLE_FTP_COULDNT_RETR_FILE && status == 226 && !received) ||
         (error == CURLE_PARTIAL_FILE && status == 426) ||
         (error == CURLE_RECV_ERROR && (status == 125 || status == 150) &&
          !received);
}

void channel_expected_etag(channel *c, const char *tag, int required) {
  c->require_etag = required;
  free(c->expected_etag);
  c->expected_etag = strdup(tag);
  if (!c->expected_etag)
    c->invalid = 1;
}

// Check the last response only, including trailers once a listing has
// finished. Any Content-Range contradicts a claimed whole representation.
int channel_lacks_header(channel *c, const char *name) {
  struct curl_header *field = NULL;
  CURLHcode result = curl_easy_header(
      c->easy, name, 0, CURLH_HEADER | CURLH_TRAILER, -1, &field);
  return result == CURLHE_MISSING || result == CURLHE_NOHEADERS;
}

int channel_no_content_range(channel *c) {
  return channel_lacks_header(c, "Content-Range");
}

// A trailer cannot supply a missing validator or override the one used
// to authorize the first body byte.
static int valid_version(channel *c, long status) {
  if (!c->expected_etag || status < 200 || status >= 300)
    return 1;
  const char *etag = channel_unique_header(c, "ETag");
  if (etag)
    return strcmp(etag, c->expected_etag) == 0;
  return !c->require_etag && channel_lacks_header(c, "ETag");
}

// Check the response *before* exposing a byte to Finder. An HTTP server
// ignoring Range must not silently serve the beginning of the wrong extent.
static int valid_extent(channel *c) {
  if (c->full < 0 || c->length == 0)
    return 1;
  long status = 0;
  if (curl_easy_getinfo(c->easy, CURLINFO_RESPONSE_CODE, &status) != CURLE_OK)
    return 0;
  if (!valid_version(c, status))
    return 0;
  if (status == 200)
    return c->first == 0 && c->length == c->full &&
           channel_no_content_range(c);
  if (status >= 300)
    return -1;
  struct curl_header *field = NULL;
  if (status != 206 ||
      curl_easy_header(c->easy, "Content-Range", 0, CURLH_HEADER, -1, &field) !=
          CURLHE_OK ||
      field->amount != 1)
    return 0;
  char range[100];
  snprintf(range, sizeof(range), "bytes %lld-%lld/%lld", (long long)c->first,
           (long long)(c->first + c->length - 1), (long long)c->full);
  return strcasecmp(range, field->value) == 0;
}

static size_t collect(char *p, size_t n, size_t k, void *ctx) {
  channel *c = ctx;
  size_t len = n * k;
  if (!len)
    return 0;
  if (!c->size) {
    int valid = valid_extent(c);
    if (valid < 0)
      return len;
    if (!valid)
      return 0;
  }
  if (len > c->limit - c->size)
    return 0;
  if (c->reader) {
    if (!c->reader(c->reader_context, (unsigned char *)p, len))
      return 0;
    c->size += len;
    return len;
  }
  if (c->size + len > c->cap) {
    // The caller already supplied a bounded range. Once the response
    // headers match, reserve that exact extent to avoid reallocating and
    // copying multi-MiB buffers on every small callback. Never trust a
    // server-supplied size or preallocate for a directory listing.
    const size_t needed = c->size + len;
    size_t cap = needed > c->limit / 2 ? c->limit : needed * 2;
    if (!c->size && c->length > 0 && c->length <= (8 << 20) &&
        (size_t)c->length >= needed && (size_t)c->length <= c->limit) {
      cap = (size_t)c->length;
    }
    // Large reads can leave tens of MiB of empty allocator regions after
    // all slices have gone away. Map only the exact, caller-bounded range
    // on its first nonempty callback. A mapping must never be reallocated.
    if (c->mapping_length)
      return 0;
    void *data = NULL;
    if (!c->data && c->length > 0 && (size_t)c->length == c->limit) {
      data = mountly_map_response(c->limit, &c->mapping_length);
      if (data)
        cap = c->limit;
    }
    if (!data)
      data = realloc(c->data, cap);
    if (!data)
      return 0;
    c->data = data;
    c->cap = cap;
  }
  if (len)
    memcpy(c->data + c->size, p, len);
  c->size += len;
  return len;
}
#define SET(option, value)                                                     \
  do {                                                                         \
    if (curl_easy_setopt(c->easy, CURLOPT_##option, value))                    \
      c->invalid = 1;                                                          \
  } while (0)
void channel_post_body(channel *c, const void *body, size_t length) {
  if (length > (1 << 20) || !length || !body) {
    c->invalid = 1;
    return;
  }
  SET(POSTFIELDSIZE_LARGE, (curl_off_t)length);
  SET(COPYPOSTFIELDS, body);
}

const char *channel_unique_header(channel *c, const char *name) {
  struct curl_header *field = NULL;
  if (curl_easy_header(c->easy, name, 0, CURLH_HEADER | CURLH_TRAILER, -1,
                       &field) != CURLHE_OK ||
      field->amount != 1 || field->origin & CURLH_TRAILER)
    return NULL;
  return field->value;
}

// The byte offsets in the Dropbox validator refer to the original file.
// Even a correctly sized range cannot be used after a transfer transform.
int channel_identity_coding(channel *c) {
  struct curl_header *field = NULL;
  CURLHcode result =
      curl_easy_header(c->easy, "Content-Encoding", 0,
                       CURLH_HEADER | CURLH_TRAILER, -1, &field);
  if (result == CURLHE_MISSING || result == CURLHE_NOHEADERS)
    return 1;
  return result == CURLHE_OK && field->amount == 1 &&
         !(field->origin & CURLH_TRAILER) && !strcasecmp(field->value, "identity");
}

void channel_request_file_time(channel *c) { SET(FILETIME, 1L); }
int channel_file_details(channel *c, int64_t *size, int64_t *modified) {
  curl_off_t length = -1, seconds = -1;
  if (curl_easy_getinfo(c->easy, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &length) !=
          CURLE_OK ||
      curl_easy_getinfo(c->easy, CURLINFO_FILETIME_T, &seconds) != CURLE_OK ||
      length < 0 || seconds < 0)
    return 0;
  *size = length;
  *modified = seconds;
  return 1;
}
static int report(void *ctx, curl_off_t total, curl_off_t received,
                  curl_off_t length, curl_off_t sent) {
  (void)total;
  (void)received;
  (void)length;
  channel *c = ctx;
  if (stopped(c))
    return 1;
  if (c->reader && !c->reader(c->reader_context, NULL, 0))
    return 1;
  if (c->progress && sent > 0)
    c->progress(c->context, c->upload_offset + sent);
  return 0;
}
void channel_stop_when(channel *c, stop_fn fn, void *ctx) {
  c->stop = fn;
  c->stop_context = ctx;
}
// Keep both bodies alive through curl_multi_perform. The caller selects
// the HTTP verb and depth. Request exactly the properties DAVListing reads.
void channel_propfind(channel *c, dav_properties fields) {
  static const char type[] =
      "<propfind xmlns=\"DAV:\"><prop><resourcetype/></prop></propfind>";
  static const char metadata[] =
      "<propfind xmlns=\"DAV:\"><prop><resourcetype/><getcontentlength/>"
      "<getlastmodified/><getetag/></prop></propfind>";
  static const char lock[] =
      "<propfind xmlns=\"DAV:\"><prop><resourcetype/><getcontentlength/>"
      "<getlastmodified/><getetag/><lockdiscovery/></prop></propfind>";
  switch (fields) {
  case DAV_RESOURCE_TYPE:
    SET(POSTFIELDSIZE, (long)(sizeof(type) - 1));
    SET(POSTFIELDS, type);
    break;
  case DAV_FILE_LOCK:
    SET(POSTFIELDSIZE, (long)(sizeof(lock) - 1));
    SET(POSTFIELDS, lock);
    break;
  case DAV_ENTRY_METADATA:
    SET(POSTFIELDSIZE, (long)(sizeof(metadata) - 1));
    SET(POSTFIELDS, metadata);
    break;
  default:
    c->invalid = 1;
    return;
  }
  channel_header(c, "Content-Type: application/xml; charset=utf-8");
}
void channel_progress(channel *c, progress_fn fn, void *ctx) {
  c->context = ctx;
  c->progress = fn;
}
// Preserve libcurl's strict known_hosts decision. No first-use trust,
// retry, interactive prompt, file update or acceptance on parse failure.
static int review_ssh(CURL *easy, const struct curl_khkey *known,
                      const struct curl_khkey *found, enum curl_khmatch match,
                      void *context) {
  (void)known;
  channel *c = context;
  if (!c || c->easy != easy || !c->review)
    return CURLKHSTAT_REJECT;
  ssh_host_result result = SSH_HOST_UNVERIFIED;
  const size_t limit = 16384;
  size_t length = 0;
  if (found && found->key) {
    length = found->len ? found->len : strnlen(found->key, limit + 1);
    if (length && length <= limit) {
      if (match == CURLKHMATCH_OK)
        result = SSH_HOST_MATCH;
      else if (match == CURLKHMATCH_MISSING)
        result = SSH_HOST_MISSING;
      else if (match == CURLKHMATCH_MISMATCH)
        result = SSH_HOST_MISMATCH;
    }
  }
  if (result == SSH_HOST_UNVERIFIED) {
    c->review(c->review_context, result, NULL, 0, 0);
    return CURLKHSTAT_REJECT;
  }
  int consistent = c->review(c->review_context, result,
                             (const uint8_t *)found->key, length,
                             found->len == 0);
  return result == SSH_HOST_MATCH && consistent ? CURLKHSTAT_FINE
                                                 : CURLKHSTAT_REJECT;
}
void channel_review_host(channel *c, host_review_fn fn, void *context) {
  c->review = fn;
  c->review_context = context;
  SET(SSH_KEYFUNCTION, review_ssh);
  SET(SSH_KEYDATA, c);
}
void channel_config(channel *c, const char *url, const char *user,
                    const char *password, const char *known, const char *key,
                    const char *region, int tls, int64_t rate) {
  curl_easy_reset(c->easy);
  c->sftp = strncmp(url, "sftp://", 7) == 0;
  c->http = strncmp(url, "https://", 8) == 0 || strncmp(url, "http://", 7) == 0;
  c->review = NULL;
  c->review_context = NULL;
  c->size = c->cap = c->mapping_length = c->invalid = 0;
  c->data = NULL;
  channel_reader(c, NULL, NULL, -1);
  channel_stop_when(c, NULL, NULL);
  SET(URL, url);
  SET(NOSIGNAL, 1L);
  SET(PROXY, "");
  SET(CONNECTTIMEOUT, 10L);
  SET(LOW_SPEED_LIMIT, 1L);
  SET(LOW_SPEED_TIME, 20L);
  SET(TIMEOUT, 90L);
  SET(WRITEFUNCTION, collect);
  SET(WRITEDATA, c);
  SET(MAXAGE_CONN, 30L);
  SET(PROTOCOLS_STR, "https,http,sftp,ftp,ftps");
  SET(SSL_OPTIONS, (long)CURLSSLOPT_NATIVE_CA);
  SET(MAX_RECV_SPEED_LARGE, (curl_off_t)rate);
  SET(MAX_SEND_SPEED_LARGE, (curl_off_t)rate);
  if (*user) {
    SET(USERNAME, user);
    // A private-key passphrase belongs only to KEYPASSWD below.
    if (!*known || !*key)
      SET(PASSWORD, password);
  }
  if (*region) {
    char scope[160];
    snprintf(scope, sizeof(scope), "aws:amz:%s:s3", region);
    SET(AWS_SIGV4, scope);
  }
  if (*known) {
    SET(SOCKOPTFUNCTION, remember_ssh);
    SET(SOCKOPTDATA, c);
    SET(CLOSESOCKETFUNCTION, close_ssh);
    SET(CLOSESOCKETDATA, c);
    SET(SSH_KNOWNHOSTS, known);
    if (*key) {
      SET(SSH_PRIVATE_KEYFILE, key);
      SET(KEYPASSWD, password);
      SET(SSH_AUTH_TYPES, (long)CURLSSH_AUTH_PUBLICKEY);
    } else
      SET(SSH_AUTH_TYPES, (long)CURLSSH_AUTH_PASSWORD);
  }
  if (tls)
    SET(USE_SSL, (long)CURLUSESSL_ALL);
#ifdef DEBUG
  if (tls && getenv("MOUNTLY_TEST_CA") &&
      (strncmp(url, "ftp://127.0.0.1:", 16) == 0 ||
       strncmp(url, "ftps://127.0.0.1:", 17) == 0))
    SET(CAINFO, getenv("MOUNTLY_TEST_CA"));
#endif
}
static void append(channel *c, struct curl_slist **list, const char *v) {
  struct curl_slist *next = curl_slist_append(*list, v);
  if (next)
    *list = next;
  else
    c->invalid = 1;
}
void channel_header(channel *c, const char *v) { append(c, &c->headers, v); }
void channel_quote(channel *c, const char *v) { append(c, &c->quote, v); }
void channel_wake(channel *c) {
  // curl_multi_wakeup is thread-safe, even for a wake just before poll.
  // Registration keeps the channel alive until all wakers release it.
  curl_multi_wakeup(c->multi);
}

// One easy handle per serial channel, as before. Let libcurl choose its
// network deadlines. A wake only asks the queue to check cancellation.
// No polling thread, no cross-thread close and no replay on a multi error.
static CURLcode perform(channel *c) {
  if (curl_multi_add_handle(c->multi, c->easy) != CURLM_OK)
    return CURLE_FAILED_INIT;
  CURLcode result = CURLE_FAILED_INIT;
  int active = 0;
  for (;;) {
    if (stopped(c)) {
      result = CURLE_ABORTED_BY_CALLBACK;
      break;
    }
    if (curl_multi_perform(c->multi, &active) != CURLM_OK)
      break;
    if (!active) {
      int remaining;
      CURLMsg *msg = curl_multi_info_read(c->multi, &remaining);
      if (msg && msg->msg == CURLMSG_DONE && msg->easy_handle == c->easy)
        result = msg->data.result;
      break;
    }
    if (curl_multi_poll(c->multi, NULL, 0, 90000, NULL) != CURLM_OK)
      break;
  }
  if (curl_multi_remove_handle(c->multi, c->easy) != CURLM_OK)
    return CURLE_FAILED_INIT;
  return result;
}

// libcurl can transparently reissue a request when it loses a reused
// connection before the response headers. The server may already have
// accepted the bytes. Let the caller resolve that uncertainty instead.
static int issue_once(void *context, char *remote, char *local, int remote_port,
                      int local_port) {
  (void)remote;
  (void)local;
  (void)remote_port;
  (void)local_port;
  channel *c = context;
  return ++c->attempts == 1 ? CURL_PREREQFUNC_OK : CURL_PREREQFUNC_ABORT;
}

int channel_run(channel *c, const char *method, const char *upload,
                int snapshot_fd, int64_t offset, int64_t count,
                int ftp_to_end, int64_t upload_offset, int64_t upload_count,
                size_t limit, long *status, unsigned char **output,
                size_t *size, size_t *mapping_length) {
  c->limit = limit;
  c->first = offset;
  c->length = count;
  c->upload_length = 0;
  c->attempts = 0;
  if (c->http && (snapshot_fd >= 0 || *upload ||
                  (strcmp(method, "GET") && strcmp(method, "HEAD") &&
                   strcmp(method, "PROPFIND") && strcmp(method, "OPTIONS")))) {
    SET(PREREQDATA, c);
    SET(PREREQFUNCTION, issue_once);
  }
  if (c->reader) {
    SET(TIMEOUT, 0L);
    SET(BUFFERSIZE, 128L * 1024);
  } else if (c->sftp && count > 1024 && count <= 32 * 1024 &&
             !*upload && snapshot_fd < 0 && !c->quote && !strcmp(method, "GET")) {
    // libssh2 can queue four receive buffers for a single SFTP read.
    // Scale the hint to short ranges, including DiskImages' 16 KiB
    // startup reads. Keep the normal window for sustained transfers.
    // Request length, allocation limit and exact-byte checks stay separate.
    const long window = (long)((count + 3) / 4);
    SET(BUFFERSIZE, window < 1024 ? 1024L : window);
  }
  if (c->reader || c->stop) {
    SET(XFERINFODATA, c);
    SET(XFERINFOFUNCTION, report);
    SET(NOPROGRESS, 0L);
  }
  SET(HTTPHEADER, c->headers);
  SET(QUOTE, c->quote);
  if (ftp_to_end) {
    // A bounded FTP range forces libcurl to ABOR, then discard the control
    // connection. For a suffix, request REST and let the server finish RETR.
    // Keep the byte limit even if the server changed the file since LIST.
    if (count <= 0 || offset < 0 || (uint64_t)count > limit)
      c->invalid = 1;
    else {
      c->limit = (size_t)count;
      if (offset)
        SET(RESUME_FROM_LARGE, (curl_off_t)offset);
    }
  } else if (count > 0) {
    char range[80];
    snprintf(range, sizeof(range), "%lld-%lld", (long long)offset,
             (long long)(offset + count - 1));
    SET(RANGE, range);
  }
  FILE *f = NULL;
  if (snapshot_fd >= 0 || *upload) {
    if (snapshot_fd >= 0) {
      // The caller owns the unlinked snapshot. Each request has its own
      // FILE and explicitly seeks, including the first multipart request.
      int fd = fcntl(snapshot_fd, F_DUPFD_CLOEXEC, 0);
      if (fd >= 0) {
        f = fdopen(fd, "rb");
        if (!f)
          close(fd);
      }
    } else {
      f = fopen(upload, "rb");
    }
    struct stat st;
    if (!f || fstat(fileno(f), &st) || !S_ISREG(st.st_mode) ||
        upload_offset < 0 || upload_count < 0 || upload_offset > st.st_size ||
        (upload_offset != 0 && upload_count == 0) ||
        upload_count > st.st_size - upload_offset)
      c->invalid = 1;
    else {
      if (fseeko(f, upload_offset, SEEK_SET))
        c->invalid = 1;
      if (c->progress) {
        c->upload_offset = upload_offset;
        SET(XFERINFODATA, c);
        SET(XFERINFOFUNCTION, report);
        SET(NOPROGRESS, 0L);
      }
      SET(UPLOAD, 1L);
      SET(READDATA, f);
      // Keep the exact count from this open file, also for an XML request
      // or a multipart range. Never reopen the pathname to check a reply.
      c->upload_length = upload_count > 0 ? upload_count : st.st_size;
      SET(INFILESIZE_LARGE, (curl_off_t)c->upload_length);
      if (!strcmp(method, "POST"))
        SET(CUSTOMREQUEST, "POST");
      SET(TIMEOUT, 0L);
    }
  } else if (!strcmp(method, "HEAD"))
    SET(NOBODY, 1L);
  else if (*method && strcmp(method, "GET"))
    SET(CUSTOMREQUEST, method);
  CURLcode rc = c->invalid ? CURLE_FAILED_INIT : perform(c);
  // A refused replay is a lost reply, not a cancellation by the caller.
  // Preserve that distinction for reconciliation of pending writes.
  if (c->attempts > 1)
    rc = CURLE_GOT_NOTHING;
  c->review = NULL;
  c->review_context = NULL;
  if (f)
    fclose(f);
  curl_easy_getinfo(c->easy, CURLINFO_RESPONSE_CODE, status);
  // A zero-length GET has no body callback. Also recheck streamed
  // responses once trailers have arrived, before reporting success.
  if (rc == CURLE_OK && !valid_version(c, *status))
    rc = CURLE_WEIRD_SERVER_REPLY;
  curl_slist_free_all(c->headers);
  c->headers = NULL;
  curl_slist_free_all(c->quote);
  c->quote = NULL;
  channel_reader(c, NULL, NULL, -1);
  channel_stop_when(c, NULL, NULL);
  free(c->expected_etag);
  c->expected_etag = NULL;
  *output = c->data;
  *size = c->size;
  *mapping_length = c->mapping_length;
  c->data = NULL;
  c->mapping_length = c->cap = c->size = 0;
  return rc;
}
const char *channel_error(int rc) { return curl_easy_strerror((CURLcode)rc); }

const char *channel_etag(channel *c) {
  const char *etag = channel_unique_header(c, "ETag");
  return etag ? etag : "";
}

channel_metrics channel_last_metrics(channel *c) {
  curl_off_t first = 0, uploaded = 0, downloaded = 0;
  curl_easy_getinfo(c->easy, CURLINFO_STARTTRANSFER_TIME_T, &first);
  curl_easy_getinfo(c->easy, CURLINFO_SIZE_UPLOAD_T, &uploaded);
  curl_easy_getinfo(c->easy, CURLINFO_SIZE_DOWNLOAD_T, &downloaded);
  curl_off_t lookup = 0, connect = 0, ready = 0;
  long connections = 0;
  curl_easy_getinfo(c->easy, CURLINFO_NAMELOOKUP_TIME_T, &lookup);
  curl_easy_getinfo(c->easy, CURLINFO_CONNECT_TIME_T, &connect);
  curl_easy_getinfo(c->easy, CURLINFO_PRETRANSFER_TIME_T, &ready);
  curl_easy_getinfo(c->easy, CURLINFO_NUM_CONNECTS, &connections);
  return (channel_metrics){first, uploaded, downloaded, lookup, connect,
                           ready, connections, c->upload_length};
}

int channel_visit_response_headers(channel *c, response_header_fn visit,
                                   void *context) {
  struct curl_header *field = NULL;
  while ((field = curl_easy_nextheader(c->easy, CURLH_HEADER, -1, field))) {
    if (!visit(context, field->name, field->value))
      return 0;
  }
  return 1;
}

int channel_has_version(channel *c, const char *version) {
  struct curl_header *field = NULL;
  return curl_easy_header(c->easy, "x-amz-version-id", 0, CURLH_HEADER, -1,
                          &field) == CURLHE_OK &&
         field->amount == 1 && !strcmp(field->value, version);
}
