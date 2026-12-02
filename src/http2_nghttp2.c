#include "http2_nghttp2.h"

#include <nghttp2/nghttp2.h>
#include <stdlib.h>
#include <string.h>

#if NGHTTP2_VERSION_NUM < 0x014400
#error "Zoda's experimental adapter requires nghttp2 >= 1.68.0"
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
} zoda_http2_stream;

struct zoda_http2_session {
  nghttp2_session *inner;
  void *context;
  zoda_http2_dispatch_fn dispatch;
  size_t max_headers;
  size_t max_header_bytes;
  size_t max_body_bytes;
  size_t max_connection_body_bytes;
  size_t buffered_body_bytes;
  zoda_http2_stream *streams;
};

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
  if (stream->owner && stream->body_len <= stream->owner->buffered_body_bytes)
    stream->owner->buffered_body_bytes -= stream->body_len;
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
  zoda_http2_stream *stream = calloc(1, sizeof(*stream));
  if (!stream) return NGHTTP2_ERR_CALLBACK_FAILURE;
  stream->owner = session;
  stream->stream_id = frame->hd.stream_id;
  stream->next = session->streams;
  session->streams = stream;
  nghttp2_session_set_stream_user_data(inner, frame->hd.stream_id, stream);
  return 0;
}

static int append_header(zoda_http2_stream *stream, const uint8_t *name,
                         size_t name_len, const uint8_t *value, size_t value_len) {
  if (stream->header_count >= stream->owner->max_headers) {
    stream->headers_too_large = 1;
    return 0;
  }
  if (stream->header_count == stream->header_capacity) {
    size_t cap = stream->header_capacity ? stream->header_capacity * 2 : 8;
    if (cap > stream->owner->max_headers) cap = stream->owner->max_headers;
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
  if (!stream) return NGHTTP2_ERR_CALLBACK_FAILURE;
  if (stream->headers_too_large) return 0;
  if (stream->field_count > stream->owner->max_headers &&
      stream->field_count - stream->owner->max_headers >= 4) {
    stream->headers_too_large = 1;
    return 0;
  }
  if (name_len > stream->owner->max_header_bytes - stream->header_bytes ||
      value_len > stream->owner->max_header_bytes - stream->header_bytes - name_len) {
    stream->headers_too_large = 1;
    return 0;
  }
  ++stream->field_count;
  stream->header_bytes += name_len + value_len;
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

static int on_data_chunk(nghttp2_session *inner, uint8_t flags, int32_t stream_id,
                        const uint8_t *data, size_t len, void *user_data) {
  (void)flags;
  (void)user_data;
  zoda_http2_stream *stream = nghttp2_session_get_stream_user_data(inner, stream_id);
  if (!stream || stream->body_too_large) return 0;
  if (len > stream->owner->max_body_bytes - stream->body_len ||
      len > stream->owner->max_connection_body_bytes - stream->owner->buffered_body_bytes) {
    stream->body_too_large = 1;
    stream->owner->buffered_body_bytes -= stream->body_len;
    free(stream->body);
    stream->body = NULL;
    stream->body_len = 0;
    return 0;
  }
  uint8_t *body = realloc(stream->body, stream->body_len + len);
  if (!body && len) return NGHTTP2_ERR_CALLBACK_FAILURE;
  stream->body = body;
  memcpy(stream->body + stream->body_len, data, len);
  stream->body_len += len;
  stream->owner->buffered_body_bytes += len;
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
  if (stream->authority) {
    int has_host = 0;
    for (size_t i = 0; i < stream->header_count; ++i) {
      if (stream->headers[i].name_len == 4 &&
          memcmp(stream->headers[i].name, "host", 4) == 0) has_host = 1;
    }
    if (!has_host && !stream->headers_too_large &&
        append_header(stream, (const uint8_t *)"host", 4, stream->authority,
                      stream->authority_len) != 0)
      return NGHTTP2_ERR_CALLBACK_FAILURE;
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
  size_t count = response.header_count + 1;
  nghttp2_nv *fields = calloc(count, sizeof(*fields));
  if (!fields) return NGHTTP2_ERR_CALLBACK_FAILURE;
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
  if ((response.status == 204 || response.status == 205 || response.status == 304 ||
       (stream->method_len == 4 && memcmp(stream->method, "HEAD", 4) == 0)))
    response.body_len = 0;
  if (copy_bytes(&stream->response_body, response.body, response.body_len)) {
    free(fields);
    return NGHTTP2_ERR_CALLBACK_FAILURE;
  }
  stream->response_body_len = response.body_len;
  nghttp2_data_provider2 provider = {{.ptr = stream}, read_response_body};
  int rv = nghttp2_submit_response2(inner, stream->stream_id, fields, out, &provider);
  free(fields);
  return rv == 0 ? 0 : NGHTTP2_ERR_CALLBACK_FAILURE;
}

static int on_stream_close(nghttp2_session *inner, int32_t stream_id,
                           uint32_t error_code, void *user_data) {
  (void)error_code;
  (void)user_data;
  zoda_http2_stream *stream = nghttp2_session_get_stream_user_data(inner, stream_id);
  if (stream) {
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
    size_t max_connection_body_bytes,
    uint64_t reset_burst, uint64_t reset_rate) {
  if (!dispatch || !max_concurrent_streams || max_concurrent_streams > UINT32_MAX ||
       !max_headers || !max_header_bytes || max_header_bytes > UINT32_MAX ||
       !max_body_bytes || max_connection_body_bytes < max_body_bytes)
    return NULL;
  zoda_http2_session *session = calloc(1, sizeof(*session));
  nghttp2_session_callbacks *callbacks = NULL;
  nghttp2_option *option = NULL;
  if (!session) return NULL;
  session->context = context;
  session->dispatch = dispatch;
  session->max_headers = max_headers;
  session->max_header_bytes = max_header_bytes;
  session->max_body_bytes = max_body_bytes;
  session->max_connection_body_bytes = max_connection_body_bytes;
  if (nghttp2_session_callbacks_new(&callbacks) != 0 || nghttp2_option_new(&option) != 0)
    goto fail;
  nghttp2_session_callbacks_set_on_begin_headers_callback(callbacks, on_begin_headers);
  nghttp2_session_callbacks_set_on_header_callback(callbacks, on_header);
  nghttp2_session_callbacks_set_on_data_chunk_recv_callback(callbacks, on_data_chunk);
  nghttp2_session_callbacks_set_on_frame_recv_callback(callbacks, on_frame_recv);
  nghttp2_session_callbacks_set_on_stream_close_callback(callbacks, on_stream_close);
  nghttp2_option_set_max_continuations(option, 8);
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
