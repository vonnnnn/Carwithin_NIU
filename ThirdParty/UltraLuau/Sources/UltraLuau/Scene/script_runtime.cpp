// Modified 2026-12-27 for CarWithin (in-memory assets, Apple rendering, read-only telemetry).
// Author: gautch29
// Notice date: 2026-11-23
// Provided as is, without warranty. See NOTICE.md.

#include <headunit/theme/script_runtime.hpp>
#include <time.h>
#include "script_graphics.hpp"
#include <Luau/Compiler.h>
#include <lua.h>
#include <lualib.h>
#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <limits>
#include <set>
#include <stdexcept>
#include <unordered_map>

namespace headunit::theme::script {
namespace {
using Clock = std::chrono::steady_clock;
constexpr std::size_t max_source = 4 * 1024 * 1024, max_source_total = 16 * 1024 * 1024;
constexpr std::size_t max_messages = 64, max_queued_bytes = 2 * (1024*1024);
constexpr const char* blob_type = "Headunit.Theme.PlistData";
constexpr const char* array_type = "Headunit.Theme.PlistArray";
constexpr const char* task_type = "Headunit.Theme.LuaTask";
constexpr const char* invalid_type = "Headunit.Theme.InvalidVehicleValue";
[[noreturn]] void fail(const char* text) {
  throw std::runtime_error(text);
}
bool valid_text(std::string_view s) {
  std::size_t i = 0;
  while (i < s.size()) {
    const auto first = static_cast<unsigned char>(s[i++]);
    if (!first) return false;
    if (first < 0x80) continue;
    const unsigned n = first >= 0xc2 && first <= 0xdf   ? 1
                       : first >= 0xe0 && first <= 0xef ? 2
                       : first >= 0xf0 && first <= 0xf4 ? 3
                                                        : 0;
    if (!n || n > s.size() - i) return false;
    std::uint32_t cp = first & (0x7f >> (n + 1));
    for (unsigned j = 0; j < n; ++j) {
      const auto c = static_cast<unsigned char>(s[i++]);
      if ((c & 0xc0) != 0x80) return false;
      cp = (cp << 6) | (c & 0x3f);
    }
    if ((n == 1 && cp < 0x80) || (n == 2 && cp < 0x800) || (n == 3 && cp < 0x10000) ||
        cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff))
      return false;
  }
  return true;
}
std::string_view string_arg(lua_State* L, int index, std::size_t max = max_source) {
  luaL_checktype(L, index, LUA_TSTRING);
  std::size_t length = 0;
  const char* data = lua_tolstring(L, index, &length);
  if (length > max) fail("script string exceeds host limit");
  return {data, length};
}
void* test_userdata(lua_State* L, int index, const char* type) {
  if (lua_type(L, index) != LUA_TUSERDATA) return nullptr;
  auto* data = lua_touserdata(L, index);
  if (!lua_getmetatable(L, index)) return nullptr;
  luaL_getmetatable(L, type);
  const bool matches = lua_rawequal(L, -1, -2);
  lua_pop(L, 2);
  return matches ? data : nullptr;
}
struct Blob {
  std::size_t size;
};
void push_blob(lua_State* L, std::span<const std::uint8_t> bytes) {
  if (bytes.size() > max_source) fail("plist data exceeds host limit");
  auto* blob = static_cast<Blob*>(lua_newuserdata(L, sizeof(Blob) + bytes.size()));
  blob->size = bytes.size();
  std::memcpy(blob + 1, bytes.data(), bytes.size());
  luaL_getmetatable(L, blob_type);
  lua_setmetatable(L, -2);
}
std::span<const std::uint8_t> binary_arg(lua_State* L, int index) {
  if (const auto* b = static_cast<Blob*>(test_userdata(L, index, blob_type)))
    return {reinterpret_cast<const std::uint8_t*>(b + 1), b->size};
  const auto s = string_arg(L, index);
  return {reinterpret_cast<const std::uint8_t*>(s.data()), s.size()};
}
}  // namespace

struct Runtime::Impl {
  struct Task {
    Impl* owner;
    lua_State* thread = nullptr;
    std::uint64_t id = 0, generation = 0;
    int thread_ref = LUA_NOREF, self_ref = LUA_NOREF;
    bool busy = false, running = false, cancelled = false;
    std::array<char, 128> name{};
  };
  struct Scheduled {
    int reference;
    std::uint64_t id, generation;
  };
  Display display;
  Limits limits;
  ResourceReader resource_reader;
  std::unique_ptr<Graphics> graphics;
  int invalid_ref = LUA_NOREF;
  bool evaluated = false;
  std::optional<std::string> startup_layout_id;
  std::function<void(const VerificationReport&)> verification_reporter;
  lua_State* state = nullptr;
  lua_State* script = nullptr;
  std::size_t memory = 0, live_tasks = 0, source_bytes = 0, logs = 0, dynamic_bytes = 0;
  std::size_t incoming_bytes = 0, outgoing_bytes = 0;
  std::uint64_t next_task = 1;
  std::uint64_t message_generation = 0;
  int log_level = 4;
  bool tasks_started = false;
  std::function<void(int, std::string_view, std::string_view)> log_sink;
  std::unordered_map<std::int64_t, std::pair<Clock::time_point, std::string>> signposts;
  std::int64_t next_signpost = 1;
  bool connected = false, faulted = false, foregrounded = false, foreground_ready_requested = false;
  std::optional<double> pts;
  Clock::time_point deadline = Clock::time_point::max();
  Clock::time_point turn_started;
  std::uint64_t turn_cpu_ns = 0, turn_budget_ms = 0;
  std::size_t turn_resumes = 0;
  struct BudgetFrame {
    std::array<char, 129> source{};
    int line = -1;
  };
  std::array<BudgetFrame, 4> budget_frames{};
  std::size_t budget_frame_count = 0;
  std::unordered_map<std::string, int> modules;
  std::set<std::string> loading;
  std::vector<Scheduled> scheduled;
  std::deque<Bytes> incoming, outgoing;

