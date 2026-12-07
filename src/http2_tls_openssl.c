#include "http2_nghttp2.h"

#include <nghttp2/nghttp2.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <time.h>

static int select_h2_alpn(SSL *ssl, const unsigned char **out,
                          unsigned char *out_len, const unsigned char *in,
                          unsigned int in_len, void *context) {
  (void)ssl;
  (void)context;
  if (nghttp2_select_alpn(out, out_len, in, in_len) == 1) return SSL_TLSEXT_ERR_OK;
  return SSL_TLSEXT_ERR_NOACK;
}

static uint64_t monotonic_ns(void) {
  struct timespec now;
  if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return 0;
  return (uint64_t)now.tv_sec * UINT64_C(1000000000) + (uint64_t)now.tv_nsec;
}

static uint64_t deadline_after(uint64_t timeout_ns);

/* Longest a flag-aware poll may sleep before re-checking the shutdown flag, so
   an idle or handshaking connection notices cancellation promptly. */
#define ZODA_H2_SHUTDOWN_POLL_MS 25
/* wait_ssl return code meaning the shutdown flag was observed. */
#define ZODA_H2_WAIT_SHUTDOWN (-2)

static int shutdown_requested(const int *shutdown_flag) {
  return shutdown_flag && __atomic_load_n(shutdown_flag, __ATOMIC_ACQUIRE) != 0;
}

static int wait_ssl(SSL *ssl, int fd, int writing, uint8_t *buffer,
                    size_t length, uint64_t deadline,
                    const int *shutdown_flag) {
  for (;;) {
    const int count = writing == 2
        ? SSL_accept(ssl)
        : (writing
        ? SSL_write(ssl, buffer, (int)(length > INT32_MAX ? INT32_MAX : length))
        : SSL_read(ssl, buffer, (int)(length > INT32_MAX ? INT32_MAX : length)));
    if ((writing == 2 && count == 1) || (writing != 2 && count > 0)) return count;
    const int ssl_error = SSL_get_error(ssl, count);
    if (writing == 0 && ssl_error == SSL_ERROR_ZERO_RETURN) return 0;
    short events;
    if (ssl_error == SSL_ERROR_WANT_READ) events = POLLIN;
    else if (ssl_error == SSL_ERROR_WANT_WRITE) events = POLLOUT;
    else return -1;

    for (;;) {
      const uint64_t now = monotonic_ns();
      if (now == 0 || now >= deadline) return -1;
      if (shutdown_requested(shutdown_flag)) return ZODA_H2_WAIT_SHUTDOWN;
      const uint64_t remaining = deadline - now;
      uint64_t ms = remaining / UINT64_C(1000000) +
                    (remaining % UINT64_C(1000000) != 0);
      if (shutdown_flag && ms > ZODA_H2_SHUTDOWN_POLL_MS) ms = ZODA_H2_SHUTDOWN_POLL_MS;
      struct pollfd descriptor = {.fd = fd, .events = events};
      const int ready = poll(&descriptor, 1, ms > INT_MAX ? INT_MAX : (int)ms);
      if (ready > 0) break;
      if (ready < 0 && errno != EINTR) return -1;
      /* Interval elapsed or EINTR: re-check the absolute deadline and flag. */
    }
  }
}

static int tls_read_deadline(SSL *ssl, int fd, uint8_t *buffer, size_t length,
                             uint64_t deadline, const int *shutdown_flag) {
  return wait_ssl(ssl, fd, 0, buffer, length, deadline, shutdown_flag);
}

static uint64_t deadline_after(uint64_t timeout_ns) {
  const uint64_t now = monotonic_ns();
  if (now == 0) return 0;
  return UINT64_MAX - now < timeout_ns ? UINT64_MAX : now + timeout_ns;
}

static int tls_write_all(SSL *ssl, int fd, const uint8_t *bytes, size_t len,
                         uint64_t deadline) {
  while (len > 0) {
    int n = wait_ssl(ssl, fd, 1, (uint8_t *)bytes, len, deadline, NULL);
    if (n <= 0) return -1;
    bytes += (size_t)n;
    len -= (size_t)n;
  }
  return 0;
}

static int flush_nghttp2(zoda_http2_session *session, SSL *ssl, int fd,
                         uint64_t write_timeout_ns) {
  const uint64_t deadline = deadline_after(write_timeout_ns);
  if (deadline == 0) return -1;
  for (;;) {
    const uint8_t *bytes = NULL;
    ptrdiff_t len = zoda_http2_session_next_output(session, &bytes);
    if (len < 0) return -1;
    if (len == 0) return 0;
    if (tls_write_all(ssl, fd, bytes, (size_t)len, deadline) != 0) return -1;
  }
}

