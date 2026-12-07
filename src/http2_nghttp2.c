#include "http2_nghttp2.h"

#include <nghttp2/nghttp2.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#if NGHTTP2_VERSION_NUM < 0x014401
#error "Zoda's experimental adapter requires nghttp2 >= 1.68.1"
#endif

typedef struct zoda_http2_stream {
  struct zoda_http2_stream *next;
  zoda_http2_session *owner;
  int32_t stream_id;
  uint8_t *method;
  size_t method_len;
  uint8_t *target;
  size_t target_len;
  uint8_t *authority;
  size_t authority_len;
  zoda_http2_field *headers;
  size_t header_count;
  size_t header_capacity;
  size_t header_bytes;
  size_t field_count;
  uint8_t *body;
  size_t body_len;
  uint8_t *response_body;
  size_t response_body_len;
  size_t response_body_pos;
  int headers_too_large;
  int body_too_large;
  int dispatched;
  size_t process_body_bytes;
  size_t process_response_bytes;
  size_t process_header_bytes;
} zoda_http2_stream;

struct zoda_http2_session {
  nghttp2_session *inner;
  void *context;
  zoda_http2_dispatch_fn dispatch;
  size_t max_headers;
  size_t max_header_bytes;
  size_t max_connection_header_bytes;
  size_t max_body_bytes;
  size_t max_connection_body_bytes;
  size_t buffered_body_bytes;
  size_t max_response_bytes;
  size_t buffered_response_bytes;
  size_t buffered_header_bytes;
  size_t active_streams;
  size_t resets;
  size_t limit_rejections;
  size_t max_process_streams;
  zoda_http2_budget_fn budget;
  void *budget_context;
  zoda_http2_stream *streams;
  int draining;
};

static void record_limit_rejection(zoda_http2_session *session) {
  ++session->limit_rejections;
  (void)session->budget(session->budget_context, 6, 1, 1);
}

static int header_name_is(const zoda_http2_field *field, const char *name) {
  size_t len = strlen(name);
  if (field->name_len != len) return 0;
  for (size_t i = 0; i < len; ++i) {
    uint8_t c = field->name[i];
    if (c >= 'A' && c <= 'Z') c = (uint8_t)(c + ('a' - 'A'));
    if (c != (uint8_t)name[i]) return 0;
  }
  return 1;
}

static int header_is_connection_named(const zoda_http2_field *headers,
                                      size_t count,
                                      const zoda_http2_field *candidate) {
  for (size_t i = 0; i < count; ++i) {
    if (!header_name_is(&headers[i], "connection")) continue;
    size_t pos = 0;
    while (pos < headers[i].value_len) {
      while (pos < headers[i].value_len &&
             (headers[i].value[pos] == ' ' || headers[i].value[pos] == '\t' ||
              headers[i].value[pos] == ','))
        ++pos;
      size_t start = pos;
      while (pos < headers[i].value_len && headers[i].value[pos] != ',') ++pos;
      size_t end = pos;
      while (end > start &&
             (headers[i].value[end - 1] == ' ' || headers[i].value[end - 1] == '\t'))
        --end;
      if (end - start == candidate->name_len) {
        size_t j = 0;
        for (; j < candidate->name_len; ++j) {
          uint8_t c = headers[i].value[start + j];
          if (c >= 'A' && c <= 'Z') c = (uint8_t)(c + ('a' - 'A'));
          if (c != candidate->name[j]) break;
        }
        if (j == candidate->name_len) return 1;
      }
    }
  }
  return 0;
}

static void free_field(zoda_http2_field *field) {
  free((void *)field->name);
  free((void *)field->value);
  field->name = NULL;
  field->value = NULL;
}

