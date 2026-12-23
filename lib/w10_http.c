#define _POSIX_C_SOURCE 200809L
#include "w10_http.h"
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <sys/socket.h>
#include <sched.h>

#define W10_MAX_FDS 65536
#define W10_SLOT_SHUTTING_DOWN (-2)
#define W10_SLOT_TIMED_OUT (-1)

typedef struct {
    int64_t deadline_ms;
    char pad[56];
} W10FdSlot;

static W10FdSlot g_fd_slots[W10_MAX_FDS];
static int g_max_fd = 0;
static int g_reaper_claimed = 0;
static int64_t g_coarse_now_ms = 0;
static time_t g_last_date_sec = 0;
static char g_date_buf[2][40];
static int g_date_idx = 0;

static const char* const W10_DAYS[7] = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"};
static const char* const W10_MONTHS[12] = {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"};

static inline int is_token(unsigned char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
           c == '!' || (c >= '#' && c <= '\'') || c == '*' || c == '+' || c == '-' ||
           c == '.' || c == '^' || c == '_' || c == '`' || c == '|' || c == '~';
}

static inline int is_ows(unsigned char c) {
    return c == ' ' || c == '\t';
}

static inline int same_name(const unsigned char* p, int len, const char* lower) {
    for (int k = 0; k < len; k++) {
        unsigned char c = p[k];
        if (c >= 'A' && c <= 'Z') c |= 0x20;
        if (c != (unsigned char)lower[k]) return 0;
    }
    return 1;
}

static inline int same_ci(const unsigned char* p, int len, const char* lower, int lower_len) {
    if (len != lower_len) return 0;
    return same_name(p, len, lower);
}

static inline int same_ci_bytes(const unsigned char* a, const unsigned char* b, int len) {
    for (int k = 0; k < len; k++) {
        unsigned char ca = a[k];
        unsigned char cb = b[k];
        if (ca >= 'A' && ca <= 'Z') ca |= 0x20;
        if (cb >= 'A' && cb <= 'Z') cb |= 0x20;
        if (ca != cb) return 0;
    }
    return 1;
}

static int64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static inline void put_2digits(char* out, int v) {
    out[0] = (char)('0' + (v / 10));
    out[1] = (char)('0' + (v % 10));
}

void w10_update_date_cache(void) {
    time_t now = time(NULL);
    if (now == g_last_date_sec && g_date_buf[__atomic_load_n(&g_date_idx, __ATOMIC_RELAXED)][0] != 0)
        return;
    struct tm gmt;
    gmtime_r(&now, &gmt);
    int next = __atomic_load_n(&g_date_idx, __ATOMIC_RELAXED) ^ 1;
    char* d = g_date_buf[next];
    memcpy(d, "Date: ", 6);
    memcpy(d + 6, W10_DAYS[gmt.tm_wday], 3);
    d[9] = ',';
    d[10] = ' ';
    put_2digits(d + 11, gmt.tm_mday);
    d[13] = ' ';
    memcpy(d + 14, W10_MONTHS[gmt.tm_mon], 3);
    d[17] = ' ';
    int y = gmt.tm_year + 1900;
    d[18] = (char)('0' + (y / 1000) % 10);
    d[19] = (char)('0' + (y / 100) % 10);
    d[20] = (char)('0' + (y / 10) % 10);
    d[21] = (char)('0' + y % 10);
    d[22] = ' ';
    put_2digits(d + 23, gmt.tm_hour);
    d[25] = ':';
    put_2digits(d + 26, gmt.tm_min);
    d[28] = ':';
    put_2digits(d + 29, gmt.tm_sec);
    memcpy(d + 31, " GMT\r\n", 6);
    d[37] = '\0';
    g_last_date_sec = now;
    __atomic_store_n(&g_date_idx, next, __ATOMIC_RELEASE);
}

int w10_copy_date_value(FibBytesData* dst, int off) {
    if (!dst || off < 0 || (unsigned int)off + 29 > dst->length) return 0;
    int idx = __atomic_load_n(&g_date_idx, __ATOMIC_ACQUIRE);
    if (g_date_buf[idx][0] == 0) {
        w10_update_date_cache();
        idx = __atomic_load_n(&g_date_idx, __ATOMIC_ACQUIRE);
    }
    memcpy(dst->data + off, g_date_buf[idx] + 6, 29);
    return 29;
}

int w10_headers_well_formed(FibBytesData* b, int end) {
    if (b == NULL || end < 0 || (unsigned int)end + 4 > b->length) return 0;
    const unsigned char* p = b->data;
    int i = 0;
    while (i < end && p[i] != '\r' && p[i] != '\n') i++;
    int framing = 0;
    while (i < end) {
        if (p[i] != '\r' || p[i + 1] != '\n') return 0;
        i += 2;
        int name = i;
        while (i < end && is_token(p[i])) i++;
        if (i == name || i >= end || p[i] != ':') return 0;
        int len = i - name;
        int bit = (len == 14 && same_name(p + name, len, "content-length")) ? 1 :
                  (len == 17 && same_name(p + name, len, "transfer-encoding")) ? 2 : 0;
        if (framing & bit) return 0;
        framing |= bit;
        for (i++; i < end && p[i] != '\r'; i++)
            if ((p[i] < 32 && p[i] != '\t') || p[i] == 127) return 0;
    }
    return 1;
}

int w10_find_crlf_crlf(FibBytesData* b, int start, int end) {
    if (!b || start < 0 || end < 0 || (unsigned int)end > b->length || end - start < 4) return -1;
    const unsigned char* base = b->data;
    const unsigned char* cur = base + start;
    const unsigned char* lim = base + end - 3;
    while (cur < lim) {
        const unsigned char* hit = (const unsigned char*)memchr(cur, '\r', (size_t)(lim - cur));
        if (!hit) return -1;
        if (hit[1] == '\n' && hit[2] == '\r' && hit[3] == '\n') return (int)(hit - base);
        cur = hit + 1;
    }
    return -1;
}

static int parse_method(const unsigned char* p, int len) {
    switch (len) {
        case 3:
            if (p[0] == 'G' && p[1] == 'E' && p[2] == 'T') return 0;
            if (p[0] == 'P' && p[1] == 'U' && p[2] == 'T') return 2;
            return -1;
        case 4:
            if (p[0] == 'P' && p[1] == 'O' && p[2] == 'S' && p[3] == 'T') return 1;
            if (p[0] == 'H' && p[1] == 'E' && p[2] == 'A' && p[3] == 'D') return 5;
            return -1;
        case 5:
            if (memcmp(p, "PATCH", 5) == 0) return 4;
            return -1;
        case 6:
            if (memcmp(p, "DELETE", 6) == 0) return 3;
            return -1;
        case 7:
            if (memcmp(p, "OPTIONS", 7) == 0) return 6;
            return -1;
        default:
            return -1;
    }
}

static int header_has_close(const unsigned char* p, int len) {
    int i = 0;
    while (i < len) {
        while (i < len && (is_ows(p[i]) || p[i] == ',')) i++;
        int start = i;
        while (i < len && p[i] != ',') i++;
        int end = i;
        while (end > start && is_ows(p[end - 1])) end--;
        if (same_ci(p + start, end - start, "close", 5)) return 1;
    }
    return 0;
}

int w10_parse_head(FibBytesData* b, int pos, int end, int max_body_size, FibBytesData* out_buf) {
    if (!b || !out_buf || pos < 0 || end < pos || (unsigned int)end + 4 > b->length || out_buf->length < 40)
        return 0;
    const unsigned char* p = b->data;
    int i = pos;
    while (i < end && p[i] != ' ' && p[i] != '\r' && p[i] != '\n') i++;
    if (i >= end || p[i] != ' ') return 0;
    int method = parse_method(p + pos, i - pos);
    if (method < 0) return 0;
    i++;

    int url_off = i;
    int q_pos = -1;
    while (i < end && p[i] != ' ' && p[i] != '\r' && p[i] != '\n') {
        if (p[i] == '?' && q_pos < 0) q_pos = i;
        i++;
    }
    if (i == url_off || i >= end || p[i] != ' ') return 0;
    int url_len = i - url_off;
    int path_len = q_pos >= 0 ? (q_pos - url_off) : url_len;
    int query_off = q_pos >= 0 ? (q_pos + 1) : 0;
    int query_len = q_pos >= 0 ? (i - (q_pos + 1)) : 0;
    i++;

    int ver_off = i;
    while (i < end && p[i] != '\r' && p[i] != '\n') i++;
    int ver_len = i - ver_off;
    int http_ver = 0;
    if (ver_len == 8 && memcmp(p + ver_off, "HTTP/1.", 7) == 0) {
        if (p[ver_off + 7] == '1') http_ver = 11;
        else if (p[ver_off + 7] == '0') http_ver = 10;
    }
    if (http_ver == 0) return 0;

    int headers_off = end;
    if (i < end) {
        if (p[i] != '\r' || p[i + 1] != '\n') return 0;
        headers_off = i + 2;
    }

    int framing = 0;
    int content_length = -1;
    int flags = 0;

    while (i < end) {
        if (p[i] != '\r' || p[i + 1] != '\n') return 0;
        i += 2;
        int name = i;
        while (i < end && is_token(p[i])) i++;
        if (i == name || i >= end || p[i] != ':') return 0;
        int nlen = i - name;
        i++;
        int val_start = i;
        while (i < end && p[i] != '\r') {
            unsigned char c = p[i];
            if ((c < 32 && c != '\t') || c == 127) return 0;
            i++;
        }
        int val_end = i;

        if (nlen == 14 && same_name(p + name, 14, "content-length")) {
            if (framing & 1) return 0;
            framing |= 1;
            int s = val_start;
            int e = val_end;
            while (s < e && is_ows(p[s])) s++;
            while (e > s && is_ows(p[e - 1])) e--;
            if (s == e) return 0;
            int64_t v = 0;
            int too_large = 0;
            for (int k = s; k < e; k++) {
                unsigned char c = p[k];
                if (c < '0' || c > '9') return 0;
                if (!too_large) {
                    v = v * 10 + (int64_t)(c - '0');
                    if (v > (int64_t)max_body_size) too_large = 1;
                }
            }
            if (too_large) {
                content_length = -2;
            } else {
                content_length = (int)v;
            }
        } else if (nlen == 17 && same_name(p + name, 17, "transfer-encoding")) {
            if (framing & 2) return 0;
            framing |= 2;
            int s = val_start;
            int e = val_end;
            while (s < e && is_ows(p[s])) s++;
            while (e > s && is_ows(p[e - 1])) e--;
            if (!same_ci(p + s, e - s, "chunked", 7)) return 0;
            flags |= 1;
        } else if (nlen == 10 && same_name(p + name, 10, "connection")) {
            if (header_has_close(p + val_start, val_end - val_start)) flags |= 2;
        }
    }

    if ((framing & 3) == 3) return 0;
    if (content_length == -2) return -1;

    int32_t* out = (int32_t*)out_buf->data;
    out[0] = method;
    out[1] = http_ver;
    out[2] = url_off;
    out[3] = url_len;
    out[4] = path_len;
    out[5] = query_off;
    out[6] = query_len;
    out[7] = headers_off;
    out[8] = content_length;
    out[9] = flags;
    return 1;
}

int w10_find_header_span(FibBytesData* b, int hdr_off, int hdr_end, const char* name, FibBytesData* out_span) {
    if (!b || !name || !out_span || out_span->length < 8 || hdr_off < 0 || hdr_end < hdr_off || (unsigned int)hdr_end > b->length)
        return 0;
    const unsigned char* target = (const unsigned char*)name;
    int tlen = (int)strlen(name);
    if (tlen <= 0) return 0;
    const unsigned char* p = b->data;
    int i = hdr_off;
    int found_off = -1;
    int found_len = 0;
    while (i < hdr_end) {
        int line_start = i;
        while (i < hdr_end && p[i] != ':' && p[i] != '\r') i++;
        if (i < hdr_end && p[i] == ':') {
            int nlen = i - line_start;
            i++;
            while (i < hdr_end && (p[i] == ' ' || p[i] == '\t')) i++;
            int vstart = i;
            while (i < hdr_end && p[i] != '\r') i++;
            if (nlen == tlen && same_ci_bytes(p + line_start, target, tlen)) {
                found_off = vstart;
                found_len = i - vstart;
            }
        } else {
            while (i < hdr_end && p[i] != '\r') i++;
        }
        if (i + 1 < hdr_end && p[i] == '\r' && p[i + 1] == '\n') i += 2;
        else break;
    }
    if (found_off < 0) return 0;
    int32_t* out = (int32_t*)out_span->data;
    out[0] = found_off;
    out[1] = found_len;
    return 1;
}

int w10_hash_bytes(FibBytesData* b, int off, int len) {
    if (!b || off < 0 || len < 0 || (unsigned int)(off + len) > b->length) return 0;
    const unsigned char* p = b->data + off;
    uint32_t h = 2166136261u;
    for (int i = 0; i < len; i++) {
        h ^= p[i];
        h *= 16777619u;
    }
    return (int)h;
}

int w10_hash_str(const char* s) {
    if (!s) return 0;
    const unsigned char* p = (const unsigned char*)s;
    uint32_t h = 2166136261u;
    while (*p) {
        h ^= *p++;
        h *= 16777619u;
    }
    return (int)h;
}

int w10_bytes_eq_str(FibBytesData* b, int off, int len, const char* s) {
    if (!b || !s || off < 0 || len < 0 || (unsigned int)(off + len) > b->length) return 0;
    int slen = (int)strlen(s);
    if (len != slen) return 0;
    return memcmp(b->data + off, s, (size_t)len) == 0 ? 1 : 0;
}

int w10_str_byte_len(const char* s) {
    return s ? (int)strlen(s) : 0;
}

static int format_uint(unsigned char* out, int v) {
    char tmp[16];
    int n = 0;
    unsigned int u = (unsigned int)v;
    do {
        tmp[n++] = (char)('0' + (u % 10));
        u /= 10;
    } while (u != 0);
    for (int i = 0; i < n; i++) out[i] = (unsigned char)tmp[n - 1 - i];
    return n;
}

int w10_write_response_head(FibBytesData* dst, int off, int status_code, const char* reason, const char* content_type, int body_len, int keep_alive, int custom_flags) {
    if (!dst || off < 0) return -1;
    int cap = (int)dst->length;
    int ct_len = content_type ? (int)strlen(content_type) : 0;
    int r_len = reason ? (int)strlen(reason) : 2;
    int need = 16 + r_len + 16 + (ct_len > 0 ? ct_len + 16 : 0) + 32 + 24 + 40 + 4;
    if (off + need > cap) return -1;

    unsigned char* p = dst->data + off;
    unsigned char* start = p;

    if (status_code == 200 && (!reason || reason[0] == '\0')) {
        memcpy(p, "HTTP/1.1 200 OK\r\n", 17);
        p += 17;
    } else {
        memcpy(p, "HTTP/1.1 ", 9);
        p += 9;
        p += format_uint(p, status_code);
        *p++ = ' ';
        if (reason) {
            memcpy(p, reason, (size_t)r_len);
            p += r_len;
        }
        *p++ = '\r';
        *p++ = '\n';
    }

    if ((custom_flags & 1) == 0) {
        memcpy(p, "Server: Warp10\r\n", 16);
        p += 16;
    }

    if (ct_len > 0) {
        memcpy(p, "Content-Type: ", 14);
        p += 14;
        memcpy(p, content_type, (size_t)ct_len);
        p += ct_len;
        *p++ = '\r';
        *p++ = '\n';
    }

    if ((custom_flags & (4 | 16)) == 0 && body_len >= 0) {
        memcpy(p, "Content-Length: ", 16);
        p += 16;
        p += format_uint(p, body_len);
        *p++ = '\r';
        *p++ = '\n';
    }

    if ((custom_flags & 8) == 0) {
        if (keep_alive) {
            memcpy(p, "Connection: keep-alive\r\n", 24);
            p += 24;
        } else {
            memcpy(p, "Connection: close\r\n", 19);
            p += 19;
        }
    }

    if ((custom_flags & 2) == 0) {
        int idx = __atomic_load_n(&g_date_idx, __ATOMIC_ACQUIRE);
        if (g_date_buf[idx][0] == 0) {
            w10_update_date_cache();
            idx = __atomic_load_n(&g_date_idx, __ATOMIC_ACQUIRE);
        }
        memcpy(p, g_date_buf[idx], 37);
        p += 37;
    }

    if ((custom_flags & 32) == 0) {
        *p++ = '\r';
        *p++ = '\n';
    }

    return off + (int)(p - start);
}

int w10_write_header_line(FibBytesData* dst, int off, const char* key, const char* val) {
    if (!dst || !key || !val || off < 0) return -1;
    int klen = (int)strlen(key);
    int vlen = (int)strlen(val);
    if (off + klen + vlen + 4 > (int)dst->length) return -1;
    unsigned char* p = dst->data + off;
    memcpy(p, key, (size_t)klen);
    p += klen;
    *p++ = ':';
    *p++ = ' ';
    memcpy(p, val, (size_t)vlen);
    p += vlen;
    *p++ = '\r';
    *p++ = '\n';
    return off + klen + vlen + 4;
}

int w10_write_str(FibBytesData* dst, int off, const char* s) {
    if (!dst || !s || off < 0) return -1;
    int len = (int)strlen(s);
    if (off + len > (int)dst->length) return -1;
    if (len > 0) memcpy(dst->data + off, s, (size_t)len);
    return off + len;
}

int w10_write_crlf(FibBytesData* dst, int off) {
    if (!dst || off < 0 || off + 2 > (int)dst->length) return -1;
    dst->data[off] = '\r';
    dst->data[off + 1] = '\n';
    return off + 2;
}

int w10_reaper_claim(void) {
    w10_reaper_tick();
    int expected = 0;
    return __atomic_compare_exchange_n(&g_reaper_claimed, &expected, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED) ? 1 : 0;
}

double w10_coarse_now_ms(void) {
    int64_t now = __atomic_load_n(&g_coarse_now_ms, __ATOMIC_RELAXED);
    if (now == 0) {
        now = monotonic_ms();
        __atomic_store_n(&g_coarse_now_ms, now, __ATOMIC_RELAXED);
    }
    return (double)now;
}

void w10_reaper_tick(void) {
    int64_t now = monotonic_ms();
    __atomic_store_n(&g_coarse_now_ms, now, __ATOMIC_RELAXED);
    w10_update_date_cache();
    int max_fd = __atomic_load_n(&g_max_fd, __ATOMIC_ACQUIRE);
    if (max_fd >= W10_MAX_FDS) max_fd = W10_MAX_FDS - 1;
    for (int fd = 0; fd <= max_fd; fd++) {
        int64_t d = __atomic_load_n(&g_fd_slots[fd].deadline_ms, __ATOMIC_RELAXED);
        if (d > 0 && now >= d) {
            if (__atomic_compare_exchange_n(&g_fd_slots[fd].deadline_ms, &d, W10_SLOT_SHUTTING_DOWN, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
                shutdown(fd, SHUT_RD);
                __atomic_store_n(&g_fd_slots[fd].deadline_ms, W10_SLOT_TIMED_OUT, __ATOMIC_RELEASE);
            }
        }
    }
}

int w10_conn_arm(int fd, int timeout_ms) {
    if (fd < 0 || fd >= W10_MAX_FDS || timeout_ms <= 0) return 0;
    int max_fd = __atomic_load_n(&g_max_fd, __ATOMIC_RELAXED);
    while (fd > max_fd) {
        if (__atomic_compare_exchange_n(&g_max_fd, &max_fd, fd, 0, __ATOMIC_RELEASE, __ATOMIC_RELAXED))
            break;
    }
    int64_t now = __atomic_load_n(&g_coarse_now_ms, __ATOMIC_RELAXED);
    if (now == 0) {
        now = monotonic_ms();
        __atomic_store_n(&g_coarse_now_ms, now, __ATOMIC_RELAXED);
    }
    __atomic_store_n(&g_fd_slots[fd].deadline_ms, now + (int64_t)timeout_ms, __ATOMIC_RELEASE);
    return 1;
}

int w10_conn_disarm(int fd) {
    if (fd < 0 || fd >= W10_MAX_FDS) return 0;
    int64_t cur = __atomic_load_n(&g_fd_slots[fd].deadline_ms, __ATOMIC_ACQUIRE);
    while (1) {
        if (cur == 0) return 0;
        if (cur == W10_SLOT_SHUTTING_DOWN) {
            sched_yield();
            cur = __atomic_load_n(&g_fd_slots[fd].deadline_ms, __ATOMIC_ACQUIRE);
            continue;
        }
        if (cur == W10_SLOT_TIMED_OUT) {
            __atomic_store_n(&g_fd_slots[fd].deadline_ms, 0, __ATOMIC_RELEASE);
            return 1;
        }
        if (__atomic_compare_exchange_n(&g_fd_slots[fd].deadline_ms, &cur, 0, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
            return 0;
    }
}
