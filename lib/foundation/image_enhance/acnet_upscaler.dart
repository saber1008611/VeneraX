import 'dart:async';
import 'dart:isolate';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/image_enhance/acnet_core.dart';
import 'package:venera/foundation/image_enhance/acnet_benchmark.dart';
import 'package:venera/foundation/image_enhance/acnet_ncnn.dart';
import 'package:venera/foundation/image_enhance/acnet_texture_cache.dart';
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

  /// The request the worker is running right now, so it can be preempted when
  /// the page on screen moves somewhere else.
  AcnetUpscaleRequest? _activeRequest;

  /// When the last pass was interrupted, so preemption cannot happen twice in a
  /// row while the reader is scrolling.
  DateTime? _lastPreempt;

  /// Enhanced pages rendered once while the view was idle, so painting them
  /// during a scroll is a blit instead of a full texture upload.
  final AcnetTextureCache _textures = AcnetTextureCache(capacity: 3);
  final Map<String, Size> _enhancedSizes = {};

  /// Tells the queue which page is on screen; it and the next one go first.
  void setCurrentPage(int page) {
    if (page == _currentPage) return;
    _currentPage = page;
    // The user is reading this page right now, so it may show the enhanced
    // copy. While the view moves the page only becomes current for an instant,
    // so nothing is admitted until the view settles (see [busy]).
    if (!busy) _enhancedPages.add(page);
    var changed = false;
    // How far ahead of the page on screen the queue may look is a property of
    // the device: a fast one finishes a page in well under a second, so it can
    // prepare the next four while the reader is still on this one (see
    // [AcnetTier.boostWindow]).
    final lastBoosted = page + boostWindow;
    for (final request in _queue) {
      final next =
          request.page >= page && request.page <= lastBoosted ? 1 : 0;
      if (request.priority != next) {
        request.priority = next;
        changed = true;
      }
    }
    final active = _activeRequest;
    if (active != null && _shouldPreempt(active, page)) {
      _preemptActive('the visible page moved');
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

  /// Pages waiting for the model before they can be shown (direct mode).
  final Map<String, Completer<AcnetPixels?>> _directWaiters = {};

  /// Enhances one page and waits for the result (direct mode).
  ///
  /// Completes with the enhanced pixels, or with null when the page was
  /// skipped, failed, or the wait timed out — the caller then draws the
  /// original, so a page is never lost to a stalled model.
  Future<AcnetPixels?> upscaleAwait({
    required Uint8List bytes,
    required String cacheKey,
    required int page,
    String? chapterEid,
  }) {
    if (!isEnabled || bytes.isEmpty) return Future.value(null);
    final key = _keyOf(cacheKey);
    final cached = _pixels[key];
    if (cached != null) return Future.value(cached);
    if (_failed.contains(key)) return Future.value(null);
    // Page already enhanced in an earlier session: the caller reads the file,
    // waiting for a worker that has nothing to do would only add a timeout.
    if (_done.contains(key)) return Future.value(null);
    final existing = _directWaiters[key];
    if (existing != null) return existing.future;
    final completer = Completer<AcnetPixels?>();
    _directWaiters[key] = completer;
    if (!_queue.any((request) => request.key == key) &&
        !_inflight.contains(key) &&
        !_done.contains(key)) {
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
    return completer.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        _directWaiters.remove(key);
        return null;
      },
    );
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
    // Page numbers restart with the chapter, so the pages admitted for the
    // enhanced copy do too.
    _enhancedPages.clear();
    _sessionProcessed = 0;
    _sessionBatch = 0;
    final active = _activeRequest;
    if (active != null && active.chapterEid != eid) {
      _preemptActive('the chapter changed');
    }
    _bump();
  }

  /// True when the pass in flight is worth losing.
  ///
  /// Aborting discards every tile already computed (the page starts over from
  /// the decoder), and the visible page changes many times per second while
  /// scrolling, so this has to stay rare: only when a page the reader is
  /// actually waiting for is queued behind a pass that is working on a page the
  /// reader already scrolled past.
  bool _shouldPreempt(AcnetUpscaleRequest active, int page) {
    final last = _lastPreempt;
    if (last != null &&
        DateTime.now().difference(last) <
            const Duration(milliseconds: 1200)) {
      return false;
    }
    // A page that is being admitted to the screen, or the one just after it,
    // is about to be looked at: never take the worker away from it.
    if (active.page >= page - 1) return false;
    return _queue.any((request) => request.page == page && request.priority > 0);
  }

  /// Stops the pass in flight when the page it is working on stopped mattering.
  ///
  /// Only the native pipeline can be interrupted mid-page; on the ONNX Runtime
  /// path the pass runs to completion and the page simply keeps its place in
  /// the queue, which is what always happened before this existed.
  void _preemptActive(String reason) {
    final active = _activeRequest;
    if (active == null || !_useNcnn) return;
    // One interruption per page is enough: a page that keeps being taken away
    // would never finish, and each attempt burns a full inference.
    if (active.preemptions >= 1) return;
    _lastPreempt = DateTime.now();
    Log.info('AcnetUpscaler', 'Preempting page ${active.page + 1} ($reason)');
    AcnetNcnn.instance?.requestAbort();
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

  /// Same as [upgradeStamp], but only pages that were already on screen while
  /// the view was still may show the enhanced copy.
  ///
  /// Every enhanced page is a second, much larger texture than the raw one, and
  /// uploading it is what drops frames while the view moves. A page that has
  /// never been "settled on" therefore keeps drawing the raw file - one upload
  /// per page, the same cost as running without super resolution - and it is
  /// swapped only once the user stops on it. Pages already swapped stay
  /// swapped, so turning back a page does not flip them to the raw file again.
  ///
  /// Only one page is admitted per settle because swapping several at once
  /// changes the size of all of them together, which reads as a jump.
  int upgradeStampFor(String diskCacheKey, int page) {
    if (!_enhancedPages.contains(page)) return 0;
    return _stamps[_keyOf(diskCacheKey)] ?? 0;
  }

  /// Pages that have been allowed to show the enhanced copy in this session.
  final Set<int> _enhancedPages = {};

  /// Runs queued pages one at a time, highest priority (lowest page) first.
  Timer? _interactionTimer;

  void _startInteractionHeartbeat() {
    _interactionTimer ??= Timer.periodic(const Duration(milliseconds: 400), (_) {
      AcnetNcnn.instance?.touch();
    });
  }

  void _stopInteractionHeartbeat() {
    _interactionTimer?.cancel();
    _interactionTimer = null;
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    _startInteractionHeartbeat();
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
          _directWaiters.remove(request.key)?.complete(_pixels[request.key]);
          continue;
        }
        _activePage = request.page;
        _activeProgress = 0;
        _activeRequest = request;
        _bump();
        var aborted = false;
        try {
          await upscalePage(
            request.bytes,
            request.cacheKey,
            page: request.page,
          );
        } on AcnetException catch (e) {
          if (e.message == AcnetNcnn.abortMessage) {
            aborted = true;
          } else {
            Log.error('AcnetUpscaler', 'Upscale queue error: ${e.message}');
          }
        } catch (e, s) {
          Log.error('AcnetUpscaler', 'Upscale queue error: $e', s);
        } finally {
          _activeRequest = null;
          _activePage = -1;
          _activeProgress = 0;
          _sessionProcessed++;
          _bump();
        }
        if (aborted) {
          // The page lost its turn (the reader moved on). Put it back rather
          // than losing it: the bytes are still in memory. Two preemptions on
          // one page means it keeps being fought over, so drop it instead of
          // looping.
          if (request.preemptions < 1) {
            _queue.add(request.repreempted());
            _bump();
          } else {
            _markFailed(request.key);
            _directWaiters.remove(request.key)?.complete(null);
          }
          continue;
        }
        // A caller in direct mode is waiting on this page. Complete it even
        // when upscalePage returned early (page already cached, skipped, or
        // paused): leaving it pending parks the page on a spinner until the
        // timeout.
        final waiter = _directWaiters.remove(request.key);
        if (waiter != null && !waiter.isCompleted) {
          waiter.complete(_pixels[request.key]);
        }
      }
    } finally {
      _stopInteractionHeartbeat();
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

  /// Shows the page only once the model has finished with it.
  ///
  /// The default (progressive) draws the original at once and swaps the sharp
  /// copy in later; that swap is one extra decode and one extra multi-megabyte
  /// texture upload per page, which is what shows up as a hitch on a 144 Hz
  /// panel. In direct mode a page is decoded and uploaded exactly once, the way
  /// it is with the feature off, at the cost of a spinner until the model is
  /// done.
  bool get isDirect => appdata.settings['readerAcnetDirect'] == 'direct';

  /// True while the reader is being scrolled/swiped. Model inference is paused
  /// for the duration: a tile loop saturates the big cores and the memory
  /// bus, which costs frames exactly when the UI needs them.
  ///
  /// The paused page simply shows the original image instead of waiting; its
  /// next load request (after scrolling ends) picks the cache back up.
  static bool get busy => _busy;

  static Timer? _scrollIdleTimer;

  /// Call on every scroll tick. Parks the model until the view has been still
  /// for a moment: a fling sends no events of its own after the finger lifts,
  /// so every tick re-arms the timer instead of waiting for a scroll-end event
  /// that a fling never delivers.
  /// Leaves the scroll gate immediately (reader closed while scrolling).
  static void resumeAfterScroll() {
    _scrollIdleTimer?.cancel();
    _scrollIdleTimer = null;
    busy = false;
    // The page the reader stopped on was drawn from the raw file while the view
    // was moving; now that it is still it may pick up the enhanced copy.
    instance.upgraded.value++;
  }

  static void notifyScrollActivity() {
    AcnetNcnn.instance?.touch();
    _scrollIdleTimer?.cancel();
    busy = true;
    _scrollIdleTimer = Timer(const Duration(milliseconds: 600), () {
      _scrollIdleTimer = null;
      busy = false;
    });
  }
  static bool _busy = false;
  static set busy(bool value) {
    if (_busy == value) return;
    _busy = value;
    // The native Vulkan pass runs on the worker isolate, but its pause flag is
    // process-wide memory, so flipping it here stops the GPU between tiles
    // immediately instead of waiting for the page to finish.
    AcnetNcnn.instance?.setUiBusy(value);
    Log.info('AcnetUpscaler', value ? 'paused for scrolling' : 'resumed');
    if (!value) {
      // The view has been still for a moment: admit the page the reader is on,
      // and only that one, so a single page swaps instead of every visible one.
      instance._enhancedPages.add(instance._currentPage);
      instance._flushPendingSwaps();
    }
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

  static const String _ncnnParamName = 'anime4k_acnet.param';
  static const String _ncnnBinName = 'anime4k_acnet.bin';
  static const String _ncnnParamAsset = 'assets/models/anime4k_acnet.param';
  static const String _ncnnBinAsset = 'assets/models/anime4k_acnet.bin';

  /// Set once the native Vulkan path has failed on this device so the session
  /// stops paying for the attempt on every page.
  bool _ncnnDisabled = false;
  String? _ncnnParamPath;
  String? _ncnnBinPath;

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
      // The ncnn pair lives next to the ONNX model and is used before either
      // of them is read, so it must be extracted even when the ONNX file is
      // already on disk from an earlier version.
      await _extractNcnnModel();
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

  /// Copies the ncnn param/bin pair next to the ONNX model. A failure is not
  /// fatal: the caller simply keeps using ONNX Runtime.
  Future<void> _extractNcnnModel() async {
    if (AcnetNcnn.instance == null) return;
    try {
      final param = File('${App.dataPath}/models/$_ncnnParamName');
      final bin = File('${App.dataPath}/models/$_ncnnBinName');
      await _writeAsset(_ncnnParamAsset, param);
      await _writeAsset(_ncnnBinAsset, bin);
      _ncnnParamPath = param.path;
      _ncnnBinPath = bin.path;
      Log.info(
        'AcnetUpscaler',
        'ncnn model ready (vulkan ${AcnetNcnn.instance?.usesGpuPipeline == true ? 'fused' : 'no gpu'})',
      );
    } catch (e, st) {
      Log.warning('AcnetUpscaler', 'Failed to extract ncnn model: $e\n$st');
      _ncnnParamPath = null;
      _ncnnBinPath = null;
    }
  }

  Future<void> _writeAsset(String asset, File target) async {
    if (await target.exists() && await target.length() > 256) return;
    final data = await rootBundle.load(asset);
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    await target.parent.create(recursive: true);
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    if (await target.exists()) await target.delete();
    await tmp.rename(target.path);
  }

  /// True when this page should run on the native Vulkan pipeline.
  bool get _useNcnn =>
      !_ncnnDisabled &&
      _ncnnParamPath != null &&
      _ncnnBinPath != null &&
      appdata.settings['readerAcnetUseVulkan'] != false;

  /// Prepares the native Vulkan pipeline during idle time (see
  /// [AcnetWorker.warmup]). Does nothing when the ONNX Runtime path is active.
  /// The enhanced copy of [diskCacheKey] on disk, when it is there.
  ///
  /// Uses a synchronous stat so callers can decide inside build without an
  /// await; the file only appears after a finished pass, so a miss just means
  /// this page is not enhanced yet.
  File? enhancedFileSync(String diskCacheKey) {
    if (!isEnabled) return null;
    final file = File('$_cacheDir/${_keyOf(diskCacheKey)}.png');
    try {
      return file.existsSync() ? file : null;
    } catch (_) {
      return null;
    }
  }

  /// Pixel size of the enhanced copy, read from the PNG header.
  ///
  /// The native surface has no intrinsic size of its own, so the reader needs
  /// it to reserve the page slot before the first frame arrives.
  Size? enhancedSizeSync(String diskCacheKey) {
    if (!isEnabled) return null;
    final key = _keyOf(diskCacheKey);
    final cached = _enhancedSizes[key];
    if (cached != null) return cached;
    final file = File('$_cacheDir/$key.png');
    try {
      if (!file.existsSync()) return null;
      final raf = file.openSync();
      try {
        final header = raf.readSync(24);
        if (header.length < 24) return null;
        // PNG: 8-byte signature, then IHDR length/type, then big-endian w/h.
        final w = (header[16] << 24) | (header[17] << 16) | (header[18] << 8) | header[19];
        final h = (header[20] << 24) | (header[21] << 16) | (header[22] << 8) | header[23];
        if (w <= 0 || h <= 0) return null;
        final size = Size(w.toDouble(), h.toDouble());
        _enhancedSizes[key] = size;
        return size;
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      return null;
    }
  }

  /// The enhanced copy of [diskCacheKey] as an image the engine already holds,
  /// or null when it is not warm. Clones share the texture, so the caller may
  /// hand it to the image cache and let it be disposed there.
  ui.Image? warmImage(String diskCacheKey) {
    if (!isEnabled) return null;
    return _textures.take(_keyOf(diskCacheKey));
  }

  /// Renders the enhanced copy of [diskCacheKey] onto the GPU ahead of time.
  ///
  /// Does nothing when the page has no enhanced copy yet: the queue will warm
  /// it the next time the view goes idle.
  Future<void> warmTexture(String diskCacheKey) async {
    if (!isEnabled) return;
    final key = _keyOf(diskCacheKey);
    if (_textures.isWarm(key)) return;
    final file = File('$_cacheDir/$key.png');
    try {
      if (!await file.exists()) return;
    } catch (_) {
      return;
    }
    await _textures.warm(key, file);
  }

  Future<void> warmup() async {
    final param = _ncnnParamPath;
    final bin = _ncnnBinPath;
    if (!_useNcnn || param == null || bin == null) return;
    final worker = await _ensureWorker();
    worker.warmup(paramPath: param, binPath: bin);
    // The first reader open is also the first moment both the model and a GPU
    // context exist, so measure the device here. It costs one page of work and
    // only runs until a tier is stored.
    if (tier == AcnetTier.unknown) unawaited(benchmarkDevice());
  }

  /// Measured speed of this device, or [AcnetTier.unknown] before the first
  /// benchmark finishes.
  AcnetTier get tier => AcnetTier.parse(appdata.settings['readerAcnetTier']);

  /// Pages after the current one that jump the queue.
  ///
  /// The tier comes from the native (Vulkan) pipeline, which only exists on
  /// Android; desktop runs ONNX Runtime at roughly the mid tier's speed, so it
  /// keeps the fixed window it had before the tiers existed.
  int get boostWindow => App.isAndroid ? tier.boostWindow : 1;

  /// Pages the reader may decode while the view is idle.
  int get idleWindow => App.isAndroid ? tier.idleWindow : 2;

  /// Milliseconds one output megapixel costs here; 0 before the benchmark.
  int get benchmarkMsPerMegapixel =>
      ((appdata.settings['readerAcnetBenchmarkMs'] as num?) ?? 0).round();

  /// Thresholds for [benchmarkDevice], on the measurements listed in
  /// [AcnetTier]. Above [_midMsPerMegapixel] the device cannot keep up with a
  /// fast scroll, so nothing is prepared beyond the visible page.
  static const double _fastMsPerMegapixel = 200;

  static const double _midMsPerMegapixel = 320;

  /// Times one synthetic page on the native pipeline and stores the tier.
  ///
  /// Uses the same FFI entry point as reading, so the number covers exactly
  /// what the reader pays: upload, tiles, shaders, readback. Returns null when
  /// the native pipeline is unavailable (desktop, or a device that fell back
  /// to ONNX Runtime).
  Future<AcnetBenchmarkResult?> benchmarkDevice() async {
    if (!Platform.isAndroid) return null;
    final ncnn = AcnetNcnn.instance;
    if (ncnn == null) return null;
    await _extractModel();
    final param = _ncnnParamPath;
    final bin = _ncnnBinPath;
    if (param == null || bin == null) return null;
    if (!ncnn.ensureLoaded(paramPath: param, binPath: bin)) return null;

    const width = 800;
    const height = 1100;
    // Fill the buffer instead of leaving it zeroed: an all-zero page lets the
    // driver short-circuit some work, and the benchmark must not be optimistic.
    final rgba = Uint8List(width * height * 4);
    for (var i = 0; i < rgba.length; i += 4) {
      final v = (i >> 2) & 0xFF;
      rgba[i] = v;
      rgba[i + 1] = (v * 5) & 0xFF;
      rgba[i + 2] = (v * 11) & 0xFF;
      rgba[i + 3] = 255;
    }

    var tensMs = -1;
    var outWidth = width * 2;
    var outHeight = height * 2;
    try {
      // Two passes: the first pays for shader compilation and buffer
      // allocation, which the reader pays once per session too.
      for (var pass = 0; pass < 2; pass++) {
        final watch = Stopwatch()..start();
        final result = ncnn.upscale(rgba, width, height);
        watch.stop();
        outWidth = result.width;
        outHeight = result.height;
        if (pass == 1) tensMs = watch.elapsedMilliseconds;
      }
    } on AcnetException catch (e) {
      Log.warning('AcnetUpscaler', 'Benchmark failed: ${e.message}');
      return null;
    }
    if (tensMs < 0 || outWidth <= 0 || outHeight <= 0) return null;

    final megapixels = outWidth * outHeight / 1000000;
    final msPerMegapixel = tensMs / megapixels;
    final measured = msPerMegapixel <= _fastMsPerMegapixel
        ? AcnetTier.fast
        : msPerMegapixel <= _midMsPerMegapixel
            ? AcnetTier.mid
            : AcnetTier.slow;
    appdata.settings['readerAcnetTier'] = measured.name;
    appdata.settings['readerAcnetBenchmarkMs'] = msPerMegapixel.round();
    Log.info(
      'AcnetUpscaler',
      'Benchmark $outWidth' 'x' '$outHeight in ${tensMs}ms '
          '(${msPerMegapixel.round()} ms/MP) -> ${measured.name}',
    );
    _bump();
    return AcnetBenchmarkResult(
      tier: measured,
      inferenceMs: tensMs,
      msPerMegapixel: msPerMegapixel,
      width: outWidth,
      height: outHeight,
    );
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

  /// Upscales one page and returns its pixels, or `null` when the feature is
  /// off, the page is unsuitable, or anything goes wrong (the reader then shows
  /// the original page).
  ///
  /// The pixels are kept in memory for the reader to draw directly: encoding a
  /// PNG and decoding it again on the way to the GPU cost ~340 ms per page and
  /// put a multi-megapixel decode in the middle of a scroll.
  ///
  /// [cacheKey] identifies the page; the reader passes its disk cache key.
  Future<AcnetPixels?> upscalePage(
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
    // Already enhanced (or already given up on) this session: the reader has
    // the pixels or the original, running the model again would only burn CPU.
    if (_done.contains(key) || _failed.contains(key)) return null;
    final cacheFile = File('$_cacheDir/$key.png');
    try {
      if (await cacheFile.exists()) {
        if (!_done.contains(key)) {
          _done.add(key);
          _bump();
        }
        // Already upscaled in an earlier session: the reader decodes the file
        // itself, decoding it here just to hand it back would be wasted work.
        return null;
      }
    } catch (_) {
      // A corrupt cache entry is simply regenerated below.
    }

    if (!_inflight.add(key)) return null;
    final started = DateTime.now();
    try {
    // Decoding stays here: `dart:ui` does it natively in ~25 ms, while a
    // pure-Dart decoder in the worker measured 100 ms+ per page on desktop and
    // more on a tablet, and that CPU competed with the frames being drawn.
    // (The worker keeps an `encodedSource` path, but it is not used by default.)
    final source = await _decode(bytes);
    if (source == null) {
      _markFailed(key);
      return null;
    }
    final useGpu =
        !_gpuDisabled && appdata.settings['readerAcnetUseGpu'] == true;
    final usedNcnn = _useNcnn;
    AcnetJob buildJob({
      String? executionProvider,
      String? libraryPath,
      String? ncnnParam,
      String? ncnnBin,
    }) => AcnetJob(
          modelPath: modelPath,
          rgba: source.rgba,
          width: source.width,
          height: source.height,
          executionProvider: executionProvider,
          libraryPath: libraryPath,
          ncnnParamPath: ncnnParam,
          ncnnBinPath: ncnnBin,
          capWidth: _outputWidthCap,
          pixelBudget: _pixelBudget,
          maxSourcePixels: _maxPixels,
        );

    final job = buildJob(
      executionProvider: useGpu ? AcnetGpu.provider : null,
      libraryPath: useGpu ? AcnetGpu.libraryPath : null,
      ncnnParam: usedNcnn ? _ncnnParamPath : null,
      ncnnBin: usedNcnn ? _ncnnBinPath : null,
    );

    void report(int done, int total) {
      if (total <= 0) return;
      final ratio = (done / total).clamp(0.0, 1.0);
      _ratio[key] = ratio;
      _activeProgress = ratio;
      _bump();
    }

    final gpuProvider = job.executionProvider;
    late AcnetUpscaleResult result;
    try {
      result = await _runJob(job, report);
      if (result.skipped) {
        if (!_warnedTooLarge &&
            result.sourceWidth * result.sourceHeight > _maxPixels) {
          _warnedTooLarge = true;
          Log.warning(
            'AcnetUpscaler',
            'Pages above $_maxPixels pixels are left as-is '
            '(saw ${result.sourceWidth}x${result.sourceHeight}).',
          );
        }
        _markFailed(key);
        return null;
      }
    } on AcnetException catch (e) {
      // A preempted pass is not a failure: the queue puts the page back.
      if (e.message == AcnetNcnn.abortMessage) rethrow;
      if (usedNcnn) {
        // The Vulkan pipeline is the fast path but some drivers reject the
        // model outright; drop to ONNX Runtime for the rest of the session
        // instead of failing every page.
        Log.warning(
          'AcnetUpscaler',
          'ncnn/Vulkan failed (${e.message}); falling back to ONNX Runtime.',
        );
        _ncnnDisabled = true;
        final ortJob = buildJob(
          executionProvider: useGpu ? AcnetGpu.provider : null,
          libraryPath: useGpu ? AcnetGpu.libraryPath : null,
        );
        try {
          result = await _runJob(ortJob, report);
          if (result.skipped) {
            _markFailed(key);
            return null;
          }
        } on AcnetException catch (e2) {
          Log.error('AcnetUpscaler', e2.message);
          _markFailed(key);
          return null;
        }
      } else if (gpuProvider == null) {
        Log.error('AcnetUpscaler', e.message);
        _markFailed(key);
        return null;
      } else {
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
        final cpuJob = buildJob();
        try {
          result = await _runJob(cpuJob, report);
          if (result.skipped) {
            _markFailed(key);
            return null;
          }
        } on AcnetException catch (e2) {
          Log.error('AcnetUpscaler', e2.message);
          _markFailed(key);
          return null;
        }
      }
    }
    final pixels = AcnetPixels(
      result.rgba!,
      result.outputWidth,
      result.outputHeight,
    );
    _rememberPixels(key, pixels);
    _directWaiters.remove(key)?.complete(pixels);
    // Persisting is off the critical path: the PNG only has to exist before the
    // next app launch, so it is encoded on its own isolate while the reader is
    // already drawing the pixels above.
    unawaited(_writeCachePng(cacheFile, pixels));
    _done.add(key);
    _stamps[key] = (_stamps[key] ?? 0) + 1;
    if (isDirect) {
      // Nothing to swap: the page is drawn from these pixels the moment the
      // caller receives them.
    } else if (_paused) {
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
      'Upscaled ${result.sourceWidth}x${result.sourceHeight} -> '
      '${result.outputWidth}x${result.outputHeight} in '
      '${DateTime.now().difference(started).inMilliseconds} ms '
      '(${pixels.rgba.lengthInBytes ~/ 1024} KB)',
    );
    return pixels;
    } catch (e, s) {
      // A preempted pass must reach the queue so the page can be put back;
      // marking it failed would leave it at the original resolution for good.
      if (e is AcnetException && e.message == AcnetNcnn.abortMessage) rethrow;
      Log.error('AcnetUpscaler', 'Upscale failed: $e', s);
      _markFailed(key);
      return null;
    } finally {
      _inflight.remove(key);
    }
  }

  Future<void> _writeCachePng(File file, AcnetPixels pixels) async {
    try {
      final rgba = pixels.rgba;
      final width = pixels.width;
      final height = pixels.height;
      final png = await Isolate.run(
        () => encodePngRgba(rgba, width, height),
        debugName: 'acnet-png-encode',
      );
      await _writeCache(file, png);
    } catch (e) {
      Log.warning('AcnetUpscaler', 'Could not persist enhanced page: $e');
    }
  }

  /// Enhanced pages kept in memory so the reader can draw them without a PNG
  /// round trip.
  final Map<String, AcnetPixels> _pixels = <String, AcnetPixels>{};
  final List<String> _pixelOrder = <String>[];
  static const int _pixelCacheSize = 6;

  /// Pixels of an enhanced page, if it is still in memory.
  AcnetPixels? peekPixels(String diskCacheKey) =>
      _pixels[_keyOf(diskCacheKey)];

  void _rememberPixels(String key, AcnetPixels pixels) {
    if (_pixels.containsKey(key)) {
      _pixelOrder.remove(key);
    } else if (_pixelOrder.length >= _pixelCacheSize) {
      final evicted = _pixelOrder.removeAt(0);
      _pixels.remove(evicted);
    }
    _pixels[key] = pixels;
    _pixelOrder.add(key);
  }

  void _markFailed(String key) {
    _directWaiters.remove(key)?.complete(null);
    _failed.add(key);
    _ratio.remove(key);
    _bump();
  }

  /// Runs one job on the shared worker, replacing the worker once if it died so
  /// a single bad page cannot disable the feature for the rest of the session.
  Future<AcnetUpscaleResult> _runJob(
    AcnetJob job,
    void Function(int done, int total) report,
  ) async {
    try {
      final worker = await _ensureWorker();
      return await worker.upscale(job, onProgress: report);
    } on AcnetException catch (e) {
      // An interrupted pass is not a broken worker: restarting it here would
      // run the same page again immediately.
      if (e.message == AcnetNcnn.abortMessage) rethrow;
      Log.warning('AcnetUpscaler', 'Worker failed, restarting: ${e.message}');
      _dropWorker();
      final worker = await _ensureWorker();
      return worker.upscale(job, onProgress: report);
    }
  }


  /// Pixel budget for the enhanced page, chosen by the reader setting.
  ///
  /// Everything above 2.4 MP is texture the panel can barely show (it is 1840 px
  /// wide) but every extra pixel is decoded and uploaded again each time the
  /// page scrolls into view, which is what made fast scrolling stutter.
  int get _pixelBudget {
    // Only real detail levels are offered: capping the output near the source
    // resolution throws away most of what the model produced, which defeats
    // the point of the feature.
    switch (appdata.settings['readerAcnetQuality']) {
      case 'balanced':
        return 3000 * 1000;
      default:
        return 3700 * 1000;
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
      _textures.clear();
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
    this.preemptions = 0,
  });

  /// This request after its pass was interrupted on purpose.
  ///
  /// The sequence is kept so the page keeps its place in the page-ordered
  /// queue; the priority drops to zero so the visible pages still win.
  AcnetUpscaleRequest repreempted() => AcnetUpscaleRequest(
    key: key,
    cacheKey: cacheKey,
    page: page,
    bytes: bytes,
    priority: 0,
    sequence: sequence,
    chapterEid: chapterEid,
    preemptions: preemptions + 1,
  );

  /// How many times a pass for this page was interrupted to run something else.
  final int preemptions;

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

/// One enhanced page, straight from the model.
class AcnetPixels {
  const AcnetPixels(this.rgba, this.width, this.height);

  final Uint8List rgba;
  final int width;
  final int height;

  int get pixelCount => width * height;
}