static void free_stream(zoda_http2_stream *stream) {
  if (!stream) return;
  if (stream->owner) {
    zoda_http2_session *owner = stream->owner;
    owner->buffered_body_bytes = stream->body_len <= owner->buffered_body_bytes ? owner->buffered_body_bytes - stream->body_len : 0;
    owner->buffered_response_bytes = stream->response_body_len <= owner->buffered_response_bytes ? owner->buffered_response_bytes - stream->response_body_len : 0;
    if (stream->header_bytes <= owner->buffered_header_bytes) owner->buffered_header_bytes -= stream->header_bytes;
    else owner->buffered_header_bytes = 0;
    if (owner->active_streams) --owner->active_streams;
    if (owner->budget) {
      if (stream->process_body_bytes) (void)owner->budget(owner->budget_context, 1, stream->process_body_bytes, 0);
      if (stream->process_response_bytes) (void)owner->budget(owner->budget_context, 2, stream->process_response_bytes, 0);
      if (stream->process_header_bytes) (void)owner->budget(owner->budget_context, 3, stream->process_header_bytes, 0);
      (void)owner->budget(owner->budget_context, 0, 1, 0);
    }
  }
  for (size_t i = 0; i < stream->header_count; ++i) free_field(&stream->headers[i]);
  free(stream->headers);
  free(stream->method);
  free(stream->target);
  free(stream->authority);
  free(stream->body);
  free(stream->response_body);
  free(stream);
}

static int copy_bytes(uint8_t **out, const uint8_t *bytes, size_t len) {
  *out = NULL;
  if (!len) return 0;
  *out = malloc(len);
  if (!*out) return -1;
  memcpy(*out, bytes, len);
  return 0;
}

static int on_begin_headers(nghttp2_session *inner, const nghttp2_frame *frame,
                            void *user_data) {
  if (frame->hd.type != NGHTTP2_HEADERS || frame->headers.cat != NGHTTP2_HCAT_REQUEST)
    return 0;
  zoda_http2_session *session = user_data;
  /* During graceful shutdown no new stream is admitted; already accepted ones
     keep draining. Refusal stays scoped to this stream (REFUSED_STREAM). */
  if (session->draining ||
      session->active_streams >= session->max_process_streams ||
      !session->budget(session->budget_context, 0, 1, 1)) {
    record_limit_rejection(session);
    (void)nghttp2_submit_rst_stream(inner, NGHTTP2_FLAG_NONE, frame->hd.stream_id, NGHTTP2_REFUSED_STREAM);
    return 0;
  }
  zoda_http2_stream *stream = calloc(1, sizeof(*stream));
  if (!stream) {
    (void)session->budget(session->budget_context, 0, 1, 0);
    return NGHTTP2_ERR_CALLBACK_FAILURE;
  }
  stream->owner = session;
  stream->stream_id = frame->hd.stream_id;
  stream->next = session->streams;
  session->streams = stream;
  ++session->active_streams;
  nghttp2_session_set_stream_user_data(inner, frame->hd.stream_id, stream);
  return 0;
}

static int append_header(zoda_http2_stream *stream, const uint8_t *name,
                         size_t name_len, const uint8_t *value, size_t value_len) {
  if (stream->header_count >= stream->owner->max_headers || stream->header_bytes > stream->owner->max_header_bytes || name_len > stream->owner->max_header_bytes - stream->header_bytes || value_len > stream->owner->max_header_bytes - stream->header_bytes - name_len) {
    stream->headers_too_large = 1;
    record_limit_rejection(stream->owner);
    return 0;
  }
  if (stream->header_count == stream->header_capacity) {
    size_t cap = stream->header_capacity ? (stream->header_capacity > SIZE_MAX / 2 ? SIZE_MAX : stream->header_capacity * 2) : 8;
    if (cap > stream->owner->max_headers) cap = stream->owner->max_headers;
    if (cap > SIZE_MAX / sizeof(*stream->headers)) return NGHTTP2_ERR_CALLBACK_FAILURE;
    zoda_http2_field *headers = realloc(stream->headers, cap * sizeof(*headers));
    if (!headers) return NGHTTP2_ERR_CALLBACK_FAILURE;
    stream->headers = headers;
    stream->header_capacity = cap;
  }
  uint8_t *n = NULL, *v = NULL;
  if (copy_bytes(&n, name, name_len) || copy_bytes(&v, value, value_len)) {
    free(n);
    free(v);
    return NGHTTP2_ERR_CALLBACK_FAILURE;
  }
  stream->headers[stream->header_count++] = (zoda_http2_field){n, name_len, v, value_len};
  return 0;
}

