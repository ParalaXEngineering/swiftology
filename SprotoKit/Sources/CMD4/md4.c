// MD4 (RFC 1320), written from the RFC. Public domain.
#include "md4.h"
#include <string.h>

#define F(x, y, z) (((x) & (y)) | (~(x) & (z)))
#define G(x, y, z) (((x) & (y)) | ((x) & (z)) | ((y) & (z)))
#define H(x, y, z) ((x) ^ (y) ^ (z))
#define ROTL(x, n) (((x) << (n)) | ((x) >> (32 - (n))))
#define R1(a, b, c, d, k, s) a = ROTL(a + F(b, c, d) + X[k], s)
#define R2(a, b, c, d, k, s) a = ROTL(a + G(b, c, d) + X[k] + 0x5a827999u, s)
#define R3(a, b, c, d, k, s) a = ROTL(a + H(b, c, d) + X[k] + 0x6ed9eba1u, s)

static void md4_block(uint32_t state[4], const uint8_t *p) {
    uint32_t X[16];
    for (int i = 0; i < 16; i++, p += 4)
        X[i] = (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
    uint32_t a = state[0], b = state[1], c = state[2], d = state[3];

    R1(a, b, c, d, 0, 3);  R1(d, a, b, c, 1, 7);  R1(c, d, a, b, 2, 11);  R1(b, c, d, a, 3, 19);
    R1(a, b, c, d, 4, 3);  R1(d, a, b, c, 5, 7);  R1(c, d, a, b, 6, 11);  R1(b, c, d, a, 7, 19);
    R1(a, b, c, d, 8, 3);  R1(d, a, b, c, 9, 7);  R1(c, d, a, b, 10, 11); R1(b, c, d, a, 11, 19);
    R1(a, b, c, d, 12, 3); R1(d, a, b, c, 13, 7); R1(c, d, a, b, 14, 11); R1(b, c, d, a, 15, 19);

    R2(a, b, c, d, 0, 3);  R2(d, a, b, c, 4, 5);  R2(c, d, a, b, 8, 9);   R2(b, c, d, a, 12, 13);
    R2(a, b, c, d, 1, 3);  R2(d, a, b, c, 5, 5);  R2(c, d, a, b, 9, 9);   R2(b, c, d, a, 13, 13);
    R2(a, b, c, d, 2, 3);  R2(d, a, b, c, 6, 5);  R2(c, d, a, b, 10, 9);  R2(b, c, d, a, 14, 13);
    R2(a, b, c, d, 3, 3);  R2(d, a, b, c, 7, 5);  R2(c, d, a, b, 11, 9);  R2(b, c, d, a, 15, 13);

    R3(a, b, c, d, 0, 3);  R3(d, a, b, c, 8, 9);  R3(c, d, a, b, 4, 11);  R3(b, c, d, a, 12, 15);
    R3(a, b, c, d, 2, 3);  R3(d, a, b, c, 10, 9); R3(c, d, a, b, 6, 11);  R3(b, c, d, a, 14, 15);
    R3(a, b, c, d, 1, 3);  R3(d, a, b, c, 9, 9);  R3(c, d, a, b, 5, 11);  R3(b, c, d, a, 13, 15);
    R3(a, b, c, d, 3, 3);  R3(d, a, b, c, 11, 9); R3(c, d, a, b, 7, 11);  R3(b, c, d, a, 15, 15);

    state[0] += a; state[1] += b; state[2] += c; state[3] += d;
}

void md4_init(md4_ctx *ctx) {
    ctx->state[0] = 0x67452301u;
    ctx->state[1] = 0xefcdab89u;
    ctx->state[2] = 0x98badcfeu;
    ctx->state[3] = 0x10325476u;
    ctx->length = 0;
}

void md4_update(md4_ctx *ctx, const void *data, size_t len) {
    const uint8_t *p = data;
    size_t used = ctx->length % 64;
    ctx->length += len;
    if (used) {
        size_t take = 64 - used < len ? 64 - used : len;
        memcpy(ctx->buffer + used, p, take);
        p += take; len -= take;
        if (used + take < 64) return;
        md4_block(ctx->state, ctx->buffer);
    }
    for (; len >= 64; p += 64, len -= 64)
        md4_block(ctx->state, p);
    memcpy(ctx->buffer, p, len);
}

void md4_final(md4_ctx *ctx, uint8_t digest[16]) {
    uint64_t bits = ctx->length * 8;
    uint8_t pad[72] = {0x80};
    size_t used = ctx->length % 64;
    size_t padlen = used < 56 ? 56 - used : 120 - used;
    for (int i = 0; i < 8; i++) pad[padlen + i] = (uint8_t)(bits >> (8 * i));
    md4_update(ctx, pad, padlen + 8);
    for (int i = 0; i < 4; i++) {
        digest[4 * i] = (uint8_t)ctx->state[i];
        digest[4 * i + 1] = (uint8_t)(ctx->state[i] >> 8);
        digest[4 * i + 2] = (uint8_t)(ctx->state[i] >> 16);
        digest[4 * i + 3] = (uint8_t)(ctx->state[i] >> 24);
    }
}
