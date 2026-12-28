#include <UltraLuau.h>
#include <headunit/theme/script_runtime.hpp>
#include <cmath>
#include <cstdio>
#include <map>
#include <stdexcept>
#include <cstring>
#ifdef __APPLE__
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#endif

namespace g = headunit::theme::graphics;
namespace host = headunit::theme::script;

std::shared_ptr<g::Image> g::decode_png(std::span<const std::uint8_t> data) {
    if (data.size() < 24 || memcmp(data.data(), "\211PNG\r\n\032\n", 8))
        throw std::runtime_error("invalid PNG");
    auto word = [&](int n) {
        uint32_t v = 0;
        for (int i = 0; i < 4; ++i) v = v * 256 + data[n+i];
        return v;
    };
    auto image = std::make_shared<Image>();
    image->width = word(16);
    image->height = word(20);
    auto pixels = uint64_t(image->width) * image->height;
    if (!pixels || pixels > 16000000) throw std::runtime_error("PNG dimensions");
#ifdef __APPLE__
    auto bytes = CFDataCreate(nullptr, data.data(), data.size());
    if (!bytes) throw std::bad_alloc();
    auto source = CGImageSourceCreateWithData(bytes, nullptr);
    CFRelease(bytes);
    if (!source) throw std::runtime_error("invalid PNG source");
    auto cg = CGImageSourceCreateImageAtIndex(source, 0, nullptr);
    CFRelease(source);
    if (!cg) throw std::runtime_error("PNG decode");
    image->native.reset(cg, [](void *p){ CGImageRelease(static_cast<CGImageRef>(p)); });
#endif
    return image;
}

struct CWScene {
    std::map<std::string, std::string, std::less<>> assets;
    size_t bytes = 0;
    bool custom_dial = false;
    std::string error;
    std::unique_ptr<host::Runtime> vm;
    std::string read(std::string_view name) {
        auto i = assets.find(name);
        if (i == assets.end()) throw std::runtime_error("missing resource: " + std::string(name));
        return i->second;
    }
    template<class F> int run(F f) noexcept {
        try { return f(); }
        catch (const std::exception &e) { try { error = e.what(); } catch (...) {} }
        catch (...) {}
        vm.reset();
        return -1;
    }
};

CWScene *cw_scene_create() {
    try { return new CWScene; } catch (...) { return nullptr; }
}
void cw_scene_free(CWScene *s) { delete s; }
const char *cw_scene_error(CWScene *s) { return s ? s->error.c_str() : ""; }
int cw_scene_add(CWScene *s, const char *name, const uint8_t *bytes, size_t size) {
    if (!s || !name || !bytes || !size || s->vm || size > 4194304 || s->assets.size() >= 4096 ||
        s->bytes + size > 48000000) return -1;
    return s->run([&]{
        std::string path(name);
        if (!(path.ends_with(".lua") || path.ends_with(".png")) || path.size() > 1024 ||
            path.starts_with("/") || path.find("..") != path.npos || path.find('\\') != path.npos)
            return -1;
        if (!s->assets.emplace(path, std::string(reinterpret_cast<const char*>(bytes), size)).second)
            return -1;
        s->bytes += size;
        return 1;
    });
}

int cw_scene_start(CWScene *s, const char *display, const char *layout, const char *palette, int dark) {
    return cw_scene_start_scaled(s, display, layout, palette, dark, 300, 186);
}

int cw_scene_start_scaled(CWScene *s, const char *display, const char *layout, const char *palette,
                          int dark, int speed_max_kmh, int speed_max_mph) {
    if (!s || !display || !layout || !palette || s->vm ||
        speed_max_kmh < 1 || speed_max_kmh > 300 || speed_max_mph < 1 || speed_max_mph > 186) return -1;
    return s->run([&]{
        host::Limits limits;
        limits.startup_ms = 5000;
        limits.frame_ms = 100;
        s->vm = std::make_unique<host::Runtime>([s](std::string_view path){return s->read(path);},
            host::Display{display, 1920, 720, 1./30, speed_max_kmh, speed_max_mph}, limits);
        auto &vm = *s->vm;
        vm.select_startup_layout(layout);
        vm.set_appearance(palette, dark);
        vm.bind_verification_reporter([](auto const&){});
#ifdef CW_SCENE_TRACE
        vm.bind_log_sink([](int, std::string_view tag, std::string_view text) {
            fprintf(stderr, "%s %s\n", std::string(tag).c_str(), std::string(text).c_str());
        });
#endif
        vm.set_foregrounded(true);
        vm.evaluate(s->read("main.lua"), "@main.lua");
        vm.start_tasks(0);
        return 1;
    });
}