static int on_header(nghttp2_session *inner, const nghttp2_frame *frame,
                     const uint8_t *name, size_t name_len, const uint8_t *value,
                     size_t value_len, uint8_t flags, void *user_data) {
  (void)flags;
  (void)user_data;
  if (frame->hd.type != NGHTTP2_HEADERS || frame->headers.cat != NGHTTP2_HCAT_REQUEST)
    return 0;
  zoda_http2_stream *stream = nghttp2_session_get_stream_user_data(inner, frame->hd.stream_id);
  /* A NULL stream means on_begin_headers refused this stream (e.g. the
     process-wide stream budget) and already submitted RST_STREAM. Ignore its
     remaining header fields so the refusal stays scoped to this stream rather
     than failing the whole connection. */
  if (!stream) return 0;
  if (stream->headers_too_large) return 0;
  if (stream->field_count > stream->owner->max_headers &&
      stream->field_count - stream->owner->max_headers >= 4) {
    stream->headers_too_large = 1;
    record_limit_rejection(stream->owner);
    return 0;
  }
  if (stream->header_bytes > stream->owner->max_header_bytes || name_len > stream->owner->max_header_bytes - stream->header_bytes ||
      value_len > stream->owner->max_header_bytes - stream->header_bytes - name_len) {
    stream->headers_too_large = 1;
    record_limit_rejection(stream->owner);
    return 0;
  }
  ++stream->field_count;
  if (name_len > SIZE_MAX - value_len || name_len + value_len > SIZE_MAX - stream->header_bytes) return NGHTTP2_ERR_CALLBACK_FAILURE;
  if (stream->owner->buffered_header_bytes > stream->owner->max_connection_header_bytes || name_len + value_len > stream->owner->max_connection_header_bytes - stream->owner->buffered_header_bytes) {
    stream->headers_too_large = 1;
    record_limit_rejection(stream->owner);
    return 0;
  }
  stream->header_bytes += name_len + value_len;
  stream->owner->buffered_header_bytes += name_len + value_len;
  if (!stream->owner->budget(stream->owner->budget_context, 3, name_len + value_len, 1)) {
    stream->header_bytes -= name_len + value_len;
    stream->owner->buffered_header_bytes -= name_len + value_len;
    stream->headers_too_large = 1;
    record_limit_rejection(stream->owner);
    return 0;
  }
  stream->process_header_bytes += name_len + value_len;
  if (name_len && name[0] == ':') {
    uint8_t **dst = NULL;
    size_t *dst_len = NULL;
    if (name_len == 7 && memcmp(name, ":method", 7) == 0) {
      dst = &stream->method;
      dst_len = &stream->method_len;
    } else if (name_len == 5 && memcmp(name, ":path", 5) == 0) {
      dst = &stream->target;
      dst_len = &stream->target_len;
    } else if (name_len == 10 && memcmp(name, ":authority", 10) == 0) {
      dst = &stream->authority;
      dst_len = &stream->authority_len;
    }
    if (dst) {
      free(*dst);
      *dst = NULL;
      if (copy_bytes(dst, value, value_len)) return NGHTTP2_ERR_CALLBACK_FAILURE;
      *dst_len = value_len;
    }
    return 0;
  }
  if (stream->headers_too_large) return 0;
  return append_header(stream, name, name_len, value, value_len);
}

/* Drop a request body that exceeded a limit, releasing its connection-local and
   process-wide accounting exactly once. Clamped so a counter can never wrap. */
static void discard_request_body(zoda_http2_stream *stream) {
  zoda_http2_session *owner = stream->owner;
  stream->body_too_large = 1;
  record_limit_rejection(owner);
  owner->buffered_body_bytes = stream->body_len <= owner->buffered_body_bytes
      ? owner->buffered_body_bytes - stream->body_len : 0;
  if (stream->process_body_bytes)
    (void)owner->budget(owner->budget_context, 1, stream->process_body_bytes, 0);
  stream->process_body_bytes = 0;
  free(stream->body);
  stream->body = NULL;
  stream->body_len = 0;
}

