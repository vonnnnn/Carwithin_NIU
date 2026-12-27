#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
struct CWThemeVM;
struct CWThemeVM *cw_theme_load(const uint8_t *source, size_t size);
void cw_theme_close(struct CWThemeVM *vm);
int cw_theme_number(struct CWThemeVM *vm, const char *path, double *result);
const char *cw_theme_text(struct CWThemeVM *vm, const char *path);
#ifdef __cplusplus
}
#endif
