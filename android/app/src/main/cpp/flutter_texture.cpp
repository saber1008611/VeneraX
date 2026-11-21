// External-texture bridge for the reader (C2 experiment).
//
// Flutter's Impeller renderer consumes `TextureRegistry.SurfaceProducer`
// surfaces through an ImageReader backed by AHardwareBuffers, so anything we
// render into that Surface reaches the compositor with zero copies. This file
// owns the produce side: an EGL window surface on the ANativeWindow that the
// producer exposes, plus the GL state needed to draw a page into it.
//
// The Vulkan/GL interop (ACNet output -> AHardwareBuffer -> EGLImage) is the
// next milestone; for now this file can
//   * allocate the EGL surface for a producer window,
//   * draw a static test pattern into it,
//   * present an AHardwareBuffer through an EGLImage (the zero-copy path's
//     display half -- the buffer is filled by CPU here only to prove that the
//     import works; the Vulkan side will write into the same buffer later), and
//   * blit RGBA8888 bytes into it (debug fallback path).
//
// Origin: written for VeneraX. No third-party code.

#include <jni.h>

#include <android/hardware_buffer.h>
#include <android/log.h>
#include <android/native_window.h>
#include <android/native_window_jni.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <dlfcn.h>
#include <mutex>
#include <string>
#include <vector>

#define TAG "ReaderTexture"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)

namespace {

// The app is compiled for API 24 but AHardwareBuffer only exists from API 26,
// so the symbols are resolved at run time instead of linking against them.
// (Direct calls fail to compile: "'AHardwareBuffer_allocate' is unavailable:
// introduced in Android 26".)
struct AhbApi {
    int (*allocate)(const AHardwareBuffer_Desc*, AHardwareBuffer**) = nullptr;
    void (*release)(AHardwareBuffer*) = nullptr;
    void (*describe)(const AHardwareBuffer*, AHardwareBuffer_Desc*) = nullptr;
    int (*lock)(AHardwareBuffer*, uint64_t, int32_t, const void*, void**) =
        nullptr;
    int (*unlock)(AHardwareBuffer*, int32_t*) = nullptr;

