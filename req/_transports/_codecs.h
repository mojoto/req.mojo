/* Optional stable streaming ABIs. Resolve at runtime so the base client and
   raw reads still work in archive installs without these shared libraries. */
#include <dlfcn.h>

typedef struct { const void *src; size_t size, pos; } ZstdInput;
typedef struct { void *dst; size_t size, pos; } ZstdOutput;

static struct {
    void *(*create)(void *(*)(void *, size_t), void (*)(void *, void *), void *);
    void (*destroy)(void *);
    int (*decode)(void *, size_t *, const uint8_t **, size_t *, uint8_t **, size_t *);
    int available;
} brotli;
static struct {
    void *(*create)(void);
    size_t (*destroy)(void *);
    size_t (*decode)(void *, ZstdOutput *, ZstdInput *);
    unsigned (*is_error)(size_t);
    int available;
} zstd;

static void *load_codec(const char *name) {
    const char *prefix = getenv("CONDA_PREFIX");
    if (prefix && *prefix == '/') {
        char path[PATH_MAX];
        int n = snprintf(path, sizeof(path), "%s/lib/%s", prefix, name);
        if (n > 0 && (size_t)n < sizeof(path)) {
            void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
            if (lib) return lib;
        }
    }
    return dlopen(name, RTLD_NOW | RTLD_LOCAL);
}

static void load_codecs(void) {
#ifdef __APPLE__
    void *br = load_codec("libbrotlidec.1.dylib");
    void *zs = load_codec("libzstd.1.dylib");
#else
    void *br = load_codec("libbrotlidec.so.1");
    void *zs = load_codec("libzstd.so.1");
#endif
    if (br) {
        brotli.create = dlsym(br, "BrotliDecoderCreateInstance");
        brotli.destroy = dlsym(br, "BrotliDecoderDestroyInstance");
        brotli.decode = dlsym(br, "BrotliDecoderDecompressStream");
        brotli.available = brotli.create && brotli.destroy && brotli.decode;
    }
    if (zs) {
        zstd.create = dlsym(zs, "ZSTD_createDCtx");
        zstd.destroy = dlsym(zs, "ZSTD_freeDCtx");
        zstd.decode = dlsym(zs, "ZSTD_decompressStream");
        zstd.is_error = dlsym(zs, "ZSTD_isError");
        zstd.available = zstd.create && zstd.destroy && zstd.decode && zstd.is_error;
    }
}

enum Coding { DEFLATE, GZIP, BROTLI, ZSTD };

static const char *accepted_codings(void) {
    if (brotli.available && zstd.available) return "gzip, deflate, br, zstd";
    if (brotli.available) return "gzip, deflate, br";
    if (zstd.available) return "gzip, deflate, zstd";
    return "gzip, deflate";
}
