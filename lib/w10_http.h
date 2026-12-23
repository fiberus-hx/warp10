#ifndef W10_HTTP_H
#define W10_HTTP_H
#include "bytes.h"

#ifdef __cplusplus
extern "C" {
#endif

int w10_headers_well_formed(FibBytesData* b, int end);
int w10_find_crlf_crlf(FibBytesData* b, int start, int end);
int w10_parse_head(FibBytesData* b, int pos, int end, int max_body_size, FibBytesData* out_buf);
int w10_find_header_span(FibBytesData* b, int hdr_off, int hdr_end, const char* name, FibBytesData* out_span);
int w10_hash_bytes(FibBytesData* b, int off, int len);
int w10_hash_str(const char* s);
int w10_bytes_eq_str(FibBytesData* b, int off, int len, const char* s);
int w10_str_byte_len(const char* s);
int w10_write_response_head(FibBytesData* dst, int off, int status_code, const char* reason, const char* content_type, int body_len, int keep_alive, int custom_flags);
int w10_write_header_line(FibBytesData* dst, int off, const char* key, const char* val);
int w10_write_str(FibBytesData* dst, int off, const char* s);
int w10_write_crlf(FibBytesData* dst, int off);
void w10_update_date_cache(void);
int w10_copy_date_value(FibBytesData* dst, int off);
int w10_reaper_claim(void);
void w10_reaper_tick(void);
double w10_coarse_now_ms(void);
int w10_conn_arm(int fd, int timeout_ms);
int w10_conn_disarm(int fd);

#ifdef __cplusplus
}
#endif
#endif