    bool ok() const {
        return allocate != nullptr && release != nullptr &&
               describe != nullptr && lock != nullptr && unlock != nullptr;
    }
};

AhbApi& GetAhbApi() {
    static AhbApi api = [] {
        AhbApi loaded;
        void* lib = dlopen("libandroid.so", RTLD_NOW | RTLD_LOCAL);
        if (lib == nullptr) {
            LOGE("dlopen(libandroid.so) failed: %s", dlerror());
            return loaded;
        }
        loaded.allocate = reinterpret_cast<decltype(loaded.allocate)>(
            dlsym(lib, "AHardwareBuffer_allocate"));
        loaded.release = reinterpret_cast<decltype(loaded.release)>(
            dlsym(lib, "AHardwareBuffer_release"));
        loaded.describe = reinterpret_cast<decltype(loaded.describe)>(
            dlsym(lib, "AHardwareBuffer_describe"));
        loaded.lock = reinterpret_cast<decltype(loaded.lock)>(
            dlsym(lib, "AHardwareBuffer_lock"));
        loaded.unlock = reinterpret_cast<decltype(loaded.unlock)>(
            dlsym(lib, "AHardwareBuffer_unlock"));
        if (!loaded.ok()) {
            LOGE("AHardwareBuffer entry points missing (need API 26+)");
        }
        return loaded;
    }();
    return api;
}

struct TextureTarget {
    ANativeWindow* window = nullptr;
    EGLDisplay display = EGL_NO_DISPLAY;
    EGLConfig config = nullptr;
    EGLContext context = EGL_NO_CONTEXT;
    EGLSurface surface = EGL_NO_SURFACE;
    int width = 0;
    int height = 0;
    GLuint texture = 0;      // scratch texture for the debug blit path
    GLuint program = 0;
    GLuint vbo = 0;
    // Zero-copy path: an AHardwareBuffer sampled through an EGLImage. The
    // buffer is what the Vulkan side will eventually write into.
    AHardwareBuffer* ahb = nullptr;
    EGLImageKHR ahb_image = EGL_NO_IMAGE_KHR;
    GLuint ahb_texture = 0;
    int ahb_width = 0;
    int ahb_height = 0;
    // Set when the buffer was (re)allocated, so the GL side knows it has
    // to import it again. GL work happens only on the presenting thread.
    bool ahb_needs_import = true;
    std::mutex lock;
};

PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC fp_eglGetNativeClientBufferANDROID = nullptr;
PFNEGLCREATEIMAGEKHRPROC fp_eglCreateImageKHR = nullptr;
PFNEGLDESTROYIMAGEKHRPROC fp_eglDestroyImageKHR = nullptr;
PFNGLEGLIMAGETARGETTEXTURE2DOESPROC fp_glEGLImageTargetTexture2DOES = nullptr;

bool LoadAhbInterop() {
    if (fp_eglGetNativeClientBufferANDROID != nullptr) {
        return true;
    }
    fp_eglGetNativeClientBufferANDROID =
        reinterpret_cast<PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC>(
            eglGetProcAddress("eglGetNativeClientBufferANDROID"));
    fp_eglCreateImageKHR = reinterpret_cast<PFNEGLCREATEIMAGEKHRPROC>(
        eglGetProcAddress("eglCreateImageKHR"));
    fp_eglDestroyImageKHR = reinterpret_cast<PFNEGLDESTROYIMAGEKHRPROC>(
        eglGetProcAddress("eglDestroyImageKHR"));
    fp_glEGLImageTargetTexture2DOES =
        reinterpret_cast<PFNGLEGLIMAGETARGETTEXTURE2DOESPROC>(
            eglGetProcAddress("glEGLImageTargetTexture2DOES"));
    if (fp_eglGetNativeClientBufferANDROID == nullptr ||
        fp_eglCreateImageKHR == nullptr ||
        fp_glEGLImageTargetTexture2DOES == nullptr) {
        LOGE("AHB interop entry points missing (nativeClientBuffer=%p "
             "createImage=%p imageTargetTexture=%p)",
             reinterpret_cast<void*>(fp_eglGetNativeClientBufferANDROID),
             reinterpret_cast<void*>(fp_eglCreateImageKHR),
             reinterpret_cast<void*>(fp_glEGLImageTargetTexture2DOES));
        return false;
    }
    return true;
}

// (Re)allocates the AHardwareBuffer + EGLImage + GL texture for `width` x
// `height`. CPU write is only requested so the stand-in fill below can prove
// the import; the Vulkan writer needs GPU sampled/framebuffer usage only.
bool EnsureAhbBuffer(TextureTarget* target, int width, int height) {
    if (target->ahb != nullptr && target->ahb_width == width &&
        target->ahb_height == height) {
        return true;
    }
    if (!GetAhbApi().ok()) {
        return false;
    }
    if (target->ahb != nullptr) {
        if (target->ahb_image != EGL_NO_IMAGE_KHR && fp_eglDestroyImageKHR) {
            fp_eglDestroyImageKHR(target->display, target->ahb_image);
            target->ahb_image = EGL_NO_IMAGE_KHR;
        }
        GetAhbApi().release(target->ahb);
        target->ahb = nullptr;
    }
    AHardwareBuffer_Desc desc = {};
    desc.width = static_cast<uint32_t>(width);
    desc.height = static_cast<uint32_t>(height);
    desc.layers = 1;
    desc.format = AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM;
    desc.usage = AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE |
                 AHARDWAREBUFFER_USAGE_GPU_FRAMEBUFFER |
                 AHARDWAREBUFFER_USAGE_CPU_WRITE_OFTEN;
    const int alloc_result = GetAhbApi().allocate(&desc, &target->ahb);
    if (alloc_result != 0 || target->ahb == nullptr) {
        LOGE("AHardwareBuffer_allocate failed: %d", alloc_result);
        return false;
    }
    target->ahb_width = width;
    target->ahb_height = height;
    target->ahb_needs_import = true;
    return true;
}

// Imports the buffer as a GL texture. Must run on a thread with the target's
// EGL context current: calling this from the upscale worker deadlocked against
// venera_acnet_init and froze the reader (ANR 2026-11-17 15:21).
bool EnsureAhbGlTexture(TextureTarget* target) {
    if (target->ahb == nullptr) {
        return false;
    }
    if (!target->ahb_needs_import && target->ahb_image != EGL_NO_IMAGE_KHR &&
        target->ahb_texture != 0) {
        return true;
    }
    if (!LoadAhbInterop()) {
        return false;
    }
    if (target->ahb_image != EGL_NO_IMAGE_KHR && fp_eglDestroyImageKHR) {
        fp_eglDestroyImageKHR(target->display, target->ahb_image);
        target->ahb_image = EGL_NO_IMAGE_KHR;
    }
    EGLClientBuffer client_buffer =
        fp_eglGetNativeClientBufferANDROID(target->ahb);
    if (client_buffer == nullptr) {
        LOGE("eglGetNativeClientBufferANDROID returned null");
        return false;
    }
    const EGLint image_attrs[] = {EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE};
    target->ahb_image = fp_eglCreateImageKHR(
        target->display, EGL_NO_CONTEXT, EGL_NATIVE_BUFFER_ANDROID,
        client_buffer, image_attrs);
    if (target->ahb_image == EGL_NO_IMAGE_KHR) {
        LOGE("eglCreateImageKHR failed: 0x%x", eglGetError());
        return false;
    }
    if (target->ahb_texture == 0) {
        glGenTextures(1, &target->ahb_texture);
    }
    glBindTexture(GL_TEXTURE_2D, target->ahb_texture);
    fp_glEGLImageTargetTexture2DOES(GL_TEXTURE_2D, target->ahb_image);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glBindTexture(GL_TEXTURE_2D, 0);
    const GLenum gl_error = glGetError();
    if (gl_error != GL_NO_ERROR) {
        LOGE("glEGLImageTargetTexture2DOES failed: 0x%x", gl_error);
        return false;
    }
    target->ahb_needs_import = false;
    LOGI("AHB target %dx%d ready (texture=%u)", target->ahb_width,
         target->ahb_height, target->ahb_texture);
    return true;
}

bool EnsureAhbTarget(TextureTarget* target, int width, int height) {
    if (!EnsureAhbBuffer(target, width, height)) {
        return false;
    }
    return EnsureAhbGlTexture(target);
}

// Fills the AHardwareBuffer from the CPU with a pattern whose orientation is
// readable from a screenshot: a white band on the first 48 rows plus a
// red/green ramp, blue = 128.
bool FillAhbStandIn(TextureTarget* target) {
    if (target->ahb == nullptr || !GetAhbApi().ok()) {
        return false;
    }
    // The row stride is only known after allocation/describe; AHardwareBuffer_lock
    // itself does not report it.
    AHardwareBuffer_Desc desc = {};
    GetAhbApi().describe(target->ahb, &desc);
    const int32_t stride_bytes =
        desc.stride > 0 ? static_cast<int32_t>(desc.stride * 4) : desc.width * 4;
    void* dst = nullptr;
    const int lock_result = GetAhbApi().lock(
        target->ahb, AHARDWAREBUFFER_USAGE_CPU_WRITE_OFTEN, -1, nullptr, &dst);
    if (lock_result != 0 || dst == nullptr) {
        LOGE("AHardwareBuffer_lock failed: %d", lock_result);
        return false;
    }
    auto* base = static_cast<uint8_t*>(dst);
    const int width = target->ahb_width;
    const int height = target->ahb_height;
    for (int y = 0; y < height; ++y) {
        uint8_t* row = base + static_cast<size_t>(y) * stride_bytes;
        for (int x = 0; x < width; ++x) {
            uint8_t* pixel = row + static_cast<size_t>(x) * 4;
            if (y < 48) {
                pixel[0] = 255;
                pixel[1] = 255;
                pixel[2] = 255;
            } else {
                pixel[0] = static_cast<uint8_t>(x * 255 / width);
                pixel[1] = static_cast<uint8_t>(y * 255 / height);
                pixel[2] = 128;
            }
            pixel[3] = 255;
        }
    }
    GetAhbApi().unlock(target->ahb, nullptr);
    return true;
}

const char* kVertexShader =
    "#version 300 es\n"
    "in vec2 a_pos;\n"
    "out vec2 v_uv;\n"
    "void main() {\n"
    "  v_uv = vec2(a_pos.x * 0.5 + 0.5, 0.5 - a_pos.y * 0.5);\n"
    "  gl_Position = vec4(a_pos, 0.0, 1.0);\n"
    "}\n";

const char* kFragmentShader =
    "#version 300 es\n"
    "precision mediump float;\n"
    "uniform sampler2D u_tex;\n"
    "uniform int u_mode;\n"    // 0 = gradient test pattern, 1 = sample u_tex
    "in vec2 v_uv;\n"
    "out vec4 fragColor;\n"
    "void main() {\n"
    "  if (u_mode == 0) {\n"
    "    fragColor = vec4(1.0, 0.0, 1.0, 1.0);\n"
    "  } else {\n"
    "    fragColor = texture(u_tex, v_uv);\n"
    "  }\n"
    "}\n";

GLuint CompileShader(GLenum type, const char* source) {
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &source, nullptr);
    glCompileShader(shader);
    GLint ok = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetShaderInfoLog(shader, sizeof(log), nullptr, log);
        LOGE("shader compile failed: %s", log);
        glDeleteShader(shader);
        return 0;
    }
    return shader;
}