static int visible(const g::Layer& l, int depth) {
    if (depth > 96 || l.hidden || l.opacity <= .001) return 0;
    int n = l.image || l.path || !l.stops.empty() || l.background.a > 0 ? 1 : 0;
#ifdef CW_SCENE_TRACE
    if (n) fprintf(stderr, "paint %d %s %d %.0f %.0f %.0f %.0f %.2f %d %d %.2f %.2f\n", depth, l.name.c_str(), int(l.kind), l.position.x, l.position.y, l.bounds.size.width, l.bounds.size.height, l.opacity, int(l.blend), bool(l.mask), l.stroke_start,l.stroke_end);
#endif
    for (auto& child : l.children) n += visible(*child, depth+1);
    return n;
}
int cw_scene_tick(CWScene *s, double seconds, double kmh, double charge) {
    return cw_scene_tick_dial(s, seconds, kmh, charge, 0, 0, -1);
}

int cw_scene_tick_dial(CWScene *s, double seconds, double kmh, double charge,
                       double maximum, double fraction, double power_fraction) {
    return cw_scene_tick_instruments(s, seconds, kmh, charge, maximum, fraction, power_fraction,
                                     -1, -273.15, -273.15);
}

int cw_scene_tick_instruments(struct CWScene *s, double seconds, double kmh, double charge,
                              double maximum, double fraction, double power_fraction,
                              double range_km, double temperature, double outside) {
    if (!s || !s->vm || !std::isfinite(seconds) || !std::isfinite(maximum) || maximum < 0 ||
        !std::isfinite(fraction) || fraction < 0 || fraction > 1 ||
        !std::isfinite(power_fraction) || (power_fraction < 0 && power_fraction != -1) ||
        power_fraction > 1) return -1;
    return s->run([&]{
        s->custom_dial = maximum > 0;
        s->vm->set_readings(kmh, charge, maximum, fraction, power_fraction, range_km, temperature, outside);
        s->vm->tick(seconds);
        auto root = s->vm->scene_root();
        return root ? visible(*root, 0) : 0;
    });
}


