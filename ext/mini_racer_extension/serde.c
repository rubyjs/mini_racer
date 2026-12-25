#include <err.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include "mini_racer_wire.h"

static void des_null(void *arg);
static void des_undefined(void *arg);
static void des_bool(void *arg, int v);
static void des_int(void *arg, int64_t v);
static void des_num(void *arg, double v);
static void des_date(void *arg, double v);
// des_bigint: |p| points to |n|/8 quadwords in little-endian order
// des_bigint: |p| is not quadword aligned
// des_bigint: |n| is in bytes, not quadwords
// des_bigint: |n| is zero when bigint is zero
// des_bigint: |sign| is 1 or -1
static void des_bigint(void *arg, const void *p, size_t n, int sign);
static void des_string(void *arg, const char *s, size_t n);
static void des_string8(void *arg, const uint8_t *s, size_t n);
// des_string16: |s| is not word aligned
// des_string16: |n| is in bytes, not code points
static void des_string16(void *arg, const void *s, size_t n);
static void des_arraybuffer(void *arg, const void *s, size_t n, bool is_rab);
// Where a view is in its buffer
typedef struct View {
    uint64_t offset, len; // in bytes
    size_t elem_size;
    bool is_length_tracking; // up to the end of the buffer; |len| is zero
    bool is_backed_by_rab;   // the buffer is resizable
} View;
// A view of a new buffer, or of the one that has object ID |id|
static void des_arraybuffer_view(void *arg, const void *s, size_t n, bool is_rab,
                                 const View *v);
static void des_object_ref_view(void *arg, uint32_t id, const View *v);
static void des_array_begin(void *arg);
static void des_array_end(void *arg);
// called if e.g. an array object has named properties
static void des_named_props_begin(void *arg);
static void des_named_props_end(void *arg);
static void des_object_begin(void *arg);
static void des_object_end(void *arg);
static void des_map_begin(void *arg);
static void des_map_end(void *arg);
// A JS receiver decoded as a scalar still takes an object ID. Each call
// reserves one ID for the next value.
static void des_ref_next(void *arg);
static void des_object_ref(void *arg, uint32_t id);
static void des_error_begin(void *arg);
static void des_error_end(void *arg);

// dynamically sized buffer with inline storage so we don't
// have to worry about allocation failures for small payloads
typedef struct Buf {
    uint8_t *buf;
    uint32_t len, cap;
    uint8_t buf_s[48];
} Buf;

typedef struct Ser {
    Buf b;
    uint32_t next_id; // V8 counts all receivers, not just Ruby arrays and hashes
    char err[64];
} Ser;

static const uint8_t the_nan[8] = {0,0,0,0,0,0,0xF8,0x7F}; // canonical nan

// note: returns |v| if v in [0,1,2]
static inline uint32_t next_power_of_two(uint32_t v) {
  v -= 1;
  v |= v >> 1;
  v |= v >> 2;
  v |= v >> 4;
  v |= v >> 8;
  v |= v >> 16;
  v += 1;
  return v;
}

static inline void buf_init(Buf *b)
{
    b->len = 0;
    b->buf = b->buf_s;
    b->cap = sizeof(b->buf_s);
}

static inline void buf_reset(Buf *b)
{
    if (b->buf != b->buf_s)
        free(b->buf);
    buf_init(b);
}

static inline void buf_move(Buf *s, Buf *d)
{
    if (s == d)
        return;
    *d = *s;
    if (s->buf == s->buf_s)
        d->buf = d->buf_s;
    buf_init(s);
}

static inline int buf_grow(Buf *b, size_t n)
{
    uint32_t cap;
    void *p;

    if (n > UINT32_MAX - b->len)
        return -1;
    n += b->len;
    if (n <= b->cap)
        return 0;
    cap = n > (1u << 31) ? UINT32_MAX : next_power_of_two((uint32_t)n);
    p = NULL;
    if (b->buf != b->buf_s)
        p = b->buf;
    p = realloc(p, cap);
    if (!p)
        return -1;
    if (b->buf == b->buf_s)
        memcpy(p, b->buf_s, b->len);
    b->buf = p;
    b->cap = cap;
    return 0;
}

static inline int buf_put(Buf *b, const void *p, size_t n)
{
    if (n == 0)
        return 0;
    if (buf_grow(b, n))
        return -1;
    memcpy(&b->buf[b->len], p, n);
    b->len += n;
    return 0;
}

