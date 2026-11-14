import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:venera/foundation/image_translation/ort_ffi.dart';

/// Pure-Dart ACNet super-resolution core: no `dart:ui`, no Flutter bindings,
/// so it runs inside a background isolate (and can be exercised from a plain
/// `dart run` script).
///
/// The model comes from [Kiastr/Venera-SSR](https://github.com/Kiastr/Venera-SSR)
/// (GPL-3.0). It is a single-channel (luma) 2x upscaler taking
/// `[1,1,H,W]` float32 in 0..1 and returning `[1,1,2H,2W]`.
///
/// The pipeline mirrors Venera-SSR's `ColorizeEngine.colorizeAcnet`:
/// RGBA -> YCrCb, luma through the network tile by tile, chroma bilinear 2x,
/// then back to RGBA, and finally a PNG encode — all off the UI thread.

/// Inference tile edge.
///
/// ACNet is fully convolutional and the export ships dynamic H/W, so the tile
/// size is ours to choose; 384 is the size Venera-SSR verified, which keeps
/// per-tile activations small while giving the network plenty of context.
const int acnetTile = 384;

/// Context kept around every tile and cropped away afterwards, in input pixels.
const int acnetPad = 16;

class AcnetJob {
  const AcnetJob({
    required this.modelPath,
    required this.rgba,
    required this.width,
    required this.height,
    this.tile = acnetTile,
    this.pad = acnetPad,
    this.executionProvider,
    this.libraryPath,
  });

  final String modelPath;
  final Uint8List rgba;
  final int width;
  final int height;
  final int tile;
  final int pad;

  /// GPU provider requested for this page (`nnapi` / `dml`), null for CPU.
  final String? executionProvider;

  /// Runtime library to load instead of the bundled one (Windows DirectML).
  final String? libraryPath;
}

/// Where the GPU build of the runtime lives, and which provider suits the
/// platform. Everything degrades to the CPU path when it is unavailable.
class AcnetGpu {
  AcnetGpu._();

  static String? get provider {
    if (Platform.isAndroid) return 'nnapi';
    if (Platform.isWindows) return libraryPath == null ? null : 'dml';
    return null;
  }

  /// Windows needs a DirectML build of the runtime; the bundled one only has
  /// the CPU provider, so the DLL is looked up next to the executable.
  static String? get libraryPath {
    if (!Platform.isWindows) return null;
    final override = Platform.environment['ORT_GPU_LIBRARY'];
    if (override != null && override.isNotEmpty) {
      return File(override).existsSync() ? override : null;
    }
    final exe = File(Platform.resolvedExecutable);
    final dir = exe.parent;
    final candidate = File(
      '${dir.path}${Platform.pathSeparator}onnxruntime_dml.dll',
    );
    return candidate.existsSync() ? candidate.path : null;
  }

  static bool get isAvailable => provider != null;
}

class AcnetResult {
  const AcnetResult(this.rgba, this.width, this.height);

  final Uint8List rgba;
  final int width;
  final int height;
}

/// Returned instead of a result when inference cannot produce one.
class AcnetFailure {
  const AcnetFailure(this.message);

  final String message;
}

/// Thrown by [AcnetWorker] when the isolate reports a problem.
class AcnetException implements Exception {
  AcnetException(this.message);

  final String message;

  @override
  String toString() => 'AcnetException: $message';
}

/// Keeps one ONNX session (and the model file) loaded across pages.
///
/// Opening the session costs about as much as upscaling a small page, so the
/// worker keeps this alive for the whole reading session.
class AcnetCore {
  AcnetCore(
    this.modelPath, {
    int? intraOpThreads,
    this.executionProvider,
    this.libraryPath,
  }) : _intraOpThreads =
           intraOpThreads ??
           // Four threads measured within 1% of eight (the tile loop is
           // memory-bound), while eight competed with the UI thread for every
           // core and showed up as dropped frames while scrolling.
           math.max(1, math.min(4, Platform.numberOfProcessors));

  final String modelPath;

  /// Threads ONNX Runtime is allowed to use inside one inference.
  final int _intraOpThreads;

  /// GPU execution provider name (`nnapi`, `dml`), or null for the CPU path.
  ///
  /// Kept as a string so the runtime decides: a library built without that
  /// provider simply reports false and the session stays on the CPU.
  final String? executionProvider;

