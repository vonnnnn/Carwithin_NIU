// Modified 2026-12-27 for CarWithin (in-memory assets, Apple rendering, read-only telemetry).
// Author: gautch29
// Notice date: 2026-11-23
// Provided as is, without warranty. See NOTICE.md.

#pragma once
#include <headunit/theme/scene.hpp>
#include <headunit/theme/video_stream.hpp>
#include <functional>
#include <memory>
#include <span>

namespace headunit::theme::script {
using ResourceReader = std::function<std::string(std::string_view)>;
struct Display {
  std::string identifier;
  std::uint32_t width = 1280, height = 720;
  double frame_duration = 1.0 / 60;
  int speed_max_kmh = 300, speed_max_mph = 186;
};
struct Limits {
  std::size_t memory_bytes = 64 * 1024 * 1024;
  std::size_t tasks = 256;
  std::uint64_t startup_ms = 2000, frame_ms = 20;
};
struct Stats {
  std::size_t memory_bytes = 0, modules = 0, active_tasks = 0, log_records = 0;
  bool faulted = false, foreground_ready_requested = false;
};
// Asset declarations for an independent UI monitor. Receiving these rectangles
// does not prove gauge correctness, visibility, or successful presentation.
struct VerificationRegion {
  std::int32_t x = 0, y = 0, width = 0, height = 0;
  std::string identifier, presentation_style;
  bool operator==(const VerificationRegion&) const = default;
};
struct VerificationReport {
  std::string display_identifier;
  std::optional<double> pts;
  std::vector<VerificationRegion> regions;
};

// One isolated Luau VM per display, opened from a previously verified asset.
// Only text modules inside that immutable bundle may be required. There is no
// arbitrary filesystem loader, native-module loader, process or network API.
// Call from one owning event-loop thread. A fault requires destroying the VM.
// The host implements our existing CP ABI and graphics bridge; full conformance
// and live independent-receiver integration still require validation.
class Runtime {
 public:
  Runtime(ResourceReader, Display, Limits = {});
  ~Runtime();
  Runtime(const Runtime&) = delete;
  Runtime& operator=(const Runtime&) = delete;
  void evaluate(std::string_view trusted_source, std::string_view label = "host");
  // Host-supplied compositor/video time in seconds, never synthesized from CPU
  // elapsed time. A missing PTS is exposed as nil. Uptime uses a monotonic clock.
  void tick(std::optional<double> presented_pts = {});
  // One initial scheduler turn after entry-point evaluation, bounded by the
  // startup deadline. Subsequent turns always use the shorter frame budget.
  // Rejects a second call or a call after normal post-evaluation scheduling.
  void start_tasks(std::optional<double> presented_pts = {});
  void set_connected(bool);
  // Host/compositor lifecycle, independent of phone connectivity and PTS.
  // Defaults false. The session supervisor must hide/fallback on VM failure.
  void set_foregrounded(bool);
  void set_appearance(std::string palette, bool dark);
  void set_readings(double kmh, double charge, double dial_max = 0, double fraction = 0,
                    double power_fraction = -1, double range_km = -1,
                    double temperature = -273.15, double outside = -273.15);
  bool receive(Bytes session_plist);
  std::optional<Bytes> take_outgoing();
  // Changes when reset/disconnect/fault clears message queues. A transport must
  // discard an unsent message taken before that change, for this display only.
  std::uint64_t message_generation() const;
  // Owner-thread access for a native compositor. Consume before the next VM
  // tick; this live scene is not an immutable cross-thread snapshot.
  std::shared_ptr<const graphics::Layer> scene_root() const;
  // Register explicitly negotiated inputs before loading the asset entry point.
  // Host retains the stream to submit mapped decoded frames and confirm display.
  std::shared_ptr<video::Stream> add_video_input(video::Input);
  // Local startup selection for a layout declared by this signed
  // asset. Supplies the asset's optional Config.json, never rewrites the pack.
  void select_startup_layout(std::string layout_id);
  // Required before an asset can report verified-UI regions. Invoked on the VM
  // owner thread; must not reenter this Runtime. Throw to reject a report.
  // A monitor must independently check the actual output and stale/missing data;
  // this notification ABI itself returns no verification result to the asset.
  void bind_verification_reporter(std::function<void(const VerificationReport&)>);
  // Optional owner-thread diagnostic sink. No script payload leaves the VM by
  // default. The host must bound retention and must not reenter this Runtime.
  void bind_log_sink(std::function<void(int, std::string_view, std::string_view)>);
  Stats stats() const;

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
  void run_tasks(std::optional<double>, bool startup);
};
}  // namespace headunit::theme::script
