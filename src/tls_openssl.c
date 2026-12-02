#include <openssl/err.h>
#include <openssl/ssl.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

static int select_http11(SSL *ssl, const unsigned char **out,
                         unsigned char *out_len, const unsigned char *in,
                         unsigned int in_len, void *context) {
  static const unsigned char protocol[] = "http/1.1";
  (void)ssl;
  (void)context;
  for (unsigned int offset = 0; offset < in_len;) {
    const unsigned int length = in[offset++];
    if (length == 0 || length > in_len - offset) return SSL_TLSEXT_ERR_ALERT_FATAL;
    if (length == sizeof(protocol) - 1 &&
        memcmp(in + offset, protocol, sizeof(protocol) - 1) == 0) {
      *out = protocol;
      *out_len = sizeof(protocol) - 1;
      return SSL_TLSEXT_ERR_OK;
    }
    offset += length;
  }
  return SSL_TLSEXT_ERR_NOACK;
}

void *zoda_tls_context_create(const char *certificate, const char *private_key) {
  SSL_CTX *context = SSL_CTX_new(TLS_server_method());
  if (!context) return NULL;
  if (SSL_CTX_set_min_proto_version(context, TLS1_2_VERSION) != 1) goto fail;
  SSL_CTX_set_options(context, SSL_OP_NO_COMPRESSION);
  SSL_CTX_set_alpn_select_cb(context, select_http11, NULL);
  if (SSL_CTX_use_certificate_chain_file(context, certificate) != 1 ||
      SSL_CTX_use_PrivateKey_file(context, private_key, SSL_FILETYPE_PEM) != 1 ||
      SSL_CTX_check_private_key(context) != 1)
    goto fail;
  return context;

fail:
  SSL_CTX_free(context);
  ERR_clear_error();
  return NULL;
}

void *zoda_tls_connection_create(void *context, int socket_fd) {
  SSL *tls = SSL_new((SSL_CTX *)context);
  if (!tls) return NULL;
  if (SSL_set_fd(tls, socket_fd) != 1) {
    SSL_free(tls);
    ERR_clear_error();
    return NULL;
  }
  return tls;
}

int zoda_tls_handshake(void *connection, int socket_fd, uint64_t timeout_ns) {
  const int old_flags = fcntl(socket_fd, F_GETFL, 0);
  if (old_flags < 0 || fcntl(socket_fd, F_SETFL, old_flags | O_NONBLOCK) < 0)
    return -1;
  struct timespec now;
  if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) goto fail_restore;
  const uint64_t start = (uint64_t)now.tv_sec * UINT64_C(1000000000) +
                         (uint64_t)now.tv_nsec;
  const uint64_t deadline = UINT64_MAX - start < timeout_ns ? UINT64_MAX : start + timeout_ns;

  for (;;) {
    const int result = SSL_accept((SSL *)connection);
    if (result == 1) {
      (void)fcntl(socket_fd, F_SETFL, old_flags);
      return 0;
    }
    const int ssl_error = SSL_get_error((SSL *)connection, result);
    short events;
    if (ssl_error == SSL_ERROR_WANT_READ)
      events = POLLIN;
    else if (ssl_error == SSL_ERROR_WANT_WRITE)
      events = POLLOUT;
    else
      goto fail_restore;

    for (;;) {
      if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) goto fail_restore;
      const uint64_t current = (uint64_t)now.tv_sec * UINT64_C(1000000000) +
                               (uint64_t)now.tv_nsec;
      if (current >= deadline) goto fail_restore;
      const uint64_t remaining = deadline - current;
      const uint64_t timeout_ms_exact = remaining / UINT64_C(1000000) +
                                        (remaining % UINT64_C(1000000) != 0);
      const int timeout_ms = timeout_ms_exact > INT_MAX ? INT_MAX : (int)timeout_ms_exact;
      struct pollfd descriptor = {.fd = socket_fd, .events = events};
      const int ready = poll(&descriptor, 1, timeout_ms);
      if (ready > 0) break;
      if (ready == 0) goto fail_restore;
      if (errno != EINTR) goto fail_restore;
    }
  }

fail_restore:
  (void)fcntl(socket_fd, F_SETFL, old_flags);
  ERR_clear_error();
  return -1;
}

