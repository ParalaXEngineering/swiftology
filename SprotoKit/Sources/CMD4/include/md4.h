// MD4 (RFC 1320). Synology Drive uses it as the file content hash.
#ifndef CMD4_MD4_H
#define CMD4_MD4_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint32_t state[4];
    uint64_t length;      // bytes processed so far
    uint8_t buffer[64];   // partial block
} md4_ctx;

void md4_init(md4_ctx *ctx);
void md4_update(md4_ctx *ctx, const void *data, size_t len);
void md4_final(md4_ctx *ctx, uint8_t digest[16]);

#endif
