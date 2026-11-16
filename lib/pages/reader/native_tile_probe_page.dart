import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:venera/foundation/log.dart';

/// EXPERIMENT (milestone 1): pages drawn by a native tile renderer, inside a
/// real Flutter scroll view.
///
/// The Flutter reader shows a page as one texture and pays for it on the frame
/// the image arrives. The native view here decodes only the visible 512px
/// squares of one page, so a page costs a few small textures instead of one
/// huge one. This screen exists to answer the go/no-go question before any
/// reader code is touched: **while Flutter scrolls, does a platform view keep
/// up (no tearing, no stretch, no extra jank)?** A previous attempt at native
/// tiled rendering failed exactly there.
///
/// The scroll is driven from Dart on purpose: `adb shell input` cannot inject
/// touches into this app on every device, and an automatic scroll is also a
/// more reproducible measurement than a hand swipe.
class NativeTileProbeApp extends StatelessWidget {
  const NativeTileProbeApp({super.key});

  static const String imagePath =
      '/data/data/io.github.kyosee.venera/files/tileprobe.webp';

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(),
      home: const NativeTileProbePage(imagePath: imagePath),
    );
  }
}

class NativeTileProbePage extends StatefulWidget {
  const NativeTileProbePage({super.key, required this.imagePath});

  final String imagePath;

  @override
  State<NativeTileProbePage> createState() => NativeTileProbePageState();
}

class NativeTileProbePageState extends State<NativeTileProbePage> {
  /// Height of one page slot, in logical pixels.
  static const double pageHeight = 760;

  static const int pageCount = 6;

  final ScrollController scroll = ScrollController();
  final Map<int, MethodChannel> channels = {};
  int imageHeight = 0;
  int imageWidth = 0;
  String stats = '';
  double offset = 0;

  /// false = native tiles, true = the plain Flutter image path. Both modes use
  /// the same scroll driver and the same picture, so their frame reports are
  /// comparable; the modes alternate automatically to keep a run hands free.
  bool flutterMode = false;
  String get modeName => flutterMode ? 'flutter' : 'native';

  /// Frame timing, mirrored from the reader's own probe so the same report
  /// lines can be compared.
  int _frames = 0;
  int _missed = 0;
  int _janky = 0;
  int _buildSumUs = 0;
  int _rasterSumUs = 0;
  int _worstBuildUs = 0;
  int _worstRasterUs = 0;

  @override
  void initState() {
    super.initState();
    scroll.addListener(() {
      final next = scroll.offset;
      if ((next - offset).abs() < 0.5) return;
      offset = next;
      if (mounted) setState(() {});
    });
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    _pollStats();
    _autoScroll();
    _autoToggle();
  }

  @override
  void dispose() {
    SchedulerBinding.instance.removeTimingsCallback(_onTimings);
    scroll.dispose();
    super.dispose();
  }

  void _onTimings(List<FrameTiming> timings) {
    const budget = 16667;
    for (final t in timings) {
      final buildUs = t.buildDuration.inMicroseconds;
      final rasterUs = t.rasterDuration.inMicroseconds;
      final totalUs = t.totalSpan.inMicroseconds;
      _frames++;
      _buildSumUs += buildUs;
      _rasterSumUs += rasterUs;
      if (buildUs > _worstBuildUs) _worstBuildUs = buildUs;
      if (rasterUs > _worstRasterUs) _worstRasterUs = rasterUs;
      if (totalUs > budget * 2) {
        _janky++;
      } else if (totalUs > budget) {
        _missed++;
      }
    }
    if (_frames >= 90) {
      final frames = _frames;
      Log.info(
        'TileProbe',
        'mode=$modeName frames=$frames janky=$_janky missed=$_missed '
            'build90=${_buildSumUs ~/ frames ~/ 1000} '
            'raster90=${_rasterSumUs ~/ frames ~/ 1000} '
            'maxBuild=$_worstBuildUs maxRaster=$_worstRasterUs '
            'offset=${scroll.hasClients ? scroll.offset.toStringAsFixed(0) : "-"}',
      );
      _frames = 0;
      _missed = 0;
      _janky = 0;
      _buildSumUs = 0;
      _rasterSumUs = 0;
      _worstBuildUs = 0;
      _worstRasterUs = 0;
    }
  }

  /// Alternates the two rendering paths so one unattended run measures both.
  /// A `tilemode` file next to the test image pins one mode instead, which is
  /// what the timing runs use: same build, same content, one variable.
  Future<void> _autoToggle() async {
    try {
      final file = File(
        NativeTileProbeApp.imagePath.replaceFirst('tileprobe.webp', 'tilemode'),
      );
      if (await file.exists()) {
        final mode = (await file.readAsString()).trim();
        if (mode == 'native' || mode == 'flutter') {
          if (mounted) setState(() => flutterMode = mode == 'flutter');
          return;
        }
      }
    } catch (_) {}
    while (mounted) {
      await Future.delayed(const Duration(seconds: 12));
      if (!mounted) return;
      setState(() => flutterMode = !flutterMode);
    }
  }

