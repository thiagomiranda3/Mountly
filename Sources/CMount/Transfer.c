#include "CMount.h"
#include <curl/curl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

struct channel {
  CURL *easy;
  struct curl_slist *headers, *quote;
  unsigned char *data;
  size_t size, cap, limit;
  progress_fn progress;
  void *context;
  int64_t upload_offset;
  int invalid;
};
static pthread_once_t once = PTHREAD_ONCE_INIT;
static void initialize(void) { curl_global_init(CURL_GLOBAL_DEFAULT); }
channel *channel_create(void) {
  pthread_once(&once, initialize);
  channel *c = calloc(1, sizeof(channel));
  if (c && !(c->easy = curl_easy_init())) {
    free(c);
    return NULL;
  }
  return c;
}
void channel_free(channel *c) {
  if (!c)
    return;
  curl_easy_cleanup(c->easy);
  curl_slist_free_all(c->headers);
  curl_slist_free_all(c->quote);
  free(c);
}
static size_t collect(char *p, size_t n, size_t k, void *ctx) {
  channel *c = ctx;
  size_t len = n * k;
  if (len > c->limit - c->size)
    return 0;
  if (c->size + len > c->cap) {
    size_t cap = (c->size + len) * 2;
    if (cap > c->limit)
      cap = c->limit;
    void *data = realloc(c->data, cap);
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
static int report(void *ctx, curl_off_t total, curl_off_t received,
                  curl_off_t length, curl_off_t sent) {
  channel *c = ctx;
  if (c->progress && sent > 0)
    c->progress(c->context, c->upload_offset + sent);
  return 0;
}
void channel_progress(channel *c, progress_fn fn, void *ctx) {
  c->context = ctx;
  c->progress = fn;
}
void channel_config(channel *c, const char *url, const char *user,
                    const char *password, const char *known, const char *key,
                    const char *region, int tls, int64_t rate) {
  curl_easy_reset(c->easy);
  c->size = c->cap = c->invalid = 0;
  c->data = NULL;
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
    SET(PASSWORD, password);
  }
  if (*region) {
    char scope[160];
    snprintf(scope, sizeof(scope), "aws:amz:%s:s3", region);
    SET(AWS_SIGV4, scope);
  }
  if (*known) {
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
      strncmp(url, "ftp://127.0.0.1:", 16) == 0)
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
int channel_run(channel *c, const char *method, const char *upload,
                int64_t offset, int64_t count, int64_t upload_offset,
                int64_t upload_count, size_t limit, long *status,
                unsigned char **output, size_t *size) {
  c->limit = limit;
  SET(HTTPHEADER, c->headers);
  SET(QUOTE, c->quote);
  if (count > 0) {
    char range[80];
    snprintf(range, sizeof(range), "%lld-%lld", (long long)offset,
             (long long)(offset + count - 1));
    SET(RANGE, range);
  }
  FILE *f = NULL;
  if (*upload) {
    f = fopen(upload, "rb");
    struct stat st;
    if (!f || fstat(fileno(f), &st))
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
      SET(INFILESIZE_LARGE,
          (curl_off_t)(upload_count > 0 ? upload_count : st.st_size));
      if (!strcmp(method, "POST"))
        SET(CUSTOMREQUEST, "POST");
      SET(TIMEOUT, 0L);
    }
  } else if (!strcmp(method, "HEAD"))
    SET(NOBODY, 1L);
  else if (*method && strcmp(method, "GET"))
    SET(CUSTOMREQUEST, method);
  CURLcode rc = c->invalid ? CURLE_FAILED_INIT : curl_easy_perform(c->easy);
  if (f)
    fclose(f);
  curl_easy_getinfo(c->easy, CURLINFO_RESPONSE_CODE, status);
  curl_slist_free_all(c->headers);
  c->headers = NULL;
  curl_slist_free_all(c->quote);
  c->quote = NULL;
  *output = c->data;
  *size = c->size;
  return rc;
}
const char *channel_error(int rc) { return curl_easy_strerror((CURLcode)rc); }

const char *channel_etag(channel *c) {
  struct curl_header *header = NULL;
  if (curl_easy_header(c->easy, "ETag", 0, CURLH_HEADER, -1, &header) ==
      CURLHE_OK)
    return header->value;
  return "";
}