static int on_data_chunk(nghttp2_session *inner, uint8_t flags, int32_t stream_id,
                        const uint8_t *data, size_t len, void *user_data) {
  (void)flags;
  (void)user_data;
  zoda_http2_stream *stream = nghttp2_session_get_stream_user_data(inner, stream_id);
  if (!stream || stream->body_too_large) return 0;
  if (stream->body_len > stream->owner->max_body_bytes || stream->owner->buffered_body_bytes > stream->owner->max_connection_body_bytes || len > stream->owner->max_body_bytes - stream->body_len ||
      len > stream->owner->max_connection_body_bytes - stream->owner->buffered_body_bytes) {
    discard_request_body(stream);
    return 0;
  }
  if (len > SIZE_MAX - stream->body_len) return NGHTTP2_ERR_CALLBACK_FAILURE;
  if (len && !stream->owner->budget(stream->owner->budget_context, 1, len, 1)) {
    discard_request_body(stream);
    return 0;
  }
  uint8_t *body = len ? realloc(stream->body, stream->body_len + len) : stream->body;
  if (!body && len) {
    (void)stream->owner->budget(stream->owner->budget_context, 1, len, 0);
    return NGHTTP2_ERR_CALLBACK_FAILURE;
  }
  stream->body = body;
  if (len) memcpy(stream->body + stream->body_len, data, len);
  stream->body_len += len;
  stream->owner->buffered_body_bytes += len;
  stream->process_body_bytes += len;
  return 0;
}

static nghttp2_ssize read_response_body(nghttp2_session *inner, int32_t stream_id,
                                        uint8_t *buf, size_t len, uint32_t *flags,
                                        nghttp2_data_source *source, void *user_data) {
  (void)inner;
  (void)stream_id;
  (void)user_data;
  zoda_http2_stream *stream = source->ptr;
  size_t left = stream->response_body_len - stream->response_body_pos;
  size_t n = left < len ? left : len;
  if (n) memcpy(buf, stream->response_body + stream->response_body_pos, n);
  stream->response_body_pos += n;
  if (stream->response_body_pos == stream->response_body_len)
    *flags |= NGHTTP2_DATA_FLAG_EOF;
  return (nghttp2_ssize)n;
}