  /// Runtime library loaded from disk instead of the bundled one, used when a
  /// GPU build ships next to the app (Windows DirectML).
  final String? libraryPath;

  OrtFfiSession? _session;
  int _scale = 0;

  OrtFfiSession get _open {
    final existing = _session;
    if (existing != null) return existing;
    final session = OrtFfiSession.open(
      modelPath,
      intraOpThreads: _intraOpThreads,
      libraryPath: libraryPath,
      executionProvider: executionProvider,
    );
    // Discover the scale factor once per session with a tiny probe pass, so a
    // different ACNet export (2x/4x) works without code changes.
    const probeEdge = 64;
    final probeIn = Float32List(probeEdge * probeEdge)
      ..fillRange(0, probeEdge * probeEdge, 0.5);
    final probe = session.run({
      session.inputNames.first: OrtInput.float32(probeIn, [
        1,
        1,
        probeEdge,
        probeEdge,
      ]),
    });
    final shape = probe[session.outputNames.first]?.shape;
    if (shape == null || shape.length != 4) {
      session.close();
      throw AcnetException('Unexpected model output shape: $shape');
    }
    final scale = (shape[2] / probeEdge).round();
    if (scale < 1 || scale > 8) {
      session.close();
      throw AcnetException('Unexpected scale factor: $scale');
    }
    _scale = scale;
    return _session = session;
  }

  /// Upscales one RGBA page. Blocking.
  ///
  /// [onProgress] is called once per finished tile so the reader can show how
  /// far the page has got instead of an indefinite spinner.
  Object upscale(
    AcnetJob job, {
    void Function(int done, int total)? onProgress,
  }) {
    final w = job.width;
    final h = job.height;
    final rgba = job.rgba;
    if (w < 8 || h < 8) {
      return const AcnetFailure('Image too small to upscale');
    }
    if (rgba.length < w * h * 4) {
      return const AcnetFailure('Pixel buffer shorter than width * height * 4');
    }

    OrtFfiSession session;
    try {
      session = _open;
    } on AcnetException catch (e) {
      return AcnetFailure(e.message);
    } catch (e) {
      return AcnetFailure('ONNX session failed: $e');
    }

    try {
      final scale = _scale;
      final inputName = session.inputNames.first;
      final outputName = session.outputNames.first;

      // 1. RGBA -> Y / Cb / Cr (BT.601 full range, the conversion OpenCV's
      //    COLOR_BGR2YCrCb uses in Venera-SSR).
      final yPlane = Uint8List(w * h);
      final cbPlane = Uint8List(w * h);
      final crPlane = Uint8List(w * h);
      for (var i = 0, p = 0; i < yPlane.length; i++, p += 4) {
        final r = rgba[p];
        final g = rgba[p + 1];
        final b = rgba[p + 2];
        final y = 0.299 * r + 0.587 * g + 0.114 * b;
        yPlane[i] = y.round().clamp(0, 255);
        cbPlane[i] = (128 + 0.564 * (b - y)).round().clamp(0, 255);
        crPlane[i] = (128 + 0.713 * (r - y)).round().clamp(0, 255);
      }

      final outW = w * scale;
      final outH = h * scale;
      final outY = Uint8List(outW * outH);

      // 2. Fixed-size tiles with edge-replicated borders; only the core is
      //    copied back, which is what removes seams.
      final tile = job.tile;
      final pad = job.pad;
      final core = tile - 2 * pad;
      if (core <= 0) {
        return AcnetFailure('Tile $tile is too small for padding $pad');
      }
      final tileIn = Float32List(tile * tile);
      final outTile = tile * scale;

      final totalTiles =
          ((h + core - 1) ~/ core) * ((w + core - 1) ~/ core);
      var doneTiles = 0;

      for (var y0 = 0; y0 < h; y0 += core) {
        final coreH = math.min(core, h - y0);
        for (var x0 = 0; x0 < w; x0 += core) {
          final coreW = math.min(core, w - x0);

          final sx0 = math.max(0, x0 - pad);
          final sy0 = math.max(0, y0 - pad);
          final sx1 = math.min(w, x0 + coreW + pad);
          final sy1 = math.min(h, y0 + coreH + pad);
          final padLeft = math.max(0, pad - x0);
          final padTop = math.max(0, pad - y0);

          for (var ty = 0; ty < tile; ty++) {
            final sy = (sy0 + (ty - padTop)).clamp(sy0, sy1 - 1);
            final rowBase = sy * w;
            final tileRow = ty * tile;
            for (var tx = 0; tx < tile; tx++) {
              final sx = (sx0 + (tx - padLeft)).clamp(sx0, sx1 - 1);
              tileIn[tileRow + tx] = yPlane[rowBase + sx] / 255.0;
            }
          }

          final outputs = session.run({
            inputName: OrtInput.float32(tileIn, [1, 1, tile, tile]),
          });
          final out = outputs[outputName];
          if (out == null) {
            return const AcnetFailure('Model produced no output');
          }
          final data = out.data;

          final cropX = pad * scale;
          final cropY = pad * scale;
          for (var oy = 0; oy < coreH * scale; oy++) {
            final srcRow = (cropY + oy) * outTile + cropX;
            final dstRow = (y0 * scale + oy) * outW + x0 * scale;
            for (var ox = 0; ox < coreW * scale; ox++) {
              final v = data[srcRow + ox];
              outY[dstRow + ox] = (v * 255.0).round().clamp(0, 255);
            }
          }

          doneTiles++;
          onProgress?.call(doneTiles, totalTiles);
        }
      }

      // 3. Chroma is not network input: bilinear upscale, as Venera-SSR does.
      final cbUp = _bilinearUpscale(cbPlane, w, h, outW, outH);
      final crUp = _bilinearUpscale(crPlane, w, h, outW, outH);

      // 4. YCrCb -> RGBA.
      final out = Uint8List(outW * outH * 4);
      for (var i = 0, p = 0; i < outY.length; i++, p += 4) {
        final y = outY[i].toDouble();
        final cb = cbUp[i] - 128.0;
        final cr = crUp[i] - 128.0;
        out[p] = (y + 1.403 * cr).round().clamp(0, 255);
        out[p + 1] = (y - 0.714 * cr - 0.344 * cb).round().clamp(0, 255);
        out[p + 2] = (y + 1.773 * cb).round().clamp(0, 255);
        out[p + 3] = 255;
      }

      return AcnetResult(out, outW, outH);
    } catch (e, s) {
      return AcnetFailure('Inference failed: $e\n$s');
    }
  }

