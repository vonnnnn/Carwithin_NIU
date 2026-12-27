#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// Input is opaque RGBA. Returns JPEG length or zero for the system encoder fallback.
// The caller owns the output buffer (capacity bytes) and both result fields.
int cw_navigation_jpeg(const uint8_t *rgba, int width, int height, int stride,
                       int hint, int ceiling, uint8_t *output, int capacity,
                       int *quality, int *attempts);
#ifdef __cplusplus
}
#endif
