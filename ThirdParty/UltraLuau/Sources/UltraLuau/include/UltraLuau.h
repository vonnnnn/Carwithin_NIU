#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
struct CWThemeVM;
struct CWScene;
struct CWScene *cw_scene_create(void);
void cw_scene_free(struct CWScene *);
int cw_scene_add(struct CWScene *, const char *name, const uint8_t *bytes, size_t length);
int cw_scene_start(struct CWScene *, const char *display, const char *layout, const char *palette, int dark);
int cw_scene_start_scaled(struct CWScene *, const char *display, const char *layout, const char *palette,
                          int dark, int speed_max_kmh, int speed_max_mph);
int cw_scene_tick(struct CWScene *, double seconds, double kmh, double charge);
// Local right dial only. A zero maximum keeps the original theme.
int cw_scene_tick_dial(struct CWScene *, double seconds, double kmh, double charge,
                       double maximum, double fraction, double power_fraction);
int cw_scene_tick_instruments(struct CWScene *s, double seconds, double kmh, double charge,
                              double maximum, double fraction, double power_fraction,
                              double range_km, double temperature, double outside);
const char *cw_scene_error(struct CWScene *);
int cw_scene_draw(struct CWScene *, void *context);
struct CWThemeVM *cw_theme_load(const uint8_t *source, size_t size);
void cw_theme_close(struct CWThemeVM *vm);
int cw_theme_number(struct CWThemeVM *vm, const char *path, double *result);
const char *cw_theme_text(struct CWThemeVM *vm, const char *path);
#ifdef __cplusplus
}
#endif
