// Luau side of mevscope overlay plugins.
//
// Script API (all coordinates in points, origin top-left; colors are 0xRRGGBBAA numbers):
//   function on_frame(ctx)              -- called ~30 times a second
//     ctx.width, ctx.height, ctx.time   -- output size in points, seconds
//     ctx.stats                         -- see README (game_fps, frame_time_ms, frame_times, ...)
//   draw.rect(x, y, w, h, color)
//   draw.outline(x, y, w, h, color, thickness = 1)
//   draw.line(x1, y1, x2, y2, color, thickness = 1)
//   draw.text(x, y, text, size = 13, color = 0xFFFFFFFF, align = 0)  -> width
//       align: 0 left, 1 center, 2 right (x is then the center / right edge)
//   draw.measure(text, size = 13) -> width, height
//   draw.polyline({x1, y1, x2, y2, ...}, color, thickness = 1)
//   draw.graph(x, y, w, h, values, min, max, color, thickness = 1)
//   mevscope.log(...)                   -- prints to mevscope's log, prefixed with the plugin name

#include "mevscope_luau.h"

#include "lua.h"
#include "lualib.h"
#include "luacode.h"

#include <CoreText/CoreText.h>

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <string>
#include <unordered_map>
#include <vector>

struct MSPlugin {
    lua_State *L = nullptr;
    std::string name;
    std::string error;
    std::vector<MSDrawCommand> commands;
    std::deque<std::string> strings;             // stable storage for text (deque never moves elements)
    std::deque<std::vector<float>> polylines;    // stable storage for points
    std::unordered_map<int, CTFontRef> fonts;    // by size * 10
    std::chrono::steady_clock::time_point deadline;
    bool hasDeadline = false;
};

static const char *kFontName = "Menlo-Bold";   // the Swift side renders text with the same font

// ---------------------------------------------------------------------------------------------
// helpers

static MSPlugin *pluginOf(lua_State *L) {
    return static_cast<MSPlugin *>(lua_touserdata(L, lua_upvalueindex(1)));
}

static uint32_t optColor(lua_State *L, int idx, uint32_t fallback) {
    if (lua_isnoneornil(L, idx)) return fallback;
    double v = luaL_checknumber(L, idx);
    if (v < 0) v = 0;
    if (v > 4294967295.0) v = 4294967295.0;
    return static_cast<uint32_t>(static_cast<uint64_t>(v));
}

static float num(lua_State *L, int idx) { return static_cast<float>(luaL_checknumber(L, idx)); }
static float optNum(lua_State *L, int idx, double d) { return static_cast<float>(luaL_optnumber(L, idx, d)); }

static MSDrawCommand blank(int kind) {
    MSDrawCommand c;
    std::memset(&c, 0, sizeof c);
    c.kind = kind;
    c.thickness = 1;
    c.color = 0xFFFFFFFFu;
    return c;
}

static CTFontRef fontFor(MSPlugin *p, double size) {
    int key = static_cast<int>(std::lround(size * 10));
    auto it = p->fonts.find(key);
    if (it != p->fonts.end()) return it->second;
    CFStringRef name = CFStringCreateWithCString(nullptr, kFontName, kCFStringEncodingUTF8);
    CTFontRef font = CTFontCreateWithName(name, size, nullptr);
    CFRelease(name);
    p->fonts[key] = font;
    return font;
}