  static Impl& self(lua_State* L) { return *static_cast<Impl*>(lua_callbacks(L)->userdata); }
  static void* allocate(void* context, void* pointer, std::size_t old, std::size_t size) {
    auto& h = *static_cast<Impl*>(context);
    if (!pointer) old = 0;
    if (!size) {
      std::free(pointer);
      h.memory -= old;
      return nullptr;
    }
    if (size > h.limits.memory_bytes - (h.memory - old)) {
      h.faulted = true;
      return nullptr;
    }
    void* result = std::realloc(pointer, size);
    if (result)
      h.memory = h.memory - old + size;
    else
      h.faulted = true;
    return result;
  }
  static void interrupt(lua_State* L, int gc) {
    if (gc >= 0) return;  // Allocation/GC callbacks cannot raise a VM error.
    auto& h = self(L);
    if (h.faulted || h.budget_expired(true)) {
      if (!h.faulted) h.capture_budget_frames(L);
      h.faulted = true;
      luaL_errorL(L, "asset execution budget exceeded");
    }
  }
  void capture_budget_frames(lua_State* L) {
    // Capture the first over-budget location before a signed protected-call
    // wrapper replaces the error's line. Inspect only fixed stack records;
    // requesting source/line does not push values or allocate in Luau.
    for (int depth = 0; depth < 12 && budget_frame_count < budget_frames.size(); ++depth) {
      lua_Debug frame{};
      if (!lua_getinfo(L, depth, "sl", &frame)) break;
      if (!frame.source || frame.source[0] != '@') continue;
      const auto* source = frame.source + 1;
      const auto length = strnlen(source, 129);
      if (!length || length > 128 || source[0] == '/') continue;
      bool valid = true;
      for (std::size_t i = 0; i < length; ++i) {
        const auto c = source[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
              c == '/' || c == '.' || c == '-' || c == '_')) {
          valid = false;
          break;
        }
      }
      if (!valid) continue;
      auto& destination = budget_frames[budget_frame_count++];
      std::memcpy(destination.source.data(), source, length);
      destination.source[length] = '\0';
      destination.line = frame.currentline;
    }
  }
  template <class F>
  static int boundary(lua_State* L, F f) {
    try {
      return f(self(L));
    } catch (const std::runtime_error& error) {
      luaL_errorL(L, "%s", error.what());
    } catch (const std::bad_alloc&) {
      self(L).faulted = true;
      luaL_errorL(L, "asset allocation failed");
    }
  }
  static void function(lua_State* L, const char* name, lua_CFunction f) {
    lua_pushcfunction(L, f, name);
    lua_setfield(L, -2, name);
  }
  static int blob_length(lua_State* L) {
    const auto* b = static_cast<Blob*>(luaL_checkudata(L, 1, blob_type));
    lua_pushnumber(L, b->size);
    return 1;
  }
  static int blob_description(lua_State* L) {
    lua_pushliteral(L, "<plist data>");
    return 1;
  }

  // The Swift session owns all wire plists. No inbound payloads reach this VM.
  static int parse(lua_State* L) { lua_pushnil(L); return 1; }
  // Session UI sync and preferences are managed by the Swift owner.
  static int storage_load(lua_State* L) { lua_pushnil(L); return 1; }
  static int storage_save(lua_State*) { return 0; }
  static int serialize(lua_State* L) { lua_pushliteral(L, ""); return 1; }
  std::string read(std::string_view path) {
    if (path.empty() || path.size() > 1024 || path.front() == '/' || path.find('\0') != path.npos ||
        path.find('\\') != path.npos)
      fail("invalid asset-relative path");
    if (resource_reader) {
      auto remaining = path;
      unsigned depth = 0;
      while (!remaining.empty()) {
        const auto separator = remaining.find('/');
        const auto part = remaining.substr(0, separator);
        if (part.empty() || part == "." || part == ".." || part.size() > 255 || ++depth > 32)
          fail("invalid asset path component");
        if (separator == remaining.npos) break;
        remaining.remove_prefix(separator + 1);
        if (remaining.empty()) fail("invalid trailing asset path separator");
      }
      auto bytes = resource_reader(path);
      if (bytes.size() > max_source) fail("asset resource exceeds source limit");
      return bytes;
    }

    fail("missing resource reader");
  }
  static int raw_asset(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      const auto path = string_arg(L, 1, 1024);
      if (path == "Config.json" && h.startup_layout_id) {
        const auto config = "{\"STARTUP\":{\"LAYOUT\":{\"ID\":\"" + *h.startup_layout_id + "\",\"PALETTE_ID\":\"" + h.palette + "\"}}}";
        lua_pushlstring(L, config.data(), config.size());
        return 1;
      }
      const auto bytes = h.read(path);
      lua_pushlstring(L, bytes.data(), bytes.size());
      return 1;
    });
  }
  void compile(lua_State* L, std::string_view source, const std::string& name) {
    if (source.size() > max_source) fail("asset source too large");
    Luau::CompileOptions options;
    options.optimizationLevel = 1;
    options.debugLevel = 1;
    const char* mutable_globals[] = {"CP", nullptr};
    options.mutableGlobals = mutable_globals;
    const auto bytecode = Luau::compile(std::string(source), options);
    if (bytecode.size() > 2 * max_source) fail("compiled asset module too large");
    if (luau_load(L, name.c_str(), bytecode.data(), bytecode.size(), 0) != 0)
      throw std::runtime_error(lua_tostring(L, -1) ? lua_tostring(L, -1)
                                                   : "asset compilation failed");
  }
  static int require(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      std::string name(string_arg(L, 1, 512));
      if (const auto i = h.modules.find(name); i != h.modules.end()) {
        lua_getref(L, i->second);
        return 1;
      }
      if (h.modules.size() >= 512 || h.loading.size() >= 64 || !h.loading.insert(name).second)
        fail("cyclic or excessive module loading");
      struct Remove {
        std::set<std::string>& s;
        const std::string& n;
        ~Remove() { s.erase(n); }
      } remove{h.loading, name};
      // Dotted APL names and slash-separated resource names are both used by
      // signed assets. Only .lua text is loaded; package/native searchers do not exist.
      if (name.empty() || name.find("..") != name.npos || name.front() == '.' || name.back() == '.')
        fail("invalid module name");
      std::string path = name;
      std::replace(path.begin(), path.end(), '.', '/');
      path += ".lua";
      const auto source = h.read(path);
      if (source.size() > max_source_total - h.source_bytes) fail("asset module budget exceeded");
      h.source_bytes += source.size();
      h.compile(L, source, "@" + path);
      if (lua_pcall(L, 0, 1, 0) != LUA_OK)
        throw std::runtime_error(lua_tostring(L, -1) ? lua_tostring(L, -1) : "asset module failed");
      if (lua_isnil(L, -1)) {
        lua_pop(L, 1);
        lua_pushboolean(L, 1);
      }
      if (name == "MeasurementLabelGauge") h.match_temperature_font(L);
      if (name == "Ticks") h.observe_dial_labels(L);
      if (name == "DigiBarProgressGauge") h.observe_power_band(L);
      if (name == "APL.StableNumberLayer") h.observe_stable_number_constructor(L);
      const int reference = lua_ref(L, -1);
      h.modules.emplace(name, reference);
      return 1;
    });
  }
  // Match the lower thermometer with the theme's own atlas. Keep signed
  // resources untouched and fit a negative two-digit value in the 96 pt slot.
  void match_temperature_font(lua_State* L) {
    const int original = lua_absindex(L, -1);
    compile(L, R"(
      return function(labels)
        local function outside(configuration, controller, appearance)
          local font = configuration.font
          if font and font.getName and font:getName() == "System-Medium-32" then
            local ok, larger = pcall(function()
              return require("APL.RasterFont").new("System-Medium-36")
            end)
            if ok and larger then
              configuration = setmetatable({font=larger, unitFont=larger, valueTracking=-1.5}, {__index=configuration})
            end
          end
          return labels.newOutsideTemperature(configuration, controller, appearance)
        end
        return setmetatable({newOutsideTemperature=outside}, {__index=labels, __metatable="outside temperature"})
      end
    )", "host-outside-temperature");
    check(lua_pcall(L, 0, 1, 0), L);
    lua_pushvalue(L, original);
    check(lua_pcall(L, 1, 1, 0), L);
    lua_setreadonly(L, -1, 1);
    lua_replace(L, original);
  }

  // Only the classic right-hand gradient has a second, independent track.
  // Retain the theme's progress shader, frame, palette, and appearance updates.
  // No changes to the theme files or to the phone's vehicle characteristics.
  void observe_power_band(lua_State* L) {
    const int original = lua_absindex(L, -1);
    compile(L, R"(
      return function(gauges)
        local live = setmetatable({}, {__mode="k"})
        local function powerController()
          local controller = {fraction = -1}
          function controller:getValue() return math.max(self.fraction, 0) end
          function controller:setUpdateHandler(callback) self.changed = callback end
          return controller
        end
        local function gradient(config, source, appearance, state, name)
          if name ~= "TachometerGradientProgressBar" then
            return gauges.newDigiBandGradientProgressBar(config, source, appearance, state, name)
          end
          local controller = powerController()
          local gauge = gauges.newDigiBandGradientProgressBar(config, controller, appearance, state, name)
          local band = gauge:getRootLayer()
          band:setName(name)
          band:setVisible(false)
          live[band] = controller
          return gauge
        end
        -- The classic dial's inner marks turn dark where a white band passes.
        -- Using battery progress here would make them black on black at full charge.
        local inner = setmetatable({}, {__mode="k"})
        local function ticks(source, appearance, redline, unit, state, params, mode, name, modifier)
          local config = params and params[1] and params[1].configuration
          local primary = config and config.tickTypeConfigurations and config.tickTypeConfigurations.primary
          if name == "TachometerTickmarks" and primary and primary.primaryColorID[0] == "partner.cobranded.innerTicksActive" then
            source = powerController()
            inner[source] = true
          end
          return gauges.newTicks(source, appearance, redline, unit, state, params, mode, name, modifier)
        end
        local function update(fraction)
          for controller in pairs(inner) do
            if controller.fraction ~= fraction then
              controller.fraction = fraction
              controller.changed()
            end
          end
          for band, controller in pairs(live) do
            if controller.fraction ~= fraction then
              controller.fraction = fraction
              controller.changed()
            end
            -- Don't show even the gradient's minimum glow at zero or offline.
            band:setVisible(fraction > 0)
          end
        end
        return setmetatable({newDigiBandGradientProgressBar=gradient, newTicks=ticks},
                            {__index=gauges, __metatable="right power band"}), update
      end
    )", "host-power-band");
    check(lua_pcall(L, 0, 1, 0), L);
    lua_pushvalue(L, original);
    check(lua_pcall(L, 1, 2, 0), L);
    power_band = lua_ref(L, -1);
    lua_pop(L, 1);
    lua_setreadonly(L, -1, 1);
    lua_replace(L, original);
  }

  // Keep the original layout, fonts, masks, gradients and tick positions.
  // The theme's own unit switch rebuilds only the right-hand label layers.
  void observe_dial_labels(lua_State* L) {
    const int original = lua_absindex(L, -1);
    compile(L, R"(
      return function(ticks)
        local maximum = 0
        local bindings = setmetatable({}, {__mode="k"})
        local function labels(p, limit)
          if limit == 0 then return p end
          local values = {}
          local count = #p.labelValues - 1
          for i = 0, count do
            local v = limit * i / count
            -- The factory raster font reserves at most three digits.
            local exact = math.abs(v * 10 - math.round(v * 10)) < 0.0001
            values[i + 1] = (i % 2 == 0 and exact) and math.round(v * 10) / 10 or " "
          end
          return ticks.Parameters.new(p.ticksConfiguration, p.style,
                                      p.ticksLayoutConfiguration, values, p.inset)
        end
        local function create(params, appearance, unit, mode)
          local p = params[unit]
          if not p or #p.labelValues ~= 9 or
             p.ticksConfiguration.tickLabelsConfiguration.labelDivider ~= 1000 then
            return ticks.create(params, appearance, unit, mode)
          end
          local numbered = mode == ticks.MODE.LABELS
          local variants = numbered and {[maximum] = labels(p, maximum)} or params
          local root, frame, value, state, selectUnit =
            ticks.create(variants, appearance, numbered and maximum or unit, mode)
          -- Progress has its own track. Retain the theme's resting color
          -- stops on both the major/minor marks and the numbered mask.
          local resting = ticks.Value.new(0, 0, 0)
          local function updateValue(v)
            value(maximum > 0 and resting or v)
          end
          bindings[root] = function(limit)
            if numbered then
              variants[limit] = labels(p, limit)
              selectUnit(limit)
              variants[maximum] = nil
            end
            value(resting)
          end
          return root, frame, updateValue, state, selectUnit
        end
        local function update(limit)
          if maximum == limit then return end
          for _, change in pairs(bindings) do change(limit) end
          maximum = limit
        end
        return setmetatable({create=create}, {__index=ticks, __metatable="dial labels"}), update
      end
    )", "host-dial-labels");
    check(lua_pcall(L, 0, 1, 0), L);
    lua_pushvalue(L, original);
    check(lua_pcall(L, 1, 2, 0), L);
    dial_labels = lua_ref(L, -1);
    lua_pop(L, 1);
    lua_setreadonly(L, -1, 1);
    lua_replace(L, original);
    dial_dirty = true;
  }

  void observe_stable_number_constructor(lua_State* L) {
    // Reserve the stable glyph container for the number actually displayed.
    // For example 19.6 formats as 20; reserving the pre-rounded tens bucket
    // allows the digits to collide with the following unit label.
    const auto original = lua_absindex(L, -1);
    compile(L, R"(
      return function(original)
        return setmetatable({new=function(...)
          local layer=original.new(...)
          local setNumber=layer.setNumber
          layer.setNumber=function(self, value, skip)
            if type(value)=='number' then
              local text=require('APL.LuaUtils').numberToString(value,
                self._maximumFractionDigits, self._minFractionDigits, self._minIntegerDigits)
              value=tonumber(text)
              assert(value~=nil, 'invalid formatted stable number')
            end
            return setNumber(self, value, skip)
          end
          return layer
        end}, {__index=original, __metatable='protected stable number adapter'})
      end
    )",
            "host-stable-number-adapter");
    check(lua_pcall(L, 0, 1, 0), L);
    lua_pushvalue(L, original);
    check(lua_pcall(L, 1, 1, 0), L);
    lua_setreadonly(L, -1, 1);
    lua_replace(L, original);
    lua_settop(L, original);
  }
  static int load_string(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      // The package's animation library builds easing functions from text.
      // Compile only bounded source through our pinned compiler, never bytecode.
      const auto source = string_arg(L, 1, 65536);
      if (source.size() > 1024 * 1024 - h.dynamic_bytes) fail("dynamic source budget exceeded");
      h.dynamic_bytes += source.size();
      const auto label = lua_isnoneornil(L, 2) ? std::string("asset-expression")
                                               : std::string(string_arg(L, 2, 256));
      const auto top = lua_gettop(L);
      try {
        h.compile(L, source, label);
        return 1;
      } catch (const std::runtime_error& e) {
        lua_settop(L, top);
        lua_pushnil(L);
        lua_pushstring(L, e.what());
        return 2;
      }
    });
  }
  static int uptime(lua_State* L) {
    lua_pushnumber(L, std::chrono::duration<double>(Clock::now().time_since_epoch()).count());
    return 1;
  }
  static int get_log(lua_State* L) {
    lua_pushinteger(L, self(L).log_level);
    return 1;
  }
  static int set_log(lua_State* L) {
    const int level = luaL_checkinteger(L, 1);
    if (level < 0 || level > 5) luaL_errorL(L, "invalid log level");
    self(L).log_level = level;
    return 0;
  }
  static int log(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      const auto level = luaL_checkinteger(L, 1);
      const auto tag = string_arg(L, 2, 1024), message = string_arg(L, 3, 16384);
      ++h.logs;
      if (h.log_sink) h.log_sink(level, tag, message);
      return 0;
    });
  }
  static int ready_to_foreground(lua_State* L) {
    self(L).foreground_ready_requested = true;
    return 0;
  }
  static int signpost_begin(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      const auto name = string_arg(L, 1, 256);
      if (!valid_text(name) || h.signposts.size() >= 128 || h.next_signpost >= 9007199254740991LL)
        fail("invalid or excessive signpost interval");
      const auto id = h.next_signpost++;
      h.signposts.emplace(id, std::pair{Clock::now(), std::string(name)});
      lua_pushnumber(L, double(id));
      return 1;
    });
  }
  static int signpost_end(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      const auto id = luaL_checkinteger(L, 1);
      const auto name = string_arg(L, 2, 256);
      if (!valid_text(name) || !h.signposts.contains(id)) fail("unknown signpost interval");
      h.signposts.erase(id);
      return 0;
    });
  }
  static int signpost_event(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      const auto name = string_arg(L, 1, 256);
      if (!valid_text(name)) fail("invalid signpost event");
      if (h.log_sink) h.log_sink(2, "signpost", name);
      return 0;
    });
  }
  static int print(lua_State* L) {
    ++self(L).logs;
    return 0;
  }
  static int output_streams(lua_State* L) {
    const auto& d = self(L).display;
    lua_newtable(L);
    lua_newtable(L);
    lua_pushlstring(L, d.identifier.data(), d.identifier.size());
    lua_setfield(L, -2, "identifier");
    lua_pushnumber(L, d.width);
    lua_setfield(L, -2, "width");
    lua_pushnumber(L, d.height);
    lua_setfield(L, -2, "height");
    lua_pushnumber(L, d.frame_duration);
    lua_setfield(L, -2, "frameDuration");
    lua_rawseti(L, -2, 1);
    return 1;
  }
  static int input_streams(lua_State* L) {
    return boundary(L, [&](Impl& h) { return h.graphics->enumerate_inputs(L); });
  }


  // Local IDs only. Unavailable channels return the theme's INVALID sentinel.
  std::string palette;
  bool dark = true;
  double kmh = -1, charge = -1, dial_max = 0, dial_fraction = 0;
  double power_fraction = -1;
  double range_km = -1, temperature = -273.15, outside = -273.15;
  int dial_labels = LUA_NOREF, power_band = LUA_NOREF;
  bool dial_dirty = false;
  bool changed = true;
  void value(lua_State* L, int id) const {
    switch (id) {
      case 1: if (kmh >= 0) { lua_pushnumber(L, kmh * 1000); return; } break;
      case 2: if (kmh >= 0) { lua_pushnumber(L, kmh); return; } break;
      case 3: if (kmh >= 0) { lua_pushnumber(L, kmh / 1.609344); return; } break;
      case 4: lua_pushnumber(L, display.speed_max_kmh); return;
      case 5: lua_pushnumber(L, display.speed_max_mph); return;
      // The local ICE widget consumes an 8000-unit track. Never expose the
      // projected fraction as a vehicle characteristic or a phone reading.
      case 18: if (dial_max > 0) { lua_pushnumber(L, dial_fraction * 8000); return; } break;
      case 20: lua_pushnumber(L, 8000); return;
      case 6: lua_pushnumber(L, 1032); return;
      case 26: if (range_km >= 0) { lua_pushnumber(L, range_km); return; } break;
      case 27: if (range_km >= 0) { lua_pushnumber(L, std::round(range_km / 1.609344)); return; } break;
      case 28: lua_pushnumber(L, 151); return;  // Units.Length.KILOMETERS
      case 29: lua_pushboolean(L, range_km < 0); return;
      case 30: lua_pushnumber(L, 1082); return; // Units.Temperature.CELSIUS
      case 31: if (temperature > -273) { lua_pushnumber(L, temperature); return; } break;
      case 32: lua_pushnumber(L, -20); return;
      case 33: lua_pushnumber(L, 100); return;
      case 34: lua_pushnumber(L, 0); return;
      case 37: if (outside > -273) { lua_pushnumber(L, outside); return; } break;
      case 13: lua_pushnumber(L, 2); return; // UISceneState.DRIVE (presentation, not gear)
      case 7: lua_pushboolean(L, dark); return;
      // All five verified ICE layouts bind their level gauge to fuelLevel.
      // Both domains use 0...100. This alias is local to the drawing VM,
      // never a fuel reading, warning state or write on the vehicle channel.
      case 8:  // batteryLevel
      case 22: // fuelLevel
        if (charge >= 0) { lua_pushnumber(L, charge); return; }
        break;
    }
    lua_getref(L, invalid_ref);
  }
  static int vehicle_config(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      lua_newtable(L);
      auto field = [&](const char* key, int id, int unit = 0) {
        lua_newtable(L);
        lua_pushinteger(L, id); lua_setfield(L, -2, "iid");
        lua_pushboolean(L, true); lua_setfield(L, -2, "supportsInvalid");
        if (unit) { lua_pushinteger(L, unit); lua_setfield(L, -2, "units"); }
        if (id == 8 || id == 22) {
          lua_pushnumber(L, 0); lua_setfield(L, -2, "minimumValue");
          lua_pushnumber(L, 100); lua_setfield(L, -2, "maximumValue");
        }
        h.value(L, id); lua_setfield(L, -2, "initialValue");
        lua_setfield(L, -2, key);
      };
      auto group = [&](const char* domain, const char* groupName, auto body) {
        lua_newtable(L);
        lua_newtable(L);
        body();
        lua_setfield(L, -2, groupName);
        lua_setfield(L, -2, domain);
      };
      group("vehicleMotion", "displayedSpeed", [&]{
        field("speed", 1, 1034); field("speedKMH", 2, 1032); field("speedMPH", 3, 1033);
        field("speedMaxKMH", 4, 1032); field("speedMaxMPH", 5, 1033);
      });
      group("vehicleUnits", "displayUnits", [&]{
        field("speedUnit", 6); field("distanceUnit", 28); field("temperatureUnit", 30);
      });
      group("tripComputer", "remainingRange", [&]{
        field("distanceKM", 26, 151); field("distanceMiles", 27, 164); field("hidden", 29);
      });
      group("environmentalConditions", "exteriorConditions", [&]{ field("temperature", 37, 1082); });
      lua_newtable(L);
      lua_newtable(L); field("nightMode", 7); lua_setfield(L, -2, "uiAppearance");
      lua_newtable(L); field("uiSceneState", 13); field("uiSceneOptions", 14);
      lua_setfield(L, -2, "uiState");
      lua_setfield(L, -2, "uiControl");
      group("highVoltageBattery", "batteryLevel", [&]{ field("batteryLevel", 8); });
      lua_newtable(L);
      lua_newtable(L); field("transmissionMode", 15); field("gearPosition", 16);
      lua_setfield(L, -2, "transmissionStatus");
      lua_newtable(L); field("gearShiftRecommendation", 17);
      lua_setfield(L, -2, "gearRecommendation");
      lua_setfield(L, -2, "driveState");
      lua_newtable(L);
      lua_newtable(L);
      field("temperature", 31, 1082); field("temperatureMin", 32, 1082); field("temperatureMax", 33, 1082);
      field("temperatureState", 34); field("temperatureMarkerCold", 35); field("temperatureMarkerHot", 36);
      lua_setfield(L, -2, "engineTemperature");
      lua_newtable(L);
        field("rotationalSpeed", 18); field("rotationalSpeedState", 19);
        field("rotationalSpeedMax", 20); field("rotationalSpeedMarkerRedline", 21);
      lua_setfield(L, -2, "engineRPM");
      lua_setfield(L, -2, "internalCombustionEngine");
      group("fuel", "fuelLevel", [&]{
        field("fuelLevel", 22); field("fuelLevelState", 23);
        field("fuelLevelMarkerLow", 24); field("portSideIndicator", 25);
      });
      group("driverAssistance", "targetSpeed", [&]{
        field("speedKMH", 9, 1032); field("speedMPH", 10, 1033);
        field("targetSpeedState", 11); field("speedLimited", 12);
      });
      return 1;
    });
  }
  static int vehicle_register(lua_State*) { return 0; }
  static int vehicle_read(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      lua_newtable(L);
      for (int id = 1; id <= 37; ++id) { h.value(L, id); lua_rawseti(L, -2, id); }
      return 1;
    });
  }
  static int vehicle_updates(lua_State* L) {
    if (!self(L).changed) { lua_newtable(L); return 1; }
    self(L).changed = false;
    return vehicle_read(L);
  }
  static int vehicle_write(lua_State* L) { lua_newtable(L); return 1; }
  static int invalid_description(lua_State* L) {
    lua_pushliteral(L, "<invalid vehicle value>");
    return 1;
  }
  static void raw_field(lua_State* L, int index, const char* name) {
    index = lua_absindex(L, index);
    lua_pushstring(L, name);
    lua_rawget(L, index);
  }
  static std::int32_t region_integer(lua_State* L, const char* name, bool size) {
    raw_field(L, -1, name);
    luaL_checktype(L, -1, LUA_TNUMBER);
    const auto value = lua_tonumber(L, -1);
    lua_pop(L, 1);
    if (!std::isfinite(value) || value < (size ? 0 : -32768) || value > 32768 ||
        std::floor(value) != value)
      fail("invalid verification region geometry");
    return static_cast<std::int32_t>(value);
  }
  static std::string region_text(lua_State* L, const char* name, std::size_t limit) {
    raw_field(L, -1, name);
    luaL_checktype(L, -1, LUA_TSTRING);
    std::size_t length = 0;
    const auto* value = lua_tolstring(L, -1, &length);
    if (!length || length > limit || !valid_text({value, length}))
      fail("invalid verification region text");
    std::string result(value, length);
    lua_pop(L, 1);
    return result;
  }
  static int update_verified_ui(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      if (!h.verification_reporter) fail("verified UI report receiver is not configured");
      luaL_checktype(L, 1, LUA_TTABLE);
      const auto count = lua_objlen(L, 1);
      if (count > 128) fail("too many verification regions");
      std::size_t entries = 0;
      lua_pushnil(L);
      while (lua_next(L, 1)) {
        if (++entries > 128 || lua_type(L, -2) != LUA_TNUMBER)
          fail("verification regions must be a dense array");
        const auto key = lua_tonumber(L, -2);
        if (!std::isfinite(key) || key < 1 || key > count || std::floor(key) != key)
          fail("verification regions must be a dense array");
        lua_pop(L, 1);
      }
      if (entries != std::size_t(count)) fail("verification regions must be a dense array");
      VerificationReport report{h.display.identifier, h.pts, {}};
      report.regions.reserve(count);
      for (int i = 1; i <= count; ++i) {
        lua_rawgeti(L, 1, i);
        luaL_checktype(L, -1, LUA_TTABLE);
        std::size_t fields = 0;
        lua_pushnil(L);
        while (lua_next(L, -2)) {
          if (++fields > 6 || lua_type(L, -2) != LUA_TSTRING)
            fail("invalid verification region fields");
          const auto key = string_arg(L, -2, 32);
          if (key != "originX" && key != "originY" && key != "width" && key != "height" &&
              key != "identifier" && key != "presentationStyle")
            fail("unknown verification region field");
          lua_pop(L, 1);
        }
        if (fields != 6) fail("missing verification region field");
        VerificationRegion region;
        region.x = region_integer(L, "originX", false);
        region.y = region_integer(L, "originY", false);
        region.width = region_integer(L, "width", true);
        region.height = region_integer(L, "height", true);
        region.identifier = region_text(L, "identifier", 256);
        region.presentation_style = region_text(L, "presentationStyle", 64);
        report.regions.push_back(std::move(region));
        lua_pop(L, 1);
      }
      h.verification_reporter(report);
      return 0;
    });
  }
  static int property(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      const auto name = string_arg(L, 2, 128);
      if (name == "PTS" && h.pts)
        lua_pushnumber(L, *h.pts);
      else if (name == "isForegrounded")
        lua_pushboolean(L, h.foregrounded && !h.faulted);
      else
        lua_pushnil(L);
      return 1;
    });
  }
  static int status(lua_State* L) {
    const auto& h = self(L);
    lua_pushboolean(L, h.connected && !h.incoming.empty());
    lua_pushboolean(
        L, h.connected && h.outgoing.size() < max_messages && h.outgoing_bytes < max_queued_bytes);
    if (!h.connected)
      lua_pushliteral(L, "closed");
    else
      lua_pushnil(L);
    return 3;
  }
  static int receive_message(lua_State* L) {
    auto& h = self(L);
    if (h.connected && !h.incoming.empty()) {
      const auto& bytes = h.incoming.front();
      push_blob(L, bytes);
      h.incoming_bytes -= bytes.size();
      h.incoming.pop_front();
      return 1;
    }
    lua_pushnil(L);
    lua_pushstring(L, h.connected ? "timeout" : "closed");
    return 2;
  }
  static int send_message(lua_State* L) {
    return boundary(L, [&](Impl& h) {
      const auto bytes = binary_arg(L, 1);
      if (bytes.empty() || bytes.size() > (1024*1024))
        fail("invalid session message size");
      if (!h.connected || h.outgoing.size() >= max_messages ||
          bytes.size() > max_queued_bytes - h.outgoing_bytes) {
        lua_pushnil(L);
        lua_pushstring(L, h.connected ? "timeout" : "closed");
        return 2;
      }
      h.outgoing.emplace_back(bytes.begin(), bytes.end());
      h.outgoing_bytes += bytes.size();
      lua_pushboolean(L, 1);
      return 1;
    });
  }
  void clear_messages() {
    ++message_generation;
    incoming.clear();
    outgoing.clear();
    incoming_bytes = outgoing_bytes = 0;
  }
  static int reset(lua_State* L) {
    self(L).clear_messages();
    return 0;
  }
  static Task& task(lua_State* L) { return *static_cast<Task*>(luaL_checkudata(L, 1, task_type)); }
  static void task_destroy(lua_State*, void* memory) {
    auto& t = *static_cast<Task*>(memory);
    --t.owner->live_tasks;
    t.~Task();
  }
  static int task_create(lua_State* L) {
    auto& h = self(L);
    if (h.live_tasks >= h.limits.tasks) luaL_errorL(L, "too many live script tasks");
    auto* t = new (lua_newuserdatadtor(L, sizeof(Task), task_destroy)) Task{};
    t->owner = &h;
    t->id = h.next_task++;
    ++h.live_tasks;
    luaL_getmetatable(L, task_type);
    lua_setmetatable(L, -2);
    return 1;
  }
  void finish(Task& t) {
    t.busy = false;
    std::erase_if(scheduled, [&](const auto& e) { return e.id == t.id; });
    if (t.thread) lua_resetthread(t.thread);
    if (t.thread_ref != LUA_NOREF) lua_unref(state, t.thread_ref);
    if (t.self_ref != LUA_NOREF) lua_unref(state, t.self_ref);
    t.thread = nullptr;
    t.thread_ref = t.self_ref = LUA_NOREF;
  }
  static int task_run(lua_State* L) {
    auto& t = task(L);
    auto& h = self(L);
    luaL_checktype(L, 2, LUA_TFUNCTION);
    if (t.running) luaL_errorL(L, "cannot restart a running task");
    h.finish(t);
    t.cancelled = false;
    ++t.generation;
    t.thread = lua_newthread(L);
    t.thread_ref = lua_ref(L, -1);
    lua_pop(L, 1);
    lua_pushvalue(L, 2);
    lua_xmove(L, t.thread, 1);
    t.self_ref = lua_ref(L, 1);
    t.busy = true;
    h.scheduled.push_back({t.self_ref, t.id, t.generation});
    return 0;
  }
  static int task_stop(lua_State* L) {
    auto& t = task(L);
    t.cancelled = true;
    if (!t.running) self(L).finish(t);
    return 0;
  }
  static int task_busy(lua_State* L) {
    const auto& t = task(L);
    lua_pushboolean(L, t.busy && !t.cancelled);
    return 1;
  }
  static int task_name(lua_State* L) {
    return boundary(L, [&](Impl&) {
      const auto name = string_arg(L, 2, 128);
      auto& t = task(L);
      if (name == "name") {
        lua_pushstring(L, t.name.data());
        return 1;
      }
      luaL_getmetatable(L, task_type);
      lua_pushvalue(L, 2);
      lua_rawget(L, -2);
      return 1;
    });
  }
  static int task_set(lua_State* L) {
    return boundary(L, [&](Impl&) {
      if (string_arg(L, 2, 128) != "name") fail("unknown task property");
      const auto name = string_arg(L, 3, 127);
      auto& t = task(L);
      t.name.fill(0);
      std::memcpy(t.name.data(), name.data(), name.size());
      return 0;
    });
  }
  static int task_class(lua_State* L) {
    lua_pushliteral(L, "DPLuaTask");
    return 1;
  }

  Impl(ResourceReader reader, Display d, Limits l)
      : display(std::move(d)), limits(l), resource_reader(std::move(reader)) {
    if (display.identifier.empty() || display.identifier.size() > 256 ||
        display.identifier.find('\0') != display.identifier.npos || !display.width ||
        display.width > 16384 || !display.height || display.height > 16384 ||
        !std::isfinite(display.frame_duration) || display.frame_duration < .001 ||
        display.frame_duration > 1 || limits.memory_bytes < 1024 * 1024 ||
        limits.memory_bytes > 512 * 1024 * 1024 || !limits.tasks || limits.tasks > 1024 ||
        !limits.startup_ms || limits.startup_ms > 10000 || !limits.frame_ms ||
        limits.frame_ms > 1000)
      fail("invalid script runtime configuration");
    state = lua_newstate(allocate, this);
    if (!state) fail("cannot create asset VM");
    try {
      lua_callbacks(state)->userdata = this;
      lua_callbacks(state)->interrupt = interrupt;
      luaL_openlibs(state);
      for (const auto* name :
           {"os", "io", "package", "loadstring", "loadfile", "dofile", "require"}) {
        lua_pushnil(state);
        lua_setglobal(state, name);
      }
      luaL_newmetatable(state, blob_type);
      function(state, "__len", blob_length);
      function(state, "__tostring", blob_description);
      lua_pushliteral(state, "protected plist data");
      lua_setfield(state, -2, "__metatable");
      lua_setreadonly(state, -1, 1);
      lua_pop(state, 1);
      luaL_newmetatable(state, array_type);
      lua_setreadonly(state, -1, 1);
      lua_pop(state, 1);
      luaL_newmetatable(state, invalid_type);
      function(state, "__tostring", invalid_description);
      lua_pushliteral(state, "protected invalid vehicle value");
      lua_setfield(state, -2, "__metatable");
      lua_setreadonly(state, -1, 1);
      lua_pop(state, 1);
      (void)lua_newuserdata(state, 1);
      luaL_getmetatable(state, invalid_type);
      lua_setmetatable(state, -2);
      invalid_ref = lua_ref(state, -1);
      lua_pop(state, 1);
      luaL_newmetatable(state, task_type);
      function(state, "run", task_run);
      function(state, "stop", task_stop);
      function(state, "isBusy", task_busy);
      function(state, "getClassName", task_class);
      function(state, "__index", task_name);
      function(state, "__newindex", task_set);
      lua_setreadonly(state, -1, 1);
      lua_pop(state, 1);
      lua_newtable(state);
      function(state, "createAssetRAW", raw_asset);
      function(state, "parsePlist", parse);
      function(state, "createPlist", serialize);
      function(state, "getSystemUpTime", uptime);
      function(state, "getLogLevel", get_log);
      function(state, "setLogLevel", set_log);
      function(state, "log", log);
      function(state, "enumerateOutputStreams", output_streams);
      function(state, "enumerateInputStreams", input_streams);
      function(state, "signpostBeginInterval", signpost_begin);
      function(state, "signpostEndInterval", signpost_end);
      function(state, "signpostEmitEvent", signpost_event);
      function(state, "loadPersistentStorage", storage_load);
      function(state, "savePersistentStorage", storage_save);
      function(state, "readyToEnterForeground", ready_to_foreground);
      function(state, "getVehicleDataConfig", vehicle_config);
      function(state, "registerVehicleDataTypes", vehicle_register);
      function(state, "getVehicleData", vehicle_read);
      function(state, "getVehicleDataUpdates", vehicle_updates);
      function(state, "setVehicleData", vehicle_write);
      lua_getref(state, invalid_ref);
      lua_setfield(state, -2, "INVALIDVALUE");
      function(state, "UpdateVerifiedUIElements", update_verified_ui);
      function(state, "status", status);
      function(state, "receiveMessage", receive_message);
      function(state, "sendMessage", send_message);
      function(state, "reset", reset);
      graphics = std::make_unique<Graphics>(display.identifier,
                                            [this](std::string_view path) { return read(path); });
      graphics->install(state, -1);
      lua_pushliteral(state, "1.4.0");
      lua_setfield(state, -2, "version");  // Target host ABI; not a claim of finished conformance.
      lua_newtable(state);
      const std::array levels{"TRACE", "DEBUG", "INFO", "WARNING", "ERROR", "NONE"};
      for (std::size_t i = 0; i < levels.size(); ++i) {
        lua_pushinteger(state, i);
        lua_setfield(state, -2, levels[i]);
      }
      lua_setreadonly(state, -1, 1);
      lua_setfield(state, -2, "LOGLEVELS");
      lua_newtable(state);
      function(state, "create", task_create);
      lua_setreadonly(state, -1, 1);
      lua_setfield(state, -2, "DPLuaTask");
      lua_newtable(state);
      function(state, "__index", property);
      lua_setreadonly(state, -1, 1);
      lua_setmetatable(state, -2);
      lua_setreadonly(state, -1, 1);
      lua_setglobal(state, "CP");
      lua_pushcfunction(state, require, "require");
      lua_setglobal(state, "require");
      lua_pushcfunction(state, load_string, "loadstring");
      lua_setglobal(state, "loadstring");
      lua_pushcfunction(state, print, "print");
      lua_setglobal(state, "print");
      luaL_sandbox(state);
      script = lua_newthread(state);
      (void)lua_ref(state, -1);
      lua_pop(state, 1);
      luaL_sandboxthread(script);
      // The asset utility replaces _G's metatable when locking globals, so a
      // fallback __index is insufficient. Copy bindings into its private table;
      // the library tables and CP objects referenced here remain immutable.
      lua_pushnil(state);
      while (lua_next(state, LUA_GLOBALSINDEX)) {
        lua_pushvalue(state, -2);
        lua_pushvalue(state, -2);
        lua_xmove(state, script, 2);
        lua_rawset(script, LUA_GLOBALSINDEX);
        lua_pop(state, 1);
      }
      lua_pushvalue(script, LUA_GLOBALSINDEX);
      lua_setglobal(script, "_G");
      // Native userdata properties can change after subscription/presentation.
      // A global alias to a layer must not let GETIMPORT cache those properties
      // at chunk load time. Library/CP read-only flags remain in force; safeenv
      // only controls import and builtin fast-path assumptions, not the sandbox.
      lua_setsafeenv(script, LUA_GLOBALSINDEX, 0);
    } catch (...) {
      lua_close(state);
      state = nullptr;
      throw;
    }
  }
  ~Impl() {
    if (state) lua_close(state);
  }
  static std::uint64_t thread_cpu_ns() {

#ifdef _WIN32
    return 0;
#else
    timespec value{};
    if (::clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value) != 0) return 0;
    return std::uint64_t(value.tv_sec) * 1000000000ULL + std::uint64_t(value.tv_nsec);
