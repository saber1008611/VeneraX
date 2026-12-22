import 'dart:async';
import 'dart:isolate';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:flutter/services.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/image_enhance/acnet_core.dart';
import 'package:venera/pages/reader/banded_page.dart';
import 'package:venera/foundation/image_enhance/acnet_benchmark.dart';
import 'package:venera/foundation/image_enhance/acnet_ncnn.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/foundation/reader_jitter_probe.dart';
import 'package:venera/foundation/reader_texture.dart';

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

  /// `diskCacheKey -> md5`, memoized.
  ///
  /// Every reader rebuild asks [upgradeStampFor] for each built page, and the
  /// answer is needed inside `_PageUpgradeWatcher.build` — i.e. on the UI
  /// isolate, several pages per frame. Hashing the key each time ran a
  /// sandboxed hash implementation per page per frame; the key itself is
  /// immutable per page, so compute it once. A tiny cache rather than a map
  /// that grows with the library: pages of the current chapter are all that
  /// ever repeat here.
  static final Map<String, String> _keyCache = <String, String>{};
  static const int _keyCacheLimit = 256;

  /// The md5 key a disk key maps to; exposed so the reader can register a
  /// page number for the key-only notification paths.
  String cacheKeyOf(String diskCacheKey) => _keyOf(diskCacheKey);

  static String _keyOf(String diskCacheKey) {
    final quality = appdata.settings['readerAcnetQuality'] == 'balanced' ? 8 : 16;
    final variant = 'acnet-v3-$quality:$diskCacheKey';
    final cached = _keyCache[variant];
    if (cached != null) return cached;
    final key = md5.convert(utf8.encode(variant)).toString();
    if (_keyCache.length >= _keyCacheLimit) _keyCache.clear();
    _keyCache[variant] = key;
    return key;
  }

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
    if (_done.contains(key) ||
        _failed.contains(key) ||
        _ratio.containsKey(key)) {
      return;
    }
    try {
      if (await File('$_cacheDir/$key.png').exists()) {
        _publishCacheHit(key);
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
  /// >192 MB of output pixels and several seconds of CPU for little gain.
  static const int _maxPixels = 12000000;

  /// Memory guard for the 2x output. This is deliberately not a display-width
  /// cap: a normal page keeps the model's full 2x result even when that is
  /// wider than the panel. Only pathological pages are downscaled here.
  int get _outputPixelBudget {
    switch (appdata.settings['readerAcnetQuality']) {
      case 'balanced':
        return 8 * 1000 * 1000;
      default:
        return 16 * 1000 * 1000;
    }
  }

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

  /// The worker reports progress once per tile batch (~20 times a second).
  /// Every report used to call [_bump] and rebuild the reader's overlay, which
  /// measured 123 frames in 6 s of a still reader and 34.7 ms per repaint
  /// (the status chip shares a layer with the whole reader stack). The chip
  /// only shows whole percentages, so notify only when the number it draws
  /// changes, and at most every 150 ms.
  int _lastReportedPercent = -1;
  DateTime _lastProgressBump = DateTime.fromMillisecondsSinceEpoch(0);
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

  /// Continuous (webtoon) readers must never abort the page in flight.
  ///
  /// mihon-webdav makes the same choice: a visible-page change does not
  /// justify throwing away an entire pass, because the page the worker is on
  /// will be reached again. It only promotes the target page in the queue.
  void setContinuous(bool value) => AcnetNcnn.instance?.setContinuous(value);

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

  /// Last gap handed to the native tile loop (see the distance-based governor
  /// in [_pump]). Kept so the change is logged only when it actually moves.
  int _coolSleepMs = 3;

  /// When the last pass was interrupted, so preemption cannot happen twice in a
  /// row while the reader is scrolling.
  DateTime? _lastPreempt;

  /// Tells the queue which page is on screen; it and the next one go first.
  void setCurrentPage(int page) {
    if (page == _currentPage) return;
    _currentTextureKey = null;
    _currentPage = page;
    // A continuous reader can move a dozen pages while C2 is paused. Every one
    // of those pages may have queued a request, and when inference resumes the
    // queue would spend seconds sharpening pages the reader has already passed,
    // streaming 14 MB textures and competing with the compositor. Keep the page
    // on screen, the one just behind it (small back-scrolls), and everything in
    // the forward prefetch window; a page that is scrolled back to later is
    // enqueued again by its builder.
    final stale = _queue.where((request) => request.page < page - 1).toList();
    if (stale.isNotEmpty) {
      _queue.removeWhere((request) => request.page < page - 1);
      Log.info(
        'AcnetUpscaler',
        'dropped ${stale.length} stale page(s) behind page $page',
      );
    }
    if (_landingQueue.isNotEmpty) {
      _landingQueue.removeWhere((landing) => landing.page < page - 1);
    }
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
      final next = request.page >= page && request.page <= lastBoosted ? 1 : 0;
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
    required int? session,
    required String cacheKey,
    required int page,
    required Uint8List bytes,
    String? chapterEid,
  }) {
    if (!ownsSession(session) || !isEnabled || bytes.isEmpty) return;
    if (_currentChapter != null &&
        chapterEid != null &&
        chapterEid != _currentChapter) {
      return;
    }
    final key = _keyOf(cacheKey);
    if (_done.contains(key) ||
        _failed.contains(key) ||
        _inflight.contains(key)) {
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

  // Episode ids (often just "0") repeat across books. A late decode must
  // never be able to restart inference after back, even on a rapid reopen.
  int _nextSession = 0;
  int? _readerSession;

  bool ownsSession(int? session) => session != null && session == _readerSession;

  int beginReaderSession() {
    final previous = _readerSession;
    if (previous != null) endReaderSession(previous);
    _currentChapter = null;
    _currentPage = 0;
    _currentTextureKey = null;
    _enhancedPages.clear();
    _sessionProcessed = 0;
    _sessionBatch = 0;
    _lastPreempt = null;
    return _readerSession = ++_nextSession;
  }

  /// Stop at pop, before the route's exit animation exposes the cover grid.
  /// Keep completed results and their disk writes. An aborted pass is neither
  /// a failed page nor a preemption to retry in the next book.
  void endReaderSession(int session) {
    if (!ownsSession(session)) return;
    _readerSession = null;
    final active = _activeRequest;
    if (active != null) {
      if (_useNcnn) AcnetNcnn.instance?.requestAbort();
      _inflight.remove(active.key);
      _ratio.remove(active.key);
    }
    Log.info('AcnetUpscaler',
        'reader closed active=$_activePage queued=${_queue.length}');
    _activeRequest = null;
    _activePage = -1;
    _activeProgress = 0;
    _queue.clear();
    _landingQueue.clear();
    _cacheTextureWant.clear();
    _swapPending = false;
    resumeAfterScroll();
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
    _currentPage = 0;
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
  ///
  /// Continuous mode used to opt out entirely, but that let a stale page keep
  /// the GPU for its full 1.3 s pass while the user was already dragging. The
  /// native abort now returns -2 and the worker treats it as a normal stop, so
  /// the same 1.2 s cooldown is safe here too.
  bool _shouldPreempt(AcnetUpscaleRequest active, int page) {
    final last = _lastPreempt;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(milliseconds: 1200)) {
      return false;
    }
    // A page that is being admitted to the screen, or the one just after it,
    // is about to be looked at: never take the worker away from it.
    if (active.page >= page - 1) return false;
    return _queue.any(
      (request) => request.page == page && request.priority > 0,
    );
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

  // The progress indicator and the image layer must agree even if prime()
  // wins the race with the image decoder.
  void _publishCacheHit(String key) {
    final changed = _done.add(key);
    _cacheTextureMissing.remove(key);
    if ((_stamps[key] ?? 0) == 0) {
      _stamps[key] = 1;
      if (_paused) {
        _swapPending = true;
      } else {
        _bumpForKey(key);
      }
    }
    if (changed) _bump();
  }

  bool hasPendingOrResidentCopy(String diskCacheKey) {
    final key = _keyOf(diskCacheKey);
    return _inflight.contains(key) || _pendingDiskKeys.contains(key) ||
        _pixels.containsKey(key) ||
        _pageTextures.containsKey(key) || _failed.contains(key) ||
        _queue.any((request) => request.key == key);
  }

  /// Returns the enhanced file without waiting for inference.
  Future<Uint8List?> cachedBytes(String diskCacheKey) async {
    if (!isEnabled) return null;
    final key = _keyOf(diskCacheKey);
    try {
      final file = File('$_cacheDir/$key.png');
      if (!await file.exists()) {
        if (!hasPendingOrResidentCopy(diskCacheKey)) {
          _done.remove(key);
          _stamps.remove(key);
        }
        return null;
      }
      final bytes = await file.readAsBytes();
      if (!_looksLikeCompleteImage(bytes)) {
        // Left over from an interrupted write: drop it and let the queue
        // regenerate the page instead of handing the decoder junk.
        await file.delete();
        _done.remove(key);
        _stamps.remove(key);
        return null;
      }
      _publishCacheHit(key);
      return bytes;
    } catch (_) {
      return null;
    }
  }

  /// Cheap sanity check: a PNG starts with the signature and ends with an
  /// IEND chunk. Anything else is a partial write left by a killed process.
  static bool _looksLikeCompleteImage(Uint8List bytes) {
    // The full-page copy is written as JPEG (a PNG of a 3 MP page costs ~300 ms
    // of CPU per page for no visible gain); bands stay PNG.
    if (bytes.length > 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[bytes.length - 2] == 0xFF &&
        bytes[bytes.length - 1] == 0xD9) {
      return true;
    }
    return _looksLikeCompletePng(bytes);
  }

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

  /// The stamp for an enhanced copy already on disk, checked without reading
  /// its bytes. This lets the reader warm the exact provider key that will be
  /// requested once the page is admitted; otherwise it warmed the stamp-0 key
  /// and the admission changed the key, so the page opened on a blank frame.
  Future<int> ensureStamp(String diskCacheKey) async {
    if (!isEnabled) return 0;
    final key = _keyOf(diskCacheKey);
    final existing = _stamps[key] ?? 0;
    if (existing != 0) return existing;
    try {
      if (!await File('$_cacheDir/$key.png').exists()) return 0;
    } catch (_) {
      return 0;
    }
    // Same bookkeeping as [cachedBytes], but without loading the image.
    _publishCacheHit(key);
    return _stamps[key] ?? 0;
  }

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

  /// C2 zero-copy bookkeeping: the token handed to the native side for the
  /// latest pass of a page, and the external texture the pass was published to.
  /// How many external textures the reader may hold at once. Full 2x pages are
  /// much larger than the old display-sized ones, and each slot also owns a
  /// triple-buffered SurfaceProducer, so the pool is the dominant graphics
  /// cost. Four slots still cover the page on screen and its immediate
  /// neighbours; the fifth only helped preloading pages the user had not
  /// reached yet.
  static const int _pageSlotCount = 4;

  int _nextToken = 1;
  final Map<String, int> _tokens = {};
  final Map<String, PageTextureSlot> _pageTextures = {};

  /// Mapped slots whose surface has not been presented yet. They are reserved
  /// and pinned, but must not be handed to the reader: drawing one before its
  /// producer has a buffer samples white on the first frame.
  final Set<String> _presentingTextures = {};

  /// Slot index -> page key currently stored in that slot.
  ///
  /// The native pool reuses an old slot for a new page. Without an owner map
  /// the Dart side keeps the old key's [PageTextureSlot] and draws whatever
  /// page later landed in that slot, which is the "enhanced page is a
  /// different picture" bug. Every mapped slot is pinned; a slot is only
  /// released when its owner is explicitly evicted below.
  final Map<int, String> _slotOwners = {};

  /// When each texture was last seen in a built page. Only recently visible
  /// pages are protected from eviction.
  final Map<String, DateTime> _textureLastSeen = {};

  /// Page number for each mapped texture, so the eviction pass can protect the
  /// pages around the one on screen even when they have not rebuilt recently.
  final Map<String, int> _texturePages = {};

  /// The page currently on screen; its texture is never evicted.
  String? _currentTextureKey;

  /// Whether the raw-RGBA fallback may run for [page].
  ///
  /// Building a [ui.Image] from the model's RGBA costs 33~48 ms on the UI
  /// isolate. Only the page on screen and its immediate neighbours are worth
  /// that; anything further away waits for its external texture or for the
  /// cache writer's JPEG (which the engine decodes off the UI thread). It is
  /// also never worth doing while the view is moving: copying 12~15 MB on the
  /// UI isolate is exactly the 15~36 ms stall that shows up when pages fly
  /// past during a fast scroll. While moving, pages use the encoded JPEG
  /// (engine decode) or the soft original instead.
  bool mayMaterializeRaw(int page) => !busy && (page - _currentPage).abs() <= 1;

  /// Serializes slot reservation between the upscale queue and cache fills.
  Future<void> _slotReservation = Future.value();

  static const Duration _textureVisibleWindow = Duration(seconds: 2);

  int _allocateToken(String key, {int page = 0}) {
    final token = _nextToken++;
    _dropTextureMapping(key);
    _tokens[key] = token;
    if (page > 0) _texturePages[key] = page;
    return token;
  }

  void _dropTextureMapping(String key, {bool notify = false}) {
    final slot = _pageTextures.remove(key);
    _presentingTextures.remove(key);
    _tokens.remove(key);
    _textureLastSeen.remove(key);
    _texturePages.remove(key);
    if (slot != null && _slotOwners[slot.index] == key) {
      _slotOwners.remove(slot.index);
    }
    if (_currentTextureKey == key) _currentTextureKey = null;
    if (notify) {
      // Only the entry holding this key needs to fall back; waking every built
      // page here was the same full-window rebuild as a landing.
      _bumpForKey(key);
    }
  }

  List<int> _ownedTokens() {
    final tokens = <int>[];
    for (final entry in _slotOwners.entries) {
      final key = entry.value;
      final slot = _pageTextures[key];
      if (slot == null || slot.index != entry.key) continue;
      final token = _tokens[key];
      if (token != null) tokens.add(token);
    }
    return tokens;
  }

  Future<void> _pinOwnedSlots() async {
    if (!PageTextureSlots.isAvailable) return;
    await PageTextureSlots.pin(_ownedTokens());
  }

  Future<void> _adoptSlot(String key, int token, PageTextureSlot slot) async {
    final previous = _slotOwners[slot.index];
    if (previous != null && previous != key) {
      _pageTextures.remove(previous);
      _presentingTextures.remove(previous);
      _tokens.remove(previous);
      _textureLastSeen.remove(previous);
      if (_currentTextureKey == previous) _currentTextureKey = null;
      // The old page may still be built and pointing at this texture id.
      // Rebuild it now so it falls back to its own image instead of drawing
      // the page that just took the slot.
      _bumpForKey(previous);
    }
    _slotOwners[slot.index] = key;
    _pageTextures[key] = slot;
    _tokens[key] = token;
    await _pinOwnedSlots();
  }

  /// The external texture published for [diskCacheKey], or null when the page
  /// has to be drawn the classic way.
  PageTextureSlot? textureFor(String diskCacheKey) {
    final key = _keyOf(diskCacheKey);
    if (_presentingTextures.contains(key)) return null;
    final slot = _pageTextures[key];
    if (slot == null) return null;
    if (_slotOwners[slot.index] != key) {
      _dropTextureMapping(key);
      return null;
    }
    // A page that finished while the user is still moving must keep its raw
    // scan until the view settles. Otherwise the first frame that samples the
    // new external texture pays a 40~80 ms raster upload right under the
    // finger. Pages that were already admitted before the drag keep their
    // texture, so scrolling back over a sharpened page does not downgrade it.
    final page = _texturePages[key];
    if (busy && page != null && !_enhancedPages.contains(page)) {
      return null;
    }
    return slot;
  }

  /// Records that [diskCacheKey] is being drawn from its external texture.
  void noteVisibleTexture(String diskCacheKey, {bool current = false}) {
    final key = _keyOf(diskCacheKey);
    final slot = _pageTextures[key];
    if (slot == null || _slotOwners[slot.index] != key) return;
    _textureLastSeen[key] = DateTime.now();
    if (current) _currentTextureKey = key;
  }

  /// Ensures the next native publish has a writable slot.
  ///
  /// All mapped slots are pinned, so native cannot silently overwrite one.
  /// When the pool is full we evict a page that is neither current nor
  /// recently visible. If every slot belongs to such a page, this pass keeps
  /// the bitmap path instead of showing a wrong texture.
  Future<bool> _reserveTextureSlot(String key) async {
    if (!PageTextureSlots.isAvailable) return false;
    final previous = _slotReservation;
    final gate = Completer<void>();
    _slotReservation = gate.future;
    try {
      await previous;
      if (_pageTextures.containsKey(key)) return true;
      _slotOwners.removeWhere((index, owner) {
        final slot = _pageTextures[owner];
        return slot == null || slot.index != index;
      });
      if (_slotOwners.length < _pageSlotCount) {
        await _pinOwnedSlots();
        return true;
      }
      final cutoff = DateTime.now().subtract(_textureVisibleWindow);
      String? victim;
      DateTime? oldest;
      var victimRank = 2;
      for (final entry in _slotOwners.entries) {
        final owner = entry.value;
        if (owner == _currentTextureKey) continue;
        // The pages around the one on screen are what the user can see (or is
        // about to see). Their lastSeen is only refreshed when they rebuild, so
        // a page that has been sitting still for a while would otherwise look
        // stale and be recycled under the reader's eyes.
        //
        // The radius is one, not two: a four-slot pool must always keep one
        // slot free for the page that is landing. Protecting current +-2
        // would pin all four slots and the native sink would silently drop
        // the next page, sending it back to the bitmap path.
        final page = _texturePages[owner];
        if (page != null && (page - _currentPage).abs() <= 1) continue;
        final seen = _textureLastSeen[owner];
        if (seen != null && seen.isAfter(cutoff)) continue;
        // Pages ahead of the view are the ones the user is about to reach, so
        // recycle pages already read first. A preloaded page has never been
        // seen, which used to make it the oldest entry and the first victim
        // the moment it landed.
        final rank = (page != null && page < _currentPage) ? 0 : 1;
        final age = seen ?? DateTime.fromMillisecondsSinceEpoch(0);
        if (victim == null ||
            rank < victimRank ||
            (rank == victimRank && age.isBefore(oldest!))) {
          victim = owner;
          oldest = age;
          victimRank = rank;
        }
      }
      if (victim == null) return false;
      _dropTextureMapping(victim, notify: true);
      await _pinOwnedSlots();
      return true;
    } finally {
      gate.complete();
    }
  }

  /// Creates the external-texture pool before any page lands.
  ///
  /// The native sink can only copy an upscaled page into a slot that already
  /// exists, so a pool created on the first landing loses that first page and
  /// every page upscaled while it is still empty. The size here is the slot's
  /// ceiling: the native side fits each page inside it, at up to 1x, with an
  /// area-average downscale (see flutter_texture.cpp:FitInto), so the texture
  /// the compositor samples is already near the size the reader draws it at
  /// instead of being minified on every raster frame.
  Future<void> preparePageTextures(int width, int height) async {
    if (!isEnabled || width <= 0 || height <= 0) return;
    await PageTextureSlots.ensure(_pageSlotCount, width, height);
  }

  /// Keys whose cached page is being decoded into a texture right now.
  final Set<String> _cacheTexturePending = {};

  /// Fills the external texture for [diskCacheKey] from the disk cache.
  ///
  /// A page upscaled in an earlier session has pixels on disk but no texture,
  /// so the reader decodes a full 2x image and uploads tens of MB of pixels on
  /// the first draw. Decoding into the slot instead keeps that off the UI
  /// isolate.
  /// Returns immediately; the reader picks the texture up on the next rebuild.
  void requestCacheTexture(
    String diskCacheKey, {
    int width = 0,
    int height = 0,
    int page = 0,
  }) {
    if (_readerSession == null || !isEnabled || !PageTextureSlots.isAvailable) return;
    // Do not swap a page from its bitmap to an external texture while the view
    // is moving. The fill completes asynchronously and calls _bump(), which
    // rebuilds the page; starting one mid-drag makes images visibly change
    // representation under the user's finger. Pages ask again on the rebuild
    // that follows the scroll settling.
    if (busy) return;
    final key = _keyOf(diskCacheKey);
    if (_pageTextures.containsKey(key)) return;
    // A page whose PNG has not been written yet (still upscaling, or a page
    // this session has not reached) is asked again on every rebuild; without
    // this guard each ask spun up another wait loop and a disk stat.
    if (_cacheTextureMissing.contains(key)) return;
    if (_cacheTextureWant.contains(key)) return;
    _cacheTextureWant.add(key);
    unawaited(_startCacheTextureFill(key, page: page));
  }

  /// Keys waiting for a decode into a slot, whether or not scrolling is active.
  final Set<String> _cacheTextureWant = {};

  /// Keys whose enhanced PNG is not on disk yet; cleared when a page lands.
  final Set<String> _cacheTextureMissing = {};

  Future<void> _startCacheTextureFill(String key, {int page = 0}) async {
    // Decoding a cached page into a slot runs on the platform executor and
    // writes the AHardwareBuffer natively, so it does not touch the raster
    // thread. Only a foreground task that needs the CPU (opening a chapter,
    // fetching a list) still holds it back.
    while (busy || _foregroundPauses > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      if (!_cacheTextureWant.contains(key)) return;
    }
    if (!_cacheTextureWant.remove(key)) return;
    if (_pageTextures.containsKey(key)) return;
    if (!_cacheTexturePending.add(key)) return;
    unawaited(_fillTextureFromCache(key, 0, 0, page: page));
  }

  /// Serializes the reserve -> decode -> adopt sequence.
  ///
  /// Two fills that reserve the same free slot both hand it to the native
  /// writer; the second one finds every slot pinned or busy and silently
  /// fails, wasting a full-page decode. Fills are rare enough that running
  /// them one at a time costs nothing.
  Future<void> _cacheFillGate = Future.value();

  Future<void> _fillTextureFromCache(
    String key,
    int width,
    int height, {
    int page = 0,
  }) async {
    final session = _readerSession;
    final previous = _cacheFillGate;
    final gate = Completer<void>();
    _cacheFillGate = gate.future;
    await previous;
    try {
      if (!ownsSession(session)) return;
      final file = File('$_cacheDir/$key.png');
      final exists = await file.exists();
      if (!ownsSession(session)) return;
      if (!exists) {
        _cacheTextureMissing.add(key);
        return;
      }
      final token = _allocateToken(key, page: page);
      if (!await _reserveTextureSlot(key) || !ownsSession(session)) {
        _dropTextureMapping(key);
        return;
      }
      final ok = await PageTextureSlots.putPixels(
        token,
        file.path,
        width,
        height,
      );
      Log.info('ReaderTexture', 'cache fill $key put=$ok token=$token');
      if (!ok || !ownsSession(session)) {
        _dropTextureMapping(key);
        return;
      }
      final slot = await PageTextureSlots.forToken(token);
      if (slot == null || _tokens[key] != token) {
        _dropTextureMapping(key);
        return;
      }
      _presentingTextures.add(key);
      await _adoptSlot(key, token, slot);
      // Produce the slot's surface here instead of on the landing frame (see
      // _publishPageTexture). A page is not exposed until this succeeds and
      // the native slot still belongs to this token.
      final presented = await PageTextureSlots.present(slot.index, token);
      if (!presented || _tokens[key] != token) {
        _dropTextureMapping(key, notify: true);
        return;
      }
      _presentingTextures.remove(key);
      _bump();
    } finally {
      _cacheTexturePending.remove(key);
      gate.complete();
    }
  }

  Future<void> _publishPageTexture(
    String key,
    int token,
    int width,
    int height,
  ) async {
    if (!PageTextureSlots.isAvailable) {
      // The pool has to exist before the native side can publish into it.
      final ready = await PageTextureSlots.ensure(
        _pageSlotCount,
        width,
        height,
      );
      if (!ready) return;
    }
    final slot = await PageTextureSlots.forToken(token);
    if (slot == null || _tokens[key] != token) {
      return;
    }
    _presentingTextures.add(key);
    await _adoptSlot(key, token, slot);
    // Draw the page into the slot's surface now, while the model is not about
    // to rebuild the reader. Doing it from the Texture widget's first build
    // (the old path) put an EGL draw + eglSwapBuffers inside the frame that
    // also swapped the page in, and that frame's raster phase stalled 30~50 ms
    // (276 ms of raster across 12 slow frames for four landings). The surface
    // can be produced as soon as the slot exists; the widget then only has to
    // sample it.
    final presented = await PageTextureSlots.present(slot.index, token);
    if (!presented || _tokens[key] != token) {
      _dropTextureMapping(key, notify: true);
      return;
    }
    _presentingTextures.remove(key);
    _bump();
  }

  int upgradeStampFor(String diskCacheKey, int page) {
    if (!_enhancedPages.contains(page)) return 0;
    return _stamps[_keyOf(diskCacheKey)] ?? 0;
  }

  /// Pages that have been allowed to show the enhanced copy in this session.
  final Set<int> _enhancedPages = {};

  /// Runs queued pages one at a time, highest priority (lowest page) first.
  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    var wasPaused = false;
    try {
      while (_queue.isNotEmpty) {
        if (_paused) {
          // Yield to the UI but keep the work: dropping it would leave pages
          // permanently at their original resolution.
          wasPaused = true;
          await Future<void>.delayed(const Duration(milliseconds: 150));
          continue;
        }
        if (wasPaused) {
          // The view has just settled. Inference submits blocks of 27~50 ms,
          // and starting them in the same breaths as the settling frames (plus
          // the swap that follows the previous page) showed up as ~700 ms of
          // raster idle in the first second after resuming. Give the reader a
          // few frames to finish its own work first.
          wasPaused = false;
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        _queue.sort(_compareRequests);
        final request = _queue.removeAt(0);
        if (request.key != _keyOf(request.cacheKey) ||
            _done.contains(request.key) || _failed.contains(request.key)) {
          continue;
        }
        // Keep the pages the reader can reach at full speed; pages further
        // down the chapter are background work. A larger gap between GPU
        // batches lowers sustained inference load without delaying what is on
        // screen (the distance is recomputed for every job, so scrolling
        // immediately restores the fast cadence for the new window).
        final ncnn = AcnetNcnn.instance;
        if (ncnn != null) {
          final distance = request.page - _currentPage;
          final cool = distance <= 1 ? 3 : (distance <= 4 ? 5 : 8);
          if (cool != _coolSleepMs) {
            _coolSleepMs = cool;
            Log.info(
              'AcnetUpscaler',
              'cool sleep $cool ms (page ${request.page}, '
                  'current $_currentPage)',
            );
          }
          ncnn.setCoolSleepMs(cool);
        }
        final session = _readerSession;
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
          if (ownsSession(session)) {
            _sessionProcessed++;
            _bump();
          }
        }
        if (!ownsSession(session)) continue;
        // Let this page's swap reach the reader before the model submits the
        // next tile batch: the two compete for the GPU, and a swap that lands
        // behind a 27~50 ms submit_and_wait stalls the frame that draws it.
        var settleFrames = 0;
        while ((_landingQueue.isNotEmpty || _landingDrainScheduled) &&
            settleFrames < 100) {
          await Future<void>.delayed(const Duration(milliseconds: 16));
          settleFrames++;
        }
        if (aborted && ownsSession(session) &&
            request.chapterEid == _currentChapter) {
          // The page lost its turn (the reader moved on). Put it back rather
          // than losing it: the bytes are still in memory. Two preemptions on
          // one page means it keeps being fought over, so drop it instead of
          // looping.
          if (request.preemptions < 1) {
            _queue.add(request.repreempted());
            _bump();
          } else {
            _markFailed(request.key);
          }
          continue;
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
  /// TEMPORARY A/B (4.39.9): `acnet=off` in jitter_flags.txt disables the
  /// upscaler entirely, for one-bijective-binary A/B runs of the frame log.
  bool get isEnabled =>
      appdata.settings['enableReaderAcnetUpscale'] == true &&
      ReaderJitterProbe.flag('acnet', fallback: true);

  static Timer? _scrollIdleTimer;

  static bool _activelyScrolling = false;
  static bool _scrollDragging = false;
  static double _scrollVelocity = 0;

  /// Below this speed the view is coasting to a stop, so the sharp copy can
  /// start rebuilding before the motion ends instead of popping in afterwards.
  static const double scrollSlowVelocity = 500;

  /// Re-arming the scroll timers more often than this adds work without
  /// changing behaviour. mihon-webdav uses 120 ms for the same reason: the
  /// scroll callback runs every frame, while the 900 ms quiet window only needs
  /// to be extended a few times per second.
  static const int scrollNotifyThrottleMs = 120;

  static int _lastScrollNotifyMs = 0;

  static bool get activelyScrolling => _activelyScrolling;

  /// Tracks whether a finger is on the screen. A drag keeps the raw scan even
  /// when its instantaneous velocity is zero at a direction change.
  static void noteScrollDragging(bool dragging) {
    _scrollDragging = dragging;
    if (dragging) {
      _refreshActiveScroll();
    } else if (busy) {
      // Start the quiet window when the finger leaves, not at the last move.
      // A long press that ends without another move must still give the GPU
      // the full 900 ms before it starts a page under the reader's eyes.
      _armScrollIdleTimer();
    }
  }

  /// Tracks the scroll velocity of the current activity (fling/ballistic).
  static void noteScrollVelocity(double velocity) {
    _scrollVelocity = velocity.isFinite ? velocity.abs() : 0;
    _refreshActiveScroll();
  }

  static void _refreshActiveScroll() {
    final moving = _scrollDragging || _scrollVelocity > scrollSlowVelocity;
    if (moving == _activelyScrolling) return;
    _activelyScrolling = moving;
    instance.upgraded.value = instance.upgraded.value + 1;
  }

  /// How long the view must stay still before the upscaler resumes.
  ///
  /// 2026-11-16: 600ms 时，一次滑动结束后 0.6s 就开始算下一页，而一页要 ~1.1s，
  /// 用户往往在下一页算到一半时又开始滑 ⇒ 每次恢复滑动都会撞上正在跑的 tile。
  /// 实测把窗口拉长可以显著减少「滑动中撞上超分」的次数（见 HANDOFF 第 12 节）。
  static const int scrollQuietMs = 900;

  static void notifyScrollActivity() {
    AcnetNcnn.instance?.touch();
    // mihon-webdav re-arms its 900 ms yield on every scroll callback, including
    // the slow tail of a fling. Only re-arming for a finger or a fast fling let
    // inference restart while the view was still moving, and the next page's
    // upload landed on top of a running GPU batch.
    final now = DateTime.now().millisecondsSinceEpoch;
    final rearm =
        !busy ||
        _lastScrollNotifyMs == 0 ||
        now - _lastScrollNotifyMs >= scrollNotifyThrottleMs;
    if (!rearm) return;
    // Record the last *re-arm*, not the last call. Scroll callbacks arrive on
    // every frame (~8 ms apart); updating this before the early return made
    // the 120 ms throttle unreachable, so the 900 ms idle timer was never
    // reset and fired in the middle of a continuous drag.
    _lastScrollNotifyMs = now;
    busy = true;
    _armScrollIdleTimer();
  }

  static void _armScrollIdleTimer() {
    _scrollIdleTimer?.cancel();
    _scrollIdleTimer = Timer(const Duration(milliseconds: scrollQuietMs), () {
      _scrollIdleTimer = null;
      _lastScrollNotifyMs = 0;
      // Holding a finger still is not "the user stopped reading". Keep the
      // GPU parked until the finger actually leaves; otherwise a pause in the
      // middle of a long drag starts a 45 ms batch that the next movement runs
      // straight into.
      if (_scrollDragging) {
        _armScrollIdleTimer();
        return;
      }
      busy = false;
    });
  }

  /// Holds the GPU for a moment right after a chapter is opened.
  ///
  /// 2026-11-17: 用户日常用法是「进阅读器 2~3 秒后就开始滑」。实测这个窗口最惨：
  /// 开章瞬间既要解码/上传首页，超分又在全速跑，二者抢 GPU，滚动起手那几帧的
  /// raster 相位 45~52ms（idle 38~45ms，说明在等 GPU）。开章后先按住一小会儿，
  /// 让首页落地、也让人先看清；等页面停下来再开始算，反而更快看到清晰页。
  static void holdAfterOpen([int ms = 2500]) {
    _scrollIdleTimer?.cancel();
    busy = true;
    _scrollIdleTimer = Timer(Duration(milliseconds: ms), () {
      _scrollIdleTimer = null;
      busy = false;
    });
  }

  /// Called when the reader goes away, so the queue does not stay paused.
  static void resumeAfterScroll() {
    _scrollIdleTimer?.cancel();
    _scrollIdleTimer = null;
    _lastScrollNotifyMs = 0;
    _scrollDragging = false;
    _scrollVelocity = 0;
    _activelyScrolling = false;
    busy = false;
  }

  static bool _busy = false;

  /// Whether the view is moving, so the queue should not start new pages.
  static bool get busy => _busy;
  static set busy(bool value) {
    if (_busy == value) return;
    _busy = value;
    // The native Vulkan pass runs on the worker isolate, but its pause flag is
    // process-wide memory, so flipping it here stops the GPU between tiles
    // immediately instead of waiting for the page to finish.
    AcnetNcnn.instance?.setUiBusy(value);
    Log.info('AcnetUpscaler', value ? 'paused for scrolling' : 'resumed');
    if (!value && instance._readerSession != null) {
      // The view has been still for a moment: admit the page the reader is on,
      // and only that one, so a single page swaps instead of every visible one.
      if (instance._enhancedPages.add(instance._currentPage)) {
        instance._swapPending = true;
      }
      instance._flushPendingSwaps();
      instance._kickCacheWrites();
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
    Log.info('Swap', 'swap page=$_currentPage');
    // The page being admitted is the one the reader is looking at; the rest of
    // the built window has nothing new to show.
    _bumpLanding(_currentPage);
  }

  /// Enhanced pages waiting for their swap into the reader.
  final List<({int page, String key, AcnetPixels pixels})> _landingQueue = [];

  bool _landingDrainScheduled = false;

  /// Swaps landed pages one at a time instead of all at once.
  ///
  /// Handing a landed page to the reader costs 17~36 ms on the UI isolate: the
  /// provider copies its 12~15 MB of RGBA into a [ui.Image] the first time it
  /// is asked for. When several pages complete while the reader is scrolling,
  /// the swaps used to land in the same frame, stacking those copies into one
  /// stall (measured: 16 UI stalls of up to 33 ms inside a 0.5 s window, 20.5%
  /// janky frames for that window). Draining the queue with a delay between
  /// entries keeps each copy in its own frame with drawn frames in between.
  void _queueLandingSwap(int page, String key, AcnetPixels pixels) {
    _landingQueue.add((page: page, key: key, pixels: pixels));
    unawaited(_drainLandingQueue());
  }

  Future<void> _drainLandingQueue() async {
    if (_landingDrainScheduled) return;
    _landingDrainScheduled = true;
    // A landing hands the reader a new multi-megapixel texture. Doing that
    // while the model is still submitting compute tiles makes the two fight
    // for the GPU: measured 841 ms of raster stall inside 38 frames and 25%
    // janky for the landing window, with the raster thread idle waiting on
    // the GPU most of it. Holding the tile loop per landing cut that to
    // 17%, but with several pages landing in a row the model got the GPU back
    // between them and the later batches stalled again (920 ms raster, 47
    // slow frames). Hold it for the whole drain instead, and keep holding
    // two frames after each swap so the rebuild is drawn before inference
    // resumes.
    final ncnn = AcnetNcnn.instance;
    var holding = false;
    try {
      while (_landingQueue.isNotEmpty) {
        final session = _readerSession;
        await Future<void>.delayed(const Duration(milliseconds: 32));
        if (_landingQueue.isEmpty || !ownsSession(session)) continue;
        // Landing a page swaps what the reader draws, and both the copy into
        // the slot and the rebuild that follows cost a frame or two. While the
        // user is scrolling the base image is already on screen, so the swap
        // waits: measured 7.1% janky in the batch where two pages landed 2.5 s
        // after opening, against 0.33% in the ones that landed while idle.
        if (_paused) {
          if (holding) {
            holding = false;
            ncnn?.setUiBusy(_paused);
          }
          await Future<void>.delayed(const Duration(milliseconds: 120));
          continue;
        }
        if (!holding) {
          ncnn?.setUiBusy(true);
          holding = true;
        }
        final landing = _landingQueue.removeAt(0);
        if (landing.page < _currentPage - 1) {
          // The reader already moved past this page while its pass was
          // finishing. Its external texture copy is already in a slot, but
          // there is no reason to expose it or spend a frame rebuilding an
          // off-screen entry.
          continue;
        }
        // When the page already has a presented external texture the reader
        // draws that instead, and materialising a ui.Image would be a 12~15 MB
        // copy on the UI isolate for nothing (measured: 13 UI stalls up to
        // 56 ms at the swap, 5.6% janky for that window). A mapped-but-not-
        // presented slot still needs the bitmap fallback; otherwise the bump
        // below can expose an empty producer buffer.
        final textureReady =
            _pageTextures.containsKey(landing.key) &&
            !_presentingTextures.contains(landing.key);
        if (!textureReady) {
          // Build the image before announcing it, so the rebuild that consumes
          // it is a cheap clone instead of a copy.
          //
          // Only pages the reader can already see are worth it. A page further
          // away has not been built yet, and materialising it here copies
          // 12~15 MB into a [ui.Image] on the UI isolate for nothing. Once its
          // cache JPEG is written (also off the UI isolate) the encoded path
          // takes over, so skipping this never leaves a page permanently soft.
          final near = mayMaterializeRaw(landing.page);
          if (near || landing.pixels.hasEncoded) {
            try {
              await landing.pixels.image();
            } catch (_) {
              // A page that cannot be materialised keeps its soft image.
              continue;
            }
          }
        }
        if (!ownsSession(session)) continue;
        _enhancedPages.add(landing.page);
        // Only announce the page that actually landed.
        //
        // [upgraded] is observed by every built `_PageUpgradeWatcher`, and the
        // sliver keeps several screens of them alive. Announcing a landing
        // through the shared notifier rebuilt all of them — and each rebuild
        // re-resolves this page's disk key and texture slot twice (watcher
        // stamp + entry body). Measured while reading: `pg` built 4~21 times
        // per frame on an idle page, 10 ms of `build` on frames where nothing
        // moved. The watcher listens per page (see [landingTick]), so a
        // landing on another page is picked up the next time that page
        // rebuilds for its own reason; the page that landed here is published
        // through [_bumpLanding].
        _bumpLanding(landing.page);
        // Give the raster thread the next two frames for the rebuild while
        // the tile loop stays parked.
        await Future<void>.delayed(const Duration(milliseconds: 32));
      }
    } finally {
      if (holding) ncnn?.setUiBusy(_paused);
      _landingDrainScheduled = false;
    }
  }

  /// Identifies one landing, for the per-page listeners in the reader.
  ///
  /// Separate from [upgraded] so a page can rebuild itself without waking
  /// every other built page.
  final ValueNotifier<int> landingTick = ValueNotifier<int>(0);

  /// The page number carried by the latest [landingTick] bump.
  int get landedPage => _landedPage;
  int _landedPage = 0;

  /// `landingTick` bump for callers that only know the disk key.
  void _bumpForKey(String key) {
    _bumpLanding(_texturePages[key] ?? _pageByDiskKey[key] ?? 0);
  }

  /// Reverse lookup from the md5 cache key to the page number.
  ///
  /// Populated where a page's disk key is resolved with its number in hand.
  /// A miss only means "no page to wake", which costs a later rebuild, never
  /// correctness.
  final Map<String, int> _pageByDiskKey = <String, int>{};

  /// Records which page a disk key belongs to, so a key-only status change can
  /// name the entry it needs to rebuild.
  void rememberPageForKey(String key, int page) {
    _pageByDiskKey[key] = page;
  }

  void _bumpLanding(int page) {
    _landedPage = page;
    landingTick.value = landingTick.value + 1;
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

  /// TEMPORARY A/B (4.39.9): `acnetcache=off` in jitter_flags.txt points the
  /// cache at a fresh directory, which forces a full chapter to run through the
  /// model again. That is the only way to reproduce "the reader stutters" from
  /// a cold cache without root access to the private cache dir, and the frame
  /// log implicates a running inference batch (177 of 205 slow frames landed in
  /// the 40 s after the model started). Revert together with the flag.
  static String get _cacheDir =>
      '${App.cachePath}/'
      '${ReaderJitterProbe.flag('acnetcache', fallback: true) ? 'acnet_upscale' : 'acnet_upscale_a'}';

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
      !_ncnnDisabled && _ncnnParamPath != null && _ncnnBinPath != null;

  final Map<String, BandedPageData?> _bands = {};

  /// Bands of an enhanced page, or null when it has none yet.
  ///
  /// The reader draws these one slice at a time, so a page never arrives as a
  /// single multi-megabyte texture upload.
  BandedPageData? enhancedBandsSync(String diskCacheKey) {
    if (!isEnabled) return null;
    final key = _keyOf(diskCacheKey);
    if (_bands.containsKey(key)) return _bands[key];
    BandedPageData? data;
    try {
      final meta = File('$_cacheDir/$key.meta');
      if (meta.existsSync()) {
        final parts = meta.readAsStringSync().split(',');
        if (parts.length == 4) {
          final w = int.tryParse(parts[0]);
          final h = int.tryParse(parts[1]);
          final band = int.tryParse(parts[2]);
          final count = int.tryParse(parts[3]);
          if (w != null && h != null && band != null && count != null) {
            final files = <File>[];
            for (var i = 0; i < count; i++) {
              final slice = File('$_cacheDir/$key.b$i.jpg');
              if (!slice.existsSync()) {
                files.clear();
                break;
              }
              files.add(slice);
            }
            if (files.isNotEmpty) {
              data = BandedPageData(
                width: w,
                height: h,
                bandHeight: band,
                files: files,
                full: File('$_cacheDir/$key.png'),
              );
            }
          }
        }
      }
    } catch (_) {
      data = null;
    }
    _bands[key] = data;
    return data;
  }

  Future<void> warmup() async {
    final param = _ncnnParamPath;
    final bin = _ncnnBinPath;
    final session = _readerSession;
    if (session == null || !_useNcnn || param == null || bin == null) return;
    final worker = await _ensureWorker();
    if (!ownsSession(session)) return;
    worker.warmup(paramPath: param, binPath: bin);
    // The first reader open is also the first moment both the model and a GPU
    // context exist, so measure the device here. It costs one page of work and
    // only runs until a tier is stored.
    if (tier == AcnetTier.unknown ||
        _benchmarkVersion != _storedBenchmarkVersion) {
      unawaited(_benchmarkWhenQuiet(session));
    }
  }

  /// Bump when the measurement itself changes meaning (precision, tile size,
  /// scheduling). A stored tier from an older build was measured on a slower
  /// pipeline and would keep the reader on the `mid` windows forever.
  static const int _benchmarkVersion = 2;

  int get _storedBenchmarkVersion =>
      ((appdata.settings['readerAcnetBenchmarkVersion'] as num?) ?? 0).toInt();

  /// Runs [benchmarkDevice] once the reader is quiet.
  ///
  /// 2026-11-17: 以前在开章 600ms 就同步跑（800x1100 跑两遍 ≈ 两页的 GPU 工作），
  /// 正好撞在「进阅读器 2~3 秒后就开始滑」的窗口上，是开头那几帧的主要争用来源。
  /// 现在等静止（`!_paused`）再跑，最多等 30s；用户一直在滑就干脆不算。
  Future<void> _benchmarkWhenQuiet(int session) async {
    for (var i = 0; i < 60; i++) {
      if (!ownsSession(session)) return;
      if (_paused) {
        await Future.delayed(const Duration(milliseconds: 500));
        continue;
      }
      final result = await benchmarkDevice();
      if (result != null) return;
      await Future.delayed(const Duration(milliseconds: 2000));
    }
    Log.info('AcnetUpscaler', 'Benchmark given up: never went quiet');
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
    appdata.settings['readerAcnetBenchmarkVersion'] = _benchmarkVersion;
    Log.info(
      'AcnetUpscaler',
      'Benchmark $outWidth'
          'x'
          '$outHeight in ${tensMs}ms '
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
    return _spawning ??= AcnetWorker.spawn()
        .then((worker) {
          _worker = worker;
          return worker;
        })
        .whenComplete(() {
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
    final session = _readerSession;
    final modelPath = await ensureModel();
    if (modelPath == null || session != _readerSession) return null;

    final key = _keyOf(cacheKey);
    // Already enhanced (or already given up on) this session: the reader has
    // the pixels or the original, running the model again would only burn CPU.
    if (_done.contains(key) || _failed.contains(key)) return null;
    final cacheFile = File('$_cacheDir/$key.png');
    try {
      if (await cacheFile.exists()) {
        if (session != _readerSession) return null;
        _publishCacheHit(key);
        Log.info(
          'ReaderIO',
          'source=acnet-cache page=$page key=${key.substring(0, 12)}',
        );
        // Already upscaled in an earlier session: the reader decodes the file
        // itself, decoding it here just to hand it back would be wasted work.
        return null;
      }
    } catch (_) {
      // A corrupt cache entry is simply regenerated below.
    }

    if (session != _readerSession || !_inflight.add(key)) return null;
    final started = DateTime.now();
    try {
      // Decoding stays here: `dart:ui` does it natively in ~25 ms, while a
      // pure-Dart decoder in the worker measured 100 ms+ per page on desktop and
      // more on a tablet, and that CPU competed with the frames being drawn.
      // (The worker keeps an `encodedSource` path, but it is not used by default.)
      final budget = _outputPixelBudget;
      final source = await _decode(bytes, budget);
      if (session != _readerSession) return null;
      if (source == null) {
        _markFailed(key);
        return null;
      }
      final usedNcnn = _useNcnn;
      // Identifies this pass to the native side; the reader later looks the token
      // up to find the external texture the pass was published into.
      final token = _allocateToken(key, page: page);
      AcnetJob buildJob({String? ncnnParam, String? ncnnBin}) => AcnetJob(
        modelPath: modelPath,
        rgba: source.rgba,
        width: source.width,
        height: source.height,
        ncnnParamPath: ncnnParam,
        ncnnBinPath: ncnnBin,
        pixelBudget: budget,
        maxSourcePixels: _maxPixels,
        token: token,
      );

      final job = buildJob(
        ncnnParam: usedNcnn ? _ncnnParamPath : null,
        ncnnBin: usedNcnn ? _ncnnBinPath : null,
      );

      // Reserve a writable slot before the native sink starts copying. All
      // mapped slots are pinned, so the sink cannot overwrite a page that is
      // still on screen; if no safe victim exists this pass uses the bitmap
      // path instead of showing another page's texture.
      if (usedNcnn) {
        await _reserveTextureSlot(key);
        if (session != _readerSession) return null;
      }

      void report(int done, int total) {
        if (total <= 0 || session != _readerSession) return;
        final ratio = (done / total).clamp(0.0, 1.0);
        _ratio[key] = ratio;
        _activeProgress = ratio;
        final percent = (ratio * 100).round();
        if (percent == _lastReportedPercent) return;
        final now = DateTime.now();
        if (now.difference(_lastProgressBump) <
            const Duration(milliseconds: 150)) {
          return;
        }
        _lastReportedPercent = percent;
        _lastProgressBump = now;
        _bump();
      }

      late AcnetUpscaleResult result;
      try {
        result = await _runJob(job, report);
        if (session != _readerSession) return null;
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
        if (session != _readerSession) return null;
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
          final ortJob = buildJob();
          try {
            result = await _runJob(ortJob, report);
            if (session != _readerSession) return null;
            if (result.skipped) {
              _markFailed(key);
              return null;
            }
          } on AcnetException catch (e2) {
            if (session != _readerSession) return null;
            Log.error('AcnetUpscaler', e2.message);
            _markFailed(key);
            return null;
          }
        } else {
          Log.error('AcnetUpscaler', e.message);
          _markFailed(key);
          return null;
        }
      }
      final pixels = AcnetPixels(
        result.rgba!,
        result.outputWidth,
        result.outputHeight,
      );
      _rememberPixels(key, pixels);
      // Persisting is off the critical path: the PNG only has to exist before the
      // next app launch. Encoding it right when a page finishes put a 14 MB
      // isolate copy plus a JPEG encode next to the landing swap; eight pages
      // encoding at once left the raster thread idle ~700 ms during the landing
      // window. Queue it and write once the reader is idle and no swap is
      // pending (a burst still forces writes, see _pumpCacheWrites).
      _pendingDiskKeys.add(key);
      _pendingCacheWrites.add((file: cacheFile, pixels: pixels));
      _kickCacheWrites();
      _done.add(key);
      _stamps[key] = (_stamps[key] ?? 0) + 1;
      // Hand the page to the reader right away — waiting for the view to settle
      // made it show a stale, soft page for a whole scroll. The queue only spaces
      // out a burst of completions so their image builds do not pile into one
      // frame (see _queueLandingSwap).
      // Publish the external texture first: the swap below then only has to
      // rebuild the entry, and _drainLandingQueue can skip materialising a
      // ui.Image for a page that is drawn from its texture.
      unawaited(_publishPageTexture(key, token, pixels.width, pixels.height));
      _queueLandingSwap(page, key, pixels);
      _ratio.remove(key);
      _bump();
      Log.info(
        'AcnetUpscaler',
        'Upscaled page=$page ${source.originalWidth}x${source.originalHeight} -> '
            '${result.outputWidth}x${result.outputHeight} in '
            '${DateTime.now().difference(started).inMilliseconds} ms '
            '(${pixels.rgba.lengthInBytes ~/ 1024} KB)',
      );
      return pixels;
    } catch (e, s) {
      if (session != _readerSession) return null;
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
    final started = DateTime.now();
    try {
      final rgba = pixels.rgba;
      final width = pixels.width;
      final height = pixels.height;
      // Bands are only ever read back when banded rendering is enabled, and
      // encoding ten JPEG slices costs ~150-250 ms of CPU per page that then
      // competes with the reader for cores and memory bandwidth. Skip it when
      // the setting is off (it is off by default and measured as no faster).
      final withBands = appdata.settings['readerAcnetBands'] == true;
      final encoded = await Isolate.run(
        () => _encodeCache(rgba, width, height, withBands),
        debugName: 'acnet-page-encode',
      );
      // The JPEG already exists for the cache; hand it to the in-memory page
      // too. The reader's bitmap fallback can then let the engine decode and
      // upload it on its own threads instead of building a ui.Image from the
      // raw RGBA on the UI isolate (measured 42~55 ms per page there).
      pixels.attachEncoded(encoded.full);
      final key = file.uri.pathSegments.last.replaceAll('.png', '');
      // A fill requested before this file existed was marked missing. Now the
      // page is on disk, so let the reader ask for a texture again.
      _cacheTextureMissing.remove(key);
      final dir = file.parent;
      // A page that landed before its JPEG was ready was left on the soft
      // original (the landing queue no longer materialises far pages). Now
      // that the encoded fallback exists, ask the reader to rebuild that page
      // so it can swap without touching the UI isolate's raw-image path.
      if (!_pageTextures.containsKey(key) && !pixels.hasImage) {
        _stamps[key] = (_stamps[key] ?? 0) + 1;
        _bumpForKey(key);
      }
      for (var i = 0; i < encoded.bands.length; i++) {
        await _writeCache(File('${dir.path}/$key.b$i.jpg'), encoded.bands[i]);
      }
      await _writeCache(
        File('${dir.path}/$key.meta'),
        Uint8List.fromList(
          utf8.encode(
            '${pixels.width},${pixels.height},'
            '${encoded.bandHeight},${encoded.bands.length}',
          ),
        ),
      );
      await _writeCache(file, encoded.full);
      _bands.remove(key);
      _cacheTextureMissing.remove(key);
      Log.info(
        'AcnetUpscaler',
        'cached page ${file.uri.pathSegments.last} in '
            '${DateTime.now().difference(started).inMilliseconds} ms',
      );
    } catch (e) {
      Log.warning('AcnetUpscaler', 'Could not persist enhanced page: $e');
    }
  }

  final List<({File file, AcnetPixels pixels})> _pendingCacheWrites = [];
  final _pendingDiskKeys = <String>{};
  Future<void>? _activeCacheWrite;
  bool _flushingCacheWrites = false;

  /// Writes queued cache pages without competing with the landing swap.
  ///
  /// The PNG is only needed by the next launch, so while the view is moving or
  /// a page is waiting to swap in, the writer waits. More than four queued
  /// pages force a write anyway: a long scroll must not keep every enhanced
  /// page's 14 MB of pixels alive until the user stops.
  void _kickCacheWrites() {
    if (_flushingCacheWrites) return;
    _flushingCacheWrites = true;
    unawaited(_pumpCacheWrites());
  }

  Future<void> _pumpCacheWrites() async {
    try {
      while (_pendingCacheWrites.isNotEmpty) {
        if ((_paused || _landingQueue.isNotEmpty) &&
            _pendingCacheWrites.length <= 4) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          continue;
        }
        final next = _pendingCacheWrites.removeAt(0);
        final key = next.file.uri.pathSegments.last.split('.').first;
        try {
          await (_activeCacheWrite = _writeCachePng(next.file, next.pixels));
        } finally {
          _pendingDiskKeys.remove(key);
          _activeCacheWrite = null;
        }
        if (_pendingCacheWrites.isNotEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
      }
    } finally {
      _flushingCacheWrites = false;
    }
  }

  /// Full-page JPEG plus horizontal bands, encoded off the UI isolate.
  ///
  /// Bands exist so the reader can upload a page one slice at a time: a whole
  /// 1462x2050 page is a single ~15 MB texture and lands as a dropped frame on
  /// a 144 Hz panel, while a 256 px band is ~1.5 MB and fits the frame budget.
  static ({Uint8List full, List<Uint8List> bands, int bandHeight}) _encodeCache(
    Uint8List rgba,
    int width,
    int height,
    bool withBands,
  ) {
    const bandHeight = 256;
    final bands = <Uint8List>[];
    if (withBands) {
      for (var y = 0; y < height; y += bandHeight) {
        final remaining = height - y;
        final rows = remaining < bandHeight ? remaining : bandHeight;
        final slice = Uint8List(width * rows * 4);
        for (var row = 0; row < rows; row++) {
          final from = ((y + row) * width) * 4;
          slice.setRange(row * width * 4, (row + 1) * width * 4, rgba, from);
        }
        // JPEG: a photographic band compresses to ~200 KB instead of ~900 KB as
        // PNG, and decodes in about half the time, which matters because the
        // reader decodes these while scrolling.
        bands.add(
          Uint8List.fromList(
            img.encodeJpg(
              img.Image.fromBytes(
                width: width,
                height: rows,
                bytes: slice.buffer,
                numChannels: 4,
              ),
              quality: 88,
            ),
          ),
        );
      }
    }
    final image = img.Image.fromBytes(
      width: width,
      height: height,
      bytes: rgba.buffer,
      numChannels: 4,
    );
    final full = Uint8List.fromList(img.encodeJpg(image, quality: 92));
    return (full: full, bands: bands, bandHeight: bandHeight);
  }

  /// Enhanced pages kept in memory so the reader can draw them without a PNG
  /// round trip.
  final Map<String, AcnetPixels> _pixels = <String, AcnetPixels>{};
  final List<String> _pixelOrder = <String>[];

  // Each entry is ~14.8 MB of RGBA. Shrinking this to 3 (tried in 4.3.7) made
  // the reader fall back to decoding the enhanced PNG from disk for pages just
  // outside the window: measured jank right after an upscale went 3.53% -> 7.02%
  // and even the "clean" windows went 0.52% -> 3.29%. Keeping 6 costs memory but
  // keeps the decode off the scroll path.
  static const int _pixelCacheSize = 3;

  /// Pixels of an enhanced page, if it is still in memory.
  AcnetPixels? peekPixels(String diskCacheKey) => _pixels[_keyOf(diskCacheKey)];

  void _rememberPixels(String key, AcnetPixels pixels) {
    if (_pixels.containsKey(key)) {
      _pixelOrder.remove(key);
    } else if (_pixelOrder.length >= _pixelCacheSize) {
      final evicted = _pixelOrder.removeAt(0);
      _pixels.remove(evicted)?.disposeImage();
    }
    _pixels[key] = pixels;
    _pixelOrder.add(key);
  }

  void _markFailed(String key) {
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
    final session = _readerSession;
    void checkSession() {
      if (session != _readerSession) throw AcnetException(AcnetNcnn.abortMessage);
    }
    try {
      final worker = await _ensureWorker();
      checkSession();
      return await worker.upscale(job, onProgress: report);
    } on AcnetException catch (e) {
      // An interrupted pass is not a broken worker: restarting it here would
      // run the same page again immediately.
      if (e.message == AcnetNcnn.abortMessage) rethrow;
      checkSession();
      Log.warning('AcnetUpscaler', 'Worker failed, restarting: ${e.message}');
      _dropWorker();
      final worker = await _ensureWorker();
      checkSession();
      return worker.upscale(job, onProgress: report);
    }
  }

  Future<_Rgba?> _decode(Uint8List bytes, int budget) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final width = descriptor.width;
      final height = descriptor.height;
      final size = width * height > _maxPixels
          ? null
          : acnetInputSize(width, height, budget);
      if (size == null) {
        if (!_warnedTooLarge) {
          _warnedTooLarge = true;
          Log.info('AcnetUpscaler',
              'Keeping original ${width}x$height before decode (budget $budget)');
        }
        return null;
      }
      // Decode directly at the inference size. Avoid allocating and copying
      // a full RGBA scan only to shrink or reject it in the worker.
      codec = await descriptor.instantiateCodec(
        targetWidth: size.$1,
        targetHeight: size.$2,
      );
      image = (await codec.getNextFrame()).image;
      final data = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      if (data == null) return null;
      final rgba = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      return _Rgba(rgba, image.width, image.height, width, height);
    } catch (e, s) {
      Log.error('AcnetUpscaler', 'Decode failed: $e', s);
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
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
      // One asynchronous stat per file. Synchronous stats in the sort
      // comparator used to block scrolling during cache maintenance.
      final entries = <({File file, FileStat stat})>[];
      var total = 0;
      await for (final entity in dir.list()) {
        if (entity is! File || entity.path.endsWith('.part')) continue;
        final stat = await entity.stat();
        if (stat.type != FileSystemEntityType.file) continue;
        total += stat.size;
        entries.add((file: entity, stat: stat));
      }
      if (total <= _cacheLimitBytes) return;
      entries.sort((a, b) => a.stat.modified.compareTo(b.stat.modified));
      for (final entry in entries) {
        if (total <= _cacheLimitBytes) break;
        final name = entry.file.uri.pathSegments.last;
        final key = name.split('.').first;
        if (_pendingDiskKeys.contains(key)) continue;
        try {
          await entry.file.delete();
          total -= entry.stat.size;
          _bands.remove(key);
          if (name.endsWith('.png')) _forgetDiskEntry(key);
        } catch (_) {}
      }
    } catch (_) {}
  }

  void _forgetDiskEntry(String key) {
    _done.remove(key);
    _stamps.remove(key);
    _cacheTextureMissing.remove(key);
    _bands.remove(key);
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
      _pendingCacheWrites.clear();
      _pendingDiskKeys.clear();
      await _activeCacheWrite;
      final dir = Directory(_cacheDir);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
      _done.clear();
      _stamps.clear();
      _failed.clear();
      _bands.clear();
      _cacheTextureMissing.clear();
      _bump();
      Log.info('AcnetUpscaler', 'Cache cleared');
    } catch (e) {
      Log.warning('AcnetUpscaler', 'Cache clear failed: $e');
    }
  }
}

class _Rgba {
  _Rgba(this.rgba, this.width, this.height, this.originalWidth, this.originalHeight);

  final int originalWidth;
  final int originalHeight;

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
  AcnetPixels(this.rgba, this.width, this.height);

  final Uint8List rgba;
  final int width;
  final int height;

  int get pixelCount => width * height;

  /// The page as a GPU-backed [ui.Image], built at most once per page.
  ///
  /// Building it copies [rgba] into a [ui.ImmutableBuffer] and runs it through a
  /// raw image descriptor, which is a full ~12 MB copy on the calling isolate.
  /// Measured on the tablet: a single frame of scrolling materialised 24 of
  /// these, because the image cache only holds ~8 enhanced pages and kept
  /// evicting and re-loading them, and each burst stalled the UI thread for
  /// 12-34 ms. Handing out clones of one master image instead pays that copy
  /// once per page.
  ui.Image? _image;
  Future<ui.Image>? _building;

  /// JPEG bytes for this page, produced by the cache writer's isolate.
  ///
  /// A [ui.Image] handle is bound to the isolate that creates it, so the raw
  /// RGBA copy cannot simply be moved to a worker. Encoded bytes can: the
  /// engine decodes them on its IO thread and uploads on the raster thread,
  /// leaving the UI isolate with only a small handle. This is the fallback
  /// path for pages without an external texture.
  Uint8List? _encoded;
  ui.Image? _encodedImage;
  Future<ui.Image>? _buildingEncoded;

  /// Whether the master image has already been built for this page.
  bool get hasImage => _image != null || _encodedImage != null;

  /// Whether [image] can take the engine-decoded path.
  bool get hasEncoded => _encoded != null;

  /// Attaches JPEG bytes produced off the UI isolate (the cache writer).
  void attachEncoded(Uint8List bytes) {
    _encoded = bytes;
  }

  Future<ui.Image> image() {
    final encoded = _encoded;
    if (encoded != null) return _buildingEncoded ??= _buildEncoded(encoded);
    return _building ??= _buildImage();
  }

  Future<ui.Image> _buildEncoded(Uint8List bytes) async {
    final sw = Stopwatch()..start();
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final frame = await codec.getNextFrame();
      _encodedImage = frame.image;
      Log.info(
        'ImgBuild',
        '${width}x$height encoded total=${sw.elapsedMilliseconds}ms '
            'bytes=${bytes.lengthInBytes ~/ 1024}KB',
      );
      return frame.image;
    } finally {
      codec.dispose();
    }
  }

  Future<ui.Image> _buildImage() async {
    final sw = Stopwatch()..start();
    final buffer = await ui.ImmutableBuffer.fromUint8List(rgba);
    final afterBufferMs = sw.elapsedMilliseconds;
    final descriptor = ui.ImageDescriptor.raw(
      buffer,
      width: width,
      height: height,
      rowBytes: width * 4,
      pixelFormat: ui.PixelFormat.rgba8888,
    );
    try {
      final codec = await descriptor.instantiateCodec();
      final afterCodecMs = sw.elapsedMilliseconds;
      try {
        final frame = await codec.getNextFrame();
        _image = frame.image;
        Log.info(
          'ImgBuild',
          '${width}x$height total=${sw.elapsedMilliseconds}ms '
              'buffer=${afterBufferMs}ms codec=${afterCodecMs - afterBufferMs}ms '
              'frame=${sw.elapsedMilliseconds - afterCodecMs}ms',
        );
        return frame.image;
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor.dispose();
      buffer.dispose();
    }
  }

  /// Releases the master image; clones already handed to the image cache stay
  /// valid, which is why they are handed out as clones.
  void disposeImage() {
    _image?.dispose();
    _image = null;
    _building = null;
    _encodedImage?.dispose();
    _encodedImage = null;
    _buildingEncoded = null;
    _encoded = null;
  }
}
