import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/image_enhance/acnet_core.dart';
import 'package:venera/foundation/log.dart';

/// Where one reader page sits in the super-resolution pipeline.
enum AcnetUpscaleState { idle, running, done, failed }

/// Anime4K v4 ACNet super-resolution for reader pages.
///
/// The model (`assets/models/anime4k_acnet.onnx`) comes from
/// [Kiastr/Venera-SSR](https://github.com/Kiastr/Venera-SSR) (GPL-3.0); see
/// `acnet_core.dart` for the pixel pipeline and the worker isolate.
///
/// This class owns everything that needs Flutter: pulling the model out of the
/// asset bundle, decoding the page, driving the worker, and caching the result
/// as a PNG keyed by the page's disk cache key — so a page is upscaled once.
class AcnetUpscaler {
  AcnetUpscaler._();

  static final AcnetUpscaler instance = AcnetUpscaler._();

  /// Bumped whenever any page's upscale state changes, so the reader's
  /// indicator can rebuild itself without polling.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// Pages already upscaled (this session, or found in the cache).
  final Set<String> _done = <String>{};

  /// Pages the worker gave up on, so the indicator stops offering progress.
  final Set<String> _failed = <String>{};

  /// Pages being inferred right now, value is 0..1.
  final Map<String, double> _ratio = <String, double>{};

  /// Set when the GPU provider failed on this device, so later pages go
  /// straight to the CPU path instead of failing once each.
  bool _gpuDisabled = false;

  static String _keyOf(String diskCacheKey) =>
      md5.convert(utf8.encode(diskCacheKey)).toString();

  /// State of the page identified by [diskCacheKey] (the reader's disk key).
  AcnetUpscaleState stateOf(String diskCacheKey) {
    final key = _keyOf(diskCacheKey);
    if (_done.contains(key)) return AcnetUpscaleState.done;
    if (_ratio.containsKey(key)) return AcnetUpscaleState.running;
    if (_failed.contains(key)) return AcnetUpscaleState.failed;
    return AcnetUpscaleState.idle;
  }

  /// Hosted fraction for [stateOf]; 0 when the page has not started.
  double progressOf(String diskCacheKey) {
    final key = _keyOf(diskCacheKey);
    if (_done.contains(key)) return 1;
    return _ratio[key] ?? 0;
  }

  /// Marks a page done when an earlier session already upscaled it, so the
  /// indicator shows the finished circle before the page is rendered again.
  Future<void> prime(String diskCacheKey) async {
    if (!isEnabled) return;
    final key = _keyOf(diskCacheKey);
    if (_done.contains(key) || _failed.contains(key) || _ratio.containsKey(key)) {
      return;
    }
    try {
      if (await File('$_cacheDir/$key.png').exists()) {
        _done.add(key);
        _bump();
      }
    } catch (_) {
      // A missing/unreadable cache dir just means "not upscaled yet".
    }
  }

  void _bump() {
    revision.value = revision.value + 1;
  }

  /// Asset path of the bundled model.
  static const String assetPath = 'assets/models/anime4k_acnet.onnx';

  static const String _fileName = 'anime4k_acnet.onnx';

  /// Pages above this many pixels are left untouched: a 2x pass would need
  /// >48 MB of output pixels and several seconds of CPU for little gain.
  static const int _maxPixels = 12000000;

  /// Cache directory cap; oldest files are dropped once it is exceeded.
  static const int _cacheLimitBytes = 400 * 1024 * 1024;

  String? _modelPath;
  Future<String?>? _extracting;

  AcnetWorker? _worker;
  Future<AcnetWorker>? _spawning;

  /// Pages being processed right now, so a page requested twice (reader plus
  /// prefetch) only costs one inference.
  final Set<String> _inflight = <String>{};

  /// One page waiting for the worker.
  ///
  /// The reader shows the original page immediately and hands the page over;
  /// ordering mirrors mihon-webdav's enhancer: the page in view jumps the
  /// queue, everything else waits in absolute page order so a page is enhanced
  /// exactly once and the queue never gets reordered by scrolling.
  int _activePage = -1;
  String? _currentChapter;
  double _activeProgress = 0;
  int _sessionProcessed = 0;
  int _sessionBatch = 0;

