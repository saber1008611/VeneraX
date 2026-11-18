import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:venera/foundation/image_enhance/acnet_core.dart';
import 'package:venera/foundation/log.dart';

/// Anime4K ACNet on the GPU through ncnn + Vulkan.
///
/// Ported from mihon-webdav (Apache-2.0): its C++ pipeline
/// (`waifu2x.cpp`), fused compute shaders and the ncnn param/bin model.
/// `android/app/src/main/cpp/acnet_ffi.cpp` is our C ABI adapter, so the Dart
/// side calls straight into the library instead of a platform channel.
///
/// Why this exists next to the ONNX Runtime path: ORT does the grey
/// conversion, the nine convolutions and the PNG encode on the CPU, so reading
/// a chapter saturated four cores and the compositor missed vsyncs. Here every
/// pixel operation runs on the GPU; the CPU only hands over one RGBA buffer.
///
/// Everything degrades to `null`: [isAvailable] is false when the library does
/// not load, and [upscale] returns an [AcnetFailure] instead of throwing so the
/// caller can fall back to ORT.
class AcnetNcnn {
  AcnetNcnn._(DynamicLibrary lib)
      : _init = lib.lookupFunction<_InitNative, _InitDart>('venera_acnet_init'),
        _ready = lib.lookupFunction<_Int0Native, _Int0Dart>('venera_acnet_ready'),
        _hasPipeline = lib.lookupFunction<_Int0Native, _Int0Dart>(
          'venera_acnet_has_gpu_pipeline',
        ),
        _tilesize = lib.lookupFunction<_Int0Native, _Int0Dart>(
          'venera_acnet_tilesize',
        ),
        _setUiBusy = lib.lookupFunction<_FlagNative, _FlagDart>(
          'venera_acnet_set_ui_busy',
        ),
        _getUiBusy = lib.lookupFunction<_Int0Native, _Int0Dart>(
          'venera_acnet_get_ui_busy',
        ),
        _touch = lib.lookupFunction<_Void0Native, _Void0Dart>(
          'venera_acnet_touch',
        ),
        _setCoolSleepMs = lib.lookupFunction<_FlagNative, _FlagDart>(
          'venera_acnet_set_cool_sleep_ms',
        ),
        _setContinuous = lib.lookupFunction<_FlagNative, _FlagDart>(
          'venera_acnet_set_continuous',
        ),
        _abort = lib.lookupFunction<_FlagNative, _FlagDart>(
          'venera_acnet_abort',
        ),
        _setPageToken = lib.lookupFunction<_LongNative, _LongDart>(
          'venera_acnet_set_page_token',
        ),
        _progress = lib.lookupFunction<_Int0Native, _Int0Dart>(
          'venera_acnet_progress',
        ),
        _process = lib.lookupFunction<_ProcessNative, _ProcessDart>(
          'venera_acnet_process',
        ),
        _destroy = lib.lookupFunction<_Void0Native, _Void0Dart>(
          'venera_acnet_destroy',
        );

  static bool _triedToOpen = false;
  static AcnetNcnn? _instance;

  /// The bridge, or null when this build/platform has no native library.
  /// Message of the [AcnetException] a preempted pass throws.
  static const String abortMessage = 'aborted';

  static AcnetNcnn? get instance {
    if (!_triedToOpen) {
      _triedToOpen = true;
      _instance = _open();
    }
    return _instance;
  }

  static AcnetNcnn? _open() {
    if (!Platform.isAndroid) return null;
    try {
      return AcnetNcnn._(DynamicLibrary.open('libvenera_acnet.so'));
    } catch (e) {
      Log.info('AcnetNcnn', 'Native library unavailable: $e');
      return null;
    }
  }

  final _InitDart _init;
  final _Int0Dart _ready;
  final _Int0Dart _hasPipeline;
  final _Int0Dart _tilesize;
  final _FlagDart _setUiBusy;
  final _Int0Dart _getUiBusy;
  final _Void0Dart _touch;
  final _FlagDart _setCoolSleepMs;
  final _FlagDart _setContinuous;
  final _FlagDart _abort;
  final _LongDart _setPageToken;
  final _Int0Dart _progress;
  final _ProcessDart _process;
  final _Void0Dart _destroy;

