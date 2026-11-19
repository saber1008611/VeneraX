// C ABI around the ncnn/Vulkan Anime4K ACNet upscaler.
//
// Ported from mihon-webdav (Apache-2.0): waifu2x.cpp / waifu2x.h /
// periodic_texture_guard.h / shaders.h and the fused .comp shaders are copied
// from that project; this file replaces its JNI bridge with a plain C ABI so
// the Flutter side can call it through dart:ffi instead of a platform channel.
//
// Only the luma (single-channel) ACNet path is wired up here: VeneraX ships a
// single model, so the 3-channel waifu2x variants and anime4k.cpp are not
// needed.
//
// Layout of the exported surface, all entry points are "last call wins" for
// configuration and serialized by an internal mutex for processing:
//
//   venera_acnet_init(param, bin, precision, fp16, tilesize, continuous)
//   venera_acnet_set_ui_busy(int)            // 1 while the reader is scrolling
//   venera_acnet_get_ui_busy()               // the worker polls this
//   venera_acnet_set_last_interaction(ms)    // steady_clock ms of last touch
//   venera_acnet_abort(int)                  // 1 to stop the current pass
//   venera_acnet_progress()                  // 0..100 of the current pass
//   venera_acnet_process(...)                // RGBA in -> RGBA out
//   venera_acnet_destroy()

#include <android/log.h>
#include <dlfcn.h>
#include <sys/system_properties.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#include "waifu2x.h"

#define LOG_TAG "VeneraAcnet"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace {

Waifu2x* g_waifu2x = nullptr;

// Serializes init/destroy against a running process(), mirroring the JNI
// bridge. process() holds it for the whole pass, so a second caller blocks
// instead of corrupting the GPU pipeline.
std::mutex g_lock;

std::atomic<int> g_progress{0};
std::atomic<int> g_ui_busy{0};
std::atomic<bool> g_abort{false};
std::atomic<long long> g_last_interaction{0};

// Source-pixel budget for the full-resolution 2x pass. Above it the source is
// area-downscaled first so the temporary 2x image stays bounded. Overridable
// for testing: `setprop debug.acnet.fullres_budget <pixels>`.
int64_t fullres_pixel_budget() {
  char value[PROP_VALUE_MAX] = {};
  if (__system_property_get("debug.acnet.fullres_budget", value) > 0) {
    const long long parsed = std::strtoll(value, nullptr, 10);
    if (parsed > 0) return parsed;
  }
  return 8000000;
}

void disable_llvm_openmp_affinity() {
  // The prebuilt ncnn statically links LLVM OpenMP, whose affinity probing
  // aborts the process on some vendor kernels the first time a CPU resize
  // runs. The GPU path does not use host-thread affinity, so disabling it is
  // free. Resolved through dlsym because the symbol only exists when the
  // runtime is actually linked in.
  setenv("KMP_AFFINITY", "disabled", 1);
  setenv("OMP_PROC_BIND", "false", 1);
  unsetenv("OMP_PLACES");
  void* sym = dlsym(RTLD_DEFAULT, "kmp_set_defaults");
  if (sym != nullptr) {
    reinterpret_cast<void (*)(const char*)>(sym)("KMP_AFFINITY=disabled");
  }
}

__attribute__((constructor)) void venera_acnet_env_guard() {
  disable_llvm_openmp_affinity();
}

