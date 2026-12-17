/*
 * zlib-compressed RGB PNG encoder over caller-provided buffers (no allocation, no X11).
 * Compiled only into the Linux runtime (never part of sans-I/O libmoonwake_core.a).
 */
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <zlib.h>

size_t odl_encode_png_bgra(const uint8_t *bgra, uint32_t stride, uint32_t rw, uint32_t rh,
                           uint8_t *scratch, size_t scratch_cap, uint8_t *out, size_t out_cap);

static void put_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)(v & 0xFF);
}

/* Appends one chunk at out[pos]; returns the new position, or 0 when it does not fit. */
static size_t png_write_chunk(uint8_t *out, size_t cap, size_t pos, const char tag[4], const uint8_t *data, size_t len) {
    if (pos > cap || len > cap - pos || cap - pos - len < 12) return 0;
    put_be32(out + pos, (uint32_t)len);
    pos += 4;
    size_t crc_start = pos;
    memcpy(out + pos, tag, 4);
    pos += 4;
    if (len > 0) {
        memcpy(out + pos, data, len);
        pos += len;
    }
    uLong c = crc32(0L, Z_NULL, 0);
    c = crc32(c, out + crc_start, (uInt)(4 + len));
    put_be32(out + pos, (uint32_t)c);
    pos += 4;
    return pos;
}

/* Encodes a BGRA region (rw x rh, stride bytes per row, stride >= rw * 4) as an RGB PNG with the Sub filter.
 * `scratch` needs (1 + rw * 3) * rh bytes for filtered scanlines. Returns the PNG length, or 0 on any failure. */
size_t odl_encode_png_bgra(
    const uint8_t *bgra,
    uint32_t stride,
    uint32_t rw,
    uint32_t rh,
    uint8_t *scratch,
    size_t scratch_cap,
    uint8_t *out,
    size_t out_cap
) {
    if (!bgra || !scratch || !out || rw == 0 || rh == 0 || out_cap < 128) return 0;
    if ((uint64_t)stride < (uint64_t)rw * 4u) return 0;
    /* PNG dimensions are limited to 2^31 - 1; this also keeps every size below in range. */
    if (rw > 0x7FFFFFFFu || rh > 0x7FFFFFFFu) return 0;
    size_t row_bytes = 1 + (size_t)rw * 3;
    if (row_bytes > SIZE_MAX / (size_t)rh) return 0;
    size_t raw_len = row_bytes * (size_t)rh;
    if (raw_len > scratch_cap || raw_len > (size_t)ULONG_MAX) return 0;

    /* PNG Sub filter (type 1): flat UI regions become runs of zeros, which deflate well at level 3. */
    for (uint32_t y = 0; y < rh; y++) {
        const uint8_t *src = bgra + (size_t)y * stride;
        uint8_t *dst = scratch + (size_t)y * row_bytes;
        dst[0] = 1;
        uint8_t pr = 0, pg = 0, pb = 0;
        for (uint32_t x = 0; x < rw; x++) {
            uint8_t b = src[(size_t)x * 4 + 0];
            uint8_t g = src[(size_t)x * 4 + 1];
            uint8_t r = src[(size_t)x * 4 + 2];
            dst[1 + (size_t)x * 3 + 0] = (uint8_t)(r - pr);
            dst[1 + (size_t)x * 3 + 1] = (uint8_t)(g - pg);
            dst[1 + (size_t)x * 3 + 2] = (uint8_t)(b - pb);
            pr = r; pg = g; pb = b;
        }
    }

    static const uint8_t sig[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
    memcpy(out, sig, 8);
    size_t pos = 8;

    uint8_t ihdr[13];
    put_be32(ihdr + 0, rw);
    put_be32(ihdr + 4, rh);
    ihdr[8] = 8;  /* bit depth */
    ihdr[9] = 2;  /* RGB */
    ihdr[10] = 0; /* deflate */
    ihdr[11] = 0; /* adaptive filter */
    ihdr[12] = 0; /* non-interlaced */
    pos = png_write_chunk(out, out_cap, pos, "IHDR", ihdr, 13);
    if (pos == 0) return 0;

    /* Compress directly into the IDAT payload inside `out`; 24 bytes stay reserved for IDAT framing and IEND. */
    if (pos + 24 >= out_cap) return 0;
    size_t zcap = out_cap - pos - 24;
    if (zcap > 0x7FFFFFFFu) zcap = 0x7FFFFFFFu; /* PNG chunk lengths are at most 2^31 - 1 */
    uLongf zlen = (uLongf)zcap;
    int zrc = compress2(out + pos + 8, &zlen, scratch, (uLong)raw_len, 3);
    if (zrc != Z_OK) return 0;

    put_be32(out + pos, (uint32_t)zlen);
    memcpy(out + pos + 4, "IDAT", 4);
    uLong c = crc32(0L, Z_NULL, 0);
    c = crc32(c, out + pos + 4, (uInt)(4 + zlen));
    put_be32(out + pos + 8 + zlen, (uint32_t)c);
    pos += 12 + (size_t)zlen;

    return png_write_chunk(out, out_cap, pos, "IEND", NULL, 0);
}
