import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:venera/foundation/image_enhance/acnet_upscaler.dart';
import 'package:venera/foundation/log.dart';

/// Diagnostic switch for the C2 external-texture path: shows one native test
/// texture inside the reader so the display path can be checked by eye.
const bool readerTextureDiagnostic = false;

/// Dart side of the C2 experiment: page pixels delivered to Flutter through an
/// external texture instead of a CPU bitmap.
///
/// Flutter's Impeller renderer backs the producer surface with AHardwareBuffers,
/// so a frame drawn into it reaches the compositor without the 14.8MB texture
/// upload that a [ui.Image] of the same page costs on every first draw.
///
/// The native side owns an EGL window surface for the producer (see
/// `android/app/src/main/cpp/flutter_texture.cpp`).
class ReaderTexture {
  ReaderTexture._(this.textureId, this._handle, this.width, this.height);

  final int textureId;
  String _handle;
  int width;
  int height;

  static const MethodChannel _channel = MethodChannel('venera/reader_texture');

  static Future<ReaderTexture?> create(int width, int height) async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'create',
        {'width': width, 'height': height},
      );
      if (result == null) {
        return null;
      }
      final textureId = (result['textureId'] as num?)?.toInt();
      final handle = result['handle'] as String?;
      if (textureId == null || handle == null) {
        return null;
      }
      Log.info('ReaderTexture', 'created id=$textureId ${width}x$height');
      return ReaderTexture._(textureId, handle, width, height);
    } catch (e) {
      Log.info('ReaderTexture', 'create failed: $e');
      return null;
    }
  }

  Future<bool> resize(int width, int height) async {
    if (width == this.width && height == this.height) {
      return true;
    }
    final ok = await _channel.invokeMethod<bool>('resize', {
      'handle': _handle,
      'width': width,
      'height': height,
    });
    if (ok == true) {
      this.width = width;
      this.height = height;
    }
    return ok ?? false;
  }

  /// Draws a static test pattern. Used to validate the display path before the
  /// zero-copy Vulkan hand-off exists.
  Future<bool> drawTest() async {
    final ok = await _channel.invokeMethod<bool>('drawTest', {'handle': _handle});
    return ok ?? false;
  }

  /// Uploads RGBA8888 pixels and presents them. This still pays an upload; it
  /// only exists as a fallback for devices where the external path fails.
  Future<bool> blit(Uint8List rgba, int width, int height) async {
    final ok = await _channel.invokeMethod<bool>('blit', {
      'handle': _handle,
      'pixels': rgba,
      'width': width,
      'height': height,
    });
    return ok ?? false;
  }

  /// Copies RGBA8888 pixels into the AHardwareBuffer (one linear write) and
  /// presents it. No texture upload and no `ui.Image` are created, so this is
  /// the shape the enhanced-page path will use.
  Future<bool> blitAhb(Uint8List rgba, int width, int height) async {
    final ok = await _channel.invokeMethod<bool>('blitAhb', {
      'handle': _handle,
      'pixels': rgba,
      'width': width,
      'height': height,
    });
    return ok ?? false;
  }

  /// Zero-copy probe: the Vulkan compute shader writes the pattern straight into
  /// the AHardwareBuffer and the GL side samples the same memory, so nothing is
  /// read back to the CPU.
  Future<String?> probeVulkan(int phase) async {
    return _channel.invokeMethod<String>('probeVulkan', {
      'handle': _handle,
      'phase': phase,
    });
  }

  /// Allocates the AHardwareBuffer that the Vulkan side will write into and
  /// imports it as a GL texture. Idempotent per size.
  Future<bool> prepareAhb(int width, int height) async {
    final ok = await _channel.invokeMethod<bool>('prepareAhb', {
      'handle': _handle,
      'width': width,
      'height': height,
    });
    return ok ?? false;
  }

  /// Presents whatever the AHardwareBuffer currently holds. No CPU copy and no
  /// upload happen on this path.
  Future<bool> presentAhb() async {
    final ok = await _channel.invokeMethod<bool>('presentAhb', {'handle': _handle});
    return ok ?? false;
  }

  /// Diagnostic: fills the AHardwareBuffer from the CPU with an
  /// orientation-readable pattern (white band on the first 48 rows, red ramp
  /// across, green ramp down, blue 128) and presents it, proving the
  /// AHB -> EGLImage -> GL -> Flutter chain.
  Future<bool> drawAhbStandIn(int width, int height) async {
    final ok = await _channel.invokeMethod<bool>('drawAhbStandIn', {
      'handle': _handle,
      'width': width,
      'height': height,
    });
    return ok ?? false;
  }

  Future<void> release() async {
    final handle = _handle;
    _handle = '';
    await _channel.invokeMethod<void>('release', {'handle': handle});
  }
}