zoda_http2_tls_context *zoda_http2_tls_context_new(
    const char *certificate_file, const char *private_key_file) {
  SSL_CTX *tls_context = SSL_CTX_new(TLS_server_method());
  if (!tls_context) goto fail;
  if (SSL_CTX_set_min_proto_version(tls_context, TLS1_2_VERSION) != 1) goto fail;
  SSL_CTX_set_options(tls_context, SSL_OP_NO_COMPRESSION);
  SSL_CTX_set_alpn_select_cb(tls_context, select_h2_alpn, NULL);
  if (SSL_CTX_use_certificate_chain_file(tls_context, certificate_file) != 1 ||
      SSL_CTX_use_PrivateKey_file(tls_context, private_key_file, SSL_FILETYPE_PEM) != 1 ||
      SSL_CTX_check_private_key(tls_context) != 1)
    goto fail;
  return (zoda_http2_tls_context *)tls_context;
fail:
  if (tls_context) SSL_CTX_free(tls_context);
  ERR_clear_error();
  return NULL;
}

void zoda_http2_tls_context_del(zoda_http2_tls_context *context) {
  if (context) SSL_CTX_free((SSL_CTX *)context);
}

int zoda_http2_serve_tls(zoda_http2_tls_context *shared_tls_context,
                        int socket_fd, void *context,
                        zoda_http2_dispatch_fn dispatch,
                         size_t max_concurrent_streams, size_t max_headers,
                          size_t max_header_bytes, size_t max_body_bytes,
                          size_t max_connection_body_bytes,
                          size_t max_response_bytes,
                          size_t max_process_streams,
                          size_t max_process_body_bytes,
                          size_t max_process_response_bytes,
                          size_t max_process_header_bytes,
                          zoda_http2_budget_fn budget, void *budget_context,
                          uint64_t reset_burst, uint64_t reset_rate,
                           uint64_t handshake_timeout_ns,
                           uint64_t initial_connection_timeout_ns,
                           uint64_t frame_read_timeout_ns,
                           uint64_t response_write_timeout_ns,
                           uint64_t idle_timeout_ns,
                           int *shutdown_flag) {
  int result = -1;
  SSL_CTX *tls_context = (SSL_CTX *)shared_tls_context;
  SSL *tls = NULL;
  zoda_http2_session *session = NULL;
  int restore_flags = 0;
  const int old_flags = fcntl(socket_fd, F_GETFL, 0);
  if (old_flags < 0 || fcntl(socket_fd, F_SETFL, old_flags | O_NONBLOCK) < 0)
    goto done;
  restore_flags = 1;

  tls = SSL_new(tls_context);
  if (!tls || SSL_set_fd(tls, socket_fd) != 1) goto done;
  {
    const uint64_t start = monotonic_ns();
    if (start == 0 || wait_ssl(tls, socket_fd, 2, NULL, 0,
        UINT64_MAX - start < handshake_timeout_ns ? UINT64_MAX : start + handshake_timeout_ns,
        shutdown_flag) < 0)
      goto done;
  }
  const unsigned char *selected_alpn = NULL;
  unsigned int selected_alpn_len = 0;
  SSL_get0_alpn_selected(tls, &selected_alpn, &selected_alpn_len);
  if (selected_alpn_len != 2 || memcmp(selected_alpn, "h2", 2) != 0) goto done;

  session = zoda_http2_session_new(context, dispatch, max_concurrent_streams,
                                    max_headers, max_header_bytes,
                                    max_body_bytes, max_connection_body_bytes,
                                    max_response_bytes,
                                    max_process_streams, max_process_body_bytes,
                                    max_process_response_bytes, max_process_header_bytes,
                                    budget, budget_context,
                                   reset_burst, reset_rate);
  if (!session || flush_nghttp2(session, tls, socket_fd, response_write_timeout_ns) != 0) goto done;

  uint8_t buffer[16 * 1024];
  size_t preface_bytes = 0;
  const uint64_t initial_deadline = deadline_after(initial_connection_timeout_ns);
  uint64_t idle_deadline = deadline_after(idle_timeout_ns);
  uint64_t frame_deadline = 0;
  size_t frame_header_bytes = 0;
  size_t frame_payload_remaining = 0;
  uint8_t frame_header[9];
  int draining = 0;
  for (;;) {
    /* Cancellation: stop admitting new work, send GOAWAY, and drain accepted
       streams. Once draining, reads no longer abort on the flag; the caller's
       grace expiry force-closes the socket if the peer never finishes. */
    if (!draining && shutdown_requested(shutdown_flag)) {
      if (zoda_http2_session_begin_graceful_shutdown(session) != 0) goto done;
      if (flush_nghttp2(session, tls, socket_fd, response_write_timeout_ns) != 0) goto done;
      draining = 1;
      if (zoda_http2_session_drained(session)) { result = 0; goto done; }
    }
    uint64_t deadline = preface_bytes < 24 ? initial_deadline : idle_deadline;
    if (preface_bytes >= 24 && frame_deadline != 0 && frame_deadline < deadline)
      deadline = frame_deadline;
    int n = tls_read_deadline(tls, socket_fd, buffer, sizeof(buffer), deadline,
                              draining ? NULL : shutdown_flag);
    if (n == ZODA_H2_WAIT_SHUTDOWN) continue;
    if (n <= 0) {
      int error = SSL_get_error(tls, n);
      if (error == SSL_ERROR_ZERO_RETURN) result = 0;
      break;
    }
    size_t cursor = 0;
    if (preface_bytes < 24) {
      const size_t consumed = (size_t)n < 24 - preface_bytes ? (size_t)n : 24 - preface_bytes;
      preface_bytes += consumed;
      cursor += consumed;
      if (preface_bytes == 24) frame_deadline = deadline_after(frame_read_timeout_ns);
    }
    idle_deadline = deadline_after(idle_timeout_ns);
    while (cursor < (size_t)n && preface_bytes >= 24) {
      if (frame_header_bytes == 0 && frame_payload_remaining == 0)
        frame_deadline = deadline_after(frame_read_timeout_ns);
      if (frame_header_bytes < sizeof(frame_header)) {
        const size_t copied = (size_t)n - cursor < sizeof(frame_header) - frame_header_bytes
            ? (size_t)n - cursor : sizeof(frame_header) - frame_header_bytes;
        memcpy(frame_header + frame_header_bytes, buffer + cursor, copied);
        frame_header_bytes += copied;
        cursor += copied;
        if (frame_header_bytes < sizeof(frame_header)) continue;
        frame_payload_remaining = ((size_t)frame_header[0] << 16) |
                                  ((size_t)frame_header[1] << 8) | frame_header[2];
        if (frame_payload_remaining == 0) {
          frame_header_bytes = 0;
          frame_deadline = 0;
          continue;
        }
      }
      const size_t consumed = (size_t)n - cursor < frame_payload_remaining
          ? (size_t)n - cursor : frame_payload_remaining;
      frame_payload_remaining -= consumed;
      cursor += consumed;
      if (frame_payload_remaining == 0) {
        frame_header_bytes = 0;
        frame_deadline = 0;
      }
    }

    size_t offset = 0;
    while (offset < (size_t)n) {
      size_t consumed = 0;
      if (zoda_http2_session_feed(session, buffer + offset, (size_t)n - offset,
                                  &consumed) != 0 || consumed == 0)
        goto done;
      offset += consumed;
    }
    if (flush_nghttp2(session, tls, socket_fd, response_write_timeout_ns) != 0) goto done;
    if (draining && zoda_http2_session_drained(session)) { result = 0; goto done; }
  }

done:
  if (session) zoda_http2_session_del(session);
  if (tls) {
    /* Do not run SSL_shutdown here: it can wait for an unbounded peer alert. */
    SSL_free(tls);
  }
  if (restore_flags) (void)fcntl(socket_fd, F_SETFL, old_flags);
  ERR_clear_error();
  return result;
}

