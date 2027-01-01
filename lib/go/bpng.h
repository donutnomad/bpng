/* bpng: make PNG files smaller. Files go in and come out as bytes in memory.
 * All functions may be called from several threads at once. */
#ifndef BPNG_H
#define BPNG_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Results of bpng_optimize; bpng_error puts them into words. */
enum {
    BPNG_OK = 0,
    BPNG_NOT_PNG,
    BPNG_DAMAGED,
    BPNG_TRUNCATED,
    BPNG_TOO_LARGE,   /* more than 4 GiB of pixels */
    BPNG_UNSUPPORTED, /* 16-bit animations */
    BPNG_BAD_OPTION,
    BPNG_NO_MEMORY,
    BPNG_INTERNAL
};

/* What may change. Animations always stay lossless. */
enum {
    BPNG_LOSSLESS = 0, /* no pixel changes; `value` is ignored */
    BPNG_LOSSY = 1,    /* `value` is the level: 1 smallest, with visible traces; 3 hard to notice; 5 finest */
    BPNG_COLORS = 2    /* at most `value` colors, 2 to 256, as close to the original as possible */
};

enum {
    BPNG_STRIP = 1,    /* drop metadata that does not affect rendering */
    BPNG_ALPHA = 2,    /* allow changing the invisible color of fully transparent pixels */
    BPNG_NO_VERIFY = 4 /* skip decoding the result and comparing it with what it should be */
};

/* Make a PNG file smaller. `effort` is 0 for the fastest, 2 for a balance, 4 for the smallest result;
 * `flags` is a sum of the flags above. On success `*out` holds `*out_len` bytes, to be released with
 * bpng_free; if no smaller file was found, it is an unchanged copy of the input. On failure it is NULL. */
int bpng_optimize(const uint8_t *png, size_t len, int mode, int value, int effort, unsigned flags,
                  uint8_t **out, size_t *out_len);

void bpng_free(uint8_t *data, size_t len);

/* The number of threads all calls together may use; 0, the default, means one per processor. */
void bpng_set_threads(size_t n);

const char *bpng_error(int code);
const char *bpng_version(void);

#ifdef __cplusplus
}
#endif
#endif