bool InitGlObjects(TextureTarget* target) {
    GLuint vs = CompileShader(GL_VERTEX_SHADER, kVertexShader);
    GLuint fs = CompileShader(GL_FRAGMENT_SHADER, kFragmentShader);
    if (!vs || !fs) {
        return false;
    }
    GLuint program = glCreateProgram();
    glAttachShader(program, vs);
    glAttachShader(program, fs);
    glLinkProgram(program);
    glDeleteShader(vs);
    glDeleteShader(fs);
    GLint ok = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetProgramInfoLog(program, sizeof(log), nullptr, log);
        LOGE("program link failed: %s", log);
        glDeleteProgram(program);
        return false;
    }
    target->program = program;

    // Full-screen triangle strip.
    const float verts[] = {
        -1.f, -1.f,
         1.f, -1.f,
        -1.f,  1.f,
         1.f,  1.f,
    };
    glGenBuffers(1, &target->vbo);
    glBindBuffer(GL_ARRAY_BUFFER, target->vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(verts), verts, GL_STATIC_DRAW);
    glBindBuffer(GL_ARRAY_BUFFER, 0);

    glGenTextures(1, &target->texture);
    glBindTexture(GL_TEXTURE_2D, target->texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glBindTexture(GL_TEXTURE_2D, 0);
    return true;
}

// Draws and presents one frame. `mode` 0 = test pattern, 1 = sample
// `source_texture`. Caller holds target->lock.
bool DrawFrame(TextureTarget* target, int mode, GLuint source_texture) {
    if (target->surface == EGL_NO_SURFACE) {
        return false;
    }
    if (!eglMakeCurrent(target->display, target->surface, target->surface,
                        target->context)) {
        LOGE("eglMakeCurrent failed: 0x%x", eglGetError());
        return false;
    }
    glViewport(0, 0, target->width, target->height);
    glClearColor(0.f, 0.f, 0.f, 1.f);
    glClear(GL_COLOR_BUFFER_BIT);

    glUseProgram(target->program);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, source_texture);
    glUniform1i(glGetUniformLocation(target->program, "u_tex"), 0);
    glUniform1i(glGetUniformLocation(target->program, "u_mode"), mode);

    GLint pos_loc = glGetAttribLocation(target->program, "a_pos");
    glBindBuffer(GL_ARRAY_BUFFER, target->vbo);
    glEnableVertexAttribArray(pos_loc);
    glVertexAttribPointer(pos_loc, 2, GL_FLOAT, GL_FALSE, 0, nullptr);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    glDisableVertexAttribArray(pos_loc);
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    glBindTexture(GL_TEXTURE_2D, 0);
    glUseProgram(0);

    if (!eglSwapBuffers(target->display, target->surface)) {
        LOGE("eglSwapBuffers failed: 0x%x", eglGetError());
        return false;
    }
    return true;
}

}  // namespace