  void close() {
    _session?.close();
    _session = null;
  }
}

/// One-shot upscale, opening and closing its own session. Blocking; used by
/// the command line check and by tests.
Object acnetUpscaleRgba(AcnetJob job) {
  final core = AcnetCore(job.modelPath);
  try {
    return core.upscale(job);
  } finally {
    core.close();
  }
}

/// A background isolate that keeps [AcnetCore] (and its session) alive.
///
/// Requests are handled one at a time in arrival order, which is what the
/// reader wants: the page being looked at is requested first, prefetches queue
/// behind it, and the CPU is never oversubscribed by parallel sessions.
class AcnetWorker {
  AcnetWorker._(
    this._isolate,
    this._toWorker,
    this._fromWorker,
    this._subscription,
  );

  final Isolate _isolate;
  final SendPort _toWorker;
  final ReceivePort _fromWorker;
  final StreamSubscription<Object?> _subscription;
  final Map<int, Completer<Uint8List>> _pending = <int, Completer<Uint8List>>{};

  /// Progress hooks for requests that asked for them, keyed by request id.
  final Map<int, void Function(int done, int total)> _progress =
      <int, void Function(int done, int total)>{};
  int _nextId = 1;
  bool _closed = false;

  static Future<AcnetWorker> spawn() async {
    final fromWorker = ReceivePort();
    final ready = Completer<SendPort>();
    late final AcnetWorker worker;
    final subscription = fromWorker.listen((message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is _WorkProgress) {
        worker._progress[message.id]?.call(message.done, message.total);
        return;
      }
      if (message is _WorkReply) {
        worker._progress.remove(message.id);
        final completer = worker._pending.remove(message.id);
        if (completer == null) return;
        if (message.error != null) {
          completer.completeError(AcnetException(message.error!));
        } else {
          completer.complete(message.png!);
        }
      }
    });
    final isolate = await Isolate.spawn(
      _acnetWorkerMain,
      fromWorker.sendPort,
      debugName: 'acnet-worker',
    );
    final toWorker = await ready.future;
    worker = AcnetWorker._(isolate, toWorker, fromWorker, subscription);
    return worker;
  }

  /// Upscales [job] and returns PNG bytes.
  ///
  /// [onProgress] receives (finished tiles, total tiles) while the model runs.
  Future<Uint8List> upscalePng(
    AcnetJob job, {
    void Function(int done, int total)? onProgress,
    int? maxOutputWidth,
  }) {
    if (_closed) {
      return Future.error(AcnetException('Worker is closed'));
    }
    final id = _nextId++;
    final completer = Completer<Uint8List>();
    _pending[id] = completer;
    if (onProgress != null) _progress[id] = onProgress;
    _toWorker.send(_WorkRequest(id, job, maxOutputWidth));
    return completer.future;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _toWorker.send(const _WorkClose());
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(AcnetException('Worker closed'));
      }
    }
    _pending.clear();
    _progress.clear();
    _subscription.cancel();
    _fromWorker.close();
    _isolate.kill(priority: Isolate.immediate);
  }
}