/* Test-only TLS client offering ALPN h2, used by the Zig deadline/shutdown
   tests to drive the real serve path over loopback. */
typedef struct {
  SSL_CTX *context;
  SSL *connection;
} zoda_http2_test_client;

void *zoda_http2_test_client_connect(int socket_fd) {
  zoda_http2_test_client *client = OPENSSL_zalloc(sizeof(*client));
  if (!client) return NULL;
  client->context = SSL_CTX_new(TLS_client_method());
  if (!client->context) goto fail;
  SSL_CTX_set_verify(client->context, SSL_VERIFY_NONE, NULL);
  client->connection = SSL_new(client->context);
  static const unsigned char alpn[] = {2, 'h', '2'};
  if (!client->connection || SSL_set_fd(client->connection, socket_fd) != 1 ||
      SSL_set_alpn_protos(client->connection, alpn, sizeof(alpn)) != 0 ||
      SSL_connect(client->connection) != 1)
    goto fail;
  return client;

fail:
  if (client->connection) SSL_free(client->connection);
  if (client->context) SSL_CTX_free(client->context);
  OPENSSL_free(client);
  ERR_clear_error();
  return NULL;
}

int zoda_http2_test_client_write(void *handle, const uint8_t *buffer,
                                 size_t length) {
  zoda_http2_test_client *client = handle;
  const int count = SSL_write(client->connection, buffer,
                              (int)(length > INT32_MAX ? INT32_MAX : length));
  return count > 0 ? count : -1;
}

/* Returns bytes read, 0 on a clean TLS close, or -1 on error/timeout. */
int zoda_http2_test_client_read(void *handle, uint8_t *buffer, size_t length) {
  zoda_http2_test_client *client = handle;
  const int count = SSL_read(client->connection, buffer,
                             (int)(length > INT32_MAX ? INT32_MAX : length));
  if (count > 0) return count;
  if (SSL_get_error(client->connection, count) == SSL_ERROR_ZERO_RETURN) return 0;
  return -1;
}

int zoda_http2_test_client_selected_h2(void *handle) {
  zoda_http2_test_client *client = handle;
  const unsigned char *selected = NULL;
  unsigned int selected_length = 0;
  SSL_get0_alpn_selected(client->connection, &selected, &selected_length);
  return selected_length == 2 && memcmp(selected, "h2", 2) == 0;
}

void zoda_http2_test_client_destroy(void *handle) {
  zoda_http2_test_client *client = handle;
  if (!client) return;
  SSL_free(client->connection);
  SSL_CTX_free(client->context);
  OPENSSL_free(client);
}