static int on_frame_recv(nghttp2_session *inner, const nghttp2_frame *frame,
                         void *user_data) {
  (void)user_data;
  if ((frame->hd.type != NGHTTP2_HEADERS && frame->hd.type != NGHTTP2_DATA) ||
      !(frame->hd.flags & NGHTTP2_FLAG_END_STREAM)) return 0;
  zoda_http2_stream *stream = nghttp2_session_get_stream_user_data(inner, frame->hd.stream_id);
  if (!stream) return 0;
  zoda_http2_session *session = stream->owner;
  /* END_STREAM is delivered once per stream; guard against re-entrant dispatch
     so response buffers and budget reservations are never duplicated. */
  if (stream->dispatched) return 0;
  stream->dispatched = 1;
  if (stream->authority) {
    int has_host = 0;
    for (size_t i = 0; i < stream->header_count; ++i) {
      if (stream->headers[i].name_len == 4 &&
          memcmp(stream->headers[i].name, "host", 4) == 0) has_host = 1;
    }
    if (!has_host && !stream->headers_too_large) {
      if (stream->authority_len > SIZE_MAX - 4) return NGHTTP2_ERR_CALLBACK_FAILURE;
      const size_t host_bytes = 4 + stream->authority_len;
      if (stream->header_bytes > session->max_header_bytes || host_bytes > session->max_header_bytes - stream->header_bytes ||
          session->buffered_header_bytes > session->max_connection_header_bytes || host_bytes > session->max_connection_header_bytes - session->buffered_header_bytes ||
          !session->budget(session->budget_context, 3, host_bytes, 1)) {
        stream->headers_too_large = 1;
        record_limit_rejection(session);
      } else {
        int rv = append_header(stream, (const uint8_t *)"host", 4, stream->authority,
                               stream->authority_len);
        if (rv != 0) {
          (void)session->budget(session->budget_context, 3, host_bytes, 0);
          return NGHTTP2_ERR_CALLBACK_FAILURE;
        }
        if (stream->headers_too_large) {
          (void)session->budget(session->budget_context, 3, host_bytes, 0);
        } else {
          stream->header_bytes += host_bytes;
          session->buffered_header_bytes += host_bytes;
          stream->process_header_bytes += host_bytes;
        }
      }
    }
  }
  zoda_http2_response response = {.status = 500};
  if (stream->body_too_large) {
    response.status = 413;
  } else if (stream->headers_too_large) {
    response.status = 431;
  } else if (stream->method && stream->target) {
    int dr = session->dispatch(session->context, stream->method, stream->method_len,
                          stream->target, stream->target_len, stream->headers,
                          stream->header_count, stream->body, stream->body_len,
                          &response);
    if (dr != 0) {
      response = (zoda_http2_response){.status = 500};
    }
  } else {
    response.status = 400;
  }

  if (response.status < 200 || response.status > 599) response.status = 500;
  /* Bodies that must not carry one are suppressed before sizing so budgets and
     fields always describe the response actually sent. */
  if (response.status == 204 || response.status == 205 || response.status == 304 ||
      (stream->method_len == 4 && memcmp(stream->method, "HEAD", 4) == 0))
    response.body_len = 0;

  size_t response_header_bytes = 0;
  int response_headers_too_large = response.header_count > session->max_headers ||
      (response.header_count && !response.headers);
  if (!response_headers_too_large) {
    for (size_t i = 0; i < response.header_count; ++i) {
      const zoda_http2_field *h = &response.headers[i];
      if (h->name_len > SIZE_MAX - h->value_len || h->name_len + h->value_len > session->max_header_bytes - response_header_bytes) {
        response_headers_too_large = 1;
        break;
      }
      response_header_bytes += h->name_len + h->value_len;
    }
  }
  int response_body_too_large = response.body_len > session->max_response_bytes ||
      session->buffered_response_bytes > session->max_response_bytes ||
      response.body_len > session->max_response_bytes - session->buffered_response_bytes;
  /* Settle the final response before reserving budgets or building fields so a
     downgrade to 503 never leaves a stale status/headers wired to the frame. */
  if (response_headers_too_large || response_body_too_large) {
    record_limit_rejection(session);
    response = (zoda_http2_response){.status = 503};
    response_header_bytes = 0;
  }

  size_t reserved_header_bytes = 0;
  size_t reserved_body_bytes = 0;
  if (response_header_bytes && !session->budget(session->budget_context, 3, response_header_bytes, 1)) {
    record_limit_rejection(session);
    response = (zoda_http2_response){.status = 503};
    response_header_bytes = 0;
  } else {
    reserved_header_bytes = response_header_bytes;
  }
  if (response.body_len && !session->budget(session->budget_context, 2, response.body_len, 1)) {
    record_limit_rejection(session);
    if (reserved_header_bytes) (void)session->budget(session->budget_context, 3, reserved_header_bytes, 0);
    reserved_header_bytes = 0;
    response = (zoda_http2_response){.status = 503};
  } else {
    reserved_body_bytes = response.body_len;
  }

  if (response.header_count > SIZE_MAX / sizeof(nghttp2_nv) - 1) {
    if (reserved_header_bytes) (void)session->budget(session->budget_context, 3, reserved_header_bytes, 0);
    if (reserved_body_bytes) (void)session->budget(session->budget_context, 2, reserved_body_bytes, 0);
    return NGHTTP2_ERR_CALLBACK_FAILURE;
  }
  size_t count = response.header_count + 1;
  nghttp2_nv *fields = calloc(count, sizeof(*fields));
  if (!fields) {
    if (reserved_header_bytes) (void)session->budget(session->budget_context, 3, reserved_header_bytes, 0);
    if (reserved_body_bytes) (void)session->budget(session->budget_context, 2, reserved_body_bytes, 0);
    return NGHTTP2_ERR_CALLBACK_FAILURE;
  }
  static const uint8_t status_name[] = ":status";
  uint8_t status_value[3] = {
      (uint8_t)('0' + response.status / 100),
      (uint8_t)('0' + (response.status / 10) % 10),
      (uint8_t)('0' + response.status % 10),
  };
  fields[0] = (nghttp2_nv){(uint8_t *)status_name, status_value, 7, 3, NGHTTP2_NV_FLAG_NONE};
  size_t out = 1;
  for (size_t i = 0; i < response.header_count; ++i) {
    const zoda_http2_field *h = &response.headers[i];
    if (!h->name_len || h->name[0] == ':' ||
        nghttp2_check_header_name(h->name, h->name_len) == 0 ||
        header_name_is(h, "connection") || header_name_is(h, "keep-alive") ||
        header_name_is(h, "proxy-connection") || header_name_is(h, "transfer-encoding") ||
        header_name_is(h, "upgrade") ||
        header_name_is(h, "te") ||
        header_is_connection_named(response.headers, response.header_count, h) ||
        nghttp2_check_header_value(h->value, h->value_len) == 0) continue;
    fields[out++] = (nghttp2_nv){(uint8_t *)h->name, (uint8_t *)h->value,
                                 h->name_len, h->value_len, NGHTTP2_NV_FLAG_NONE};
  }
  if (copy_bytes(&stream->response_body, response.body, response.body_len)) {
    if (reserved_header_bytes) (void)session->budget(session->budget_context, 3, reserved_header_bytes, 0);
    if (reserved_body_bytes) (void)session->budget(session->budget_context, 2, reserved_body_bytes, 0);
    free(fields);
    return NGHTTP2_ERR_CALLBACK_FAILURE;
  }
  stream->response_body_len = response.body_len;
  stream->process_response_bytes = reserved_body_bytes;
  stream->process_header_bytes += reserved_header_bytes;
  session->buffered_response_bytes += response.body_len;
  nghttp2_data_provider2 provider = {{.ptr = stream}, read_response_body};
  int rv = nghttp2_submit_response2(inner, stream->stream_id, fields, out, &provider);
  free(fields);
  /* On submit failure the session is torn down and free_stream releases the
     retained bytes and budget reservations recorded above. */
  return rv == 0 ? 0 : NGHTTP2_ERR_CALLBACK_FAILURE;
}