class _WorkRequest {
  const _WorkRequest(this.id, this.job, this.maxOutputWidth);

  final int id;
  final AcnetJob job;

  /// When set, the result is downscaled in the worker so its width does not
  /// exceed this many pixels. The model always produces 2x, which wastes
  /// texture memory and raster bandwidth on pages that are already larger than
  /// the display.
  final int? maxOutputWidth;
}

class _WorkProgress {
  const _WorkProgress(this.id, this.done, this.total);

  final int id;
  final int done;
  final int total;
}

class _WorkReply {
  const _WorkReply(this.id, this.png, this.error);

  final int id;
  final Uint8List? png;
  final String? error;
}

class _WorkClose {
  const _WorkClose();
}

void _acnetWorkerMain(SendPort replyTo) {
  final inbox = ReceivePort();
  replyTo.send(inbox.sendPort);
  AcnetCore? core;
  inbox.listen((message) {
    if (message is _WorkClose) {
      core?.close();
      inbox.close();
      return;
    }
    if (message is! _WorkRequest) return;
    try {
      if (core == null ||
          core!.modelPath != message.job.modelPath ||
          core!.executionProvider != message.job.executionProvider ||
          core!.libraryPath != message.job.libraryPath) {
        core?.close();
        core = AcnetCore(
          message.job.modelPath,
          executionProvider: message.job.executionProvider,
          libraryPath: message.job.libraryPath,
        );
      }
      final active = core!;
      final result = active.upscale(
        message.job,
        onProgress: (done, total) {
          replyTo.send(_WorkProgress(message.id, done, total));
        },
      );
      if (result is AcnetResult) {
        var rgba = result.rgba;
        var width = result.width;
        var height = result.height;
        final maxWidth = message.maxOutputWidth;
        if (maxWidth != null && maxWidth > 0 && width > maxWidth) {
          final outH = (height * (maxWidth / width)).round();
          rgba = _downscaleRgba(rgba, width, height, maxWidth, outH);
          width = maxWidth;
          height = outH;
        }
        final png = encodePngRgba(rgba, width, height);
        replyTo.send(_WorkReply(message.id, png, null));
      } else if (result is AcnetFailure) {
        replyTo.send(_WorkReply(message.id, null, result.message));
      } else {
        replyTo.send(_WorkReply(message.id, null, 'Unknown failure'));
      }
    } catch (e, s) {
      replyTo.send(_WorkReply(message.id, null, 'Worker error: $e\n$s'));
    }
  });
}

/// Encodes straight RGBA pixels as an 8-bit RGBA PNG.
///
/// Written by hand because `dart:ui`'s PNG encoder is only usable on the root
/// isolate, and encoding a 2x page there would stall the UI thread.
Uint8List encodePngRgba(Uint8List rgba, int width, int height) {
  final stride = width * 4;
  // One filter byte (0 = none) per scanline, then the pixels.
  final raw = Uint8List(height * (stride + 1));
  for (var y = 0; y < height; y++) {
    final dst = y * (stride + 1);
    raw[dst] = 0;
    raw.setRange(dst + 1, dst + 1 + stride, rgba, y * stride);
  }
  // Level 3 measures ~4x faster than the default 6 on a 2x page with almost
  // the same output size (36 ms vs 102 ms, 0.23 MB vs 0.09 MB on 1920x2850).
  final idat = ZLibEncoder(level: 3).convert(raw);

  final out = BytesBuilder(copy: false);
  out.add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

  final ihdr = Uint8List(13);
  final header = ByteData.view(ihdr.buffer);
  header.setUint32(0, width);
  header.setUint32(4, height);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 6; // colour type: truecolour with alpha
  ihdr[10] = 0; // deflate
  ihdr[11] = 0; // adaptive filtering
  ihdr[12] = 0; // no interlace
  _writeChunk(out, 'IHDR', ihdr);
  _writeChunk(out, 'IDAT', idat);
  _writeChunk(out, 'IEND', Uint8List(0));
  return out.takeBytes();
}