extern "C" {

// Creates the EGL surface for a producer Surface. Returns 0 on failure.
JNIEXPORT jlong JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativeCreate(JNIEnv* env,
                                                        jclass /*clazz*/,
                                                        jobject surface,
                                                        jint width,
                                                        jint height) {
    if (surface == nullptr || width <= 0 || height <= 0) {
        return 0;
    }
    auto* target = new TextureTarget();
    target->window = ANativeWindow_fromSurface(env, surface);
    if (target->window == nullptr) {
        LOGE("ANativeWindow_fromSurface returned null");
        delete target;
        return 0;
    }
    target->width = width;
    target->height = height;

    target->display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (target->display == EGL_NO_DISPLAY ||
        !eglInitialize(target->display, nullptr, nullptr)) {
        LOGE("eglInitialize failed: 0x%x", eglGetError());
        delete target;
        return 0;
    }
    const EGLint config_attrs[] = {
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RED_SIZE, 8,
        EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8,
        EGL_ALPHA_SIZE, 8,
        EGL_NONE,
    };
    EGLint num_configs = 0;
    if (!eglChooseConfig(target->display, config_attrs, &target->config, 1,
                         &num_configs) ||
        num_configs < 1) {
        LOGE("eglChooseConfig failed: 0x%x", eglGetError());
        delete target;
        return 0;
    }
    const EGLint context_attrs[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    target->context = eglCreateContext(target->display, target->config,
                                       EGL_NO_CONTEXT, context_attrs);
    if (target->context == EGL_NO_CONTEXT) {
        LOGE("eglCreateContext failed: 0x%x", eglGetError());
        delete target;
        return 0;
    }
    target->surface = eglCreateWindowSurface(target->display, target->config,
                                             target->window, nullptr);
    if (target->surface == EGL_NO_SURFACE) {
        LOGE("eglCreateWindowSurface failed: 0x%x", eglGetError());
        delete target;
        return 0;
    }
    if (!eglMakeCurrent(target->display, target->surface, target->surface,
                        target->context)) {
        LOGE("initial eglMakeCurrent failed: 0x%x", eglGetError());
        delete target;
        return 0;
    }
    if (!InitGlObjects(target)) {
        LOGE("InitGlObjects failed");
        delete target;
        return 0;
    }
    LOGI("created target %dx%d", width, height);
    return reinterpret_cast<jlong>(target);
}

JNIEXPORT jboolean JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativeDrawTest(JNIEnv* /*env*/,
                                                          jclass /*clazz*/,
                                                          jlong handle) {
    auto* target = reinterpret_cast<TextureTarget*>(handle);
    if (target == nullptr) {
        return JNI_FALSE;
    }
    std::lock_guard<std::mutex> guard(target->lock);
    return DrawFrame(target, 0, target->texture) ? JNI_TRUE : JNI_FALSE;
}

// Makes sure the AHardwareBuffer for this size exists and is imported as a GL
// texture, then presents its current content. Split out from the CPU-filled
// stand-in below because the real producer (Vulkan) will write into the same
// buffer and only needs the present step.
JNIEXPORT jboolean JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePrepareAhb(JNIEnv* /*env*/,
                                                            jclass /*clazz*/,
                                                            jlong handle,
                                                            jint width,
                                                            jint height) {
    auto* target = reinterpret_cast<TextureTarget*>(handle);
    if (target == nullptr || width <= 0 || height <= 0) {
        return JNI_FALSE;
    }
    std::lock_guard<std::mutex> guard(target->lock);
    if (!eglMakeCurrent(target->display, target->surface, target->surface,
                        target->context)) {
        LOGE("eglMakeCurrent failed: 0x%x", eglGetError());
        return JNI_FALSE;
    }
    return EnsureAhbTarget(target, width, height) ? JNI_TRUE : JNI_FALSE;
}

// Presents whatever the AHardwareBuffer currently holds (zero copies on the
// GL side). No CPU fill.
JNIEXPORT jboolean JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePresentAhb(JNIEnv* /*env*/,
                                                            jclass /*clazz*/,
                                                            jlong handle) {
    auto* target = reinterpret_cast<TextureTarget*>(handle);
    if (target == nullptr) {
        return JNI_FALSE;
    }
    std::lock_guard<std::mutex> guard(target->lock);
    if (target->ahb_image == EGL_NO_IMAGE_KHR) {
        return JNI_FALSE;
    }
    return DrawFrame(target, 1, target->ahb_texture) ? JNI_TRUE : JNI_FALSE;
}

// Fills the AHardwareBuffer from the CPU with an orientation-readable pattern
// and presents it. Proves the AHB -> EGLImage -> GL -> Flutter chain without
// involving Vulkan yet.
JNIEXPORT jboolean JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativeDrawAhbStandIn(
    JNIEnv* /*env*/, jclass /*clazz*/, jlong handle, jint width, jint height) {
    auto* target = reinterpret_cast<TextureTarget*>(handle);
    if (target == nullptr || width <= 0 || height <= 0) {
        return JNI_FALSE;
    }
    std::lock_guard<std::mutex> guard(target->lock);
    if (!eglMakeCurrent(target->display, target->surface, target->surface,
                        target->context)) {
        LOGE("eglMakeCurrent failed: 0x%x", eglGetError());
        return JNI_FALSE;
    }
    if (!EnsureAhbTarget(target, width, height)) {
        return JNI_FALSE;
    }
    if (!FillAhbStandIn(target)) {
        return JNI_FALSE;
    }
    return DrawFrame(target, 1, target->ahb_texture) ? JNI_TRUE : JNI_FALSE;
}

// Copies RGBA8888 bytes into the AHardwareBuffer (one linear CPU write, no
// texture upload) and presents it. This is the shape the ACNet page path will
// use: the worker thread hands over finished pixels, the compositor samples the
// same buffer through the EGLImage, and nothing ever becomes a ui.Image.
JNIEXPORT jboolean JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativeBlitAhbRgba(
    JNIEnv* env, jclass /*clazz*/, jlong handle, jbyteArray pixels, jint width,
    jint height) {
    auto* target = reinterpret_cast<TextureTarget*>(handle);
    if (target == nullptr || pixels == nullptr || width <= 0 || height <= 0) {
        return JNI_FALSE;
    }
    if (!GetAhbApi().ok()) {
        return JNI_FALSE;
    }
    std::lock_guard<std::mutex> guard(target->lock);
    if (!eglMakeCurrent(target->display, target->surface, target->surface,
                        target->context)) {
        return JNI_FALSE;
    }
    if (!EnsureAhbTarget(target, width, height)) {
        return JNI_FALSE;
    }
    const jsize len = env->GetArrayLength(pixels);
    if (len < static_cast<jsize>(width) * height * 4) {
        return JNI_FALSE;
    }
    // Borrow the Java array instead of copying it into a vector: a full page is
    // ~14.8 MB and that extra copy cost 20~40 ms of platform-thread time per
    // blit, which is exactly what this path is supposed to avoid.
    jbyte* buffer = env->GetByteArrayElements(pixels, nullptr);
    if (buffer == nullptr) {
        return JNI_FALSE;
    }

    AHardwareBuffer_Desc desc = {};
    GetAhbApi().describe(target->ahb, &desc);
    const int32_t stride_bytes =
        desc.stride > 0 ? static_cast<int32_t>(desc.stride * 4) : desc.width * 4;
    void* dst = nullptr;
    const int lock_result = GetAhbApi().lock(
        target->ahb, AHARDWAREBUFFER_USAGE_CPU_WRITE_OFTEN, -1, nullptr, &dst);
    if (lock_result != 0 || dst == nullptr) {
        LOGE("AHardwareBuffer_lock failed: %d", lock_result);
        env->ReleaseByteArrayElements(pixels, buffer, JNI_ABORT);
        return JNI_FALSE;
    }
    auto* base = static_cast<uint8_t*>(dst);
    const auto* src = reinterpret_cast<const uint8_t*>(buffer);
    const size_t row_bytes = static_cast<size_t>(width) * 4;
    for (int y = 0; y < height; ++y) {
        std::memcpy(base + static_cast<size_t>(y) * stride_bytes,
                    src + static_cast<size_t>(y) * row_bytes, row_bytes);
    }
    GetAhbApi().unlock(target->ahb, nullptr);
    env->ReleaseByteArrayElements(pixels, buffer, JNI_ABORT);
    return DrawFrame(target, 1, target->ahb_texture) ? JNI_TRUE : JNI_FALSE;
}

// Uploads RGBA8888 pixels and presents them. Debug fallback path that still
// pays one texture upload, used to validate geometry/colour before the
// zero-copy Vulkan path lands.
JNIEXPORT jboolean JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativeBlitRgba(JNIEnv* env,
                                                          jclass /*clazz*/,
                                                          jlong handle,
                                                          jbyteArray pixels,
                                                          jint width,
                                                          jint height) {
    auto* target = reinterpret_cast<TextureTarget*>(handle);
    if (target == nullptr || pixels == nullptr) {
        return JNI_FALSE;
    }
    std::lock_guard<std::mutex> guard(target->lock);
    if (width != target->width || height != target->height) {
        target->width = width;
        target->height = height;
    }
    jsize len = env->GetArrayLength(pixels);
    if (len < static_cast<jsize>(width) * height * 4) {
        return JNI_FALSE;
    }
    std::vector<uint8_t> buffer(static_cast<size_t>(len));
    env->GetByteArrayRegion(pixels, 0, len,
                            reinterpret_cast<jbyte*>(buffer.data()));
    if (!eglMakeCurrent(target->display, target->surface, target->surface,
                        target->context)) {
        return JNI_FALSE;
    }
    glBindTexture(GL_TEXTURE_2D, target->texture);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, width, height, 0, GL_RGBA,
                 GL_UNSIGNED_BYTE, buffer.data());
    glBindTexture(GL_TEXTURE_2D, 0);
    return DrawFrame(target, 1, target->texture) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativeRelease(JNIEnv* /*env*/,
                                                         jclass /*clazz*/,
                                                         jlong handle) {
    auto* target = reinterpret_cast<TextureTarget*>(handle);
    if (target == nullptr) {
        return;
    }
    {
        std::lock_guard<std::mutex> guard(target->lock);
        if (target->display != EGL_NO_DISPLAY) {
            eglMakeCurrent(target->display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                           EGL_NO_CONTEXT);
            if (target->ahb_image != EGL_NO_IMAGE_KHR && fp_eglDestroyImageKHR) {
                fp_eglDestroyImageKHR(target->display, target->ahb_image);
                target->ahb_image = EGL_NO_IMAGE_KHR;
            }
            if (target->surface != EGL_NO_SURFACE) {
                eglDestroySurface(target->display, target->surface);
            }
            if (target->context != EGL_NO_CONTEXT) {
                eglDestroyContext(target->display, target->context);
            }
            eglTerminate(target->display);
        }
    }
    if (target->ahb != nullptr) {
        GetAhbApi().release(target->ahb);
        target->ahb = nullptr;
    }
    if (target->window != nullptr) {
        ANativeWindow_release(target->window);
    }
    delete target;
    LOGI("released target");
}

}  // extern "C"

// ---------------------------------------------------------------------------
// Zero-copy probe: thin JNI bridge to the hand-written Vulkan writer that lives
// in ahb_vulkan_probe.cpp. That file includes the real Vulkan headers and must
// stay in its own translation unit: ncnn's simplevk declares the same symbols,
// so mixing both in one file breaks the build with redefinition errors.
//
// We borrow ncnn's VkDevice/VkQueue (so the buffers ACNet produced live on the
// same device) and import the AHardwareBuffer as a VkImage, so the compute
// shader writes straight into the memory the GL side samples through its
// EGLImage. Nothing is read back to the CPU and no ui.Image is created.
// ---------------------------------------------------------------------------
#if defined(__aarch64__) && defined(__ANDROID_API__) && (__ANDROID_API__ >= 26)

#include "gpu.h"
#include "shaders.h"

extern "C" int VeneraAhbWriteWithVulkan(void* device, void* queue, unsigned queue_family,
                                        AHardwareBuffer* ahb, int width, int height,
                                        int phase, const uint32_t* spv, size_t spv_size,
                                        char* error, int error_len);

extern "C" JNIEXPORT jstring JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativeAhbProbeVulkan(
    JNIEnv* env, jclass, jlong handle, jint phase) {
    char message[256];
    TextureTarget* target = reinterpret_cast<TextureTarget*>(handle);
    if (target == nullptr) {
        return env->NewStringUTF("bad handle");
    }
    if (!eglMakeCurrent(target->display, target->surface, target->surface,
                        target->context)) {
        return env->NewStringUTF("makeCurrent failed");
    }
    if (!EnsureAhbTarget(target, target->width, target->height)) {
        return env->NewStringUTF("ahb unavailable");
    }
    ncnn::VulkanDevice* vkdev = ncnn::get_gpu_device(0);
    if (vkdev == nullptr) {
        return env->NewStringUTF("no vulkan device");
    }
    void* device = vkdev->vkdevice();
    if (device == nullptr) {
        return env->NewStringUTF("vulkan device not initialised");
    }
    const uint32_t queue_family = vkdev->info.compute_queue_family_index();
    auto queue = vkdev->acquire_queue(queue_family);
    if (queue == nullptr) {
        return env->NewStringUTF("no vulkan compute queue");
    }
    char error[256];
    const int result = VeneraAhbWriteWithVulkan(
        device, queue, queue_family, target->ahb, target->width, target->height, phase,
        waifu2x_ahb_probe_spv, sizeof(waifu2x_ahb_probe_spv), error, sizeof(error));
    vkdev->reclaim_queue(queue_family, queue);
    if (result != 0) {
        snprintf(message, sizeof(message), "vulkan write failed: %s", error);
        LOGE("%s", message);
        return env->NewStringUTF(message);
    }
    glFinish();
    const bool drawn = DrawFrame(target, 1, target->ahb_texture);
    snprintf(message, sizeof(message), "vulkan wrote %dx%d phase=%d drawn=%d",
             target->width, target->height, static_cast<int>(phase), drawn ? 1 : 0);
    LOGI("%s", message);
    return env->NewStringUTF(message);
}

#else

extern "C" JNIEXPORT jstring JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativeAhbProbeVulkan(
    JNIEnv* env, jclass, jlong, jint) {
    return env->NewStringUTF("requires arm64 android-26 build");
}

#endif

// ---------------------------------------------------------------------------
// Page texture slots: a small pool of AHardwareBuffer-backed Flutter textures.
// The upscale worker fills one slot per finished page with a Vulkan copy of the
// packed RGBA buffer (no CPU readback); Dart binds the slot's texture id to the
// page and asks us to present it when the page scrolls into view.
// ---------------------------------------------------------------------------
#if defined(__aarch64__) && defined(__ANDROID_API__) && (__ANDROID_API__ >= 26)

#include <atomic>
#include <set>
#include <string>
#include <vector>

#include "gpu.h"
#include "shaders.h"
#include "waifu2x.h"

extern "C" int VeneraAhbCopyPackedBuffer(void* device, void* queue, unsigned queue_family,
                                         AHardwareBuffer* ahb, int src_w, int src_h, int dst_w,
                                         int dst_h, void* src_buffer, uint32_t src_size_bytes,
                                         uint32_t src_offset_bytes, const uint32_t* spv,
                                         size_t spv_size, char* error, int error_len);

namespace {

struct PageSlot {
    TextureTarget* target = nullptr;
    long long token = 0;
    int width = 0;
    int height = 0;
    bool has_content = false;
    bool pinned = false;
    uint64_t stamp = 0;
    std::atomic<bool> busy{false};
};

std::mutex g_page_mutex;
std::vector<PageSlot*> g_page_slots;
uint64_t g_page_stamp = 0;

// Largest rectangle with the source's aspect ratio that fits the slot's EGL
// surface, used as the AHardwareBuffer size.
//
// The page is published at roughly 1x here, not at ACNet's 2x. The surface is
// already about the width the reader draws at, so leaving the page at 2x meant
// every present paid a bilinear minification of a 26 MB buffer, and Flutter then
// sampled the result at a third, non-integer ratio (2050 into 1840 px). Doing
// the reduction once, as an exact area average in the copy shader, keeps the
// picture band-limited so whatever sampling is left cannot alias.
//
// The buffer keeps the page's own aspect rather than the surface's, because
// DrawFrame stretches the buffer to fill the surface and the reader sizes the
// page box from the buffer's aspect. Those two stretch factors are inverses, so
// the page is not distorted - and the page box is unchanged from before this
// size change, which keeps layout (and therefore the scroll offset) stable.
void FitInto(int src_w, int src_h, int max_w, int max_h, int* dst_w, int* dst_h) {
    if (src_w <= 0 || src_h <= 0 || max_w <= 0 || max_h <= 0) {
        *dst_w = src_w > 0 ? src_w : 1;
        *dst_h = src_h > 0 ? src_h : 1;
        return;
    }
    // Shrinking only. A page narrower than the slot keeps its size: enlarging it
    // here would add no detail and would make the compositor magnify, which is
    // strictly worse than sampling the model's own output at 1:1.
    if (src_w <= max_w && src_h <= max_h) {
        *dst_w = src_w;
        *dst_h = src_h;
        return;
    }
    const double src_aspect = static_cast<double>(src_w) / src_h;
    const double max_aspect = static_cast<double>(max_w) / max_h;
    int w = max_w;
    int h = max_h;
    if (src_aspect > max_aspect) {
        h = static_cast<int>(std::lround(max_w / src_aspect));
    } else {
        w = static_cast<int>(std::lround(max_h * src_aspect));
    }
    *dst_w = std::max(1, w);
    *dst_h = std::max(1, h);
}

// Area-averaging RGBA downscale on the CPU, mirroring the copy shader.
//
// Only the cached-page path uses it: a page restored from an earlier session is
// a 2x PNG on disk with no GPU buffer behind it, so it is decoded and scaled
// here before the AHardwareBuffer write. Same target size and same filter as
// the Vulkan path keeps a restored page indistinguishable from one upscaled in
// this session - notably, the same aspect ratio, so the page box does not
// change height.
void DownscaleRgbaArea(const uint8_t* src, int src_w, int src_h, uint8_t* dst, int dst_w,
                       int dst_h) {
    // Per-destination-column taps, computed once (same layout as
    // acnet_ffi.cpp:resize_area_rgba). A 6.5 MP page shrinks by ~1.1x here, so
    // each axis averages two or three samples; precomputing removes the weight
    // arithmetic from the inner loop.
    std::vector<int> x_begin(dst_w);
    std::vector<float> x_weights(static_cast<size_t>(dst_w) * 3);
    std::vector<int> x_taps(dst_w);
    const double scale_x = static_cast<double>(src_w) / dst_w;
    for (int dx = 0; dx < dst_w; ++dx) {
        const double start = dx * scale_x;
        const double end = (dx + 1) * scale_x;
        const int first = std::clamp(static_cast<int>(std::floor(start)), 0, src_w - 1);
        const int last = std::clamp(static_cast<int>(std::ceil(end)), first + 1, src_w);
        x_begin[dx] = first;
        x_taps[dx] = last - first;
        for (int sx = first; sx < last; ++sx) {
            const double overlap =
                std::min(end, sx + 1.0) - std::max(start, static_cast<double>(sx));
            x_weights[static_cast<size_t>(dx) * 3 + (sx - first)] =
                static_cast<float>(std::max(0.0, overlap) / scale_x);
        }
    }

    const double scale_y = static_cast<double>(src_h) / dst_h;
    const size_t row_stride = static_cast<size_t>(src_w) * 4;
    for (int dy = 0; dy < dst_h; ++dy) {
        const double start_y = dy * scale_y;
        const double end_y = (dy + 1) * scale_y;
        const int first_y = std::clamp(static_cast<int>(std::floor(start_y)), 0, src_h - 1);
        const int last_y = std::clamp(static_cast<int>(std::ceil(end_y)), first_y + 1, src_h);
        uint8_t* dst_row = dst + static_cast<size_t>(dy) * dst_w * 4;
        for (int dx = 0; dx < dst_w; ++dx) {
            float sum[4] = {0.f, 0.f, 0.f, 0.f};
            float weight_sum = 0.f;
            const float* wx = &x_weights[static_cast<size_t>(dx) * 3];
            const int taps = x_taps[dx];
            const uint8_t* src_row =
                src + static_cast<size_t>(first_y) * row_stride + x_begin[dx] * 4;
            for (int sy = first_y; sy < last_y; ++sy) {
                const float wy = static_cast<float>(
                    (std::min(end_y, sy + 1.0) - std::max(start_y, static_cast<double>(sy))) /
                    scale_y);
                if (wy > 0.f) {
                    for (int i = 0; i < taps; ++i) {
                        const float weight = wy * wx[i];
                        const uint8_t* pixel = src_row + static_cast<size_t>(i) * 4;
                        for (int c = 0; c < 4; ++c) sum[c] += pixel[c] * weight;
                        weight_sum += weight;
                    }
                }
                src_row += row_stride;
            }
            // weight_sum is always > 0 here: the rectangle above is clamped to
            // at least one source texel and its overlap with the texel is
            // positive by construction.
            for (int c = 0; c < 4; ++c) {
                dst_row[dx * 4 + c] = static_cast<uint8_t>(
                    std::clamp(sum[c] / weight_sum + 0.5f, 0.f, 255.f));
            }
        }
    }
}

PageSlot* PickWritableSlotLocked() {
    PageSlot* best = nullptr;
    for (auto* slot : g_page_slots) {
        if (slot->pinned || slot->busy.load()) {
            continue;
        }
        if (best == nullptr || slot->stamp < best->stamp) {
            best = slot;
        }
    }
    return best;
}

// Runs on the upscale worker thread, right after the fused post-processing pass.
void OnPageTexture(long long token, void* buffer, size_t offset, int width, int height) {
    if (token == 0 || buffer == nullptr || width <= 0 || height <= 0) {
        return;
    }
    ncnn::VulkanDevice* vkdev = ncnn::get_gpu_device(0);
    if (vkdev == nullptr || vkdev->vkdevice() == nullptr) {
        return;
    }
    PageSlot* slot = nullptr;
    {
        std::lock_guard<std::mutex> guard(g_page_mutex);
        slot = PickWritableSlotLocked();
    }
    if (slot == nullptr) {
        return;
    }
    slot->busy.store(true);
    bool ok = false;
    int dst_w = width;
    int dst_h = height;
    if (slot->target != nullptr) {
        FitInto(width, height, slot->target->width, slot->target->height, &dst_w, &dst_h);
        if (EnsureAhbBuffer(slot->target, dst_w, dst_h)) {
            char error[192];
            const uint32_t size_bytes = static_cast<uint32_t>(width) * height * 4u;
            const uint32_t queue_family = vkdev->info.compute_queue_family_index();
            const auto copy_start = std::chrono::steady_clock::now();
            auto queue = vkdev->acquire_queue(queue_family);
            int result = -1;
            if (queue != nullptr) {
                result = VeneraAhbCopyPackedBuffer(
                    vkdev->vkdevice(), queue, queue_family, slot->target->ahb, width, height,
                    dst_w, dst_h, buffer, size_bytes, static_cast<uint32_t>(offset),
                    waifu2x_ahb_copy_spv, sizeof(waifu2x_ahb_copy_spv), error, sizeof(error));
                vkdev->reclaim_queue(queue_family, queue);
            } else {
                snprintf(error, sizeof(error), "no vulkan compute queue");
            }
            const auto copy_us = std::chrono::duration_cast<std::chrono::microseconds>(
                std::chrono::steady_clock::now() - copy_start).count();
            if (copy_us >= 5000) {
                LOGI("page texture copy token=%lld %dx%d -> %dx%d took %.1fms", token, width,
                     height, dst_w, dst_h, copy_us / 1000.0);
            }
            ok = result == 0;
            if (!ok) {
                LOGE("page texture copy failed: %s", error);
            }
        }
    }
    {
        std::lock_guard<std::mutex> guard(g_page_mutex);
        if (ok) {
            slot->token = token;
            slot->width = dst_w;
            slot->height = dst_h;
            slot->has_content = true;
            slot->stamp = ++g_page_stamp;
            LOGI("page texture ready token=%lld %dx%d", token, dst_w, dst_h);
        }
    }
    slot->busy.store(false);
}

PageSlot* SlotAt(int index) {
    std::lock_guard<std::mutex> guard(g_page_mutex);
    if (index < 0 || index >= static_cast<int>(g_page_slots.size())) {
        return nullptr;
    }
    return g_page_slots[index];
}

}  // namespace

extern "C" JNIEXPORT jint JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotAttach(JNIEnv*, jclass, jlong handle) {
    auto* target = reinterpret_cast<TextureTarget*>(handle);
    if (target == nullptr) {
        return -1;
    }
    auto* slot = new PageSlot();
    slot->target = target;
    {
        std::lock_guard<std::mutex> guard(g_page_mutex);
        g_page_slots.push_back(slot);
        const jint index = static_cast<jint>(g_page_slots.size()) - 1;
        set_page_texture_sink(&OnPageTexture);
        LOGI("page slot %d attached", index);
        return index;
    }
}

extern "C" JNIEXPORT jint JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotFindToken(JNIEnv*, jclass, jlong token) {
    std::lock_guard<std::mutex> guard(g_page_mutex);
    for (size_t i = 0; i < g_page_slots.size(); ++i) {
        if (g_page_slots[i]->token == token && g_page_slots[i]->has_content) {
            return static_cast<jint>(i);
        }
    }
    return -1;
}

extern "C" JNIEXPORT jboolean JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotPresent(
        JNIEnv*, jclass, jint index, jlong token) {
    if (token == 0) {
        return JNI_FALSE;
    }
    PageSlot* slot = SlotAt(index);
    if (slot == nullptr || slot->target == nullptr) {
        return JNI_FALSE;
    }
    {
        std::lock_guard<std::mutex> guard(g_page_mutex);
        if (!slot->has_content || slot->token != token) {
            return JNI_FALSE;
        }
    }
    TextureTarget* target = slot->target;
    if (!eglMakeCurrent(target->display, target->surface, target->surface, target->context)) {
        return JNI_FALSE;
    }
    const auto import_start = std::chrono::steady_clock::now();
    if (!EnsureAhbGlTexture(target)) {
        return JNI_FALSE;
    }
    const auto import_us = std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::steady_clock::now() - import_start).count();
    const auto draw_start = std::chrono::steady_clock::now();
    const bool drawn = DrawFrame(target, 1, target->ahb_texture);
    const auto draw_us = std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::steady_clock::now() - draw_start).count();
    if (import_us >= 5000 || draw_us >= 5000) {
        LOGI("slot %d present import=%.1fms draw=%.1fms", (int)index,
             import_us / 1000.0, draw_us / 1000.0);
    }
    if (!drawn) {
        return JNI_FALSE;
    }
    {
        std::lock_guard<std::mutex> guard(g_page_mutex);
        if (!slot->has_content || slot->token != token) {
            return JNI_FALSE;
        }
    }
    return JNI_TRUE;
}