static void measure(MSPlugin *p, const char *text, double size, double *outW, double *outH) {
    *outW = 0;
    *outH = 0;
    CFStringRef str = CFStringCreateWithCString(nullptr, text, kCFStringEncodingUTF8);
    if (!str) return;
    CTFontRef font = fontFor(p, size);
    const void *keys[] = {kCTFontAttributeName};
    const void *vals[] = {font};
    CFDictionaryRef attrs = CFDictionaryCreate(nullptr, keys, vals, 1, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    CFAttributedStringRef astr = CFAttributedStringCreate(nullptr, str, attrs);
    CTLineRef line = CTLineCreateWithAttributedString(astr);
    CGFloat ascent = 0, descent = 0, leading = 0;
    *outW = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    *outH = ascent + descent;
    CFRelease(line);
    CFRelease(astr);
    CFRelease(attrs);
    CFRelease(str);
}

// ---------------------------------------------------------------------------------------------
// draw.*

static int l_rect(lua_State *L) {
    MSDrawCommand c = blank(MS_CMD_RECT);
    c.x = num(L, 1); c.y = num(L, 2); c.w = num(L, 3); c.h = num(L, 4);
    c.color = optColor(L, 5, 0xFFFFFFFFu);
    pluginOf(L)->commands.push_back(c);
    return 0;
}

static int l_outline(lua_State *L) {
    MSDrawCommand c = blank(MS_CMD_OUTLINE);
    c.x = num(L, 1); c.y = num(L, 2); c.w = num(L, 3); c.h = num(L, 4);
    c.color = optColor(L, 5, 0xFFFFFFFFu);
    c.thickness = optNum(L, 6, 1);
    pluginOf(L)->commands.push_back(c);
    return 0;
}

static int l_line(lua_State *L) {
    MSDrawCommand c = blank(MS_CMD_LINE);
    c.x = num(L, 1); c.y = num(L, 2); c.w = num(L, 3); c.h = num(L, 4);
    c.color = optColor(L, 5, 0xFFFFFFFFu);
    c.thickness = optNum(L, 6, 1);
    pluginOf(L)->commands.push_back(c);
    return 0;
}

static int l_text(lua_State *L) {
    MSPlugin *p = pluginOf(L);
    MSDrawCommand c = blank(MS_CMD_TEXT);
    c.x = num(L, 1); c.y = num(L, 2);
    size_t len = 0;
    const char *s = luaL_checklstring(L, 3, &len);
    c.size = optNum(L, 4, 13);
    c.color = optColor(L, 5, 0xFFFFFFFFu);
    c.align = static_cast<int32_t>(luaL_optinteger(L, 6, 0));
    p->strings.emplace_back(s, len);
    c.text = p->strings.back().c_str();
    p->commands.push_back(c);
    double w = 0, h = 0;
    measure(p, c.text, c.size, &w, &h);
    lua_pushnumber(L, w);
    return 1;
}

static int l_measure(lua_State *L) {
    const char *s = luaL_checkstring(L, 1);
    double size = luaL_optnumber(L, 2, 13);
    double w = 0, h = 0;
    measure(pluginOf(L), s, size, &w, &h);
    lua_pushnumber(L, w);
    lua_pushnumber(L, h);
    return 2;
}

static int l_polyline(lua_State *L) {
    MSPlugin *p = pluginOf(L);
    luaL_checktype(L, 1, LUA_TTABLE);
    int n = lua_objlen(L, 1);
    if (n < 4) return 0;
    std::vector<float> pts;
    pts.reserve(n);
    for (int i = 1; i <= n; i++) {
        lua_rawgeti(L, 1, i);
        pts.push_back(static_cast<float>(lua_tonumber(L, -1)));
        lua_pop(L, 1);
    }
    MSDrawCommand c = blank(MS_CMD_POLYLINE);
    c.color = optColor(L, 2, 0xFFFFFFFFu);
    c.thickness = optNum(L, 3, 1);
    p->polylines.push_back(std::move(pts));
    c.points = p->polylines.back().data();
    c.pointCount = static_cast<int32_t>(p->polylines.back().size() / 2);
    p->commands.push_back(c);
    return 0;
}

// draw.graph(x, y, w, h, values, min, max, color, thickness): values left→right, clamped to [min, max].
static int l_graph(lua_State *L) {
    MSPlugin *p = pluginOf(L);
    float x = num(L, 1), y = num(L, 2), w = num(L, 3), h = num(L, 4);
    luaL_checktype(L, 5, LUA_TTABLE);
    double lo = luaL_checknumber(L, 6), hi = luaL_checknumber(L, 7);
    uint32_t color = optColor(L, 8, 0xFFFFFFFFu);
    float thickness = optNum(L, 9, 1);
    int n = lua_objlen(L, 5);
    if (n < 2 || hi <= lo) return 0;
    std::vector<float> pts;
    pts.reserve(n * 2);
    for (int i = 1; i <= n; i++) {
        lua_rawgeti(L, 5, i);
        double v = lua_tonumber(L, -1);
        lua_pop(L, 1);
        if (v < lo) v = lo;
        if (v > hi) v = hi;
        pts.push_back(x + w * static_cast<float>(i - 1) / static_cast<float>(n - 1));
        pts.push_back(y + h - h * static_cast<float>((v - lo) / (hi - lo)));
    }
    MSDrawCommand c = blank(MS_CMD_POLYLINE);
    c.color = color;
    c.thickness = thickness;
    p->polylines.push_back(std::move(pts));
    c.points = p->polylines.back().data();
    c.pointCount = static_cast<int32_t>(p->polylines.back().size() / 2);
    p->commands.push_back(c);
    return 0;
}

static int l_log(lua_State *L) {
    MSPlugin *p = pluginOf(L);
    std::string line;
    int n = lua_gettop(L);
    for (int i = 1; i <= n; i++) {
        size_t len = 0;
        const char *s = luaL_tolstring(L, i, &len);   // pushes the string
        if (i > 1) line += " ";
        line.append(s, len);
        lua_pop(L, 1);
    }
    std::fprintf(stderr, "[mevscope:%s] %s\n", p->name.c_str(), line.c_str());
    return 0;
}

// ---------------------------------------------------------------------------------------------
// time budget: stop runaway scripts (an endless loop must not freeze the overlay thread)

static void interrupt(lua_State *L, int gc) {
    if (gc >= 0) return;   // called for a GC step, not a VM safepoint
    MSPlugin *p = static_cast<MSPlugin *>(lua_getthreaddata(lua_mainthread(L)));
    if (p && p->hasDeadline && std::chrono::steady_clock::now() > p->deadline) {
        p->hasDeadline = false;
        luaL_error(L, "script took too long (time budget exceeded)");
    }
}

// ---------------------------------------------------------------------------------------------
// C API

static void registerLib(MSPlugin *p, const char *libName, const char *const *names, const lua_CFunction *fns, int count) {
    lua_State *L = p->L;
    lua_createtable(L, 0, count);
    for (int i = 0; i < count; i++) {
        lua_pushlightuserdata(L, p);
        lua_pushcclosure(L, fns[i], names[i], 1);
        lua_setfield(L, -2, names[i]);
    }
    lua_setglobal(L, libName);
}

extern "C" MSPlugin *ms_plugin_create(const char *name) {
    MSPlugin *p = new MSPlugin();
    p->name = name ? name : "plugin";
    p->L = luaL_newstate();
    luaL_openlibs(p->L);
    lua_setthreaddata(p->L, p);
    lua_callbacks(p->L)->interrupt = interrupt;

    static const char *const drawNames[] = {"rect", "outline", "line", "text", "measure", "polyline", "graph"};
    static const lua_CFunction drawFns[] = {l_rect, l_outline, l_line, l_text, l_measure, l_polyline, l_graph};
    registerLib(p, "draw", drawNames, drawFns, 7);

    static const char *const msNames[] = {"log"};
    static const lua_CFunction msFns[] = {l_log};
    registerLib(p, "mevscope", msNames, msFns, 1);
    lua_getglobal(p->L, "mevscope");
    lua_pushstring(p->L, "1");
    lua_setfield(p->L, -2, "api_version");
    lua_setglobal(p->L, "macscope");   // old name, so plugins written before the rename keep working

    lua_newtable(p->L);
    lua_setglobal(p->L, "stats");
    return p;
}

extern "C" void ms_plugin_destroy(MSPlugin *p) {
    if (!p) return;
    if (p->L) lua_close(p->L);
    for (auto &kv : p->fonts) CFRelease(kv.second);
    delete p;
}

extern "C" int ms_plugin_load(MSPlugin *p, const char *source, size_t length) {
    size_t bytecodeSize = 0;
    char *bytecode = luau_compile(source, length, nullptr, &bytecodeSize);
    std::string chunk = "=" + p->name;
    int rc = luau_load(p->L, chunk.c_str(), bytecode, bytecodeSize, 0);
    std::free(bytecode);
    if (rc != 0) {
        const char *msg = lua_tostring(p->L, -1);
        p->error = msg ? msg : "compile error";
        lua_pop(p->L, 1);
        return -1;
    }
    p->deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
    p->hasDeadline = true;
    rc = lua_pcall(p->L, 0, 0, 0);
    p->hasDeadline = false;
    if (rc != 0) {
        const char *msg = lua_tostring(p->L, -1);
        p->error = msg ? msg : "runtime error";
        lua_pop(p->L, 1);
        return -1;
    }
    return 0;
}

extern "C" void ms_plugin_set_number(MSPlugin *p, const char *key, double value) {
    lua_getglobal(p->L, "stats");
    lua_pushnumber(p->L, value);
    lua_setfield(p->L, -2, key);
    lua_pop(p->L, 1);
}

extern "C" void ms_plugin_set_string(MSPlugin *p, const char *key, const char *value) {
    lua_getglobal(p->L, "stats");
    lua_pushstring(p->L, value ? value : "");
    lua_setfield(p->L, -2, key);
    lua_pop(p->L, 1);
}

extern "C" void ms_plugin_set_numbers(MSPlugin *p, const char *key, const double *values, int count) {
    lua_getglobal(p->L, "stats");
    lua_createtable(p->L, count > 0 ? count : 0, 0);
    for (int i = 0; i < count; i++) {
        lua_pushnumber(p->L, values[i]);
        lua_rawseti(p->L, -2, i + 1);
    }
    lua_setfield(p->L, -2, key);
    lua_pop(p->L, 1);
}

extern "C" int ms_plugin_frame(MSPlugin *p, double width, double height, double time, double budgetMs) {
    p->commands.clear();
    p->strings.clear();
    p->polylines.clear();

    lua_State *L = p->L;
    lua_getglobal(L, "on_frame");
    if (!lua_isfunction(L, -1)) {
        lua_pop(L, 1);
        return 0;   // nothing to draw
    }
    lua_createtable(L, 0, 4);
    lua_pushnumber(L, width);  lua_setfield(L, -2, "width");
    lua_pushnumber(L, height); lua_setfield(L, -2, "height");
    lua_pushnumber(L, time);   lua_setfield(L, -2, "time");
    lua_getglobal(L, "stats"); lua_setfield(L, -2, "stats");

    p->deadline = std::chrono::steady_clock::now() + std::chrono::microseconds(static_cast<long long>(budgetMs * 1000));
    p->hasDeadline = true;
    int rc = lua_pcall(L, 1, 0, 0);
    p->hasDeadline = false;
    if (rc != 0) {
        const char *msg = lua_tostring(L, -1);
        p->error = msg ? msg : "runtime error";
        lua_pop(L, 1);
        p->commands.clear();
        return -1;
    }
    return 0;
}

extern "C" int ms_plugin_command_count(const MSPlugin *p) {
    return static_cast<int>(p->commands.size());
}

extern "C" const MSDrawCommand *ms_plugin_commands(const MSPlugin *p) {
    return p->commands.empty() ? nullptr : p->commands.data();
}

extern "C" const char *ms_plugin_error(const MSPlugin *p) {
    return p->error.c_str();
}