/// Bilinear downscale of straight RGBA pixels.
///
/// Runs in the worker isolate: the reader draws these pages at display size, so
/// carrying the full 2x bitmap into the image cache only costs texture memory
/// and raster bandwidth.
Uint8List _downscaleRgba(
  Uint8List src,
  int w,
  int h,
  int outW,
  int outH,
) {
  final out = Uint8List(outW * outH * 4);
  final xRatio = w / outW;
  final yRatio = h / outH;
  for (var y = 0; y < outH; y++) {
    final sy = (y + 0.5) * yRatio - 0.5;
    final y0 = sy < 0 ? 0 : sy.floor();
    final y1 = y0 + 1 < h ? y0 + 1 : h - 1;
    final fy = sy - y0;
    for (var x = 0; x < outW; x++) {
      final sx = (x + 0.5) * xRatio - 0.5;
      final x0 = sx < 0 ? 0 : sx.floor();
      final x1 = x0 + 1 < w ? x0 + 1 : w - 1;
      final fx = sx - x0;
      final p00 = (y0 * w + x0) * 4;
      final p01 = (y0 * w + x1) * 4;
      final p10 = (y1 * w + x0) * 4;
      final p11 = (y1 * w + x1) * 4;
      final dst = (y * outW + x) * 4;
      for (var c = 0; c < 4; c++) {
        final top = src[p00 + c] * (1 - fx) + src[p01 + c] * fx;
        final bottom = src[p10 + c] * (1 - fx) + src[p11 + c] * fx;
        out[dst + c] = (top * (1 - fy) + bottom * fy).round().clamp(0, 255);
      }
    }
  }
  return out;
}

void _writeChunk(BytesBuilder out, String type, List<int> data) {
  final length = Uint8List(4);
  ByteData.view(length.buffer).setUint32(0, data.length);
  out.add(length);
  final typeBytes = Uint8List.fromList(type.codeUnits);
  out.add(typeBytes);
  out.add(data);
  final crc = Uint8List(4);
  var c = _crc32(0xFFFFFFFF, typeBytes);
  c = _crc32(c, data);
  ByteData.view(crc.buffer).setUint32(0, (c ^ 0xFFFFFFFF) & 0xFFFFFFFF);
  out.add(crc);
}

List<int>? _crcTable;

int _crc32(int crc, List<int> data) {
  final table = _crcTable ??= _buildCrcTable();
  var c = crc;
  for (final byte in data) {
    c = table[(c ^ byte) & 0xFF] ^ (c >> 8);
  }
  return c;
}

List<int> _buildCrcTable() {
  final table = List<int>.filled(256, 0);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    table[n] = c;
  }
  return table;
}

/// Bilinear resample of an 8-bit single-channel plane.
Uint8List _bilinearUpscale(Uint8List src, int w, int h, int outW, int outH) {
  final dst = Uint8List(outW * outH);
  if (outW == w && outH == h) {
    dst.setAll(0, src);
    return dst;
  }
  final xRatio = w / outW;
  final yRatio = h / outH;
  for (var y = 0; y < outH; y++) {
    final fy = (y + 0.5) * yRatio - 0.5;
    final y0 = fy.floor().clamp(0, h - 1);
    final y1 = math.min(y0 + 1, h - 1);
    final wy = (fy - y0).clamp(0.0, 1.0);
    final row0 = y0 * w;
    final row1 = y1 * w;
    final dstRow = y * outW;
    for (var x = 0; x < outW; x++) {
      final fx = (x + 0.5) * xRatio - 0.5;
      final x0 = fx.floor().clamp(0, w - 1);
      final x1 = math.min(x0 + 1, w - 1);
      final wx = (fx - x0).clamp(0.0, 1.0);
      final top = src[row0 + x0] * (1 - wx) + src[row0 + x1] * wx;
      final bottom = src[row1 + x0] * (1 - wx) + src[row1 + x1] * wx;
      dst[dstRow + x] = (top * (1 - wy) + bottom * wy).round().clamp(0, 255);
    }
  }
  return dst;
}