#endif
  }
  std::string failure_detail(const char* error) const {
    const auto wall =
        std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - turn_started).count();
    const auto cpu = thread_cpu_ns();
    std::string frames;
    for (std::size_t i = 0; i < budget_frame_count; ++i) {
      if (i) frames += ',';
      frames += budget_frames[i].source.data();
      frames += ':';
      frames += std::to_string(budget_frames[i].line);
    }
    return std::string(error).substr(0, 4096) + " [turn wallUs=" + std::to_string(wall) +
           ";cpuUs=" +
           (turn_cpu_ns && cpu >= turn_cpu_ns ? std::to_string((cpu - turn_cpu_ns) / 1000)
                                              : "unavailable") +
           ";budgetMs=" + std::to_string(turn_budget_ms) +
           ";resumes=" + std::to_string(turn_resumes) +
           (frames.empty() ? "" : ";budgetStack=" + frames) + "]";
  }
  bool budget_expired(bool allow_early_wall_check = false) const {
    const auto now = Clock::now();
    if (now >= deadline) return true;
    if (!turn_cpu_ns) return false;  // Clock unavailable: retain the strict wall limit.
    // Thread CPU cannot consume the full budget in the first half of its
    // elapsed wall interval. Avoid a CPU-clock syscall at every VM loop/call
    // checkpoint during that conservative window. After it, check exact CPU
    // time at every checkpoint; completed/yielded VM turns always check it.
    if (allow_early_wall_check &&
        now - turn_started < std::chrono::milliseconds(turn_budget_ms / 2))
      return false;
    const auto cpu = thread_cpu_ns();
    return cpu >= turn_cpu_ns && cpu - turn_cpu_ns >= turn_budget_ms * 1000000ULL;
  }
  void begin(std::uint64_t milliseconds) {
    if (faulted) fail("asset VM is faulted");
    turn_started = Clock::now();
    turn_cpu_ns = thread_cpu_ns();
    turn_budget_ms = milliseconds;
    turn_resumes = 0;
    budget_frame_count = 0;
    // The Pi can deschedule this owner thread during a tiny Lua turn. CPU
    // time enforces the script budget; a 100 ms wall ceiling still bounds
    // blocked host callbacks and a missing CPU clock falls back to strict wall.
    deadline = turn_started +
               std::chrono::milliseconds(turn_cpu_ns ? std::max(milliseconds, std::uint64_t(100))
                                                     : milliseconds);
  }
  void check(int result, lua_State* L) {
    if (result != LUA_OK && result != LUA_YIELD) {
      faulted = true;
      const char* detail = lua_tostring(L, -1);
      throw std::runtime_error(detail ? std::string(detail).substr(0, 4096)
                                      : "asset script failed");
    }
    if (faulted || budget_expired()) {
      faulted = true;
      fail("asset execution budget exceeded");
    }
  }
};
Runtime::Runtime(ResourceReader reader, Display d, Limits l)
    : impl_(std::make_unique<Impl>(std::move(reader), std::move(d), l)) {}
