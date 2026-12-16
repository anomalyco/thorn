int thorn_cache_get(const char *url, const char *dst, const char *ca, uint64_t limit) {
    return bounded_get(url, dst, ca, limit, limit == 256 ? 5L : 180L);
}

// Keep cache signing separate from release signing. Authenticate the requested
// identity as well as both digests before fetching or unpacking any archive.
int thorn_cache_verify(const char *id, const char *meta) {
    static const unsigned char public_key[32] = {0x17, 0x7c, 0x94, 0xaa, 0xc5, 0xa8, 0xe5, 0x45, 0xb2, 0x47, 0xdc, 0xa1, 0xfc, 0x64, 0x61, 0xf5, 0x0e, 0x12, 0x80, 0x5d, 0x93, 0xb8, 0xa3, 0x30, 0x78, 0x2b, 0x88, 0x2e, 0x43, 0xc3, 0x8a, 0x3b};
    if (strlen(id) != 64 || strlen(meta) != 256 ||
        strspn(meta, "0123456789abcdef") != 256)
        return fail("invalid cache metadata");
    unsigned char signature[64];
    for (int i = 0; i < 64; i++) {
        char pair[] = {meta[128 + i*2], meta[129 + i*2], 0};
        signature[i] = strtoul(pair, NULL, 16);
    }
    char message[256];
    int n = snprintf(message, sizeof message, "anomaly.thorn.cache.v1\n%s\n%.128s\n", id, meta);
    EVP_PKEY *key = EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, NULL, public_key, sizeof public_key);
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    int ok = key && ctx && EVP_DigestVerifyInit(ctx, NULL, NULL, NULL, key) == 1 &&
        EVP_DigestVerify(ctx, signature, sizeof signature, (unsigned char *)message, n) == 1;
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(key);
    return ok ? 0 : fail("invalid cache signature");
}
