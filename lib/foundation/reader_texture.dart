import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:venera/foundation/log.dart';

/// Dart handle on the native pool of AHardwareBuffer-backed page textures.
///
/// Why: turning a page into a `ui.Image` costs 17~36ms on the UI isolate (a
/// ~15MB `ImmutableBuffer` copy plus the codec), and the first draw of that
/// image uploads another ~14.8MB on the raster thread. The upscale worker fills
/// a slot with a Vulkan copy of the finished page instead, so showing that page
/// costs no `ui.Image` build and no texture upload: the compositor samples the
/// very buffer ACNet wrote (see `android/app/src/main/cpp/flutter_texture.cpp`).
class PageTextureSlot {
  const PageTextureSlot(this.index, this.textureId, this.width, this.height);

  final int index;
  final int textureId;
  final int width;
  final int height;
}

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
  /// upload 14.8MB on the first draw. [width]/[height] of 0 keep the decoded
  /// size.
  static Future<bool> putPixels(
    int token,
    String path,
    int width,
    int height,
  ) async {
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
      if (index == null ||
          textureId == null ||
          width == null ||
          height == null) {
        return null;
      }
      return PageTextureSlot(index, textureId, width, height);
    } catch (e) {
      return null;
    }
  }

  static Future<bool> present(int index, int token) async {
    if (!_created || token == 0) return false;
    try {
      return await _channel.invokeMethod<bool>('presentPageSlot', {
            'index': index,
            'token': '$token',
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
  // The slot's surface is produced when the texture is published (see
  // AcnetUpscaler._publishPageTexture / _fillTextureFromCache). Presenting it
  // again from the widget would put an EGL draw + swap inside the landing
  // frame; this widget only samples the ready surface.

  @override
  Widget build(BuildContext context) {
    final slot = widget.slot;
    final aspect = slot.height == 0 ? 0.75 : slot.width / slot.height;
    // AspectRatio would be overruled by tight constraints: the continuous
    // reader places this with Positioned.fill inside a page box whose height is
    // pinned to a (possibly estimated) ratio, and a `Texture` stretches to
    // whatever box it is given. Fitting a box of its own aspect ratio inside
    // that space keeps the enhanced copy undistorted even when the pin is a few
    // percent off — the same letterbox the raw layer gets from BoxFit.contain.
    return Center(
      child: AspectRatio(
        aspectRatio: aspect,
        child: Texture(textureId: slot.textureId),
      ),
    );
  }
}