  bool _initialized = false;
  String? _loadedParamPath;

  bool get isInitialized => _initialized && _ready() == 1;

  /// True when the fused Vulkan pipeline exists, i.e. tiles run on the GPU
  /// without a CPU staged pass in between.
  bool get usesGpuPipeline => isInitialized && _hasPipeline() == 1;

  /// Tile edge the native side settled on after clamping to the GPU heap
  /// budget.
  int get tilesize => isInitialized ? _tilesize() : 0;

  int get progress => isInitialized ? _progress() : 0;

  /// Loads the model. Returns false when the library rejected it, in which case
  /// the caller must keep using the ORT path.
  bool ensureLoaded({
    required String paramPath,
    required String binPath,
    bool continuous = true,
  }) {
    if (_initialized && _loadedParamPath == paramPath && _ready() == 1) {
      return true;
    }
    if (!File(paramPath).existsSync() || !File(binPath).existsSync()) {
      Log.warning('AcnetNcnn', 'Model files missing: $paramPath');
      return false;
    }
    final param = paramPath.toNativeUtf8();
    final bin = binPath.toNativeUtf8();
    try {
      // precision 1 = FP32. The ACNet weights are tiny so FP16 buys nothing,
      // and Mali/Immortalis renders visible artifacts with it.
      //
      // Tile edge 96, not 256. Since 4.10.7 inference runs at the source
      // resolution, so a 1500x2357 page is ~60 tiles at 256 and one fused
      // batch blocks the GPU for 55~109ms; a scroll that starts mid-page then
      // waits 8~16 frames (measured: p99 48.6ms, 3.9% drops). At 96 the same
      // page has ~4x the tiles but each submit is ~10~22ms, which brought the
      // same scroll to p99 13.9ms / 1.2% drops. The page is only ~20% slower
      // once cool sleep is scaled down with the batch. The native side still
      // clamps to its heap budget (ARM 128 / low-end 128~192).
      final ret = _init(param, bin, 1, 0, 96, continuous ? 1 : 0);
      _initialized = ret == 0;
      _loadedParamPath = _initialized ? paramPath : null;
      if (!_initialized) {
        Log.warning('AcnetNcnn', 'init failed (ret=$ret) for $paramPath');
        return false;
      }
      Log.info(
        'AcnetNcnn',
        'Model ready (tilesize=${_tilesize()}, '
        'fused=${usesGpuPipeline ? 'yes' : 'no'})',
      );
      // Give the compositor a slice of the GPU between dispatches. A 96px
      // batch is ~10~20ms, so 3ms keeps roughly the same 15~20% yield that
      // 12ms gave to the old 256px batches without multiplying the smaller
      // batch count into seconds of extra page time.
      setCoolSleepMs(3);
      return true;
    } finally {
      malloc.free(param);
      malloc.free(bin);
    }
  }

  /// True while the reader is scrolling. The worker polls this between
  /// phases so a page already in flight stops instead of competing with the
  /// frames the user is looking at.
  bool get uiBusy => _getUiBusy() != 0;

  /// These setters intentionally do not check [_initialized].
  ///
  /// The model is loaded in the worker isolate, so the UI isolate's instance
  /// never calls [ensureLoaded] (the benchmark only runs once per device).
  /// The native side keeps these flags in globals that are safe before the
  /// model exists, and the worker polls them. Guarding on a UI-isolate
  /// `_initialized` silently disabled every yield: the model kept running at
  /// full speed during scroll and while a page was being presented.

  /// Refreshes the native "user interacted just now" timestamp. While it is
  /// recent the tile loop sleeps a few milliseconds between batches so the
  /// compositor keeps its slice of the GPU.
  void touch() => _touch();

  /// Gap inserted between fused batches (0 = full speed).
  void setCoolSleepMs(int ms) => _setCoolSleepMs(ms < 0 ? 0 : ms);

  void setUiBusy(bool busy) => _setUiBusy(busy ? 1 : 0);

