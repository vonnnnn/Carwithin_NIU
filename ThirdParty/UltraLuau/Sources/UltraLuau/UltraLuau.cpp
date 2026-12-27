#include "UltraLuau.h"
#include "lua.h"
#include "lualib.h"
#include "luacode.h"
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <memory>

// Per-module interpreter. No JIT, native libraries, package loader, filesystem,
// network or vehicle bindings. Only the importer of pinned archives calls this API.
struct CWThemeVM {
    lua_State *L = nullptr;
    size_t used = 0;
    std::chrono::steady_clock::time_point deadline;
    ~CWThemeVM() { if (L) lua_close(L); }
};

static void *allocate(void *context, void *p, size_t oldSize, size_t size) {
    auto &vm = *static_cast<CWThemeVM *>(context);
    constexpr size_t cap = 32 * 1024 * 1024;
    if (!p) oldSize = 0;
    if (oldSize > vm.used || size > cap - (vm.used - oldSize)) return nullptr;
    if (!size) {
        vm.used -= oldSize;
        std::free(p);
        return nullptr;
    }
    void *result = std::realloc(p, size);
    if (result) vm.used = vm.used - oldSize + size;
    return result;
}

static void interrupt(lua_State *L, int gc) {
    if (gc < 0 && std::chrono::steady_clock::now() >
        static_cast<CWThemeVM *>(lua_callbacks(L)->userdata)->deadline)
        luaL_error(L, "theme execution timed out");
}

CWThemeVM *cw_theme_load(const uint8_t *source, size_t size) {
    if (!source || !size || size > 3 * 1024 * 1024) return nullptr;
    try {
        auto vm = std::make_unique<CWThemeVM>();
        size_t length = 0;
        std::unique_ptr<char, decltype(&std::free)> code(
            luau_compile(reinterpret_cast<const char *>(source), size, nullptr, &length), &std::free);
        if (!code || !length || code.get()[0] == 0) return nullptr;
        lua_State *L = vm->L = lua_newstate(allocate, vm.get());
        if (!L) return nullptr;
        luaL_sandbox(L);
        lua_callbacks(L)->userdata = vm.get();
        lua_callbacks(L)->interrupt = interrupt;
        vm->deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
        if (luau_load(L, "CarDDP", code.get(), length, 0) || lua_pcall(L, 0, 1, 0) ||
            !lua_istable(L, 1) || vm->used > 28 * 1024 * 1024) return nullptr;
        return vm.release();
    } catch (...) { return nullptr; }
}

void cw_theme_close(CWThemeVM *vm) { delete vm; }

// Bounded read-only table queries. #N selects a 1-based integer index.
// Each lookup starts at the module result, with at most three stack values.
static int field(CWThemeVM *vm, const char *path) {
    if (!vm || !path || !*path || std::strlen(path) > 512) return LUA_TNIL;
    lua_State *L = vm->L;
    lua_settop(L, 1);
    lua_pushvalue(L, 1);
    while (*path) {
        if (!lua_istable(L, -1)) return LUA_TNIL;
        const size_t count = std::strcspn(path, "/");
        if (!count || count > 128) return LUA_TNIL;
        if (*path == '#') {
            if (count < 2 || count > 6) return LUA_TNIL;
            int index = 0;
            for (size_t i = 1; i < count; ++i) {
                if (path[i] < '0' || path[i] > '9') return LUA_TNIL;
                index = index * 10 + path[i] - '0';
            }
            lua_rawgeti(L, -1, index);
        } else {
            lua_pushlstring(L, path, count);
            lua_rawget(L, -2);
        }
        lua_remove(L, -2);
        path += count;
        if (*path) ++path;
    }
    return lua_type(L, -1);
}

int cw_theme_number(CWThemeVM *vm, const char *path, double *result) {
    if (!result || field(vm, path) != LUA_TNUMBER) return 0;
    *result = lua_tonumber(vm->L, -1);
    return 1;
}

const char *cw_theme_text(CWThemeVM *vm, const char *path) {
    return field(vm, path) == LUA_TSTRING ? lua_tostring(vm->L, -1) : nullptr;
}