/// Diagnostic: renders one external texture with the native test pattern so the
/// display path can be checked by eye.
class ReaderTextureProbe extends StatefulWidget {
  const ReaderTextureProbe({super.key, this.width = 200, this.height = 300});

  final int width;
  final int height;

  @override
  State<ReaderTextureProbe> createState() => _ReaderTextureProbeState();
}

class _ReaderTextureProbeState extends State<ReaderTextureProbe> {
  ReaderTexture? _texture;
  Timer? _phaseTimer;
  int _phase = 0;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final texture = await ReaderTexture.create(widget.width, widget.height);
    if (texture == null) {
      return;
    }
    // Milestone B1.5: Dart -> native memcpy -> AHardwareBuffer -> EGLImage ->
    // GL -> Flutter. The pixels come from Dart so this is exactly the shape the
    // enhanced-page hand-off will take (worker thread produces RGBA, the
    // compositor samples the same buffer).
    final stopwatch = Stopwatch()..start();
    final ok = await texture.blitAhb(
      _diagnosticPattern(widget.width, widget.height),
      widget.width,
      widget.height,
    );
    Log.info(
      'ReaderTexture',
      'ahb blit ${widget.width}x${widget.height} ok=$ok in ${stopwatch.elapsedMilliseconds}ms',
    );
    if (!mounted) {
      await texture.release();
      return;
    }
    setState(() => _texture = texture);
    await _runVulkanProbe(texture);
    _phaseTimer = Timer.periodic(const Duration(milliseconds: 900), (_) {
      _phase = (_phase + 1) & 1;
      _runVulkanProbe(texture);
    });
  }

  /// Milestone C probe: Vulkan writes the AHB, GL samples it. The parity stripes
  /// in the shader flip with [phase], so a stale frame is visible by eye.
  Future<void> _runVulkanProbe(ReaderTexture texture) async {
    final stopwatch = Stopwatch()..start();
    final message = await texture.probeVulkan(_phase);
    Log.info(
      'ReaderTexture',
      'vulkan probe phase=$_phase -> $message in ${stopwatch.elapsedMilliseconds}ms',
    );
  }

  /// Orientation-readable pattern: white band on the first 48 rows, then a red
  /// ramp across, a green ramp down, blue 128.
  static Uint8List _diagnosticPattern(int width, int height) {
    final pixels = Uint8List(width * height * 4);
    var offset = 0;
    for (var y = 0; y < height; y++) {
      final green = (y * 255 ~/ height) & 0xff;
      for (var x = 0; x < width; x++) {
        if (y < 48) {
          pixels[offset] = 255;
          pixels[offset + 1] = 255;
          pixels[offset + 2] = 255;
        } else {
          pixels[offset] = (x * 255 ~/ width) & 0xff;
          pixels[offset + 1] = green;
          pixels[offset + 2] = 128;
        }
        pixels[offset + 3] = 255;
        offset += 4;
      }
    }
    return pixels;
  }

  @override
  void dispose() {
    _phaseTimer?.cancel();
    _phaseTimer = null;
    final texture = _texture;
    _texture = null;
    texture?.release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final texture = _texture;
    if (texture == null) {
      return SizedBox(width: widget.width.toDouble(), height: widget.height.toDouble());
    }
    return SizedBox(
      width: widget.width.toDouble(),
      height: widget.height.toDouble(),
      child: Texture(textureId: texture.textureId),
    );
  }
}