static inline int buf_putc(Buf *b, uint8_t c)
{
    return buf_put(b, &c, 1);
}

static inline void w(Ser *s, const void *p, size_t n)
{
    if (*s->err)
        return;
    if (buf_put(&s->b, p, n))
        snprintf(s->err, sizeof(s->err), "out of memory");
}

static inline void w_byte(Ser *s, uint8_t c)
{
    w(s, &c, 1);
}

static inline void w_varint(Ser *s, uint64_t v)
{
    uint8_t b[10]; // 10 == 1 + 64/7
    size_t n;

    for (n = 0; v > 127; v >>= 7)
        b[n++] = 128 | (v & 127);
    b[n++] = v;
    w(s, b, n);
}

static inline void w_zigzag(Ser *s, int64_t v)
{
    uint64_t t;

    if (v < 0) {
        t = -v;
    } else {
        t = v;
    }
    t += t;
    t -= (v < 0);
    w_varint(s, t);
}

// Format 16 widened buffer lengths and view offsets, but not object IDs or
// string lengths. Reject overflow in the last group before shifting.
static inline int read_varint(const uint8_t **p, const uint8_t *pe,
                              uint64_t *r, unsigned bits)
{
    const uint8_t *cur = *p;
    uint64_t v = 0;

    for (unsigned shift = 0; shift < bits && cur < pe; shift += 7) {
        uint8_t byte = *cur++;
        if (bits-shift < 7 && byte >= (1u << (bits-shift)))
            return -1;
        v |= (uint64_t)(byte & 0x7f) << shift;
        if (byte < 0x80) {
            *p = cur;
            *r = v;
            return 0;
        }
    }
    return -1;
}

static inline int r_varint(const uint8_t **p, const uint8_t *pe, uint64_t *r)
{
    return read_varint(p, pe, r, 32);
}

static inline int r_varint64(const uint8_t **p, const uint8_t *pe, uint64_t *r)
{
    return read_varint(p, pe, r, 64);
}

static inline int r_zigzag(const uint8_t **p, const uint8_t *pe, int64_t *r)
{
    uint64_t v;

    if (r_varint(p, pe, &v))
        return -1;
    *r = v&1 ? -(int64_t)(v/2)-1 : (int64_t)(v/2);
    return 0;
}

static void ser_init0(Ser *s)
{
    memset(s, 0, sizeof(*s));
    buf_init(&s->b);
}

static void ser_header(Ser *s)
{
    w_byte(s, MINI_RACER_WIRE_VERSION_TAG);
    w_varint(s, MINI_RACER_WIRE_FORMAT_VERSION);
}

static void ser_init1(Ser *s, uint8_t c)
{
    ser_init0(s);
    w_byte(s, c);
    ser_header(s);
}

static void ser_reset(Ser *s)
{
    buf_reset(&s->b);
}

static void ser_null(Ser *s)
{
    w_byte(s, '0');
}

static void ser_undefined(Ser *s)
{
    w_byte(s, '_');
}

static void ser_bool(Ser *s, int v)
{
    w_byte(s, "TF"[!v]);
}

static void ser_num(Ser *s, double v)
{
    w_byte(s, 'N');
    if (isnan(v)) {
        w(s, the_nan, sizeof(the_nan));
    } else {
        w(s, &v, sizeof(v));
    }
}

// ser_bigint: |p| points to |n| bytes, interpreted as little-endian
// 64-bit words. Keep the interface byte-oriented so callers don't need to
// expose a concrete word type.
static void ser_bigint(Ser *s, const void *p, size_t n, int sign)
{
    const uint8_t *bytes;

    if (*s->err)
        return;
    if (n % 8) {
        snprintf(s->err, sizeof(s->err), "bad bigint");
        return;
    }
    bytes = p;
    w_byte(s, 'Z');
    // chop off high all-zero words
    while (n > 0 && bytes[n-1] == 0)
        n--;
    if (n == 0) {
        w_byte(s, 0); // normalized zero
    } else {
        n = (n + 7) & ~(size_t)7;
        w_varint(s, 2*n + (sign < 0));
        w(s, bytes, n);
    }
}