static int on_stream_close(nghttp2_session *inner, int32_t stream_id,
                           uint32_t error_code, void *user_data) {
  (void)user_data;
  zoda_http2_stream *stream = nghttp2_session_get_stream_user_data(inner, stream_id);
  if (stream) {
    if (error_code != NGHTTP2_NO_ERROR) {
      ++stream->owner->resets;
      (void)stream->owner->budget(stream->owner->budget_context, 4, 1, 1);
    }
    zoda_http2_stream **cursor = &stream->owner->streams;
    while (*cursor && *cursor != stream) cursor = &(*cursor)->next;
    if (*cursor) *cursor = stream->next;
  }
  free_stream(stream);
  nghttp2_session_set_stream_user_data(inner, stream_id, NULL);
  return 0;
}

zoda_http2_session *zoda_http2_session_new(
    void *context, zoda_http2_dispatch_fn dispatch, size_t max_concurrent_streams,
    size_t max_headers, size_t max_header_bytes, size_t max_body_bytes,
    size_t max_connection_body_bytes, size_t max_response_bytes,
    size_t max_process_streams, size_t max_process_body_bytes,
    size_t max_process_response_bytes, size_t max_process_header_bytes,
    zoda_http2_budget_fn budget, void *budget_context,
    uint64_t reset_burst, uint64_t reset_rate) {
  if (!dispatch || !max_concurrent_streams || max_concurrent_streams > UINT32_MAX ||
       !max_headers || !max_header_bytes || max_header_bytes > UINT32_MAX ||
       !max_body_bytes || max_connection_body_bytes < max_body_bytes || !max_response_bytes || max_header_bytes > SIZE_MAX / max_concurrent_streams || !max_process_streams || !max_process_body_bytes || !max_process_response_bytes || !max_process_header_bytes || !budget)
    return NULL;
  zoda_http2_session *session = calloc(1, sizeof(*session));
  nghttp2_session_callbacks *callbacks = NULL;
  nghttp2_option *option = NULL;
  if (!session) return NULL;
  session->context = context;
  session->dispatch = dispatch;
  session->max_headers = max_headers;
  session->max_header_bytes = max_header_bytes;
  session->max_connection_header_bytes = max_header_bytes * max_concurrent_streams;
  session->max_body_bytes = max_body_bytes;
  session->max_connection_body_bytes = max_connection_body_bytes;
  session->max_response_bytes = max_response_bytes;
  session->max_process_streams = max_process_streams;
  session->budget = budget;
  session->budget_context = budget_context;
  if (nghttp2_session_callbacks_new(&callbacks) != 0 || nghttp2_option_new(&option) != 0)
    goto fail;
  nghttp2_session_callbacks_set_on_begin_headers_callback(callbacks, on_begin_headers);
  nghttp2_session_callbacks_set_on_header_callback(callbacks, on_header);
  nghttp2_session_callbacks_set_on_data_chunk_recv_callback(callbacks, on_data_chunk);
  nghttp2_session_callbacks_set_on_frame_recv_callback(callbacks, on_frame_recv);
  nghttp2_session_callbacks_set_on_stream_close_callback(callbacks, on_stream_close);
  nghttp2_option_set_max_continuations(option, 8);
  nghttp2_option_set_max_outbound_ack(option, 32);
  nghttp2_option_set_max_settings(option, 16);
  nghttp2_option_set_max_send_header_block_length(option, max_header_bytes);
  nghttp2_option_set_max_deflate_dynamic_table_size(option, 4096);
  nghttp2_option_set_stream_reset_rate_limit(option, reset_burst, reset_rate);
  nghttp2_option_set_glitch_rate_limit(option, reset_burst, reset_rate);
  if (nghttp2_session_server_new2(&session->inner, callbacks, session, option) != 0)
    goto fail;
  nghttp2_session_callbacks_del(callbacks);
  nghttp2_option_del(option);
  nghttp2_settings_entry settings[] = {
      {NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS, (uint32_t)max_concurrent_streams},
      {NGHTTP2_SETTINGS_MAX_HEADER_LIST_SIZE, (uint32_t)max_header_bytes},
  };
  if (nghttp2_submit_settings(session->inner, NGHTTP2_FLAG_NONE, settings, 2) != 0) {
    zoda_http2_session_del(session);
    return NULL;
  }
  return session;
fail:
  if (callbacks) nghttp2_session_callbacks_del(callbacks);
  if (option) nghttp2_option_del(option);
  free(session);
  return NULL;
}