/// Renders an ACNet-enhanced page straight out of an AHardwareBuffer.
///
/// Why: turning a page into a `ui.Image` costs 17~36 ms on the UI isolate (a
/// ~15 MB `ImmutableBuffer` copy plus the codec), and the first draw of that
/// image uploads another ~14.8 MB on the raster thread. Writing the same RGBA
/// into an AHardwareBuffer and showing it as a Flutter external texture skips
/// both: only one linear memcpy remains, and it runs on the platform thread.
const bool readerTexturePages = true;

class EnhancedPageTexture extends StatefulWidget {
  const EnhancedPageTexture({
    super.key,
    required this.pageKey,
    required this.pixels,
  });

  /// Identity of this page's picture (chapter key + page number).
  final String pageKey;

  final AcnetPixels pixels;

  @override
  State<EnhancedPageTexture> createState() => _EnhancedPageTextureState();
}

class _EnhancedPageTextureState extends State<EnhancedPageTexture> {
  ReaderTexture? _texture;

  @override
  void initState() {
    super.initState();
    _acquire();
  }

  @override
  void didUpdateWidget(EnhancedPageTexture oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pageKey != widget.pageKey ||
        !identical(oldWidget.pixels, widget.pixels)) {
      _acquire();
    }
  }

  Future<void> _acquire() async {
    final texture = await PageTexturePool.instance.acquire(
      widget.pageKey,
      widget.pixels,
    );
    if (!mounted) return;
    setState(() => _texture = texture);
  }

  @override
  Widget build(BuildContext context) {
    final texture = _texture;
    if (texture == null) return const SizedBox.shrink();
    return AspectRatio(
      aspectRatio: texture.width / texture.height,
      child: Texture(textureId: texture.textureId),
    );
  }
}

/// Keeps a few page textures alive: scrolling back and forth re-enters the same
/// pages, and rebuilding a texture costs another full buffer copy.
class PageTexturePool {
  PageTexturePool._();

  static final PageTexturePool instance = PageTexturePool._();

  static const int _maxTextures = 3;

  final Map<String, ReaderTexture> _assigned = {};
  final List<String> _order = [];
  final List<ReaderTexture> _idle = [];

  Future<ReaderTexture?> acquire(String key, AcnetPixels pixels) async {
    final existing = _assigned[key];
    if (existing != null &&
        existing.width == pixels.width &&
        existing.height == pixels.height) {
      _order.remove(key);
      _order.add(key);
      return existing;
    }
    if (existing != null) {
      _assigned.remove(key);
      _order.remove(key);
      _idle.add(existing);
    }
    ReaderTexture? texture;
    for (var i = _idle.length - 1; i >= 0; i--) {
      final candidate = _idle[i];
      if (candidate.width == pixels.width &&
          candidate.height == pixels.height) {
        _idle.removeAt(i);
        texture = candidate;
        break;
      }
    }
    texture ??= await ReaderTexture.create(pixels.width, pixels.height);
    if (texture == null) return null;
    final stopwatch = Stopwatch()..start();
    final ok = await texture.blitAhb(pixels.rgba, pixels.width, pixels.height);
    if (!ok) {
      _idle.add(texture);
      return null;
    }
    Log.info(
      'ReaderTexture',
      'page ${pixels.width}x${pixels.height} blit '
          '${stopwatch.elapsedMilliseconds}ms key=$key',
    );
    _assigned[key] = texture;
    _order.add(key);
    while (_order.length > _maxTextures) {
      final oldest = _order.removeAt(0);
      final evicted = _assigned.remove(oldest);
      // Kept alive in [_idle] instead of released: a page just scrolled out is
      // usually the next one scrolled back in, and re-creating the EGLImage is
      // far more expensive than one more blit.
      if (evicted != null) _idle.add(evicted);
    }
    return texture;
  }
}

/// One published page inside the native slot pool.
class PageTextureSlot {
  const PageTextureSlot(this.index, this.textureId, this.width, this.height);