static void ser_int(Ser *s, int64_t v)
{
    uint8_t bytes[8];
    uint64_t t;
    size_t i;
    int sign;

    if (*s->err)
        return;
    if (v < INT32_MIN || v > INT32_MAX) {
        if (v > INT64_MIN/1024)
            if (v <= INT64_MAX/1024)
                return ser_num(s, v);
        t = v < 0 ? (uint64_t)(-(v + 1)) + 1 : (uint64_t)v;
        for (i = 0; i < sizeof(bytes); i++)
            bytes[i] = t >> (8*i);
        sign = v < 0 ? -1 : 1;
        ser_bigint(s, bytes, sizeof(bytes), sign);
    } else {
        w_byte(s, 'I');
        w_zigzag(s, v);
    }
}

// |v| is the timestamp in milliseconds since the UNIX epoch
static void ser_date(Ser *s, double v)
{
    s->next_id++;
    w_byte(s, 'D');
    if (isfinite(v)) {
        w(s, &v, sizeof(v));
    } else {
        w(s, the_nan, sizeof(the_nan));
    }
}

// string must be utf8
static void ser_string(Ser *s, const char *p, size_t n)
{
    w_byte(s, 'S');
    w_varint(s, n);
    w(s, p, n);
}

// string must be latin1
static void ser_string8(Ser *s, const uint8_t *p, size_t n)
{
    w_byte(s, '"');
    w_varint(s, n);
    w(s, p, n);
}

// string must be utf16le; |n| is in bytes, not code points
static void ser_string16(Ser *s, const void *p, size_t n)
{
    w_byte(s, 'c');
    w_varint(s, n);
    w(s, p, n);
}

// Uint8Array: ArrayBuffer header + data + typed array view descriptor
static void ser_uint8array(Ser *s, const void *p, size_t n)
{
    s->next_id += 2;    // backing buffer and view
    w_byte(s, 'B');     // ArrayBuffer tag
    w_varint(s, n);     // byte length
    w(s, p, n);         // raw bytes
    w_byte(s, 'V');     // typed array view tag
    w_byte(s, 'B');     // Uint8Array type
    w_varint(s, 0);     // byteOffset
    w_varint(s, n);     // byteLength
    w_varint(s, 0);     // flags
}

static void ser_object_begin(Ser *s)
{
    s->next_id++;
    w_byte(s, 'o');
}

// |count| is the property count
static void ser_object_end(Ser *s, uint32_t count)
{
    w_byte(s, '{');
    w_varint(s, count);
}

static void ser_map_begin(Ser *s)
{
    s->next_id++;
    w_byte(s, ';');
}

// |count| is the entry (key/value pair) count
static void ser_map_end(Ser *s, uint32_t count)
{
    w_byte(s, ':');
    w_varint(s, (uint64_t)2 * count);
}

static void ser_object_ref(Ser *s, uint32_t id)
{
    w_byte(s, '^');
    w_varint(s, id);
}

static void ser_array_begin(Ser *s, uint32_t count)
{
    s->next_id++;
    w_byte(s, 'A');     // 'A'=dense, 'a'=sparse
    w_varint(s, count); // element count
}

// |count| is the element count
static void ser_array_end(Ser *s, uint32_t count)
{
    w_byte(s, '$');
    w_varint(s, 0);     // property count, always zero
    w_varint(s, count); // element count
}

static int bail(char (*err)[64], const char *str)
{
    snprintf(*err, sizeof(*err), "%s", str);
    return -1;
}

static int des1_num(const uint8_t **p, const uint8_t *pe, double *d)
{
    if (pe-*p < (int)sizeof(*d))
        return -1;
    memcpy(d, *p, sizeof(*d));
    *p += sizeof(*d);
    if (isnan(*d))
        memcpy(d, the_nan, sizeof(the_nan));
    return 0;
}

// Fails if |v| can't be a view of a buffer of |buf_len| bytes. |*len| is its real length.
static int view_length(const View *v, uint64_t buf_len, bool is_rab, size_t *len)
{
    uint64_t n;

    if (v->is_backed_by_rab != is_rab || (v->is_length_tracking && !is_rab))
        return -1;
    if (v->offset > buf_len)
        return -1;
    n = v->len;
    if (v->is_length_tracking) {
        n = buf_len - v->offset;
        n -= n % v->elem_size; // like JS, that ignores the rest
    }
    if (n > buf_len - v->offset)
        return -1;
    *len = (size_t)n;
    return 0;
}

