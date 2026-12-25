// Blood passes every slice as (pointer, size_t). No EVP object or pointer
// to key material is retained between calls.
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <stdint.h>

enum { KEY_BYTES = 32, SIGNATURE_BYTES = 64 };

static int public_bytes(EVP_PKEY *key, uint8_t *out) {
    size_t n = KEY_BYTES;
    return EVP_PKEY_get_raw_public_key(key, out, &n) == 1 && n == KEY_BYTES;
}

uint64_t ssh_keygen(uint8_t *seed, size_t seed_len, uint8_t *pub, size_t pub_len) {
    if (seed_len != KEY_BYTES || pub_len != KEY_BYTES) return 0;
    EVP_PKEY *key = EVP_PKEY_Q_keygen(NULL, NULL, "ED25519");
    size_t n = seed_len;
    int ok = key && public_bytes(key, pub) &&
             EVP_PKEY_get_raw_private_key(key, seed, &n) == 1 && n == KEY_BYTES;
    EVP_PKEY_free(key);
    if (!ok) OPENSSL_cleanse(seed, seed_len);
    return ok;
}

uint64_t ssh_public(const uint8_t *seed, size_t seed_len, uint8_t *pub, size_t pub_len) {
    if (seed_len != KEY_BYTES || pub_len != KEY_BYTES) return 0;
    EVP_PKEY *key = EVP_PKEY_new_raw_private_key_ex(NULL, "ED25519", NULL, seed, seed_len);
    int ok = key && public_bytes(key, pub);
    EVP_PKEY_free(key);
    return ok;
}

// Ed25519 uses one-shot signing with a NULL digest.
uint64_t ssh_sign(const uint8_t *seed, size_t seed_len, const uint8_t *data, size_t len,
                  uint8_t *signature, size_t signature_len) {
    if (seed_len != KEY_BYTES || signature_len != SIGNATURE_BYTES) return 0;
    EVP_PKEY *key = EVP_PKEY_new_raw_private_key_ex(NULL, "ED25519", NULL, seed, seed_len);
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    size_t n = signature_len;
    int ok = key && ctx && EVP_DigestSignInit(ctx, NULL, NULL, NULL, key) == 1 &&
             EVP_DigestSign(ctx, signature, &n, data, len) == 1 && n == SIGNATURE_BYTES;
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(key);
    return ok;
}

// Preserve the distinction between a bad signature (0) and a library error (-1).
int64_t ssh_verify(const uint8_t *pub, size_t pub_len, const uint8_t *data, size_t len,
                   const uint8_t *signature, size_t signature_len) {
    if (pub_len != KEY_BYTES || signature_len != SIGNATURE_BYTES) return 0;
    EVP_PKEY *key = EVP_PKEY_new_raw_public_key_ex(NULL, "ED25519", NULL, pub, pub_len);
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    int status = -1;
    if (key && ctx && EVP_DigestVerifyInit(ctx, NULL, NULL, NULL, key) == 1)
        status = EVP_DigestVerify(ctx, signature, signature_len, data, len);
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(key);
    return status;
}

uint64_t ssh_random(uint8_t *out, size_t len) {
    return RAND_bytes_ex(NULL, out, len, 0) == 1;
}