  /// Page the worker is upscaling right now (0-based), or -1 when idle. The
  /// reader draws this at the bottom-left so the user can tell the feature is
  /// alive even though pages stay blurry until their turn comes.
  int get activePage => _activePage;

  /// Progress of [activePage] between 0 and 1.
  double get activeProgress => _activeProgress;

  /// Pages still waiting for the worker.
  int get queuedCount => _queue.length;

  /// Pages finished since the reader opened; see [sessionBatch].
  int get sessionProcessed => _sessionProcessed;

  /// Pages requested since the reader opened.
  int get sessionBatch => _sessionBatch;

  final List<AcnetUpscaleRequest> _queue = <AcnetUpscaleRequest>[];

  /// Page index the reader is showing, 0 when unknown.
  int _currentPage = 0;

  /// Bumped for each finished page, so the reader can rebuild just that page.
  final ValueNotifier<int> upgraded = ValueNotifier<int>(0);

  /// Completion counter per page, used as part of the provider key: an enhanced
  /// page must not reuse the image cache entry of its original version.
  final Map<String, int> _stamps = <String, int>{};

  int _sequence = 0;

  bool _pumping = false;

  /// Tells the queue which page is on screen; it and the next one go first.
  void setCurrentPage(int page) {
    if (page == _currentPage) return;
    _currentPage = page;
    var changed = false;
    for (final request in _queue) {
      final next = request.page == page || request.page == page + 1 ? 1 : 0;
      if (request.priority != next) {
        request.priority = next;
        changed = true;
      }
    }
    if (changed) unawaited(_pump());
  }

  /// Queues [bytes] (the encoded original page) for enhancement.
  ///
  /// Returns immediately: the caller keeps showing the original, and
  /// [upgraded] fires when the sharp copy is on disk.
  void enqueue({
    required String cacheKey,
    required int page,
    required Uint8List bytes,
    String? chapterEid,
  }) {
    if (!isEnabled || bytes.isEmpty) return;
    if (_currentChapter != null &&
        chapterEid != null &&
        chapterEid != _currentChapter) {
      return;
    }
    final key = _keyOf(cacheKey);
    if (_done.contains(key) || _failed.contains(key) || _inflight.contains(key)) {
      return;
    }
    if (_queue.any((request) => request.key == key)) return;
    _queue.add(
      AcnetUpscaleRequest(
        key: key,
        cacheKey: cacheKey,
        page: page,
        bytes: bytes,
        priority: page == _currentPage || page == _currentPage + 1 ? 1 : 0,
        sequence: _sequence++,
        chapterEid: chapterEid ?? _currentChapter,
      ),
    );
    _sessionBatch++;
    _bump();
    unawaited(_pump());
  }

  /// Starts a fresh status batch (chapter changed) so the bottom-left bar
  /// measures this chapter instead of the whole session.
  void resetSession() {
    _sessionProcessed = 0;
    _sessionBatch = 0;
    _bump();
  }

  /// Chapter (episode id) whose pages are on screen. Requests from another
  /// chapter are dropped: they belong to a comic the user already left, and
  /// letting them run made the status line report pages past the end of the
  /// current chapter.
  void setCurrentChapter(String? eid) {
    if (eid == _currentChapter) return;
    _currentChapter = eid;
    _queue.removeWhere((request) => request.chapterEid != eid);
    _sessionProcessed = 0;
    _sessionBatch = 0;
    _bump();
  }

  /// Drops queued work for pages outside [from]..[to] (chapter changed).
  void dropOutside({required int from, required int to}) {
    _queue.removeWhere((request) => request.page < from || request.page > to);
  }

