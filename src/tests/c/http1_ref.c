/* Test-only reference wrapper around facil.io's http1_parser.h.
 *
 * `http1_parse` is declared `static` in the header, so it cannot be linked
 * from Zig directly; this file #includes the header, implements the required
 * callbacks by recording them into a caller-provided event sink, and exports
 * `zap_ref_parse` for the differential test in
 * src/tests/test_http1_parser.zig.
 *
 * Event encoding (little-endian), mirrored by the Zig recorder:
 *   'M' u32 len bytes                 method
 *   'S' i64 num u32 len bytes         status
 *   'P' u32 len bytes                 path
 *   'Q' u32 len bytes                 query
 *   'V' u32 len bytes                 version
 *   'H' u32 nlen bytes u32 vlen bytes header
 *   'B' u32 len bytes                 body chunk
 *   'R' u64 next_offset               request complete
 *   'O' u64 next_offset               response complete
 *   'X'                               protocol error
 *
 * This file is compiled into the parser test binary only; it is deleted
 * together with the C sources at the end of the native-backend migration.
 */
#include <stdint.h>
#include <string.h>

#include "http1_parser.h"

static uint8_t *g_sink = NULL;
static size_t g_sink_capa = 0;
static size_t g_sink_len = 0;
static int g_sink_overflow = 0;
static const uint8_t *g_buffer_base = NULL;

void zap_ref_set_sink(uint8_t *buf, size_t capa) {
  g_sink = buf;
  g_sink_capa = capa;
  g_sink_len = 0;
  g_sink_overflow = 0;
}

size_t zap_ref_sink_len(void) { return g_sink_len; }
int zap_ref_sink_overflow(void) { return g_sink_overflow; }

static int rec_bytes(const void *data, size_t len) {
  if (g_sink_len + len > g_sink_capa) {
    g_sink_overflow = 1;
    return -1;
  }
  memcpy(g_sink + g_sink_len, data, len);
  g_sink_len += len;
  return 0;
}

static int rec_u32(uint32_t v) { return rec_bytes(&v, 4); }
static int rec_u64(uint64_t v) { return rec_bytes(&v, 8); }
static int rec_i64(int64_t v) { return rec_bytes(&v, 8); }
static int rec_tag(char tag) { return rec_bytes(&tag, 1); }

static int rec_slice(char tag, const char *data, size_t len) {
  if (rec_tag(tag) || rec_u32((uint32_t)len) || rec_bytes(data, len))
    return -1;
  return 0;
}

/* callbacks required by http1_parser.h (prototyped in the header) ---------- */

static int http1_on_method(http1_parser_s *parser, char *method,
                           size_t method_len) {
  (void)parser;
  return rec_slice('M', method, method_len);
}
static int http1_on_status(http1_parser_s *parser, size_t status,
                           char *status_str, size_t len) {
  (void)parser;
  if (rec_tag('S') || rec_i64((int64_t)status) || rec_u32((uint32_t)len) ||
      rec_bytes(status_str, len))
    return -1;
  return 0;
}
static int http1_on_path(http1_parser_s *parser, char *path,
                         size_t path_len) {
  (void)parser;
  return rec_slice('P', path, path_len);
}
static int http1_on_query(http1_parser_s *parser, char *query,
                          size_t query_len) {
  (void)parser;
  return rec_slice('Q', query, query_len);
}
static int http1_on_version(http1_parser_s *parser, char *version,
                            size_t len) {
  (void)parser;
  return rec_slice('V', version, len);
}
static int http1_on_header(http1_parser_s *parser, char *name,
                           size_t name_len, char *data, size_t data_len) {
  (void)parser;
  if (rec_tag('H') || rec_u32((uint32_t)name_len) ||
      rec_bytes(name, name_len) || rec_u32((uint32_t)data_len) ||
      rec_bytes(data, data_len))
    return -1;
  return 0;
}
static int http1_on_body_chunk(http1_parser_s *parser, char *data,
                               size_t data_len) {
  (void)parser;
  return rec_slice('B', data, data_len);
}
static int http1_on_request(http1_parser_s *parser) {
  if (rec_tag('R') ||
      rec_u64((uint64_t)(parser->state.next - g_buffer_base)))
    return -1;
  return 0;
}
static int http1_on_response(http1_parser_s *parser) {
  if (rec_tag('O') ||
      rec_u64((uint64_t)(parser->state.next - g_buffer_base)))
    return -1;
  return 0;
}
static int http1_on_error(http1_parser_s *parser) {
  (void)parser;
  return rec_tag('X');
}

/* exported API ------------------------------------------------------------- */

size_t zap_ref_parser_size(void) { return sizeof(http1_parser_s); }

void zap_ref_parser_init(void *parser) {
  memset(parser, 0, sizeof(http1_parser_s));
}

size_t zap_ref_parse(void *parser, void *buffer, size_t length) {
  g_buffer_base = (const uint8_t *)buffer;
  return http1_parse((http1_parser_s *)parser, buffer, length);
}
