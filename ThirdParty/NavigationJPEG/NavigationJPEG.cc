#include "include/NavigationJPEG.h"
#include "lib/jpegli/encode.h"
#include <algorithm>
#include <csetjmp>
#include <cstdlib>
#include <cstring>

namespace {
// Keep allocations and compressor state outside the function containing setjmp.
// libjpeg's default fatal error handler exits the process.
struct Error {
    jpeg_error_mgr base;
    std::jmp_buf jump;
};
struct Attempt {
    jpeg_compress_struct jpeg{};
    Error error{};
    unsigned char *bytes = nullptr;
    unsigned long size = 0;
    ~Attempt() {
        jpegli_destroy_compress(&jpeg);
        std::free(bytes);
    }
};

bool encode(Attempt &a, const uint8_t *rgba, int w, int h, int stride, int q,
            bool tightBudget) {
    auto *c = &a.jpeg;
    c->err = jpegli_std_error(&a.error.base);
    c->err->error_exit = [](j_common_ptr info) {
        std::longjmp(reinterpret_cast<Error *>(info->err)->jump, 1);
    };
    if (setjmp(a.error.jump)) return false;
    jpegli_create_compress(c);
    jpegli_mem_dest(c, &a.bytes, &a.size);
    c->image_width = w;
    c->image_height = h;
    c->input_components = 4;
    c->in_color_space = JCS_EXT_RGBA;
    jpegli_set_defaults(c);
    jpegli_set_progressive_level(c, 0);
    jpegli_set_quality(c, q, TRUE);
    // On small UI frames, photo-oriented adaptive quantization softens hard
    // edges. Under 0.32 bits/pixel, prioritize luma detail over chroma detail.
    jpegli_enable_adaptive_quantization(c, FALSE);
    if (tightBudget) {
        for (auto &step : c->quant_tbl_ptrs[1]->quantval) {
            step = std::min(255, step * 3 / 2);
        }
    }
    c->optimize_coding = TRUE;
    c->write_JFIF_header = TRUE;
    for (int i = 0; i < 3; ++i) {
        c->comp_info[i].h_samp_factor = c->comp_info[i].v_samp_factor = i == 0 ? 2 : 1;
    }
    jpegli_start_compress(c, TRUE);
    while (c->next_scanline < c->image_height) {
        JSAMPROW row = const_cast<JSAMPROW>(rgba + size_t(c->next_scanline) * stride);
        if (jpegli_write_scanlines(c, &row, 1) != 1) return false;
    }
    jpegli_finish_compress(c);
    return a.bytes && a.size > 0;
}
} // namespace

int cw_navigation_jpeg(const uint8_t *rgba, int width, int height, int stride,
                       int hint, int ceiling, uint8_t *output, int capacity,
                       int *quality, int *attempts) {
    if (!rgba || !output || !quality || !attempts || width < 1 || height < 1 ||
        width > 1024 || height > 1024 || stride < width * 4 ||
        capacity < 1 || capacity > 9216 || ceiling < 1 || ceiling > 100) return 0;
    const bool tightBudget = capacity * 25 < width * height;
    int low = 1, high = ceiling, best = 0;
    int q = std::clamp(hint, low, high);
    *quality = *attempts = 0;
    // Probe the neighboring quality first. Unchanged frames usually finish in two
    // passes. Then bisect the remaining range, always keeping a complete JPEG.
    while (low <= high && *attempts < 9) {
        Attempt a;
        ++*attempts;
        if (!encode(a, rgba, width, height, stride, q, tightBudget)) return 0;
        if (a.size <= static_cast<unsigned long>(capacity)) {
            best = static_cast<int>(a.size);
            std::memcpy(output, a.bytes, best);
            *quality = q;
            low = q + 1;
            q = *attempts == 1 ? low : (low + high) / 2;
        } else {
            high = q - 1;
            q = *attempts == 1 ? high : (low + high) / 2;
        }
    }
    return best;
}
