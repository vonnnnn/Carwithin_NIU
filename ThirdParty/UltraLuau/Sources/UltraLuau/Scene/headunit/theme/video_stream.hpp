#pragma once
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <vector>
namespace headunit {
using Bytes = std::vector<std::uint8_t>;
namespace theme::video {
// AirPlay video is owned by UltraCompositor. The VM only receives a view.
struct Memory {};
struct Input { std::string identifier; unsigned width, height; double frame_duration; int type; };
enum class State {closed, subscribed, data_available, unsubscribed, invalid};
struct Stream {
  Input descriptor;
  Stream(Input i, std::shared_ptr<Memory>):descriptor(std::move(i)) {}
  const Input& input() const { return descriptor; }
  bool closed() const { return false; }
  void flush() {}
  std::optional<double> current_pts() const { return {}; }
  std::optional<double> next_pts() const { return {}; }
};
struct View {
  std::shared_ptr<Stream> stream;
  bool subscribed = false;
  bool active() const { return stream && subscribed; }
  State state() const { return active() ? State::subscribed : State::unsubscribed; }
};
}
}
