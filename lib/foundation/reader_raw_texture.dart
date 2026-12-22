import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/image_enhance/acnet_upscaler.dart';
import 'package:venera/foundation/image_provider/reader_image.dart';
import 'package:venera/foundation/reader_jitter_probe.dart';

/// A plain page whose encoded file has been decoded and drawn by Android into
/// a Flutter external texture. Unlike ACNet's C2 path this does not need a
/// native RGBA copy, and unlike ComicImage it never creates a ui.Image.
class ReaderRawTexture {
  const ReaderRawTexture({
    required this.key,
    required this.textureId,
    required this.width,
    required this.height,
    required this.sourceWidth,
    required this.sourceHeight,
  });

  final String key;
  final int textureId;
  final int width;
  final int height;
  final int sourceWidth;
  final int sourceHeight;

  double get aspectRatio => height / width;
}

/// Owns the Dart side of the independent plain-page SurfaceProducer pool.
///
/// The pool is deliberately small. The current page and its neighbours are
/// protected by the reader, while the remaining slot renders the next page.
/// Every native eviction invalidates the matching Dart entry, so a Texture can
/// never silently start showing another page's pixels.
final _rawEnhancementSubmissions = <(int?, String)>{};

/// Feeds the encoded original to ACNet without materialising a [ui.Image].
///
/// A raw ReaderImageProvider deliberately skips this in `load()`: before the
/// native texture path, that flag was used by callers which only wanted a cheap
/// preview. The reader now displays raw pages without calling `load()`, so the
/// enhancement request has to be explicit and independent of presentation.
Future<void> enqueueReaderRawEnhancement(
  ReaderImageProvider provider,
  String path,
) async {
  final upscaler = AcnetUpscaler.instance;
  if (!upscaler.isEnabled ||
      !upscaler.ownsSession(provider.enhancementSession)) {
    return;
  }
  final diskKey = provider.diskCacheKey;
  final variant = (provider.enhancementSession, upscaler.cacheKeyOf(diskKey));
  if (upscaler.hasPendingOrResidentCopy(diskKey) ||
      !_rawEnhancementSubmissions.add(variant)) {
    return;
  }
  try {
    if (await upscaler.ensureStamp(diskKey) != 0 || !upscaler.isEnabled) return;
    final bytes = await File(path).readAsBytes();
    upscaler.enqueue(
      session: provider.enhancementSession,
      cacheKey: diskKey,
      page: provider.page,
      bytes: bytes,
      chapterEid: provider.eid,
    );
  } catch (_) {
    // A transient file/cache failure can be retried by the next visible or
    // prefetch request. Enhancement must never break raw presentation.
  } finally {
    _rawEnhancementSubmissions.remove(variant);
  }
}

class ReaderRawTexturePool extends ChangeNotifier {
  ReaderRawTexturePool._() {
    _channel.setMethodCallHandler(_onNativeCall);
  }

  static final ReaderRawTexturePool instance = ReaderRawTexturePool._();

  static const MethodChannel _channel = MethodChannel(
    'venera/reader_raw_texture',
  );

  /// Above this size the established bitmap path is safer than retaining
  /// several multi-buffered native surfaces. Normal viewport-sized pages are
  /// around 3–4 MP on the 1840 px tablet.
  static const int pixelLimit = 6000000;

  /// Mirrors `POOL_SIZE` in [ReaderRawTextures.kt].
  ///
  /// The native pool recycles only a slot that is *not* protected, so a
  /// protected set that fills every slot leaves it nothing to build the next
  /// page in: `render` answers `busy`, the visible page drops to the bitmap
  /// path, and a few frames later it takes a slot again. The reader therefore
  /// keeps at least one slot unprotected.
  ///
  /// Six, because three on-screen pages plus the neighbour the reading line is
  /// heading towards already need four, and the sliver builds up to
  /// `preCacheCount` screens ahead — every one of those asks for a texture. At
  /// five slots the reader had exactly one slot left over for that build-ahead
  /// while a visible page held the others, so a visible render could still find
  /// the only free slot busy and drop to the 900 px preview: on device that was
  /// 23 texture→preview rebinds of on-screen pages inside one drag, and 10 of
  /// 67 page entries arriving blurry or blank before snapping sharp. Six slots
  /// leave two free for the build-ahead. Costs about one page of texture memory
  /// (~14 MB at 1500x2400).
  static const int poolSizeLimit = 8;

