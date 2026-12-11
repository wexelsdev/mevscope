// mevscope overlay plugins: a tiny C API around one Luau VM per plugin.
// Pure C, so Swift can import it; the implementation (shim/mevscope_luau.cpp) is C++.
#ifndef MEVSCOPE_LUAU_H
#define MEVSCOPE_LUAU_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MSPlugin MSPlugin;

enum {
    MS_CMD_RECT = 1,        // filled rect: x, y, w, h
    MS_CMD_OUTLINE = 2,     // rect outline: x, y, w, h, thickness
    MS_CMD_LINE = 3,        // line from (x, y) to (w, h), thickness
    MS_CMD_TEXT = 4,        // text at (x, y) = top-left, size, align, text
    MS_CMD_POLYLINE = 5,    // points = x0, y0, x1, y1, ..., pointCount points, thickness
};

/// One drawing command. Coordinates are in points, origin top-left of the output.
/// `text` and `points` stay valid until the next ms_plugin_frame / ms_plugin_destroy.
typedef struct {
    int32_t kind;
    float x, y, w, h;
    float thickness;
    float size;
    uint32_t color;         // 0xRRGGBBAA
    int32_t align;          // text: 0 left, 1 center, 2 right
    const char *text;
    const float *points;
    int32_t pointCount;
} MSDrawCommand;

MSPlugin *ms_plugin_create(const char *name);
void ms_plugin_destroy(MSPlugin *plugin);

/// Compiles and runs the script's top level. 0 on success, otherwise see ms_plugin_error.
int ms_plugin_load(MSPlugin *plugin, const char *source, size_t length);

/// Fields of the `stats` table passed to on_frame as ctx.stats.
void ms_plugin_set_number(MSPlugin *plugin, const char *key, double value);
void ms_plugin_set_string(MSPlugin *plugin, const char *key, const char *value);
void ms_plugin_set_numbers(MSPlugin *plugin, const char *key, const double *values, int count);

/// Calls the script's on_frame(ctx) and collects its draw commands. 0 on success.
/// A script that runs longer than `budgetMs` is stopped with an error.
int ms_plugin_frame(MSPlugin *plugin, double width, double height, double time, double budgetMs);

int ms_plugin_command_count(const MSPlugin *plugin);
const MSDrawCommand *ms_plugin_commands(const MSPlugin *plugin);
const char *ms_plugin_error(const MSPlugin *plugin);

#ifdef __cplusplus
}
#endif

#endif
