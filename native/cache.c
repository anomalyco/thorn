int thorn_cache_get(const char *url, const char *dst, const char *ca, uint64_t limit) {
    return bounded_get(url, dst, ca, limit, limit == 256 ? 5L : 180L);
}
