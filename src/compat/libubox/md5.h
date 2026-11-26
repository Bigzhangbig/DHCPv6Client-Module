#ifndef COMPAT_LIBUBOX_MD5_H
#define COMPAT_LIBUBOX_MD5_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint32_t state[4];
    uint64_t count;
    uint8_t buffer[64];
} md5_ctx_t;

void md5_begin(md5_ctx_t *ctx);
void md5_hash(const void *data, size_t len, md5_ctx_t *ctx);
void md5_end(void *resbuf, md5_ctx_t *ctx);

#endif /* COMPAT_LIBUBOX_MD5_H */