#ifdef __APPLE__
#include <algorithm>
#include <numbers>
namespace {
using namespace headunit::theme::graphics;
using Context = CGContextRef;

void fill(Context c, Color v) { CGContextSetRGBFillColor(c,v.r,v.g,v.b,v.a); }
void stroke(Context c, Color v) { CGContextSetRGBStrokeColor(c,v.r,v.g,v.b,v.a); }
void boxPath(Context c, CGRect r, double radius) {
    radius = std::min({radius, r.size.width/2, r.size.height/2});
    if (radius <= 0) { CGContextAddRect(c, r); return; }
    auto p = CGPathCreateWithRoundedRect(r, radius, radius, nullptr);
    CGContextAddPath(c,p);
    CGPathRelease(p);
}

// Arc gauges use a trimmed stroke. Preserve exact Beziers for untrimmed artwork.
void path(Context c, const Path& p, double begin = 0, double end = 1) {
    constexpr double tau = 2 * std::numbers::pi;
    bool trim = begin > 0 || end < 1;
    g::Point last{};
    for (auto& s : p.segments) {
        auto a = s.p, b = s.c1, d = s.c2;
        switch (s.type) {
        case SegmentType::move:
            CGContextMoveToPoint(c,a.x,a.y);
            break;
        case SegmentType::line:
            if (trim) {
                CGContextMoveToPoint(c,last.x+(a.x-last.x)*begin,last.y+(a.y-last.y)*begin);
                CGContextAddLineToPoint(c,last.x+(a.x-last.x)*end,last.y+(a.y-last.y)*end);
            } else CGContextAddLineToPoint(c,a.x,a.y);
            break;
        case SegmentType::quad: CGContextAddQuadCurveToPoint(c,b.x,b.y,a.x,a.y); break;
        case SegmentType::cubic: CGContextAddCurveToPoint(c,b.x,b.y,d.x,d.y,a.x,a.y); break;
        case SegmentType::ellipse:
            if (trim && b.x > 0 && b.y > 0) {
                CGContextSaveGState(c);
                CGContextTranslateCTM(c,a.x+b.x/2,a.y+b.y/2);
                CGContextScaleCTM(c,b.x/2,b.y/2);
                CGContextAddArc(c,0,0,1,tau*begin,tau*end,0);
                CGContextRestoreGState(c);
            } else CGContextAddEllipseInRect(c,CGRectMake(a.x,a.y,b.x,b.y));
            break;
        case SegmentType::arc: {
            double span = s.end-s.start;
            if (s.clockwise && span < 0) span += tau;
            if (!s.clockwise && span > 0) span -= tau;
            double start = s.start+begin*span;
            if (trim) CGContextMoveToPoint(c,a.x+s.radius*cos(start),a.y+s.radius*sin(start));
            CGContextAddArc(c,a.x,a.y,s.radius,start,s.start+end*span,!s.clockwise);
            break;
        }
        case SegmentType::close: if (!trim) CGContextClosePath(c); break;
        }
        last = a;
    }
}

void gradient(Context c, const Layer& l, CGRect r) {
    auto point = [&](g::Point p){ return CGPointMake(r.origin.x+r.size.width*p.x,r.origin.y+r.size.height*p.y); };
    auto a = point(l.gradient_start), b = point(l.gradient_end);
    CGContextSaveGState(c);
    boxPath(c,r,l.corner_radius);
    CGContextClip(c);
    if (l.gradient_kind == GradientKind::conical) {
        double angle = atan2(b.y-a.y,b.x-a.x);
        double radius = hypot(r.size.width,r.size.height) * 2;
        constexpr int count = 720;
        // DP conical stops run counterclockwise from the gradient's end
        // point. In the y-down scene the angle must decrease, so both the
        // highlight and its tick mask trail the reading toward zero.
        constexpr double step = -2 * std::numbers::pi / count;
        CGContextSetShouldAntialias(c, false);
        for (int i=0; i<count; ++i) {
            double u = (i+.5)/count;
            auto hi = std::lower_bound(l.stops.begin(),l.stops.end(),u,
                [](const Stop& s,double t){return s.location < t;});
            if (hi == l.stops.end()) --hi;
            auto lo = hi == l.stops.begin() ? hi : hi-1;
            double f = hi->location > lo->location ? (u-lo->location)/(hi->location-lo->location) : 0;
            f = std::clamp(f,0.,1.);
            auto x=lo->color,y=hi->color;
            fill(c,{x.r+(y.r-x.r)*f,x.g+(y.g-x.g)*f,x.b+(y.b-x.b)*f,x.a+(y.a-x.a)*f});
            double t=angle+i*step;
            CGContextMoveToPoint(c,a.x,a.y);
            CGContextAddLineToPoint(c,a.x+radius*cos(t),a.y+radius*sin(t));
            CGContextAddLineToPoint(c,a.x+radius*cos(t+step),a.y+radius*sin(t+step));
            CGContextFillPath(c);
        }
    } else {
        std::vector<CGFloat> colors, locations;
        for (auto& s:l.stops) {
            auto v=s.color;
            colors.insert(colors.end(),{v.r,v.g,v.b,v.a});
            locations.push_back(s.location);
        }
        auto space=CGColorSpaceCreateDeviceRGB();
        auto grad=CGGradientCreateWithColorComponents(space,colors.data(),locations.data(),locations.size());
        CGColorSpaceRelease(space);
        if (grad) {
            auto options = static_cast<CGGradientDrawingOptions>(kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            if (l.gradient_kind == GradientKind::linear) CGContextDrawLinearGradient(c,grad,a,b,options);
            else CGContextDrawRadialGradient(c,grad,a,0,a,hypot(b.x-a.x,b.y-a.y),options);
            CGGradientRelease(grad);
        }
    }
    CGContextRestoreGState(c);
}

CGBlendMode blendMode(Blend b) {
    static constexpr CGBlendMode modes[] = {
        kCGBlendModeNormal, kCGBlendModeCopy, kCGBlendModeClear, kCGBlendModeSourceIn,
        kCGBlendModeSourceOut, kCGBlendModeSourceAtop, kCGBlendModeDestinationOver,
        kCGBlendModeDestinationIn, kCGBlendModeDestinationOut, kCGBlendModeDestinationAtop,
        kCGBlendModePlusLighter, kCGBlendModeXOR, kCGBlendModeScreen, kCGBlendModeExclusion,
        kCGBlendModeLighten, kCGBlendModeDarken, kCGBlendModeDifference, kCGBlendModeDifference,
        kCGBlendModeDestinationIn
    };
    return modes[static_cast<unsigned>(b)];
}

void paint(Context c, const Layer& l, int depth, int& count, bool customDial) {
    if (depth > 64 || ++count > 4096) throw std::runtime_error("scene too complex");
    if (l.hidden || l.opacity <= .001) return;
    auto t=l.local_transform();
    if (std::abs(t.a*t.d-t.b*t.c)<1e-12) return;
    auto r=CGRectMake(l.bounds.origin.x,l.bounds.origin.y,l.bounds.size.width,l.bounds.size.height);
    CGContextSaveGState(c);
    CGContextConcatCTM(c,CGAffineTransformMake(t.a,t.b,t.c,t.d,t.tx,t.ty));
    CGContextSetShouldAntialias(c,l.antialiased);
    if (l.clip) { boxPath(c,r,l.corner_radius); CGContextClip(c); }
    CGContextSetBlendMode(c,blendMode(l.blend));
    CGContextSetAlpha(c,l.opacity);
    bool group = l.mask || l.opacity < 1 || l.blend != Blend::source_over;
    if (group) CGContextBeginTransparencyLayer(c,nullptr);
    // The fullscreen backing color belongs below the phone's remote map.
    if (l.background.a > 0 && !(depth <= 2 && r.size.width >= 1920 && r.size.height >= 720)) {
        fill(c,l.background);
        boxPath(c,r,l.corner_radius);
        CGContextFillPath(c);
    }
    if (l.path) {
        if (l.fill.a > 0) {
            fill(c,l.fill);
            path(c,*l.path);
            if (l.fill_rule == FillRule::evenodd) CGContextEOFillPath(c); else CGContextFillPath(c);
        }
        if (l.stroke.a > 0 && l.stroke_end > l.stroke_start && l.line_width > 0) {
            stroke(c,l.stroke);
            CGContextSetLineWidth(c,l.line_width);
            CGContextSetLineCap(c,static_cast<CGLineCap>(l.cap));
            CGContextSetLineJoin(c,static_cast<CGLineJoin>(l.join));
            path(c,*l.path,l.stroke_start,l.stroke_end);
            CGContextStrokePath(c);
        }
    }
    if (!l.stops.empty()) gradient(c,l,r);
    if (l.image && l.image->native && !CGRectIsEmpty(r) &&
        !(customDial && l.image->dial_art == Image::DialArt::rpmOnly)) {
        auto image = static_cast<CGImageRef>(l.image->native.get());
        CGContextSaveGState(c);
        // The classic 600×600 ornament includes the printed RPM unit at
        // lower left. Exclude only that gap in the ring, before the image flip.
        if (customDial && l.image->dial_art == Image::DialArt::ringWithRPM &&
            l.image->width == 600 && l.image->height == 600) {
            auto x = CGRectGetMinX(r), y = CGRectGetMinY(r);
            auto w = CGRectGetWidth(r), h = CGRectGetHeight(r);
            const CGRect keep[] = {CGRectMake(x,y,w,h*414/600),
                                   CGRectMake(x+w*104/600,y,w*496/600,h)};
            CGContextClipToRects(c,keep,2);
        }
        CGContextTranslateCTM(c,0,CGRectGetMinY(r)+CGRectGetMaxY(r));
        CGContextScaleCTM(c,1,-1);
        if (l.tint.r == 1 && l.tint.g == 1 && l.tint.b == 1 && l.tint.a == 1)
            CGContextDrawImage(c,r,image);
        else {
            CGContextClipToMask(c,r,image);
            fill(c,l.tint);
            CGContextFillRect(c,r);
        }
        CGContextRestoreGState(c);
    }
    for (auto& child:l.children) paint(c,*child,depth+1,count,customDial);
    if (l.border_width > 0 && l.border.a > 0) {
        stroke(c,l.border);
        CGContextSetLineWidth(c,l.border_width);
        boxPath(c,CGRectInset(r,l.border_width/2,l.border_width/2),l.corner_radius);
        CGContextStrokePath(c);
    }
    if (l.mask) {
        CGContextSetBlendMode(c,kCGBlendModeDestinationIn);
        CGContextBeginTransparencyLayer(c,nullptr);
        paint(c,*l.mask,depth+1,count,customDial);
        CGContextEndTransparencyLayer(c);
    }
    if (group) CGContextEndTransparencyLayer(c);
    CGContextRestoreGState(c);
}
}
#endif

int cw_scene_draw(CWScene *s, void *context) {
#ifdef __APPLE__
    if (!s || !s->vm || !context) return -1;
    return s->run([&]{
        auto root=s->vm->scene_root();
        if (!root) return 0;
        int count=0;
        paint(static_cast<CGContextRef>(context),*root,0,count,s->custom_dial);
        return count;
    });
#else
    return -1;
#endif
}