void Runtime::set_appearance(std::string palette, bool dark) {
  if (palette.size() > 96 || palette.find_first_not_of(
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-") != palette.npos)
    fail("invalid palette");
  impl_->palette = std::move(palette);
  impl_->dark = dark;
}
void Runtime::set_readings(double kmh, double charge, double dial_max, double fraction,
                           double power_fraction, double range_km, double temperature, double outside) {
  auto& h = *impl_;
  range_km = range_km >= 0 && range_km <= 9999 ? range_km : -1;
  temperature = temperature >= -80 && temperature <= 200 ? temperature : -273.15;
  outside = outside >= -80 && outside <= 200 ? outside : -273.15;
  h.changed |= h.range_km != range_km || h.temperature != temperature || h.outside != outside;
  h.range_km = range_km;
  h.temperature = temperature;
  h.outside = outside;
  kmh = kmh >= 0 && kmh <= 300 ? kmh : -1;
  charge = charge >= 0 && charge <= 100 ? charge : -1;
  h.dial_dirty |= h.dial_max != dial_max;
  h.changed |= kmh != h.kmh || charge != h.charge || h.dial_dirty || fraction != h.dial_fraction;
  h.dial_max = dial_max;
  h.dial_fraction = fraction;
  h.power_fraction = power_fraction;
  h.kmh = kmh;
  h.charge = charge;
}
void Runtime::select_startup_layout(std::string layout_id) {
  auto& h = *impl_;
  if (h.faulted || h.evaluated) fail("startup layout selection must precede asset evaluation");
  if (layout_id.size() != 36) fail("invalid startup layout identifier");
  for (std::size_t i = 0; i < layout_id.size(); ++i) {
    const auto c = layout_id[i];
    if ((i == 8 || i == 13 || i == 18 || i == 23)
            ? c != '-'
            : !(c >= '0' && c <= '9') && !(c >= 'A' && c <= 'F'))
      fail("invalid startup layout identifier");
  }
  h.startup_layout_id = std::move(layout_id);
}
void Runtime::bind_log_sink(std::function<void(int, std::string_view, std::string_view)> sink) {
  impl_->log_sink = std::move(sink);
}
Runtime::~Runtime() = default;
void Runtime::evaluate(std::string_view source, std::string_view label) {
  auto& h = *impl_;
  h.begin(h.limits.startup_ms);
  h.evaluated = true;
  if (label.size() > 256 || label.find('\0') != label.npos) fail("invalid script label");
  try {
    // Compile the fixed host adapter once within the existing startup budget.
    // Catalogue/control turns only execute it; they retain their frame budget.
    h.compile(h.script, source, std::string(label));
    h.check(lua_pcall(h.script, 0, 0, 0), h.script);
    lua_settop(h.script, 0);
    h.deadline = Clock::time_point::max();
  } catch (const std::exception& error) {
    h.faulted = true;
    h.clear_messages();
    throw std::runtime_error(h.failure_detail(error.what()));
  }
}
void Runtime::tick(std::optional<double> pts) {
  run_tasks(pts, false);
}
void Runtime::start_tasks(std::optional<double> pts) {
  run_tasks(pts, true);
}
void Runtime::run_tasks(std::optional<double> pts, bool startup) {
  auto& h = *impl_;
  if (startup && (!h.evaluated || h.tasks_started)) fail("startup task turn is unavailable");
  if (pts && (!std::isfinite(*pts) || *pts < 0 || (h.pts && *pts < *h.pts)))
    fail("invalid presented timestamp");
  if (h.evaluated) h.tasks_started = true;
  h.pts = pts;
  h.begin(startup ? h.limits.startup_ms : h.limits.frame_ms);
  const auto scheduled = h.scheduled;
  try {
    if (h.dial_dirty && h.dial_labels != LUA_NOREF) {
      lua_getref(h.script, h.dial_labels);
      lua_pushnumber(h.script, h.dial_max);
      h.check(lua_pcall(h.script, 1, 0, 0), h.script);
      h.dial_dirty = false;
    }
    for (const auto& entry : scheduled) {
      lua_getref(h.state, entry.reference);
      auto* t = static_cast<Impl::Task*>(test_userdata(h.state, -1, task_type));
      if (t && t->id == entry.id && t->generation == entry.generation && t->busy && !t->cancelled) {
        t->running = true;
        ++h.turn_resumes;
        const auto result = lua_resume(t->thread, nullptr, 0);
        t->running = false;
        h.check(result, t->thread);
        if (result == LUA_OK || t->cancelled)
          h.finish(*t);
        else
          lua_settop(t->thread, 0);
      }
      lua_pop(h.state, 1);
    }
    if (h.power_band != LUA_NOREF) {
      lua_getref(h.script, h.power_band);
      lua_pushnumber(h.script, h.power_fraction);
      h.check(lua_pcall(h.script, 1, 0, 0), h.script);
    }
    h.deadline = Clock::time_point::max();
  } catch (const std::exception& error) {
    h.faulted = true;
    h.clear_messages();
    throw std::runtime_error(h.failure_detail(error.what()));
  }
}
void Runtime::set_connected(bool connected) {
  auto& h = *impl_;
  if (connected != h.connected) h.clear_messages();
  h.connected = connected;
}
void Runtime::set_foregrounded(bool visible) {
  auto& h = *impl_;
  if (h.faulted) fail("asset VM is faulted");
  h.foregrounded = visible;
}
bool Runtime::receive(Bytes bytes) {
  auto& h = *impl_;
  if (!h.connected || h.faulted || bytes.empty() || bytes.size() > (1024*1024) ||
      h.incoming.size() >= max_messages || bytes.size() > max_queued_bytes - h.incoming_bytes)
    return false;
  h.incoming_bytes += bytes.size();
  h.incoming.push_back(std::move(bytes));
  return true;
}
std::optional<Bytes> Runtime::take_outgoing() {
  auto& h = *impl_;
  if (h.faulted || h.outgoing.empty()) return {};
  auto bytes = std::move(h.outgoing.front());
  h.outgoing.pop_front();
  h.outgoing_bytes -= bytes.size();
  return bytes;
}
std::uint64_t Runtime::message_generation() const {
  return impl_->message_generation;
}
Stats Runtime::stats() const {
  const auto& h = *impl_;
  return {h.memory, h.modules.size(), h.scheduled.size(),
          h.logs,   h.faulted,        h.foreground_ready_requested};
}
std::shared_ptr<const graphics::Layer> Runtime::scene_root() const {
  const auto& h = *impl_;
  if (h.faulted) fail("asset VM is faulted");
  return h.graphics->root();
}
std::shared_ptr<video::Stream> Runtime::add_video_input(video::Input input) {
  auto& h = *impl_;
  if (h.faulted) fail("asset VM is faulted");
  return h.graphics->add_video_input(std::move(input));
}
void Runtime::bind_verification_reporter(std::function<void(const VerificationReport&)> reporter) {
  auto& h = *impl_;
  if (h.faulted || h.evaluated || !reporter)
    fail("verification receiver must be configured before asset evaluation");
  h.verification_reporter = std::move(reporter);
}
}  // namespace headunit::theme::script