static int des1(char (*err)[64], const uint8_t **p, const uint8_t *pe,
                void *arg, int depth)
{
    const uint8_t *buf_ptr = NULL;
    uint64_t buf_len = 0;
    bool has_buf = false;
    bool is_rab = false;
    uint64_t s, t, u;
    uint8_t c;
    int64_t i;
    double d;

    if (depth < 0)
        return bail(err, "too much recursion");
again:
    if (*p >= pe)
        goto too_short;
    switch ((c = *(*p)++)) {
    default:
        if (c > 32 && c < 127) {
            snprintf(*err, sizeof(*err), "bad tag: %c", c);
        } else {
            snprintf(*err, sizeof(*err), "bad tag: %02x", c);
        }
        return -1;
    case '\0': // skip alignment padding for two-byte strings
        if (*p < pe)
            goto again;
        break;
    case '^':
        if (r_varint(p, pe, &u))
            goto bad_varint;
        // A new view can also refer to an already serialized buffer.
        goto typed_array;
    case '0':
        des_null(arg);
        break;
    case '_':
        des_undefined(arg);
        break;
    case 'A': // dense array
        if (r_varint(p, pe, &u))
            goto bad_varint;
        t = u;
        des_array_begin(arg);
        while (u--) {
            if (*p >= pe)
                goto too_short;
            // '-' is 'the hole', a marker for representing absent
            // elements that is inserted when a dense array turns
            // sparse during serialization; we replace it with undefined
            if (**p == '-') {
                (*p)++;
                des_undefined(arg);
            } else {
                if (des1(err, p, pe, arg, depth-1))
                    return -1;
            }
        }
        for (s = 0; /*empty*/; s++) {
            if (*p >= pe)
                goto too_short;
            if (**p == '$')
                break;
            if (s < 1)
                des_named_props_begin(arg);
            if (des1(err, p, pe, arg, depth-1)) // key
                return -1;
            if (des1(err, p, pe, arg, depth-1)) // value
                return -1;
        }
        (*p)++;
        if (s > 0)
            des_named_props_end(arg);
        if (r_varint(p, pe, &u))
            goto bad_varint;
        if (s != u)
            return bail(err, "array property count mismatch");
        if (r_varint(p, pe, &u))
            goto bad_varint;
        if (t != u)
            return bail(err, "array element count mismatch");
        des_array_end(arg);
        break;
    case 'B': // arraybuffer
    case 'C': // immutable arraybuffer
    case '~': // resizable arraybuffer (RAB)
        if (r_varint64(p, pe, &u))
            goto bad_varint;
        if (c == '~') {
            if (r_varint64(p, pe, &t)) // maxByteLength
                goto bad_varint;
            if (u > t)
                return bail(err, "bad arraybuffer");
        }
        if (u > (uint64_t)(size_t)(pe - *p))
            goto too_short;
        buf_ptr = *p;
        buf_len = u;
        has_buf = true;
        is_rab = (c == '~');
        *p += (size_t)u;
    typed_array:
        {
            const uint8_t *q = *p;
            while (q < pe && *q == '\0')
                q++;
            if (q < pe && *q == 'V') {
                uint64_t view_tag, view_flags;
                View v;

                *p = q + 1;
                if (r_varint(p, pe, &view_tag))
                    goto bad_varint;
                switch (view_tag) {
                case '?': // DataView
                case 'B': // Uint8Array
                case 'C': // Uint8ClampedArray
                case 'b': // Int8Array
                    v.elem_size = 1;
                    break;
                case 'W': // Uint16Array
                case 'w': // Int16Array
                case 'h': // Float16Array
                    v.elem_size = 2;
                    break;
                case 'D': // Uint32Array
                case 'd': // Int32Array
                case 'f': // Float32Array
                    v.elem_size = 4;
                    break;
                case 'Q': // BigUint64Array
                case 'q': // BigInt64Array
                case 'F': // Float64Array
                    v.elem_size = 8;
                    break;
                default:
                    return bail(err, "bad typed array");
                }
                if (r_varint64(p, pe, &v.offset)) // byteOffset
                    goto bad_varint;
                if (r_varint64(p, pe, &v.len)) // byteLength
                    goto bad_varint;
                if (r_varint(p, pe, &view_flags)) // flags, only non-zero when backed by RAB
                    goto bad_varint;
                if (v.offset % v.elem_size != 0 || v.len % v.elem_size != 0)
                    return bail(err, "bad typed array");
                v.is_length_tracking = (view_flags & 1u) != 0;
                v.is_backed_by_rab = (view_flags & 2u) != 0;
                // V8 always writes zero then, the length depends on the buffer.
                if (v.is_length_tracking && v.len != 0)
                    return bail(err, "bad typed array");
                if (has_buf)
                    des_arraybuffer_view(arg, buf_ptr, (size_t)buf_len, is_rab, &v);
                else
                    des_object_ref_view(arg, u, &v);
                break;
            }
        }
        if (has_buf) {
            des_ref_next(arg);
            des_arraybuffer(arg, buf_ptr, (size_t)buf_len, is_rab);
        } else {
            des_object_ref(arg, u);
        }
        break;
    case 'a': // sparse array
        // total element count; ignored because we drop sparse entries
        if (r_varint(p, pe, &t))
            goto bad_varint;
        des_array_begin(arg);
        for (u = s = 0;;) {
            if (*p >= pe)
                goto too_short;
            c = **p;
            if (c == '@')
                break;
            // With pointer compression V8 writes indices >= 2^30 as doubles.
            // As with small indices, keep the value but compact away the holes.
            if ((c == 'I' || c == 'N') && !s) {
                u++, (*p)++;
                if (c == 'I') {
                    if (r_zigzag(p, pe, &i))
                        goto bad_varint;
                } else if (des1_num(p, pe, &d)) {
                    goto too_short;
                }
                if (des1(err, p, pe, arg, depth-1))
                    return -1;
            } else {
                if (!s++)
                    des_named_props_begin(arg);
                if (des1(err, p, pe, arg, depth-1)) // key
                    return -1;
                if (des1(err, p, pe, arg, depth-1)) // value
                    return -1;
            }
        }
        (*p)++;
        if (s > 0)
            des_named_props_end(arg);
        if (r_varint(p, pe, &t))
            goto bad_varint;
        if (t != u+s)
            return bail(err, "element count mismatch");
        // total element count; ignored because we drop sparse entries
        if (r_varint(p, pe, &t))
            goto bad_varint;
        des_array_end(arg);
        break;
    case 'D':
        if (des1_num(p, pe, &d))
            goto too_short;
        des_ref_next(arg);
        des_date(arg, d);
        break;
    case 'F':
    case 'T': // primitive boolean
    case 'x':
    case 'y': // new Boolean(...)
        if (c == 'x' || c == 'y')
            des_ref_next(arg);
        des_bool(arg, c == 'T' || c == 'y');
        break;
    case 'I':
        if (r_zigzag(p, pe, &i))
            goto bad_varint;
        des_int(arg, i);
        break;
    case 'N': // primitive number
    case 'n': // new Number(...)
        if (des1_num(p, pe, &d))
            goto too_short;
        if (c == 'n')
            des_ref_next(arg);
        des_num(arg, d);
        break;
    case 'Z': // primitive bigint
    case 'z': // Object(1n)
        if (r_varint(p, pe, &u))
            goto bad_varint;
        t = u & 1;
        u = u >> 1;
        if (u & 7)
            return bail(err, "bad bigint");
        // V8's serializer never emits -0n;
        // its deserializer rejects it with DataCloneError
        if (t && !u)
            return bail(err, "negative zero bigint");
        if (u > (uint64_t)(size_t)(pe - *p))
            goto too_short;
        if (c == 'z')
            des_ref_next(arg);
        des_bigint(arg, *p, (size_t)u, 1-2*(int)t);
        *p += (size_t)u;
        break;
    case 'R': // RegExp, deserialized as string
    case 's': // string object, decoded as primitive string
        while (*p < pe && **p == '\0') // alignment padding for two-byte strings
            (*p)++;
        if (*p >= pe)
            goto too_short;
        if (!strchr("\"Sc", **p))
            return bail(err, c == 'R' ? "bad regexp" : "bad string object");
        des_ref_next(arg);
        if (des1(err, p, pe, arg, depth-1))
            return -1;
        if (c == 'R' && r_varint(p, pe, &t)) // flags; ignored
            goto bad_varint;
        break;
    case '"': // ascii/latin1
        if (r_varint(p, pe, &u))
            goto bad_varint;
        if (u > (uint64_t)(size_t)(pe - *p))
            goto too_short;
        des_string8(arg, *p, (size_t)u);
        *p += (size_t)u;
        break;
    case 'S': // utf8
        if (r_varint(p, pe, &u))
            goto bad_varint;
        if (u > (uint64_t)(size_t)(pe - *p))
            goto too_short;
        des_string(arg, (const char *)*p, (size_t)u);
        *p += (size_t)u;
        break;
    case 'c': // utf16-le
        if (r_varint(p, pe, &u))
            goto bad_varint;
        if (u > (uint64_t)(size_t)(pe - *p))
            goto too_short;
        if (u & 1)
            return bail(err, "bad utf16 string size");
        des_string16(arg, *p, (size_t)u);
        *p += (size_t)u;
        break;
    case 'o':
        des_object_begin(arg);
        for (u = 0;; u++) {
            if (pe-*p < 1)
                goto too_short;
            if (**p == '{')
                break;
            if (des1(err, p, pe, arg, depth-1)) // key
                return -1;
            if (des1(err, p, pe, arg, depth-1)) // value
                return -1;
        }
        (*p)++;
        if (r_varint(p, pe, &t))
            goto bad_varint;
        if (t != u)
            return bail(err, "object properties count mismatch");
        des_object_end(arg);
        break;
    case ';': // Map
        des_map_begin(arg);
        for (u = 0; /*empty*/; u++) {
            if (*p >= pe)
                goto too_short;
            if (**p == ':')
                break;
            if (des1(err, p, pe, arg, depth-1)) // key
                return -1;
            if (des1(err, p, pe, arg, depth-1)) // value
                return -1;
        }
        (*p)++;
        if (r_varint(p, pe, &t))
            goto bad_varint;
        if (t != 2*u)
            return bail(err, "map element count mismatch");
        des_map_end(arg);
        break;
    case '\'': // Set
        des_array_begin(arg);
        for (u = 0; /*empty*/; u++) {
            if (*p >= pe)
                goto too_short;
            if (**p == ',')
                break;
            if (des1(err, p, pe, arg, depth-1)) // value
                return -1;
        }
        (*p)++;
        if (r_varint(p, pe, &t))
            goto bad_varint;
        if (t != u)
            return bail(err, "set element count mismatch");
        des_array_end(arg);
        break;
    case 'r':
        // shortest error is /r[.]/ - Error with no message, cause, or stack
        // longest error is /r[EFRSTU]m<string>c<any>s<string>[.]/ where
        // EFRSTU is one of {Eval,Reference,Range,Syntax,Type,URI}Error
        des_error_begin(arg);
        if (*p >= pe)
            goto too_short;
        c = *(*p)++;
        if (c == '\0' || !strchr("EFRSTU", c))
            goto r_message;
        if (*p >= pe)
            goto too_short;
        c = *(*p)++;
    r_message:
        if (c != 'm')
            goto r_stack;
        des_string(arg, "message", sizeof("message")-1);
        while (*p < pe && **p == '\0')
            (*p)++;
        if (*p >= pe)
            goto too_short;
        if (**p == '\0' || !strchr("\"Sc", **p))
            return bail(err, "error .message is not a string");
        if (des1(err, p, pe, arg, depth-1))
            return -1;
        if (*p >= pe)
            goto too_short;
        c = *(*p)++;
    r_stack:
        if (c != 's')
            goto r_cause;
        des_string(arg, "stack", sizeof("stack")-1);
        while (*p < pe && **p == '\0')
            (*p)++;
        if (*p >= pe)
            goto too_short;
        if (**p == '\0' || !strchr("\"Sc", **p))
            return bail(err, "error .stack is not a string");
        if (des1(err, p, pe, arg, depth-1))
            return -1;
        if (*p >= pe)
            goto too_short;
        c = *(*p)++;
    r_cause:
        if (c != 'c')
            goto r_end;
        des_string(arg, "cause", sizeof("cause")-1);
        if (des1(err, p, pe, arg, depth-1))
            return -1;
        if (*p >= pe)
            goto too_short;
        c = *(*p)++;
    r_end:
        if (c != '.')
            return bail(err, "bad error object");
        des_error_end(arg);
        break;
    }
    return 0;
too_short:
    return bail(err, "input too short");
bad_varint:
    return bail(err, "bad varint");
}

int des(char (*err)[64], const void *b, size_t n, void *arg)
{
    const uint8_t *p, *pe;
    uint64_t version;

    p = b, pe = p + n;
    if (n < 2)
        return bail(err, "input too short");
    if (*p++ != MINI_RACER_WIRE_VERSION_TAG)
        return bail(err, "bad header");
    if (r_varint(&p, pe, &version) || version != MINI_RACER_WIRE_FORMAT_VERSION)
        return bail(err, "bad version");
    while (p < pe)
        if (des1(err, &p, pe, arg, /*depth*/96))
            return -1;
    return 0;
}
