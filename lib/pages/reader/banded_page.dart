import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// One enhanced page, stored as a stack of horizontal bands.
///
/// A Flutter `Image` widget hands the engine a whole page as a single texture:
/// a 1462x2050 enhanced page costs one ~12 MB upload the first time it paints,
/// measured at 20-30 ms of raster time, i.e. a dropped frame on a 144 Hz panel.
/// mihon-webdav avoids that by rendering pages through SubsamplingScaleImageView,
/// which decodes and uploads only the tiles that are on screen.
///
/// This file is the same idea inside Flutter, without the `Image` widget: the
/// bands are decoded into `ui.Image` tiles by [AcnetTileCache] one at a time and
/// painted with a `CustomPaint`. Each tile therefore uploads on its own frame,
/// and a tile that is already decoded is never decoded again.
class BandedPageData {
  const BandedPageData({
    required this.width,
    required this.height,
    required this.bandHeight,
    required this.files,
    this.full,
  });

  final int width;
  final int height;
  final int bandHeight;
  final List<File> files;

  /// Whole page at low resolution, painted under the bands so a page is never
  /// blank while its tiles decode.
  final File? full;
}

/// Decodes band files into GPU images a few at a time.
///
/// Tiles are decoded one per tick: the engine uploads an image on the first
/// frame that draws it, so pacing the decodes paces the uploads. Without this
/// pacing a page arrives as one burst of 17 textures, which measured *worse*
/// than the single big upload it replaced.
class AcnetTileCache {
  AcnetTileCache._();

  static final AcnetTileCache instance = AcnetTileCache._();

  static const int _maxImages = 28;
  static const int _decodeGapMs = 8;

  final Map<String, ui.Image> _images = {};
  final Map<String, int> _used = {};
  final Set<String> _loading = {};
  final List<_Pending> _queue = [];
  bool _pumping = false;
  int _tick = 0;

  /// Bumped whenever a tile becomes available, so pages repaint.
  ///
  /// Coalesced to one bump per frame: notifying per tile rebuilt every visible
  /// page up to 17 times per page, which showed up as scroll stutter.
  final ValueNotifier<int> revision = ValueNotifier(0);
  bool _notifyScheduled = false;

  void _scheduleNotify() {
    if (_notifyScheduled) return;
    _notifyScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _notifyScheduled = false;
      revision.value++;
    });
  }

  ui.Image? image(String path) {
    final image = _images[path];
    if (image != null) _used[path] = ++_tick;
    return image;
  }

  /// Queues [path] for decoding. Cheap to call every frame.
  void request(String path, {int? targetWidth}) {
    if (_images.containsKey(path) || _loading.contains(path)) return;
    if (_queue.any((p) => p.path == path)) return;
    _queue.add(_Pending(path, targetWidth));
    unawaited(_pump());
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    while (_queue.isNotEmpty) {
      final pending = _queue.removeAt(0);
      if (_images.containsKey(pending.path)) continue;
      _loading.add(pending.path);
      try {
        final bytes = await File(pending.path).readAsBytes();
        final codec = await ui.instantiateImageCodec(
          bytes,
          targetWidth: pending.targetWidth,
        );
        final frame = await codec.getNextFrame();
        _evict();
        _images[pending.path] = frame.image;
        _used[pending.path] = ++_tick;
        _scheduleNotify();
      } catch (_) {
        // A missing or half-written band stays absent; the page keeps showing
        // the placeholder underneath it.
      } finally {
        _loading.remove(pending.path);
      }
      // Let the frame that uploaded this tile finish before the next decode.
      await Future.delayed(const Duration(milliseconds: _decodeGapMs));
    }
    _pumping = false;
  }

  void _evict() {
    while (_images.length >= _maxImages) {
      String? oldest;
      var best = 1 << 30;
      _used.forEach((key, value) {
        if (value < best) {
          best = value;
          oldest = key;
        }
      });
      if (oldest == null) return;
      _images.remove(oldest)?.dispose();
      _used.remove(oldest);
    }
  }
}

class _Pending {
  _Pending(this.path, this.targetWidth);

  final String path;
  final int? targetWidth;
}

class BandedPage extends StatefulWidget {
  const BandedPage({
    super.key,
    required this.data,
    required this.width,
    required this.height,
    required this.fit,
  });

  final BandedPageData data;
  final double? width;
  final double? height;
  final BoxFit fit;

  @override
  State<BandedPage> createState() => _BandedPageState();
}

class _BandedPageState extends State<BandedPage> {
  ScrollPosition? _position;
  bool _checkScheduled = false;

