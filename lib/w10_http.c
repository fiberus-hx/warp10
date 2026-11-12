#include "w10_http.h"

/* RFC 9110 tchar: letters, digits and  ! # $ % & ' * + - . ^ _ ` | ~ */
static int is_token(unsigned char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '!' || (c >= '#' && c <= '\'') ||
           c == '*' || c == '+' || c == '-' || c == '.' || c == '^' || c == '_' || c == '`' || c == '|' || c == '~';
}

/* The name p[0 .. len) is `lower` (lower case, `len` bytes) in any case. Token bytes only, so
 * | 0x20 maps an upper-case letter to lower case and changes nothing else that can match. */
static int same_name(const unsigned char* p, int len, const char* lower) {
    for (int k = 0; k < len; k++)
        if ((p[k] | 0x20) != (unsigned char)lower[k])
            return 0;
    return 1;
}

int w10_headers_well_formed(FibBytesData* b, int end) {
    /* b[end .. end + 3] is the final CR LF CR LF: the reads below at end and end + 1 stay inside. */
    if (b == NULL || end < 0 || (unsigned int)end + 4 > b->length)
        return 0;
    const unsigned char* p = b->data;
    int i = 0;
    while (i < end && p[i] != '\r' && p[i] != '\n')
        i++; /* the request line (checked by the caller) */
    int framing = 0; /* bit 1: Content-Length seen, bit 2: Transfer-Encoding seen */
    while (i < end) {
        if (p[i] != '\r' || p[i + 1] != '\n')
            return 0;
        i += 2;
        int name = i;
        while (i < end && is_token(p[i]))
            i++;
        if (i == name || i >= end || p[i] != ':')
            return 0;
        int len = i - name;
        int bit = (len == 14 && same_name(p + name, len, "content-length")) ? 1 : (len == 17 && same_name(p + name, len, "transfer-encoding")) ? 2 : 0;
        if (framing & bit)
            return 0;
        framing |= bit;
        for (i++; i < end && p[i] != '\r'; i++)
            if ((p[i] < 32 && p[i] != '\t') || p[i] == 127)
                return 0; /* this also refuses a bare LF and a NUL */
    }
    return 1;
}