extern "C" JNIEXPORT void JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotPin(JNIEnv* env, jclass,
                                                              jlongArray tokens) {
    std::set<long long> wanted;
    if (tokens != nullptr) {
        const jsize count = env->GetArrayLength(tokens);
        jlong* values = env->GetLongArrayElements(tokens, nullptr);
        if (values != nullptr) {
            for (jsize i = 0; i < count; ++i) {
                wanted.insert(values[i]);
            }
            env->ReleaseLongArrayElements(tokens, values, JNI_ABORT);
        }
    }
    std::lock_guard<std::mutex> guard(g_page_mutex);
    for (auto* slot : g_page_slots) {
        slot->pinned = wanted.count(slot->token) > 0;
    }
}

extern "C" JNIEXPORT jboolean JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotPutPixels(JNIEnv* env, jclass,
                                                                    jlong token,
                                                                    jbyteArray pixels,
                                                                    jint width, jint height) {
    if (token == 0 || pixels == nullptr || width <= 0 || height <= 0) {
        return JNI_FALSE;
    }
    PageSlot* slot = nullptr;
    {
        std::lock_guard<std::mutex> guard(g_page_mutex);
        slot = PickWritableSlotLocked();
    }
    if (slot == nullptr || slot->target == nullptr) {
        return JNI_FALSE;
    }
    slot->busy.store(true);
    bool ok = false;
    int dst_w = width;
    int dst_h = height;
    if (slot->target != nullptr) {
        FitInto(width, height, slot->target->width, slot->target->height, &dst_w, &dst_h);
    }
    if (slot->target != nullptr && EnsureAhbBuffer(slot->target, dst_w, dst_h)) {
        const jsize length = env->GetArrayLength(pixels);
        jbyte* src = env->GetByteArrayElements(pixels, nullptr);
        if (src != nullptr && length >= width * height * 4) {
            const auto* src_bytes = reinterpret_cast<const uint8_t*>(src);
            // Only pay for a scratch copy when the page actually has to shrink;
            // a 1:1 write stays a straight row copy.
            std::vector<uint8_t> scaled;
            const uint8_t* write_src = src_bytes;
            if (dst_w != width || dst_h != height) {
                scaled.resize(static_cast<size_t>(dst_w) * dst_h * 4);
                DownscaleRgbaArea(src_bytes, width, height, scaled.data(), dst_w, dst_h);
                write_src = scaled.data();
            }
            AHardwareBuffer_Desc desc;
            GetAhbApi().describe(slot->target->ahb, &desc);
            const int32_t stride_bytes = static_cast<int32_t>(desc.stride) * 4;
            void* dst = nullptr;
            if (GetAhbApi().lock(slot->target->ahb, AHARDWAREBUFFER_USAGE_CPU_WRITE_OFTEN, -1,
                                 nullptr, &dst) == 0 &&
                dst != nullptr) {
                const int32_t row_bytes = dst_w * 4;
                for (int y = 0; y < dst_h; ++y) {
                    memcpy(static_cast<uint8_t*>(dst) + static_cast<size_t>(y) * stride_bytes,
                           write_src + static_cast<size_t>(y) * row_bytes, row_bytes);
                }
                ok = GetAhbApi().unlock(slot->target->ahb, nullptr) == 0;
            }
        }
        if (src != nullptr) {
            env->ReleaseByteArrayElements(pixels, src, JNI_ABORT);
        }
    }
    {
        std::lock_guard<std::mutex> guard(g_page_mutex);
        if (ok) {
            slot->token = token;
            slot->width = dst_w;
            slot->height = dst_h;
            slot->has_content = true;
            slot->stamp = ++g_page_stamp;
            LOGI("page texture uploaded token=%lld %dx%d -> %dx%d", token, width, height, dst_w,
                 dst_h);
        }
    }
    slot->busy.store(false);
    return ok ? JNI_TRUE : JNI_FALSE;
}