static int zoda_tls_io(void *connection, int socket_fd, uint8_t *buffer,
                       size_t length, uint64_t timeout_ns, int writing) {
  const int old_flags = fcntl(socket_fd, F_GETFL, 0);
  if (old_flags < 0 || fcntl(socket_fd, F_SETFL, old_flags | O_NONBLOCK) < 0)
    return -1;
  struct timespec now;
  if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) goto fail_restore;
  const uint64_t start = (uint64_t)now.tv_sec * UINT64_C(1000000000) +
                         (uint64_t)now.tv_nsec;
  const uint64_t deadline = UINT64_MAX - start < timeout_ns ? UINT64_MAX : start + timeout_ns;
  SSL *tls = connection;

  for (;;) {
    const int count = writing
        ? SSL_write(tls, buffer, (int)(length > INT32_MAX ? INT32_MAX : length))
        : SSL_read(tls, buffer, (int)(length > INT32_MAX ? INT32_MAX : length));
    if (count > 0) {
      (void)fcntl(socket_fd, F_SETFL, old_flags);
      return count;
    }
    const int ssl_error = SSL_get_error(tls, count);
    if (!writing && ssl_error == SSL_ERROR_ZERO_RETURN) {
      (void)fcntl(socket_fd, F_SETFL, old_flags);
      return 0;
    }
    short events;
    if (ssl_error == SSL_ERROR_WANT_READ)
      events = POLLIN;
    else if (ssl_error == SSL_ERROR_WANT_WRITE)
      events = POLLOUT;
    else
      goto fail_restore;

    for (;;) {
      if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) goto fail_restore;
      const uint64_t current = (uint64_t)now.tv_sec * UINT64_C(1000000000) +
                               (uint64_t)now.tv_nsec;
      if (current >= deadline) goto fail_restore;
      const uint64_t remaining = deadline - current;
      const uint64_t timeout_ms_exact = remaining / UINT64_C(1000000) +
                                        (remaining % UINT64_C(1000000) != 0);
      const int timeout_ms = timeout_ms_exact > INT_MAX ? INT_MAX : (int)timeout_ms_exact;
      struct pollfd descriptor = {.fd = socket_fd, .events = events};
      const int ready = poll(&descriptor, 1, timeout_ms);
      if (ready > 0) break;
      if (ready == 0) goto fail_restore;
      if (errno != EINTR) goto fail_restore;
    }
  }

fail_restore:
  (void)fcntl(socket_fd, F_SETFL, old_flags);
  ERR_clear_error();
  return -1;
}

int zoda_tls_read(void *connection, int socket_fd, uint8_t *buffer,
                  size_t length, uint64_t timeout_ns) {
  return zoda_tls_io(connection, socket_fd, buffer, length, timeout_ns, 0);
}

int zoda_tls_write(void *connection, int socket_fd, const uint8_t *buffer,
                   size_t length, uint64_t timeout_ns) {
  return zoda_tls_io(connection, socket_fd, (uint8_t *)buffer, length,
                     timeout_ns, 1);
}

void zoda_tls_connection_destroy(void *connection) {
  SSL *tls = (SSL *)connection;
  if (!tls) return;
  (void)SSL_shutdown(tls);
  SSL_free(tls);
  ERR_clear_error();
}

void zoda_tls_context_destroy(void *context) {
  if (context) SSL_CTX_free((SSL_CTX *)context);
}

typedef struct {
  SSL_CTX *context;
  SSL *connection;
} zoda_tls_test_client;

void *zoda_tls_test_client_connect(int socket_fd, const unsigned char *alpn,
                                   unsigned int alpn_length) {
  zoda_tls_test_client *client = OPENSSL_zalloc(sizeof(*client));
  if (!client) return NULL;
  client->context = SSL_CTX_new(TLS_client_method());
  if (!client->context) goto fail;
  SSL_CTX_set_verify(client->context, SSL_VERIFY_NONE, NULL);
  client->connection = SSL_new(client->context);
  if (!client->connection || SSL_set_fd(client->connection, socket_fd) != 1 ||
      SSL_set_alpn_protos(client->connection, alpn, alpn_length) != 0 ||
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

int zoda_tls_test_client_write(void *handle, const unsigned char *buffer,
                               size_t length) {
  zoda_tls_test_client *client = handle;
  const int count = SSL_write(client->connection, buffer,
                              (int)(length > INT32_MAX ? INT32_MAX : length));
  return count > 0 ? count : -1;
}

int zoda_tls_test_client_read(void *handle, unsigned char *buffer,
                              size_t length) {
  zoda_tls_test_client *client = handle;
  const int count = SSL_read(client->connection, buffer,
                             (int)(length > INT32_MAX ? INT32_MAX : length));
  return count > 0 ? count : -1;
}

int zoda_tls_test_client_selected_http11(void *handle) {
  zoda_tls_test_client *client = handle;
  const unsigned char *selected = NULL;
  unsigned int selected_length = 0;
  SSL_get0_alpn_selected(client->connection, &selected, &selected_length);
  return selected_length == 8 && memcmp(selected, "http/1.1", 8) == 0;
}

void zoda_tls_test_client_destroy(void *handle) {
  zoda_tls_test_client *client = handle;
  if (!client) return;
  SSL_free(client->connection);
  SSL_CTX_free(client->context);
  OPENSSL_free(client);
}