  /// Scrolls up and down forever so a measurement window always has motion.
  Future<void> _autoScroll() async {
    while (mounted) {
      if (!scroll.hasClients || scroll.position.maxScrollExtent <= 0) {
        await Future.delayed(const Duration(milliseconds: 200));
        continue;
      }
      final max = scroll.position.maxScrollExtent;
      await scroll.animateTo(
        max,
        duration: const Duration(milliseconds: 2600),
        curve: Curves.easeInOut,
      );
      if (!mounted) return;
      await scroll.animateTo(
        0,
        duration: const Duration(milliseconds: 2600),
        curve: Curves.easeInOut,
      );
      if (!mounted) return;
      await Future.delayed(const Duration(milliseconds: 600));
    }
  }

  Future<void> _pollStats() async {
    while (mounted) {
      await Future.delayed(const Duration(seconds: 1));
      if (!mounted) return;
      var decodes = 0;
      var tiles = 0;
      var worstDraw = 0;
      for (final channel in channels.values) {
        try {
          final map = await channel.invokeMethod<Map>('stats');
          if (map == null) continue;
          decodes += (map['decodes'] as num?)?.toInt() ?? 0;
          tiles += (map['tiles'] as num?)?.toInt() ?? 0;
          final draw = (map['lastDrawMicros'] as num?)?.toInt() ?? 0;
          if (draw > worstDraw) worstDraw = draw;
        } on PlatformException {
          return;
        }
      }
      if (!mounted) return;
      setState(() {
        stats = 'views=${channels.length} decodes=$decodes '
            'tileMB=${(tiles / 1048576).toStringAsFixed(1)} '
            'draw=${worstDraw}us off=${scroll.offset.toStringAsFixed(0)}';
      });
    }
  }

  Future<void> _attach(int id) async {
    final channel = MethodChannel('venera/reader_tiles_$id');
    channels[id] = channel;
    try {
      final size = await channel.invokeMethod<Map>('setPage', {
        'path': widget.imagePath,
      });
      imageHeight = (size?['height'] as num?)?.toInt() ?? 0;
      imageWidth = (size?['width'] as num?)?.toInt() ?? 0;
    } on PlatformException catch (e) {
      debugPrint('setPage failed: $e');
    }
  }

  /// The slice this slot shows, in **page pixels**: it starts where the slot
  /// starts, so scrolling sweeps through the page instead of repeating a row.
  double _sliceOffset(int index) {
    if (imageHeight <= 0) return 0;
    final step = imageHeight / pageCount;
    return (index * step).clamp(0, imageHeight.toDouble()).toDouble();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('tile probe', style: TextStyle(fontSize: 14)),
        toolbarHeight: 36,
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Center(
              child: Text(stats, style: const TextStyle(fontSize: 9)),
            ),
          ),
        ],
      ),
      body: ListView.builder(
        controller: scroll,
        itemExtent: pageHeight,
        itemCount: pageCount,
        // ignore: deprecated_member_use
        cacheExtent: pageHeight * 2,
        itemBuilder: (context, index) {
          return SizedBox(
            height: pageHeight,
            child: flutterMode
                ? _buildFlutterPage(context, index)
                : _buildNativePage(context, index),
          );
        },
      ),
    );
  }

  /// The path the reader uses today: the whole page is one image widget that
  /// Flutter rasterises and textures as a unit.
  Widget _buildFlutterPage(BuildContext context, int index) {
    final width = MediaQuery.sizeOf(context).width;
    return ClipRect(
      child: OverflowBox(
        alignment: Alignment.topLeft,
        maxHeight: double.infinity,
        child: Transform.translate(
          offset: Offset(0, -_sliceOffset(index) * _logicalPerPagePixel(width)),
          child: Image.file(
            File(widget.imagePath),
            width: width,
            fit: BoxFit.fitWidth,
            alignment: Alignment.topLeft,
            filterQuality: FilterQuality.low,
            gaplessPlayback: true,
          ),
        ),
      ),
    );
  }

  /// Native tiles: only the visible 512px squares of the page are decoded, so
  /// nothing large is ever handed to the Flutter raster thread.
  Widget _buildNativePage(BuildContext context, int index) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final scale = imageWidth > 0 && constraints.maxWidth > 0
            ? imageWidth / constraints.maxWidth
            : 1.0;
        return IgnorePointer(
          child: AndroidView(
            viewType: 'venera/reader_tiles',
            creationParams: const <String, dynamic>{},
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: (id) async {
              await _attach(id);
              if (!mounted) return;
              await channels[id]?.invokeMethod('setViewport', {
                'offsetY': _sliceOffset(index),
                'scale': scale,
              });
            },
          ),
        );
      },
    );
  }

  /// Page pixels per logical pixel, so both modes show the same slice.
  double _logicalPerPagePixel(double logicalWidth) {
    if (imageWidth <= 0 || logicalWidth <= 0) return 1;
    return logicalWidth / imageWidth;
  }
}