  final _textures = <String, ReaderRawTexture>{};
  final _pending = <String, Future<ReaderRawTexture?>>{};
  final _failures = <String>{};
  final _transientFailures = <String>{};
  final _lastTouch = <String, int>{};
  var _protectedKeys = <String>{};
  var _generation = 0;

  bool get isSupported => Platform.isAndroid;

  bool isProtected(String key) => _protectedKeys.contains(key);

  bool hasTransientFailure(String key) => _transientFailures.contains(key);

  bool isCurrent(ReaderRawTexture texture) =>
      identical(_textures[texture.key], texture);

  ReaderRawTexture? textureFor(String key) {
    final texture = _textures[key];
    if (texture != null) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final last = _lastTouch[key] ?? 0;
      if (now - last > 1000) {
        _lastTouch[key] = now;
        unawaited(
          _channel.invokeMethod<void>('touch', {'key': key}).catchError((_) {}),
        );
      }
    }
    return texture;
  }

  Future<ReaderRawTexture?> prepare({
    required ReaderImageProvider provider,
    required String path,
    bool urgent = true,
    int paintedWidth = 0,
  }) {
    if (!isSupported) return Future.value(null);
    final key = provider.key;
    final existing = _textures[key];
    if (existing != null) return Future.value(existing);
    if (_failures.contains(key)) return Future.value(null);
    final pending = _pending[key];
    if (pending != null) return pending;

    final generation = _generation;
    late final Future<ReaderRawTexture?> future;
    future = _render(
      provider,
      path,
      generation,
      urgent: urgent,
      paintedWidth: paintedWidth,
    ).whenComplete(() {
      if (identical(_pending[key], future)) _pending.remove(key);
    });
    _pending[key] = future;
    return future;
  }

  Future<ReaderRawTexture?> _render(
    ReaderImageProvider provider,
    String path,
    int generation, {
    bool urgent = true,
    int paintedWidth = 0,
  }) async {
    final key = provider.key;
    try {
      final response = await _channel
          .invokeMapMethod<String, dynamic>('render', {
            'key': key,
            'path': path,
            'maxWidth': paintedWidth > 0
                ? paintedWidth
                : (provider.enableResize ? provider.decodeMaxWidth : 0),
            // Decode 1:1 with the display instead of only shrinking. A 1500 px
            // scan painted across a 1840 px viewport is a 1.2267x resample that
            // the GPU redoes on every scrolled frame, at a slightly different
            // texel phase each time — see [ReaderRawTextures.decode]. `tex1to1=off`
            // restores the shrink-only decode for A/B on device.
            'upscale': ReaderJitterProbe.flag('tex1to1'),
            'pixelLimit': pixelLimit,
            // A prefetch must not evict another prefetch. The native pool keeps
            // a wanted slot for a page that is still needed, and only an urgent
            // request (the page is protected, i.e. on screen) may take it. See
            // [ReaderRawTextures.wantedKeys].
            'urgent': urgent,
          })
          .timeout(const Duration(seconds: 20));
      if (generation != _generation) return null;
      if (response == null) {
        _transientFailures.remove(key);
        _failures.add(key);
        notifyListeners();
        return null;
      }
      final texture = ReaderRawTexture(
        key: key,
        textureId: response['textureId'] as int,
        width: response['width'] as int,
        height: response['height'] as int,
        sourceWidth: response['sourceWidth'] as int? ?? 0,
        sourceHeight: response['sourceHeight'] as int? ?? 0,
      );
      _textures[key] = texture;
      _failures.remove(key);
      _transientFailures.remove(key);
      notifyListeners();
      return texture;
    } on PlatformException catch (error) {
      // A full/protected pool is transient. A visible RawPageImage retries it;
      // permanent decoder/argument failures use the bitmap fallback instead.
      // `incomplete` joins `busy`: the cache file was still being written when
      // the decode started (see `ReaderRawTextures.IncompleteFile` — the vendor
      // WebP decoder SIGSEGVs on a truncated file, so the check is native and
      // this is its answer).
      if (error.code == 'busy' || error.code == 'incomplete') {
        _transientFailures.add(key);
      } else {
        _failures.add(key);
        _transientFailures.remove(key);
      }
    } catch (_) {
      // A native render may still complete after a Dart timeout. Let the next
      // request join/read that slot instead of permanently forcing a bitmap.
      _transientFailures.add(key);
    }
    notifyListeners();
    return null;
  }

  Future<void> _onNativeCall(MethodCall call) async {
    if (call.method != 'onEvicted') return;
    final args = call.arguments as Map<dynamic, dynamic>;
    final key = args['key'] as String?;
    final textureId = args['textureId'] as int?;
    final current = _textures[key];
    if (current != null && current.textureId == textureId) {
      _textures.remove(key);
      _lastTouch.remove(key);
      notifyListeners();
    }
  }

  void updateWindow(Set<String> protected, Set<String> wanted) {
    if (setEquals(_protectedKeys, protected) && setEquals(_wantedKeys, wanted)) {
      return;
    }
    // A row notified between the two updates would see stale wanted keys
    // and never get a second chance to start decoding.
    _setProtectedKeys(protected);
    _setWantedKeys(wanted);
    notifyListeners();
  }

  void _setProtectedKeys(Set<String> keys) {
    if (setEquals(_protectedKeys, keys)) return;
    _protectedKeys = Set<String>.of(keys);
    unawaited(
      _channel
          .invokeMethod<void>('protect', {'keys': keys.toList(growable: false)})
          .catchError((_) {}),
    );
  }

  /// Keys the reader wants *ready* although they are not on screen yet.
  ///
  /// Wanting a page and protecting it are different questions, and the pool
  /// has room for both answers. A protected slot may never be recycled: that
  /// is what keeps the pages under the finger from ever falling back to a
  /// preview. A wanted key may be recycled at any time — it only means "start
  /// uploading this page now, so it is already sharp when it scrolls in".
  ///
  /// This distinction was missing, and it cost the two slots the pool keeps
  /// free. `RawPageImage` only started a texture for a *protected* page, so
  /// four of six slots were ever used and the two left for build-ahead did
  /// nothing. Measured on device (2026-11-24, one drag): every single
  /// `preview -> texture` swap happened while the page was already on screen —
  /// 15 times in one session, and again 6 times in a fresh chapter. That swap
  /// is a visible change of the picture with the page box not moving by a
  /// pixel, which is exactly what the geometry probes cannot see.
  var _wantedKeys = <String>{};

  bool isWanted(String key) =>
      _protectedKeys.contains(key) || _wantedKeys.contains(key);

  /// Local and native: a wanted key may be recycled only by an *urgent*
  /// request. The native pool needs the set for the same reason the reader
  /// does — without it a prefetch that evicts another prefetch is a rotation,
  /// not a prefetch, and the whole window re-decodes itself forever.
  void _setWantedKeys(Set<String> keys) {
    if (setEquals(_wantedKeys, keys)) return;
    _wantedKeys = Set<String>.of(keys);
    unawaited(
      _channel
          .invokeMethod<void>('want', {'keys': keys.toList(growable: false)})
          .catchError((_) {}),
    );
  }

  Future<void> clear() async {
    _generation++;
    _textures.clear();
    _pending.clear();
    _failures.clear();
    _transientFailures.clear();
    _lastTouch.clear();
    _rawEnhancementSubmissions.clear();
    _protectedKeys = <String>{};
    _wantedKeys = <String>{};
    notifyListeners();
    try {
      await _channel.invokeMethod<void>('clear');
    } catch (_) {}
  }
}

/// Resolves the exact encoded file used by ReaderImageProvider. A cache miss
/// reuses the deduplicated download stream; after it completes the bytes are
/// already in CacheManager, so native presentation needs no second network
/// fetch or Dart image decode. ACNet independently reads the encoded file only
/// when it still needs to enqueue that page.
Future<String?> resolveReaderRawFile(
  ReaderImageProvider provider, {
  bool download = false,
}) async {
  if (provider.imageKey.startsWith('file://')) {
    return provider.imageKey.substring(7);
  }
  final cacheKey =
      '${provider.imageKey}@${provider.sourceKey}@${provider.cid}@${provider.eid}';
  const duration = 365 * 24 * 60 * 60 * 1000;
  var file = await CacheManager().findCache(cacheKey, duration);
  if (file == null && download) {
    // The texture path consumes the file, not progress events. Closing an
    // unlistened single-subscription stream waits indefinitely, even after
    // the last byte has been written. A broadcast sink discards unused events.
    final events = StreamController<ImageChunkEvent>.broadcast();
    try {
      await provider.load(events, () {});
    } finally {
      await events.close();
    }
    file = await CacheManager().findCache(cacheKey, duration);
  }
  return file?.path;
}