  final int index;
  final int textureId;
  final int width;
  final int height;
}

/// Dart handle on the native pool of AHardwareBuffer-backed page textures.
///
/// The upscale worker fills a slot with a Vulkan copy of the finished page, so
/// showing that page costs no `ui.Image` build and no texture upload: the
/// compositor samples the very buffer ACNet wrote.
class PageTextureSlots {
  static const MethodChannel _channel = MethodChannel('venera/reader_texture');

  static List<int> textureIds = const [];
  static bool _created = false;

  static bool get isAvailable => _created && textureIds.isNotEmpty;

  static Future<bool> ensure(int count, int width, int height) async {
    if (_created) {
      return true;
    }
    try {
      final ids = await _channel.invokeListMethod<int>('createPageSlots', {
        'count': count,
        'width': width,
        'height': height,
      });
      if (ids == null || ids.isEmpty) {
        return false;
      }
      textureIds = ids;
      _created = true;
      Log.info('ReaderTexture', 'page slots ready: $ids ${width}x$height');
      return true;
    } catch (e) {
      Log.info('ReaderTexture', 'page slots failed: $e');
      return false;
    }
  }

  /// Decodes the enhanced page stored at [path] and writes it into a slot.
  ///
  /// Used for pages restored from an earlier session: they have pixels on disk
  /// but no texture, so the reader would otherwise decode a 3.7MP image and
  /// upload 14.8MB on the first draw.
  static Future<bool> putPixels(
      int token, String path, int width, int height) async {
    if (!_created || token == 0) return false;
    try {
      return await _channel.invokeMethod<bool>('putPagePixels', {
            'token': '$token',
            'path': path,
            'width': width,
            'height': height,
          }) ??
          false;
    } catch (e) {
      return false;
    }
  }

  static Future<PageTextureSlot?> forToken(int token) async {
    if (!_created || token == 0) {
      return null;
    }
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>(
        'pageSlotForToken',
        {'token': '$token'},
      );
      if (map == null) {
        return null;
      }
      final index = (map['index'] as num?)?.toInt();
      final textureId = (map['textureId'] as num?)?.toInt();
      final width = (map['width'] as num?)?.toInt();
      final height = (map['height'] as num?)?.toInt();
      if (index == null || textureId == null || width == null || height == null) {
        return null;
      }
      return PageTextureSlot(index, textureId, width, height);
    } catch (e) {
      return null;
    }
  }

  static Future<bool> present(int index) async {
    try {
      return await _channel.invokeMethod<bool>('presentPageSlot', {
            'index': index,
          }) ??
          false;
    } catch (e) {
      return false;
    }
  }

  static Future<void> pin(List<int> tokens) async {
    if (!_created) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('pinTokens', {'tokens': tokens});
    } catch (e) {
      // Pinning is best effort: a missed pin only costs a re-render.
    }
  }

  static Future<void> release() async {
    if (!_created) {
      return;
    }
    _created = false;
    textureIds = const [];
    try {
      await _channel.invokeMethod<void>('releasePageSlots');
    } catch (e) {
      // Ignore: the engine tears the producers down with the activity.
    }
  }
}

/// Draws one published page straight from its external texture.
class PageTextureView extends StatefulWidget {
  const PageTextureView({super.key, required this.slot});

  final PageTextureSlot slot;

  @override
  State<PageTextureView> createState() => _PageTextureViewState();
}

class _PageTextureViewState extends State<PageTextureView> {
  @override
  void initState() {
    super.initState();
    unawaited(PageTextureSlots.present(widget.slot.index));
  }

  @override
  void didUpdateWidget(covariant PageTextureView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.slot.index != widget.slot.index) {
      unawaited(PageTextureSlots.present(widget.slot.index));
    }
  }

  @override
  Widget build(BuildContext context) {
    final slot = widget.slot;
    final aspect = slot.height == 0 ? 0.75 : slot.width / slot.height;
    return AspectRatio(
      aspectRatio: aspect,
      child: Texture(textureId: slot.textureId),
    );
  }
}