// Area-averaging downscale. The bicubic resize in ncnn keeps a fixed four-tap
// support when shrinking, so halftone dots fold into a low-frequency beat
// pattern before the 2x model sees them.
void resize_area_rgba(const unsigned char* src, int src_width, int src_height,
                      unsigned char* dst, int dst_width, int dst_height) {
  std::vector<std::vector<float>> x_weights(dst_width);
  std::vector<int> x_begin(dst_width);
  const double scale_x = src_width / static_cast<double>(dst_width);
  for (int dx = 0; dx < dst_width; ++dx) {
    const double start = dx * scale_x;
    const double end = (dx + 1) * scale_x;
    const int first = std::max(0, static_cast<int>(std::floor(start)));
    const int last = std::min(src_width, static_cast<int>(std::ceil(end)));
    x_begin[dx] = first;
    x_weights[dx].resize(last - first);
    for (int sx = first; sx < last; ++sx) {
      const double overlap =
          std::min(end, sx + 1.0) - std::max(start, static_cast<double>(sx));
      x_weights[dx][sx - first] = static_cast<float>(overlap / scale_x);
    }
  }

  const double scale_y = src_height / static_cast<double>(dst_height);
  for (int dy = 0; dy < dst_height; ++dy) {
    const double start_y = dy * scale_y;
    const double end_y = (dy + 1) * scale_y;
    const int first_y = std::max(0, static_cast<int>(std::floor(start_y)));
    const int last_y = std::min(src_height, static_cast<int>(std::ceil(end_y)));
    unsigned char* dst_row = dst + static_cast<size_t>(dy) * dst_width * 4;
    for (int dx = 0; dx < dst_width; ++dx) {
      float sum[4] = {0.0f, 0.0f, 0.0f, 0.0f};
      const float* wx = x_weights[dx].data();
      for (int sy = first_y; sy < last_y; ++sy) {
        const float wy = static_cast<float>(
            (std::min(end_y, sy + 1.0) -
             std::max(start_y, static_cast<double>(sy))) /
            scale_y);
        const unsigned char* src_row =
            src + static_cast<size_t>(sy) * src_width * 4 + x_begin[dx] * 4;
        for (int i = 0; i < static_cast<int>(x_weights[dx].size()); ++i) {
          const float weight = wy * wx[i];
          sum[0] += src_row[i * 4] * weight;
          sum[1] += src_row[i * 4 + 1] * weight;
          sum[2] += src_row[i * 4 + 2] * weight;
          sum[3] += src_row[i * 4 + 3] * weight;
        }
      }
      for (int c = 0; c < 4; ++c) {
        dst_row[dx * 4 + c] = static_cast<unsigned char>(
            std::clamp(sum[c] + 0.5f, 0.0f, 255.0f));
      }
    }
  }
}

}  // namespace