void zoda_http2_session_get_stats(const zoda_http2_session *session,
                                  zoda_http2_session_stats *stats) {
  if (!stats) return;
  *stats = (zoda_http2_session_stats){0};
  if (!session) return;
  stats->active_streams = session->active_streams;
  stats->active_request_body_bytes = session->buffered_body_bytes;
  stats->active_response_body_bytes = session->buffered_response_bytes;
  stats->active_header_bytes = session->buffered_header_bytes;
  stats->resets = session->resets;
  stats->limit_rejections = session->limit_rejections;
}

int zoda_http2_session_begin_graceful_shutdown(zoda_http2_session *session) {
  if (!session || !session->inner) return -1;
  if (session->draining) return 0;
  session->draining = 1;
  /* Name the last processed stream so accepted streams may finish; nghttp2
     ignores HEADERS that would open a newer stream after GOAWAY. */
  const int32_t last = nghttp2_session_get_last_proc_stream_id(session->inner);
  return nghttp2_submit_goaway(session->inner, NGHTTP2_FLAG_NONE, last,
                               NGHTTP2_NO_ERROR, NULL, 0);
}

int zoda_http2_session_drained(const zoda_http2_session *session) {
  if (!session || !session->inner) return 1;
  return nghttp2_session_want_read(session->inner) == 0 &&
         nghttp2_session_want_write(session->inner) == 0;
}

void zoda_http2_session_del(zoda_http2_session *session) {
  if (!session) return;
  if (session->inner) nghttp2_session_del(session->inner);
  while (session->streams) {
    zoda_http2_stream *stream = session->streams;
    session->streams = stream->next;
    free_stream(stream);
  }
  free(session);
}

int zoda_http2_session_feed(zoda_http2_session *session, const uint8_t *data,
                            size_t len, size_t *consumed) {
  if (!session || !consumed) return NGHTTP2_ERR_INVALID_ARGUMENT;
  nghttp2_ssize n = nghttp2_session_mem_recv2(session->inner, data, len);
  if (n < 0) return (int)n;
  *consumed = (size_t)n;
  return 0;
}

ptrdiff_t zoda_http2_session_next_output(zoda_http2_session *session,
                                         const uint8_t **data) {
  if (!session || !data) return NGHTTP2_ERR_INVALID_ARGUMENT;
  ptrdiff_t rv = (ptrdiff_t)nghttp2_session_mem_send2(session->inner, data);
  return rv;
}
