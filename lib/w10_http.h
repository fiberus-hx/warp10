/* warp10: request-header checks that run for each request, in C for speed. */
#ifndef W10_HTTP_H
#define W10_HTTP_H
#include "bytes.h"

/* 1 when the header block b[0 .. end) of a request is well formed, else 0 (RFC 9112 section 5).
 * The block is the request line, then the header lines, each line ended by CR LF; `end` is where
 * the final CR LF CR LF starts. 0 for each form that a proxy in front and this server could read
 * in two ways: a CR or LF that is not part of a CR LF, a line without a colon, a name that is not
 * a token (this includes a space before the colon and a folded line), a control character other
 * than tab in a value (NUL included), a second Content-Length or Transfer-Encoding. */
int w10_headers_well_formed(FibBytesData* b, int end);
#endif
