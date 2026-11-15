import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:venera/foundation/log.dart';

/// Shows one enhanced page through a native GPU surface.
///
/// Flutter uploads an image the first time it paints it, and an enhanced page
/// is 3.7 MP (15 MB) — far beyond a 144 Hz frame budget, so every page scrolled
/// into view used to cost one over-budget frame however the upscaler was
/// scheduled. Here the file never enters Flutter's image pipeline: the native
/// side decodes it in bands on its own thread and draws them onto a surface, so
/// the reader only composites a texture it already owns.
///
/// Falls back to nothing (an empty box) when the plugin is unavailable, so a
/// desktop build simply never shows it.
class AcnetTiledSurface extends StatefulWidget {
  const AcnetTiledSurface({super.key, required this.path});

  /// Absolute path of the enhanced PNG.
  final String path;

  @override
  State<AcnetTiledSurface> createState() => _AcnetTiledSurfaceState();
}

/// Allocates the texture for [path] while the view is idle.
///
/// The allocation itself (a full-page BufferQueue slot) is what lands in a
/// frame; doing it a page early moves that cost out of the scroll entirely.
Future<void> warmAcnetSurface(String path) async {
  try {
    await _surfaceChannel.invokeMethod('warm', {'path': path});
  } catch (_) {
    // The native side is Android-only; everywhere else this is a no-op.
  }
}

const MethodChannel _surfaceChannel = MethodChannel('venera/acnet_surface');

class _AcnetTiledSurfaceState extends State<AcnetTiledSurface> {
  static const MethodChannel _channel = _surfaceChannel;

  static bool _supported = true;

  int? _id;

  @override
  void initState() {
    super.initState();
    unawaited(_create());
  }

  Future<void> _create() async {
    if (!_supported) return;
    int? id;
    try {
      id = await _channel.invokeMethod<int>('create', {'path': widget.path});
    } on MissingPluginException {
      _supported = false;
    } on PlatformException catch (e) {
      _supported = false;
      Log.warning('AcnetSurface', 'Unavailable: ${e.message}');
    } catch (e) {
      Log.warning('AcnetSurface', 'Create failed: $e');
    }
    if (!mounted) {
      if (id != null) unawaited(_release());
      return;
    }
    if (id != null) setState(() => _id = id);
  }

  /// Drops this widget's reference. The native side keeps the texture resident
  /// so scrolling back to the page reuses it instead of decoding again; it only
  /// frees the oldest idle ones when the pool is full.
  Future<void> _release() async {
    try {
      await _channel.invokeMethod('release', {'path': widget.path});
    } catch (_) {
      // The engine may already be gone; nothing to clean up then.
    }
  }

  @override
  void dispose() {
    if (_id != null) unawaited(_release());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final id = _id;
    if (id == null) return const SizedBox.expand();
    return Texture(textureId: id);
  }
}