  /// Inclusive range of band indices that are close to the viewport. One
  /// listener for the whole page: a listener per band meant dozens of
  /// `getOffsetToReveal` calls in every frame of a scroll.
  int _first = 0;
  int _last = -1;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.maybeOf(context)?.position;
    if (position != _position) {
      _position?.removeListener(_onScroll);
      _position = position;
      _position?.addListener(_onScroll);
    }
    _scheduleCheck();
  }

  @override
  void dispose() {
    _position?.removeListener(_onScroll);
    super.dispose();
  }

  void _onScroll() => _scheduleCheck();

  void _scheduleCheck() {
    if (_checkScheduled) return;
    _checkScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkScheduled = false;
      if (!mounted) return;
      final box = context.findRenderObject();
      final position = _position;
      if (box is! RenderBox || !box.hasSize || position == null) return;
      final viewport = RenderAbstractViewport.maybeOf(box);
      if (viewport == null) return;
      final top = viewport.getOffsetToReveal(box, 0).offset;
      final bottom = top + box.size.height;
      final pixels = position.pixels;
      final extent = position.viewportDimension;
      if (bottom < pixels || top > pixels + extent) return;

      final bandCount = widget.data.files.length;
      if (bandCount == 0) return;
      final scale = box.size.width / widget.data.width;
      final bandHeight = widget.data.bandHeight * scale;
      if (bandHeight <= 0) return;
      // One band of slack: the next band starts decoding before it is needed,
      // without pulling in bands that are a screen away.
      final slack = bandHeight;
      final first = math.max(0, ((pixels - slack - top) / bandHeight).floor());
      final last = math.min(
        bandCount - 1,
        ((pixels + extent + slack - top) / bandHeight).ceil(),
      );
      if (first != _first || last != _last) {
        setState(() {
          _first = first;
          _last = last;
        });
      }
      _requestTiles(first, last);
    });
  }

  void _requestTiles(int first, int last) {
    final cache = AcnetTileCache.instance;
    final full = widget.data.full;
    if (full != null) cache.request(full.path, targetWidth: 240);
    for (var i = first; i <= last; i++) {
      cache.request(widget.data.files[i].path);
    }
  }

  @override
  Widget build(BuildContext context) {
    final vertical = widget.width == double.infinity || widget.height == null;
    if (!vertical) {
      // Horizontal continuous mode stacks pages along the width axis; bands
      // would have to be vertical strips, so that mode keeps the plain image.
      return const SizedBox.shrink();
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final slot = constraints.maxWidth;
        final data = widget.data;
        if (!slot.isFinite || slot <= 0 || data.width <= 0) {
          return const SizedBox.shrink();
        }
        final scale = slot / data.width;
        final pageHeight = data.height * scale;
        if (_last < 0) {
          // First layout: start filling the page without waiting for a scroll
          // notification.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _scheduleCheck();
          });
        }
        return RepaintBoundary(
          child: SizedBox(
            width: slot,
            height: pageHeight,
            child: ValueListenableBuilder<int>(
              valueListenable: AcnetTileCache.instance.revision,
              builder: (context, _, __) {
                return CustomPaint(
                  size: Size(slot, pageHeight),
                  painter: _TiledPagePainter(
                    data: data,
                    scale: scale,
                    slot: slot,
                    first: _first,
                    last: _last,
                    cache: AcnetTileCache.instance,
                    revision: AcnetTileCache.instance.revision.value,
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }
}

class _TiledPagePainter extends CustomPainter {
  _TiledPagePainter({
    required this.data,
    required this.scale,
    required this.slot,
    required this.first,
    required this.last,
    required this.cache,
    required this.revision,
  });

  final BandedPageData data;
  final double scale;
  final double slot;
  final int first;
  final int last;
  final AcnetTileCache cache;

  /// Tile cache generation: a new tile means the page has more to draw.
  final int revision;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..filterQuality = FilterQuality.medium;

    // Blurry whole-page preview first: a page is never blank, and its texture
    // is tiny (a 240 px wide decode).
    final full = data.full;
    if (full != null) {
      final preview = cache.image(full.path);
      if (preview != null) {
        canvas.drawImageRect(
          preview,
          Rect.fromLTWH(
            0,
            0,
            preview.width.toDouble(),
            preview.height.toDouble(),
          ),
          Rect.fromLTWH(0, 0, slot, data.height * scale),
          paint,
        );
      }
    }

    if (last < first) return;
    for (var i = first; i <= last; i++) {
      final band = cache.image(data.files[i].path);
      if (band == null) continue;
      final destTop = i * data.bandHeight * scale;
      final remaining = data.height - i * data.bandHeight;
      final destHeight =
          math.min(data.bandHeight, remaining).toDouble() * scale;
      canvas.drawImageRect(
        band,
        Rect.fromLTWH(0, 0, band.width.toDouble(), band.height.toDouble()),
        Rect.fromLTWH(0, destTop, slot, destHeight),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_TiledPagePainter oldDelegate) {
    return oldDelegate.first != first ||
        oldDelegate.last != last ||
        oldDelegate.slot != slot ||
        oldDelegate.data != data ||
        oldDelegate.revision != revision;
  }
}
