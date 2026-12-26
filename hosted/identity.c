#include <openssl/crypto.h>
#include <openssl/sha.h>
#include <stdint.h>

uint64_t boiler_sha256(const uint8_t *data, uint64_t size, uint8_t *digest, uint64_t capacity) {
    return capacity == SHA256_DIGEST_LENGTH && SHA256(data, size, digest) != NULL;
}

uint64_t boiler_equal(const uint8_t *a, uint64_t a_len, const uint8_t *b, uint64_t b_len) {
    return a_len == b_len && CRYPTO_memcmp(a, b, a_len) == 0;
}