extern "C" {

/// Loads the ACNet param/bin pair. Returns 0 on success.
int venera_acnet_init(const char* param_path, const char* bin_path,
                      int precision_mode, int fp16_arithmetic, int tilesize,
                      int continuous_mode) {
  if (param_path == nullptr || bin_path == nullptr) return -1;
  g_abort.store(true);
  std::lock_guard<std::mutex> lock(g_lock);
  g_abort.store(false);

  ncnn::create_gpu_instance();

  delete g_waifu2x;
  g_waifu2x = new Waifu2x(/*gpuid=*/0, /*tta_mode=*/false, /*num_threads=*/0,
                          precision_mode, fp16_arithmetic != 0);
  g_waifu2x->luma_model = true;
  // Keep the source colours untouched: forcing grayscale neutralizes warm
  // black-and-white scans into cold gray, which is a visible change.
  g_waifu2x->disable_grayscale_check = true;
  // The halftone guard reroutes pages to the slow staged path; mihon-webdav
  // turned it off because it hurt scrolling.
  g_waifu2x->enable_periodic_texture_guard = false;
  g_waifu2x->noise = 0;
  g_waifu2x->scale = 2;  // model structure is fixed at 2x
  g_waifu2x->continuous_mode = continuous_mode != 0;
  g_waifu2x->progress_ptr = &g_progress;
  g_waifu2x->ui_busy_ptr = &g_ui_busy;
  g_waifu2x->should_abort_ptr = &g_abort;
  g_waifu2x->last_interaction_ms.store(g_last_interaction.load());
  if (tilesize > 0) g_waifu2x->set_tilesize(tilesize);
  g_progress.store(0);

  const int ret = g_waifu2x->load(param_path, bin_path);
  LOGI("init param=%s bin=%s tilesize=%d gpu_pipeline=%d ret=%d", param_path,
       bin_path, g_waifu2x->tilesize,
       g_waifu2x->has_gpu_pipeline() ? 1 : 0, ret);
  if (ret != 0) {
    delete g_waifu2x;
    g_waifu2x = nullptr;
  }
  return ret;
}

int venera_acnet_ready() { return g_waifu2x != nullptr ? 1 : 0; }

int venera_acnet_has_gpu_pipeline() {
  return (g_waifu2x != nullptr && g_waifu2x->has_gpu_pipeline()) ? 1 : 0;
}

void venera_acnet_set_ui_busy(int busy) { g_ui_busy.store(busy != 0 ? 1 : 0); }

// Read back the flag from any isolate: the worker uses it to stop between
// phases (decode / inference / encode) instead of only between pages.
int venera_acnet_get_ui_busy(void) { return g_ui_busy.load(); }

void venera_acnet_set_last_interaction(long long millis) {
  g_last_interaction.store(millis);
  if (g_waifu2x != nullptr) g_waifu2x->last_interaction_ms.store(millis);
}

void venera_acnet_set_continuous(int on) {
  if (g_waifu2x != nullptr) g_waifu2x->continuous_mode = on != 0;
}

void venera_acnet_set_tilesize(int requested) {
  if (g_waifu2x != nullptr && requested > 0) g_waifu2x->set_tilesize(requested);
}

int venera_acnet_tilesize() {
  return g_waifu2x != nullptr ? g_waifu2x->tilesize : 0;
}

void venera_acnet_abort(int on) { g_abort.store(on != 0); }

void venera_acnet_set_page_token(long long token) { set_page_texture_token(token); }

int venera_acnet_progress() { return g_progress.load(); }

/// Upscales `in` (packed RGBA, width*height*4 bytes) into `out`, which must hold
/// at least out_stride * out_height bytes for the size reported back through
/// out_width/out_height. max_out_width caps the result (0 = no cap): inference
/// always runs at the source resolution, then the 2x result is area-downscaled
/// so halftone dots never sit at the model input's Nyquist limit.
///
/// Returns 0 on success, negative on failure/abort.
int venera_acnet_process(const unsigned char* in, int width, int height,
                         unsigned char* out, int out_stride, int max_out_width,
                         int* out_width, int* out_height) {
  if (g_waifu2x == nullptr || in == nullptr || out == nullptr || width <= 0 ||
      height <= 0) {
    return -1;
  }

  std::unique_lock<std::mutex> lock(g_lock);
  if (g_abort.load()) return -2;
  g_progress.store(0);

  const int scale = g_waifu2x->scale;
  const int full_model_w = width * scale;
  const int full_model_h = height * scale;
  int final_w = full_model_w;
  int final_h = full_model_h;
  if (max_out_width > 0 && max_out_width < full_model_w) {
    final_w = max_out_width;
    final_h = (int)std::lround(height * final_w / static_cast<double>(width));
    if (final_h < 1) final_h = 1;
  }

  // The full-resolution pass keeps the whole 2x image in a temporary buffer
  // before area-downscaling it to final_w/final_h. That buffer, the packed
  // input and the Vulkan output all scale with the source pixels, so a 12 MP
  // page would need ~190 MB of GPU memory plus ~190 MB of CPU scratch. Above
  // this budget the source is area-downscaled first (still anti-aliased, which
  // is what keeps halftone dots from folding). The cap is far below 2x the
  // reduced width, so the reported output size does not change.
  const int64_t full_res_pixel_budget = fullres_pixel_budget();
  int model_width = width;
  int model_height = height;
  std::vector<unsigned char> downscaled_in;
  const unsigned char* model_pixels = in;
  if (final_w < full_model_w &&
      (int64_t)width * height > full_res_pixel_budget) {
    const double ratio = std::sqrt(
        full_res_pixel_budget / static_cast<double>((int64_t)width * height));
    int sw = std::max(1, (int)std::lround(width * ratio));
    int sh = std::max(1, (int)std::lround(height * ratio));
    const int min_w = (final_w + 1) / 2;
    if (sw < min_w) {
      sh = std::max(1, (int)std::lround(sh * static_cast<double>(min_w) / sw));
      sw = min_w;
    }
    downscaled_in.resize((size_t)sw * sh * 4);
    resize_area_rgba(in, width, height, downscaled_in.data(), sw, sh);
    model_pixels = downscaled_in.data();
    model_width = sw;
    model_height = sh;
    LOGI("source %dx%d over budget, inferring at %dx%d", width, height, sw, sh);
  }
  const int model_w = model_width * scale;
  const int model_h = model_height * scale;
  if (out_width != nullptr) *out_width = final_w;
  if (out_height != nullptr) *out_height = final_h;
  if (out_stride < final_w * 4) return -4;

  bool input_has_alpha = false;
  for (int i = 0; i < width * height; i++) {
    if (in[(size_t)i * 4 + 3] != 255) {
      input_has_alpha = true;
      break;
    }
  }

  std::vector<unsigned char> full;
  unsigned char* model_out = out;
  int model_stride = out_stride;
  if (final_w != model_w || final_h != model_h) {
    full.resize((size_t)model_w * model_h * 4);
    model_out = full.data();
    model_stride = model_w * 4;
  }

  int ret = -1;
  if (!g_abort.load() && g_waifu2x->has_gpu_pipeline()) {
    ncnn::Mat packed(model_width, model_height, (size_t)4u, 1);
    if (packed.empty()) return -5;
    memcpy(packed.data, model_pixels, (size_t)model_width * model_height * 4);
    ret = g_waifu2x->process_gpu(packed, model_out, model_stride,
                                 input_has_alpha, &g_progress);
  }
  if (ret != 0 && !g_abort.load()) {
    LOGI("fused Vulkan path unavailable (ret=%d), using staged CPU path", ret);
    ncnn::Mat planar = ncnn::Mat::from_pixels(model_pixels,
                                              ncnn::Mat::PIXEL_RGBA,
                                              model_width, model_height);
    ret = g_waifu2x->process(planar, model_out, model_stride, input_has_alpha,
                             lock, &g_progress);
  }
  if (ret == 0 && model_out != out) {
    resize_area_rgba(model_out, model_w, model_h, out, final_w, final_h);
  }
  // The Dart worker treats -2 as the normal preemption path. Returning -1
  // made it log "Worker failed" and restart the native worker after every
  // abort, throwing away the queue and the warmed-up Vulkan state.
  if (g_abort.load()) return -2;
  return ret;
}

// Marks "the user is interacting right now" using the native steady clock.
// Dart cannot read that clock, and passing epoch millis would make the window
// comparison meaningless, so the timestamp is taken here.
void venera_acnet_touch(void) {
  const auto now = std::chrono::duration_cast<std::chrono::milliseconds>(
                       std::chrono::steady_clock::now().time_since_epoch())
                       .count();
  g_last_interaction.store(now);
  if (g_waifu2x != nullptr) g_waifu2x->last_interaction_ms.store(now);
}

// Sleep between fused batches without shrinking the batch (unlike
// tile_sleep_ms, which forces a batch of one). Used to hand the GPU back to
// the compositor between dispatches.
void venera_acnet_set_cool_sleep_ms(int ms) {
  if (g_waifu2x != nullptr) g_waifu2x->cool_sleep_ms = ms < 0 ? 0 : ms;
}

void venera_acnet_destroy() {
  g_abort.store(true);
  std::lock_guard<std::mutex> lock(g_lock);
  delete g_waifu2x;
  g_waifu2x = nullptr;
  g_progress.store(0);
  g_abort.store(false);
}

}  // namespace
