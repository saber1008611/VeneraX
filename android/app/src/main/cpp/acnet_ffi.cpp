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

#include <atomic>
#include <chrono>
#include <cmath>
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
/// out_width/out_height. max_out_width caps the result (0 = no cap): when the
/// 2x result would be wider, the *input* is scaled down first so no pixels are
/// inferred only to be thrown away.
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

  // Decide the working size: the model is fixed at 2x, so the only lever for a
  // capped output is the input size.
  int work_width = width;
  int work_height = height;
  if (max_out_width > 0 && max_out_width < width * 2) {
    const double factor = max_out_width / (double)(width * 2);
    work_width = (int)std::lround(width * factor);
    work_height = (int)std::lround(height * factor);
    if (work_width < 1) work_width = 1;
    if (work_height < 1) work_height = 1;
  }

  std::vector<unsigned char> scaled;
  const unsigned char* work_pixels = in;
  if (work_width != width || work_height != height) {
    ncnn::Mat src = ncnn::Mat::from_pixels(in, ncnn::Mat::PIXEL_RGBA, width,
                                           height);
    ncnn::Mat dst;
    ncnn::resize_bicubic(src, dst, work_width, work_height);
    if (dst.empty()) return -3;
    scaled.resize((size_t)work_width * work_height * 4);
    dst.to_pixels(scaled.data(), ncnn::Mat::PIXEL_RGBA);
    work_pixels = scaled.data();
  }

  const int out_w = work_width * g_waifu2x->scale;
  const int out_h = work_height * g_waifu2x->scale;
  if (out_width != nullptr) *out_width = out_w;
  if (out_height != nullptr) *out_height = out_h;
  if (out_stride < out_w * 4) return -4;

  bool input_has_alpha = false;
  for (int i = 0; i < work_width * work_height; i++) {
    if (work_pixels[(size_t)i * 4 + 3] != 255) {
      input_has_alpha = true;
      break;
    }
  }

  int ret = -1;
  if (!g_abort.load() && g_waifu2x->has_gpu_pipeline()) {
    ncnn::Mat packed(work_width, work_height, (size_t)4u, 1);
    if (packed.empty()) return -5;
    memcpy(packed.data, work_pixels, (size_t)work_width * work_height * 4);
    ret = g_waifu2x->process_gpu(packed, out, out_stride, input_has_alpha,
                                 &g_progress);
  }
  if (ret != 0 && !g_abort.load()) {
    LOGI("fused Vulkan path unavailable (ret=%d), using staged CPU path", ret);
    ncnn::Mat planar = ncnn::Mat::from_pixels(work_pixels, ncnn::Mat::PIXEL_RGBA,
                                              work_width, work_height);
    ret = g_waifu2x->process(planar, out, out_stride, input_has_alpha, lock,
                             &g_progress);
  }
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
