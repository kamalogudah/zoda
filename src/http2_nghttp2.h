#ifndef ZODA_HTTP2_NGHTTP2_H
#define ZODA_HTTP2_NGHTTP2_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
  const uint8_t *name;
  size_t name_len;
  const uint8_t *value;
  size_t value_len;
} zoda_http2_field;

typedef struct {
  uint16_t status;
  const zoda_http2_field *headers;
  size_t header_count;
  const uint8_t *body;
  size_t body_len;
} zoda_http2_response;

typedef int (*zoda_http2_dispatch_fn)(
    void *context, const uint8_t *method, size_t method_len,
    const uint8_t *target, size_t target_len, const zoda_http2_field *headers,
    size_t header_count, const uint8_t *body, size_t body_len,
    zoda_http2_response *response);

typedef struct zoda_http2_session zoda_http2_session;
typedef struct ssl_ctx_st zoda_http2_tls_context;
typedef struct {
  size_t active_streams;
  size_t active_request_body_bytes;
  size_t active_response_body_bytes;
  size_t active_header_bytes;
  size_t resets;
  size_t limit_rejections;
} zoda_http2_session_stats;
typedef int (*zoda_http2_budget_fn)(void *context, unsigned int kind,
                                    size_t amount, int reserve);

zoda_http2_session *zoda_http2_session_new(
    void *context, zoda_http2_dispatch_fn dispatch, size_t max_concurrent_streams,
    size_t max_headers, size_t max_header_bytes, size_t max_body_bytes,
    size_t max_connection_body_bytes, size_t max_response_bytes,
    size_t max_process_streams, size_t max_process_body_bytes,
    size_t max_process_response_bytes, size_t max_process_header_bytes,
    zoda_http2_budget_fn budget, void *budget_context,
    uint64_t reset_burst, uint64_t reset_rate);
void zoda_http2_session_get_stats(const zoda_http2_session *session,
                                  zoda_http2_session_stats *stats);
/* Begin graceful shutdown: submit GOAWAY naming the last processed stream so
   already accepted streams may finish while new ones are refused. Returns 0 on
   success. Idempotent. */
int zoda_http2_session_begin_graceful_shutdown(zoda_http2_session *session);
/* Nonzero once nghttp2 wants neither further reads nor writes, i.e. every
   accepted stream has been handled after GOAWAY and the connection may close. */
int zoda_http2_session_drained(const zoda_http2_session *session);
void zoda_http2_session_del(zoda_http2_session *session);
int zoda_http2_session_feed(zoda_http2_session *session, const uint8_t *data,
                            size_t len, size_t *consumed);
ptrdiff_t zoda_http2_session_next_output(zoda_http2_session *session,
                                         const uint8_t **data);
zoda_http2_tls_context *zoda_http2_tls_context_new(
    const char *certificate_file, const char *private_key_file);
void zoda_http2_tls_context_del(zoda_http2_tls_context *context);
int zoda_http2_serve_tls(zoda_http2_tls_context *tls_context, int socket_fd,
                         void *context,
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
                           int *shutdown_flag);

#endif