  /// The enhanced PNG for [diskCacheKey], or null when there is none yet.
  /// Never waits for the worker.
  Future<Uint8List?> cachedBytes(String diskCacheKey) async {
    if (!isEnabled) return null;
    final key = _keyOf(diskCacheKey);
    try {
      final file = File('$_cacheDir/$key.png');
      if (!await file.exists()) {
        _done.remove(key);
        return null;
      }
      final bytes = await file.readAsBytes();
      if (!_looksLikeCompletePng(bytes)) {
        // Left over from an interrupted write: drop it and let the queue
        // regenerate the page instead of handing the decoder junk.
        await file.delete();
        _done.remove(key);
        return null;
      }
      if (!_done.contains(key)) {
        _done.add(key);
        _stamps[key] = (_stamps[key] ?? 0) + 1;
      }
      return bytes;
    } catch (_) {
      return null;
    }
  }

  /// Cheap sanity check: a PNG starts with the signature and ends with an
  /// IEND chunk. Anything else is a partial write left by a killed process.
  static bool _looksLikeCompletePng(Uint8List bytes) {
    if (bytes.length < 64) return false;
    const signature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    for (var i = 0; i < signature.length; i++) {
      if (bytes[i] != signature[i]) return false;
    }
    return bytes[bytes.length - 8] == 0x49 &&
        bytes[bytes.length - 7] == 0x45 &&
        bytes[bytes.length - 6] == 0x4E &&
        bytes[bytes.length - 5] == 0x44;
  }

  /// Version of [diskCacheKey] the reader should ask for; changes once the
  /// enhanced copy lands so the image cache does not replay the original.
  int upgradeStamp(String diskCacheKey) => _stamps[_keyOf(diskCacheKey)] ?? 0;

