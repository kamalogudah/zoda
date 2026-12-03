#include "http2_nghttp2.h"

#include <nghttp2/nghttp2.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <stdint.h>
#include <string.h>

static int select_h2_alpn(SSL *ssl, const unsigned char **out,
                          unsigned char *out_len, const unsigned char *in,
                          unsigned int in_len, void *context) {
  (void)ssl;
  (void)context;
  if (nghttp2_select_alpn(out, out_len, in, in_len) == 1) return SSL_TLSEXT_ERR_OK;
  return SSL_TLSEXT_ERR_NOACK;
}

static int tls_write_all(SSL *ssl, const uint8_t *bytes, size_t len) {
  while (len > 0) {
    int n = SSL_write(ssl, bytes, (int)(len > INT32_MAX ? INT32_MAX : len));
    if (n <= 0) return -1;
    bytes += (size_t)n;
    len -= (size_t)n;
  }
  return 0;
}

static int flush_nghttp2(zoda_http2_session *session, SSL *ssl) {
  for (;;) {
    const uint8_t *bytes = NULL;
    ptrdiff_t len = zoda_http2_session_next_output(session, &bytes);
    if (len < 0) return -1;
    if (len == 0) return 0;
    if (tls_write_all(ssl, bytes, (size_t)len) != 0) return -1;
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
                         uint64_t reset_burst, uint64_t reset_rate) {
  int result = -1;
  SSL_CTX *tls_context = (SSL_CTX *)shared_tls_context;
  SSL *tls = NULL;
  zoda_http2_session *session = NULL;

  tls = SSL_new(tls_context);
  if (!tls || SSL_set_fd(tls, socket_fd) != 1 || SSL_accept(tls) != 1) goto done;
  const unsigned char *selected_alpn = NULL;
  unsigned int selected_alpn_len = 0;
  SSL_get0_alpn_selected(tls, &selected_alpn, &selected_alpn_len);
  if (selected_alpn_len != 2 || memcmp(selected_alpn, "h2", 2) != 0) goto done;

  session = zoda_http2_session_new(context, dispatch, max_concurrent_streams,
                                   max_headers, max_header_bytes,
                                   max_body_bytes, max_connection_body_bytes,
                                   reset_burst, reset_rate);
  if (!session || flush_nghttp2(session, tls) != 0) goto done;

  uint8_t buffer[16 * 1024];
  for (;;) {
    int n = SSL_read(tls, buffer, sizeof(buffer));
    if (n <= 0) {
      int error = SSL_get_error(tls, n);
      if (error == SSL_ERROR_ZERO_RETURN) result = 0;
      break;
    }

    size_t offset = 0;
    while (offset < (size_t)n) {
      size_t consumed = 0;
      if (zoda_http2_session_feed(session, buffer + offset, (size_t)n - offset,
                                  &consumed) != 0 || consumed == 0)
        goto done;
      offset += consumed;
    }
    if (flush_nghttp2(session, tls) != 0) goto done;
  }

done:
  if (session) zoda_http2_session_del(session);
  if (tls) {
    (void)SSL_shutdown(tls);
    SSL_free(tls);
  }
  ERR_clear_error();
  return result;
}
