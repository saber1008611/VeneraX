import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:venera/foundation/reader_band_decoder.dart';

/// Paints a very tall raw page from native region decodes.
///
/// Only the bands intersecting the viewport (plus one on each side) are
/// decoded and uploaded. A 1200x20000 strip therefore costs a few 1200x768
/// textures instead of one 24 MP texture, and the decode happens as the band
/// enters rather than on the frame the whole page appears.
class BandedRawImage extends StatefulWidget {
  const BandedRawImage({
    super.key,
    required this.path,
    required this.imageWidth,
    required this.imageHeight,
    required this.backgroundColor,
  });

  final String path;
  final int imageWidth;
  final int imageHeight;
  final Color backgroundColor;

  @override
  State<BandedRawImage> createState() => _BandedRawImageState();
}

class _BandedRawImageState extends State<BandedRawImage> {
  static const int bandHeight = 768;
  static const int maxCachedBands = 12;

  final _bands = <int, ui.Image>{};
  final _loading = <int>{};
  int _first = -1;
  int _last = -2;
  ScrollPosition? _position;
  bool _scheduled = false;
  bool _closed = false;

  int get _bandCount => (widget.imageHeight / bandHeight).ceil();

  @override
  void initState() {
    super.initState();
    unawaited(ReaderBandDecoder.open(widget.path));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.maybeOf(context)?.position;
    if (!identical(position, _position)) {
      _position?.removeListener(_scheduleUpdate);
      _position = position;
      _position?.addListener(_scheduleUpdate);
    }
    _scheduleUpdate();
  }

  @override
  void dispose() {
    _position?.removeListener(_scheduleUpdate);
    for (final image in _bands.values) {
      image.dispose();
    }
    _bands.clear();
    if (!_closed) {
      _closed = true;
      unawaited(ReaderBandDecoder.close(widget.path));
    }
    super.dispose();
  }

  void _scheduleUpdate() {
    if (_scheduled || !mounted) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted) _updateVisible();
    });
  }

  void _updateVisible() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || box.size.width <= 0) return;
    final scrollable = Scrollable.maybeOf(context);
    final viewportBox = scrollable?.context.findRenderObject();
    final viewportTop = viewportBox is RenderBox
        ? viewportBox.localToGlobal(Offset.zero).dy
        : 0.0;
    final viewportHeight =
        scrollable?.position.viewportDimension ??
        MediaQuery.sizeOf(context).height;
    final scale = box.size.width / widget.imageWidth;
    if (!scale.isFinite || scale <= 0) return;
    final top = box.localToGlobal(Offset.zero).dy;
    final visibleTop = ((viewportTop - top) / scale).clamp(
      0.0,
      widget.imageHeight.toDouble(),
    );
    final visibleBottom = ((viewportTop + viewportHeight - top) / scale).clamp(
      0.0,
      widget.imageHeight.toDouble(),
    );
    final first = ((visibleTop ~/ bandHeight) - 1)
        .clamp(0, _bandCount - 1)
        .toInt();
    final last = ((visibleBottom / bandHeight).ceil() + 1)
        .clamp(0, _bandCount - 1)
        .toInt();
    if (first == _first && last == _last) return;
    _first = first;
    _last = last;
    for (var i = first; i <= last; i++) {
      _requestBand(i);
    }
    _evictFarBands();
    if (mounted) setState(() {});
  }

  Future<void> _requestBand(int index) async {
    if (_bands.containsKey(index) || !_loading.add(index)) return;
    final box = context.findRenderObject();
    final width = box is RenderBox && box.hasSize
        ? (box.size.width * MediaQuery.devicePixelRatioOf(context)).round()
        : widget.imageWidth;
    final top = index * bandHeight;
    final bottom = (top + bandHeight).clamp(0, widget.imageHeight).toInt();
    final image = await ReaderBandDecoder.decodeBand(
      path: widget.path,
      left: 0,
      top: top,
      right: widget.imageWidth,
      bottom: bottom,
      targetWidth: width.clamp(1, widget.imageWidth),
    );
    _loading.remove(index);
    if (!mounted || image == null) {
      image?.dispose();
      return;
    }
    _bands[index]?.dispose();
    _bands[index] = image;
    _evictFarBands();
    setState(() {});
  }

  void _evictFarBands() {
    if (_bands.length <= maxCachedBands) return;
    final keep = <int>{for (var i = _first; i <= _last; i++) i};
    for (final key in _bands.keys.toList()) {
      if (keep.contains(key)) continue;
      _bands.remove(key)?.dispose();
      if (_bands.length <= maxCachedBands) break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        if (!width.isFinite || width <= 0) return const SizedBox.shrink();
        final scale = width / widget.imageWidth;
        final height = widget.imageHeight * scale;
        return RepaintBoundary(
          child: CustomPaint(
            size: Size(width, height),
            painter: _BandPainter(
              bands: Map<int, ui.Image>.of(_bands),
              scale: scale,
              imageHeight: widget.imageHeight,
              backgroundColor: widget.backgroundColor,
            ),
          ),
        );
      },
    );
  }
}

class _BandPainter extends CustomPainter {
  _BandPainter({
    required this.bands,
    required this.scale,
    required this.imageHeight,
    required this.backgroundColor,
  });

  final Map<int, ui.Image> bands;
  final double scale;
  final int imageHeight;
  final Color backgroundColor;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = backgroundColor);
    final paint = Paint()..filterQuality = FilterQuality.low;
    for (final entry in bands.entries) {
      final index = entry.key;
      final image = entry.value;
      final top = index * _BandedRawImageState.bandHeight * scale;
      final remaining = imageHeight - index * _BandedRawImageState.bandHeight;
      final destHeight =
          remaining.clamp(0, _BandedRawImageState.bandHeight).toDouble() *
          scale;
      canvas.drawImageRect(
        image,
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        Rect.fromLTWH(0, top, size.width, destHeight),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_BandPainter oldDelegate) =>
      oldDelegate.bands != bands ||
      oldDelegate.scale != scale ||
      oldDelegate.imageHeight != imageHeight;
}