extern "C" JNIEXPORT jintArray JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotInfo(JNIEnv* env, jclass, jint index) {
    PageSlot* slot = SlotAt(index);
    if (slot == nullptr) {
        return nullptr;
    }
    jint values[3] = {slot->width, slot->height, slot->has_content ? 1 : 0};
    jintArray out = env->NewIntArray(3);
    if (out != nullptr) {
        env->SetIntArrayRegion(out, 0, 3, values);
    }
    return out;
}

extern "C" JNIEXPORT void JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotRelease(JNIEnv*, jclass) {
    std::vector<PageSlot*> slots;
    {
        std::lock_guard<std::mutex> guard(g_page_mutex);
        slots.swap(g_page_slots);
        set_page_texture_sink(nullptr);
    }
    for (auto* slot : slots) {
        delete slot;
    }
    LOGI("page slots released");
}

#else

#include <jni.h>

extern "C" JNIEXPORT jint JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotAttach(JNIEnv*, jclass, jlong) {
    return -1;
}
extern "C" JNIEXPORT jint JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotFindToken(JNIEnv*, jclass, jlong) {
    return -1;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotPresent(
        JNIEnv*, jclass, jint, jlong) {
    return JNI_FALSE;
}
extern "C" JNIEXPORT jintArray JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotInfo(JNIEnv*, jclass, jint) {
    return nullptr;
}
extern "C" JNIEXPORT void JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotPin(JNIEnv*, jclass, jlongArray) {}
extern "C" JNIEXPORT void JNICALL
Java_io_github_kyosee_venera_ReaderTextures_nativePageSlotRelease(JNIEnv*, jclass) {}

#endif