  /// Runs queued pages one at a time, highest priority (lowest page) first.
  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (_queue.isNotEmpty) {
        if (_paused) {
          // Yield to the UI but keep the work: dropping it would leave pages
          // permanently at their original resolution.
          await Future<void>.delayed(const Duration(milliseconds: 150));
          continue;
        }
        _queue.sort(_compareRequests);
        final request = _queue.removeAt(0);
        if (_done.contains(request.key) || _failed.contains(request.key)) {
          continue;
        }
        _activePage = request.page;
        _activeProgress = 0;
        _bump();
        try {
          await upscalePage(
            request.bytes,
            request.cacheKey,
            page: request.page,
          );
        } catch (e, s) {
          Log.error('AcnetUpscaler', 'Upscale queue error: $e', s);
        } finally {
          _activePage = -1;
          _activeProgress = 0;
          _sessionProcessed++;
          _bump();
        }
      }
    } finally {
      _pumping = false;
    }
  }

  static int _compareRequests(AcnetUpscaleRequest a, AcnetUpscaleRequest b) {
    final byPriority = b.priority.compareTo(a.priority);
    if (byPriority != 0) return byPriority;
    final byPage = a.page.compareTo(b.page);
    if (byPage != 0) return byPage;
    return a.sequence.compareTo(b.sequence);
  }

  int _writesSinceSweep = 0;

  bool _warnedTooLarge = false;

  /// Whether the user turned the feature on.
  bool get isEnabled => appdata.settings['enableReaderAcnetUpscale'] == true;

  /// True while the reader is being scrolled/swiped. Model inference is paused
  /// for the duration: a tile loop saturates the big cores and the memory
  /// bus, which costs frames exactly when the UI needs them.
  ///
  /// The paused page simply shows the original image instead of waiting; its
  /// next load request (after scrolling ends) picks the cache back up.
  static bool get busy => _busy;
  static bool _busy = false;
  static set busy(bool value) {
    if (_busy == value) return;
    _busy = value;
    if (!value) instance._flushPendingSwaps();
  }

  /// Pauses requested by foreground work (fetching a chapter list, opening a
  /// comic).
  ///
  /// Counted rather than assigned: `busy` is also driven by scrolling, and two
  /// overlapping foreground tasks that simply wrote `busy = true/false` would
  /// resume inference while the other one still needs the CPU.
  static int _foregroundPauses = 0;

  /// A page finished while the reader was scrolling: swapping it in right away
  /// would decode and upload a multi-megapixel bitmap mid-fling. Held back
  /// until the scrolling stops.
  bool _swapPending = false;

  void _flushPendingSwaps() {
    if (!_swapPending || _paused) return;
    _swapPending = false;
    upgraded.value = upgraded.value + 1;
  }

  static bool get _paused => busy || _foregroundPauses > 0;

  /// Runs [action] with model inference held off, so CPU-bound foreground work
  /// (network + JS on the same cores) is not starved by a tile loop.
  static Future<T> suspendForForeground<T>(Future<T> Function() action) async {
    if (!instance.isEnabled) return await action();
    _foregroundPauses++;
    try {
      return await action();
    } finally {
      if (_foregroundPauses > 0) _foregroundPauses--;
    }
  }

  static String get _modelFile => '${App.dataPath}/models/$_fileName';

  static String get _cacheDir => '${App.cachePath}/acnet_upscale';

  /// Copies the bundled model out of the asset bundle on first use.
  ///
  /// Returns `null` when the asset is missing or cannot be written, in which
  /// case the reader silently keeps the original page.
  Future<String?> ensureModel() {
    final cached = _modelPath;
    if (cached != null) return Future.value(cached);
    return _extracting ??= _extractModel().whenComplete(() {
      _extracting = null;
    });
  }

  Future<String?> _extractModel() async {
    final target = File(_modelFile);
    try {
      if (await target.exists() && await target.length() > 1024) {
        return _modelPath = target.path;
      }
      final data = await rootBundle.load(assetPath);
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      await target.parent.create(recursive: true);
      // Write through a temporary file: an interrupted extraction must not
      // leave a truncated model that would fail on every later start.
      final tmp = File('${target.path}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
      Log.info('AcnetUpscaler', 'Model ready at ${target.path}');
      return _modelPath = target.path;
    } catch (e, s) {
      Log.error('AcnetUpscaler', 'Failed to extract model: $e', s);
      return null;
    }
  }

  Future<AcnetWorker> _ensureWorker() {
    final existing = _worker;
    if (existing != null) return Future.value(existing);
    return _spawning ??= AcnetWorker.spawn().then((worker) {
      _worker = worker;
      return worker;
    }).whenComplete(() {
      _spawning = null;
    });
  }

  void _dropWorker() {
    _worker?.close();
    _worker = null;
  }

  /// Upscales one page and returns PNG bytes of the 2x image, or `null` when
  /// the feature is off, the page is unsuitable, or anything goes wrong (the
  /// reader then shows the original page).
  ///
  /// [cacheKey] identifies the page; the reader passes its disk cache key.
  Future<Uint8List?> upscalePage(
    Uint8List bytes,
    String cacheKey, {
    int page = 0,
  }) async {
    if (!isEnabled || bytes.isEmpty) return null;
    // Never run the model against an active scroll: dropped frames cost more
    // than one page staying at its original resolution.
    if (_paused) return null;
    final modelPath = await ensureModel();
    if (modelPath == null) return null;

    final key = _keyOf(cacheKey);
    final cacheFile = File('$_cacheDir/$key.png');
    try {
      if (await cacheFile.exists()) {
        final bytes = await cacheFile.readAsBytes();
        if (!_done.contains(key)) {
          _done.add(key);
          _bump();
        }
        return bytes;
      }
    } catch (_) {
      // A corrupt cache entry is simply regenerated below.
    }

    if (!_inflight.add(key)) return null;
    final started = DateTime.now();
    try {
      final source = await _decode(bytes);
      if (source == null) {
        _markFailed(key);
        return null;
      }
      final pixels = source.width * source.height;
      if (pixels > _maxPixels) {
        if (!_warnedTooLarge) {
          _warnedTooLarge = true;
          Log.warning(
            'AcnetUpscaler',
            'Pages above $_maxPixels pixels are left as-is '
            '(saw ${source.width}x${source.height}).',
          );
        }
        _markFailed(key);
        return null;
      }
      final useGpu =
          !_gpuDisabled && appdata.settings['readerAcnetUseGpu'] == true;
      // Never build a bitmap bigger than the screen can show: on a phone-sized
      // display that would be 2x the pixels for no visible gain.
      final capWidth = _outputWidthCap;
      if (capWidth > 0 && source.width >= capWidth) {
        // Already at least as wide as the display: mark it handled (not done,
        // so no stamp changes) and never queue it again.
        _markFailed(key);
        return null;
      }
      final doubleWidth = source.width * 2;
      final maxOutputWidth =
          capWidth > 0 && doubleWidth > capWidth ? capWidth : null;
      final outWidth = maxOutputWidth ?? doubleWidth;
      final outHeight =
          (source.height * outWidth / source.width).round();
      final job = AcnetJob(
        modelPath: modelPath,
        rgba: source.rgba,
        width: source.width,
        height: source.height,
        executionProvider: useGpu ? AcnetGpu.provider : null,
        libraryPath: useGpu ? AcnetGpu.libraryPath : null,
      );

      void report(int done, int total) {
        if (total <= 0) return;
        final ratio = (done / total).clamp(0.0, 1.0);
        _ratio[key] = ratio;
        _activeProgress = ratio;
        _bump();
      }

      final gpuProvider = job.executionProvider;
      late Uint8List png;
      try {
        png = await _runJob(job, report, maxOutputWidth: maxOutputWidth);
      } on AcnetException catch (e) {
        if (gpuProvider == null) {
          Log.error('AcnetUpscaler', e.message);
          _markFailed(key);
          return null;
        }
        // Some drivers (Mali/Immortalis in particular) accept the GPU provider
        // but then fail every inference. Retry this page on the CPU session and
        // keep the feature on the CPU for the rest of the session.
        Log.warning(
          'AcnetUpscaler',
          'GPU provider "$gpuProvider" failed (${e.message}); '
          'falling back to the CPU path.',
        );
        _gpuDisabled = true;
        _dropWorker();
        final cpuJob = AcnetJob(
          modelPath: modelPath,
          rgba: source.rgba,
          width: source.width,
          height: source.height,
        );
        try {
          png = await _runJob(cpuJob, report, maxOutputWidth: maxOutputWidth);
        } on AcnetException catch (e2) {
          Log.error('AcnetUpscaler', e2.message);
          _markFailed(key);
          return null;
        }
      }
      await _writeCache(cacheFile, png);
      _done.add(key);
      _stamps[key] = (_stamps[key] ?? 0) + 1;
      if (_paused) {
        _swapPending = true;
      } else if (page == _currentPage) {
        // Only the page on screen is worth swapping right away. Handing the
        // reader a new provider for an off-screen page would decode and upload
        // a multi-megapixel bitmap for something nobody can see; those pages
        // pick the sharp copy up whenever they are built again.
        upgraded.value = upgraded.value + 1;
      }
      _ratio.remove(key);
      _bump();
      Log.info(
        'AcnetUpscaler',
        'Upscaled ${source.width}x${source.height} -> '
        '${outWidth}x$outHeight in '
        '${DateTime.now().difference(started).inMilliseconds} ms '
        '(${png.lengthInBytes ~/ 1024} KB)',
      );
      return png;
    } catch (e, s) {
      Log.error('AcnetUpscaler', 'Upscale failed: $e', s);
      _markFailed(key);
      return null;
    } finally {
      _inflight.remove(key);
    }
  }

  void _markFailed(String key) {
    _failed.add(key);
    _ratio.remove(key);
    _bump();
  }

  /// Runs one job on the shared worker, replacing the worker once if it died so
  /// a single bad page cannot disable the feature for the rest of the session.
  Future<Uint8List> _runJob(
    AcnetJob job,
    void Function(int done, int total) report, {
    int? maxOutputWidth,
  }) async {
    try {
      final worker = await _ensureWorker();
      return await worker.upscalePng(
        job,
        onProgress: report,
        maxOutputWidth: maxOutputWidth,
      );
    } on AcnetException catch (e) {
      Log.warning('AcnetUpscaler', 'Worker failed, restarting: ${e.message}');
      _dropWorker();
      final worker = await _ensureWorker();
      return worker.upscalePng(
        job,
        onProgress: report,
        maxOutputWidth: maxOutputWidth,
      );
    }
  }

  /// Width in image pixels beyond which upscaling stops paying off: the reader
  /// draws pages at most one display wide, so anything larger is carried around
  /// as texture memory and raster bandwidth only — the thing that makes flinging
  /// through a chapter stutter.
  int get _outputWidthCap {
    final view = ui.PlatformDispatcher.instance.implicitView;
    final width = view?.physicalSize.width ?? 0;
    if (width <= 0) return 0;
    // Exactly the physical width: a 10% margin only added pixels the panel can
    // never show, and every extra pixel costs decode + upload time.
    return width.round();
  }

  Future<_Rgba?> _decode(Uint8List bytes) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      image = frame.image;
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return null;
      final rgba = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      final w = image.width;
      final h = image.height;
      // `rawRgba` is premultiplied; undo it so the luma conversion is exact
      // for the (rare) pages that carry transparency.
      var needsUnpremultiply = false;
      for (var i = 3; i < rgba.length; i += 4) {
        if (rgba[i] != 255) {
          needsUnpremultiply = true;
          break;
        }
      }
      if (needsUnpremultiply) {
        for (var i = 0; i < rgba.length; i += 4) {
          final a = rgba[i + 3];
          if (a == 0 || a == 255) continue;
          for (var c = 0; c < 3; c++) {
            rgba[i + c] = (rgba[i + c] * 255 ~/ a).clamp(0, 255);
          }
        }
      }
      return _Rgba(rgba, w, h);
    } catch (e, s) {
      Log.error('AcnetUpscaler', 'Decode failed: $e', s);
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  Future<void> _writeCache(File file, Uint8List data) async {
    try {
      await file.parent.create(recursive: true);
      // Write next to the target and rename: the reader polls this cache
      // from the image path while the worker is still writing, and a half
      // written PNG decodes into a blank page.
      final temp = File('${file.path}.part');
      await temp.writeAsBytes(data, flush: true);
      await temp.rename(file.path);
    } catch (e) {
      // A read-only cache directory must not break reading.
      Log.warning('AcnetUpscaler', 'Cache write failed: $e');
      return;
    }
    if (++_writesSinceSweep >= 20) {
      _writesSinceSweep = 0;
      unawaited(_sweepCache());
    }
  }

  /// Drops the oldest entries once the cache exceeds [_cacheLimitBytes].
  Future<void> _sweepCache() async {
    try {
      final dir = Directory(_cacheDir);
      if (!await dir.exists()) return;
      final entries = <File>[];
      var total = 0;
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        try {
          total += await entity.length();
          entries.add(entity);
        } catch (_) {}
      }
      if (total <= _cacheLimitBytes) return;
      entries.sort(
        (a, b) => a.statSync().modified.compareTo(b.statSync().modified),
      );
      for (final entity in entries) {
        if (total <= _cacheLimitBytes) break;
        try {
          total -= await entity.length();
          await entity.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Total size of the super-resolution cache, in bytes.
  Future<int> cacheSize() async {
    try {
      final dir = Directory(_cacheDir);
      if (!await dir.exists()) return 0;
      var total = 0;
      await for (final entity in dir.list()) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Deletes every cached upscaled page.
  Future<void> clearCache() async {
    try {
      final dir = Directory(_cacheDir);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
      Log.info('AcnetUpscaler', 'Cache cleared');
    } catch (e) {
      Log.warning('AcnetUpscaler', 'Cache clear failed: $e');
    }
  }
}

class _Rgba {
  _Rgba(this.rgba, this.width, this.height);

  final Uint8List rgba;
  final int width;
  final int height;
}

/// One page handed to [AcnetUpscaler] for enhancement.
class AcnetUpscaleRequest {
  AcnetUpscaleRequest({
    required this.key,
    required this.cacheKey,
    required this.page,
    required this.bytes,
    required this.priority,
    required this.sequence,
    this.chapterEid,
  });

  /// Hashed disk cache key, the identity used by the cache and the sets here.
  final String key;

  /// The reader's disk cache key, needed to write the result back.
  final String cacheKey;

  /// Absolute page index inside the current chapter.
  final int page;

  /// Encoded original page.
  final Uint8List bytes;

  /// Chapter this page belongs to, so a chapter change can drop stale work.
  final String? chapterEid;

  /// 1 for the page in view (and the one after it), 0 for the rest.
  int priority;

  final int sequence;
}
