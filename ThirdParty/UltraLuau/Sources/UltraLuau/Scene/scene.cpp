// Modified 2026-12-27 for CarWithin (in-memory assets, Apple rendering, read-only telemetry).
// Author: gautch29
// Notice date: 2026-11-23
// Provided as is, without warranty. See NOTICE.md.

#include <headunit/theme/scene.hpp>
#include <headunit/theme/video_stream.hpp>
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstring>
#include <numbers>
#include <optional>
#include <stdexcept>
#include <string_view>

namespace headunit::theme::graphics {
namespace {
constexpr double pi = std::numbers::pi;
void check(bool ok, const char* reason) {
  if (!ok) throw std::invalid_argument(reason);
}
void scalar(double v) {
  check(std::isfinite(v) && std::abs(v) <= 1e7, "invalid drawing coordinate");
}
void point(Point p) {
  scalar(p.x);
  scalar(p.y);
}
void rectangle(Rect r) {
  point(r.origin);
  scalar(r.size.width);
  scalar(r.size.height);
  check(r.size.width >= 0 && r.size.height >= 0, "negative drawing size");
}
}  // namespace
Point Transform::apply(Point p) const {
  return {a * p.x + c * p.y + tx, b * p.x + d * p.y + ty};
}
Transform Transform::multiply(const Transform& r) const {
  return {a * r.a + c * r.b, b * r.a + d * r.b,        a * r.c + c * r.d,
          b * r.c + d * r.d, a * r.tx + c * r.ty + tx, b * r.tx + d * r.ty + ty};
}
std::optional<Transform> Transform::inverse() const {
  const auto det = a * d - b * c;
  if (!std::isfinite(det) || std::abs(det) < 1e-12) return {};
  return Transform{
      d / det, -b / det, -c / det, a / det, (c * ty - d * tx) / det, (b * tx - a * ty) / det};
}
void Path::append(Segment s) {
  check(segments.size() < 65536, "path segment limit exceeded");
  point(s.p);
  point(s.c1);
  point(s.c2);
  scalar(s.radius);
  scalar(s.start);
  scalar(s.end);
  check(s.radius >= 0, "negative arc radius");
  check(s.type != SegmentType::ellipse || (s.c1.x >= 0 && s.c1.y >= 0), "negative ellipse size");
  segments.push_back(s);
  point_count += s.type == SegmentType::cubic   ? 3
                 : s.type == SegmentType::quad  ? 2
                 : s.type == SegmentType::close ? 0
                                                : 1;
}
bool Layer::needs_group(double alpha) const {
  if (mask) return true;
  if (!group_blending) return false;
  if (alpha < 1 || blend != Blend::source_over) return true;
  return std::any_of(children.begin(), children.end(), [](const auto& child) {
    if (!child || child->hidden || child->opacity == 0) return false;
    return child->blend == Blend::dest_out || child->blend == Blend::dest_in ||
           child->blend == Blend::clear || child->blend == Blend::copy;
  });
}
Rect Layer::frame() const {
  const auto w = bounds.size.width, h = bounds.size.height;
  const auto x = -anchor.x * w, y = -anchor.y * h;
  std::array<Point, 4> points{transform.apply({x, y}), transform.apply({x + w, y}),
                              transform.apply({x, y + h}), transform.apply({x + w, y + h})};
  auto min = points[0], max = min;
  for (const auto p : points) {
    min.x = std::min(min.x, p.x);
    min.y = std::min(min.y, p.y);
    max.x = std::max(max.x, p.x);
    max.y = std::max(max.y, p.y);
  }
  return {{position.x + min.x, position.y + min.y}, {max.x - min.x, max.y - min.y}};
}
void Layer::set_frame(Rect r) {
  rectangle(r);
  const auto& t = transform;
  for (const auto v : {t.a, t.b, t.c, t.d, t.tx, t.ty})
    scalar(v);
  // A path-only shape uses a zero-size frame to position its rotated origin.
  // This is unambiguous even though resizing a rotated bounding box may not be.
  if ((r.size.width == 0 && r.size.height == 0) || (t.a == 1 && t.b == 0 && t.c == 0 && t.d == 1)) {
    bounds.size = r.size;
    position = {r.origin.x + anchor.x * r.size.width - t.tx,
                r.origin.y + anchor.y * r.size.height - t.ty};
    return;
  }
  const auto current = frame();
  check(std::abs(current.size.width - r.size.width) < 1e-9 &&
            std::abs(current.size.height - r.size.height) < 1e-9,
        "resizing a transformed layer frame is ambiguous");
  position.x += r.origin.x - current.origin.x;
  position.y += r.origin.y - current.origin.y;
}
void Layer::detach() {
  if (auto p = parent.lock()) p->remove(shared_from_this());
}
void Layer::insert(std::shared_ptr<Layer> child, std::size_t index) {
  check(child && child.get() != this && index <= children.size(), "invalid layer insertion");
  unsigned depth = 0;
  for (auto p = shared_from_this(); p; p = p->parent.lock()) {
    check(p != child && ++depth <= 64, "cyclic or excessive layer hierarchy");
  }
  auto same = std::find(children.begin(), children.end(), child);
  if (same != children.end() && std::size_t(same - children.begin()) < index) --index;
  child->detach();
  children.insert(children.begin() + static_cast<std::ptrdiff_t>(index), child);
  child->parent = shared_from_this();
}
void Layer::remove(std::shared_ptr<Layer> child) {
  if (!child) return;
  if (mask == child) {
    mask->parent.reset();
    mask.reset();
    return;
  }
  const auto i = std::find(children.begin(), children.end(), child);
  if (i != children.end()) {
    (*i)->parent.reset();
    children.erase(i);
  }
}
void Layer::set_mask(std::shared_ptr<Layer> value) {
  if (value == mask) return;
  if (value) {
    unsigned depth = 0;
    for (auto p = shared_from_this(); p; p = p->parent.lock())
      check(p != value && ++depth <= 64, "cyclic mask hierarchy");
  }
  if (mask) mask->parent.reset();
  if (value) value->detach();
  mask = value;
  if (mask) mask->parent = shared_from_this();
}
Transform Layer::local_transform() const {
  return Transform{1, 0, 0, 1, position.x, position.y}.multiply(transform).multiply(
      {1, 0, 0, 1, -bounds.origin.x - anchor.x * bounds.size.width,
       -bounds.origin.y - anchor.y * bounds.size.height});
}
std::optional<Transform> Layer::transform_to(const std::shared_ptr<Layer>& target) const {
  if (!target) return {};
  auto world = [](const Layer* layer) {
    Transform matrix{};
    const Layer* root = layer;
    unsigned depth = 0;
    while (layer) {
      check(++depth <= 64, "excessive transform hierarchy");
      matrix = layer->local_transform().multiply(matrix);
      root = layer;
      auto p = layer->parent.lock();
      layer = p.get();
    }
    return std::pair{root, matrix};
  };
  const auto [a, ma] = world(this);
  const auto [b, mb] = world(target.get());
  if (a != b) return {};
  const auto inverse = mb.inverse();
  return inverse ? std::optional(inverse->multiply(ma)) : std::nullopt;
}
void Layer::clear() {
  for (auto& child : children)
    child->parent.reset();
  children.clear();
}
void BlurFilter::detach() {
  if (auto p = parent.lock()) p->remove_filter(shared_from_this());
}
void Layer::add_filter(std::shared_ptr<BlurFilter> filter) {
  check(kind == Kind::backdrop && bool(filter), "blur filters currently require a backdrop layer");
  if (filter->parent.lock().get() == this) return;
  check(filters.size() < 8, "too many backdrop filters");
  filters.reserve(filters.size() + 1);
  filter->detach();
  filters.push_back(filter);
  filter->parent = shared_from_this();
}
void Layer::remove_filter(std::shared_ptr<BlurFilter> filter) {
  const auto found = std::find(filters.begin(), filters.end(), filter);
  if (found != filters.end()) {
    (*found)->parent.reset();
    filters.erase(found);
  }
}
}