  /// Continuous (webtoon) readers keep enhancing between tiles while scrolling;
  /// paged readers stop outright.
  void setContinuous(bool continuous) => _setContinuous(continuous ? 1 : 0);

  /// Asks the running pass to stop; the next [upscale] clears the flag.
  void requestAbort() => _abort(1);

  /// Runs one page and returns RGBA pixels, or throws [AcnetException] when the
  /// native pass fails (the caller then falls back to ONNX Runtime).
  ///
  /// [maxOutputWidth] is a memory guard for unusually large pages, never a
  /// display-width cap: normal pages keep the full 2x result.
  AcnetResult upscale(
    Uint8List rgba,
    int width,
    int height, {
    int? maxOutputWidth,
    int token = 0,
    void Function(int done, int total)? onProgress,
  }) {
    if (!_initialized) throw AcnetException('native library not ready');

    // The model is fully convolutional and always returns 2x the source. A cap
    // here only protects memory on unusually large pages; it is not tied to the
    // display width.
    final cap = maxOutputWidth ?? 0;
    final outWidth = cap > 0 && cap < width * 2 ? cap : width * 2;
    final outHeight = outWidth == width * 2
        ? height * 2
        : (height * outWidth / width).round();

    _abort(0);
    if (token != 0) {
      _setPageToken(token);
    }

    final input = malloc.allocate<Uint8>(rgba.length);
    final output = malloc.allocate<Uint8>(outWidth * outHeight * 4);
    final gotWidth = malloc.allocate<Int32>(1);
    final gotHeight = malloc.allocate<Int32>(1);
    try {
      input.asTypedList(rgba.length).setAll(0, rgba);
      final ret = _process(
        input,
        width,
        height,
        output,
        outWidth * 4,
        cap,
        gotWidth,
        gotHeight,
      );
      if (ret != 0) {
        throw AcnetException(
        ret == -2 ? abortMessage : 'native pass failed (ret=$ret)',
      );
      }
      if (gotWidth.value != outWidth || gotHeight.value != outHeight) {
        throw AcnetException(
          'unexpected output size ${gotWidth.value}x${gotHeight.value}, '
          'expected ${outWidth}x$outHeight',
        );
      }
      final bytes = Uint8List.fromList(output.asTypedList(outWidth * outHeight * 4));
      onProgress?.call(1, 1);
      return AcnetResult(bytes, outWidth, outHeight);
    } finally {
      malloc.free(input);
      malloc.free(output);
      malloc.free(gotWidth);
      malloc.free(gotHeight);
    }
  }

  void dispose() {
    if (_initialized) _destroy();
    _initialized = false;
    _loadedParamPath = null;
  }
}

typedef _InitNative =
    Int32 Function(
      Pointer<Utf8> param,
      Pointer<Utf8> bin,
      Int32 precision,
      Int32 fp16,
      Int32 tilesize,
      Int32 continuous,
    );
typedef _InitDart =
    int Function(
      Pointer<Utf8> param,
      Pointer<Utf8> bin,
      int precision,
      int fp16,
      int tilesize,
      int continuous,
    );

typedef _ProcessNative =
    Int32 Function(
      Pointer<Uint8> input,
      Int32 width,
      Int32 height,
      Pointer<Uint8> output,
      Int32 outStride,
      Int32 maxOutWidth,
      Pointer<Int32> outWidth,
      Pointer<Int32> outHeight,
    );
typedef _ProcessDart =
    int Function(
      Pointer<Uint8> input,
      int width,
      int height,
      Pointer<Uint8> output,
      int outStride,
      int maxOutWidth,
      Pointer<Int32> outWidth,
      Pointer<Int32> outHeight,
    );

typedef _FlagNative = Void Function(Int32);
typedef _FlagDart = void Function(int);
typedef _LongNative = Void Function(Int64);
typedef _LongDart = void Function(int);

typedef _Int0Native = Int32 Function();
typedef _Int0Dart = int Function();

typedef _Void0Native = Void Function();
typedef _Void0Dart = void Function();
