import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/image_enhance/acnet_upscaler.dart';
import 'package:venera/foundation/image_provider/reader_image.dart';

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
final _rawEnhancementSubmissions = <String>{};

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
  if (!upscaler.isEnabled) return;
  final diskKey = provider.diskCacheKey;
  if (_rawEnhancementSubmissions.contains(diskKey)) return;
  _rawEnhancementSubmissions.add(diskKey);
  try {
    final enhanced = await upscaler.cachedBytes(diskKey);
    if (enhanced != null || !upscaler.isEnabled) return;
    final bytes = await File(path).readAsBytes();
    upscaler.enqueue(
      cacheKey: diskKey,
      page: provider.page,
      bytes: bytes,
      chapterEid: provider.eid,
    );
  } catch (_) {
    // A transient file/cache failure can be retried by the next visible or
    // prefetch request. Enhancement must never break raw presentation.
    _rawEnhancementSubmissions.remove(diskKey);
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
  static const int poolSizeLimit = 4;

  final _textures = <String, ReaderRawTexture>{};
  final _pending = <String, Future<ReaderRawTexture?>>{};
  final _failures = <String>{};
  final _transientFailures = <String>{};
  final _lastTouch = <String, int>{};
  var _protectedKeys = <String>{};
  var _generation = 0;

  bool get isSupported => App.isAndroid;

  bool isProtected(String key) => _protectedKeys.contains(key);

  bool hasTransientFailure(String key) => _transientFailures.contains(key);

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
    future = _render(provider, path, generation).whenComplete(() {
      if (identical(_pending[key], future)) _pending.remove(key);
    });
    _pending[key] = future;
    return future;
  }

  Future<ReaderRawTexture?> _render(
    ReaderImageProvider provider,
    String path,
    int generation,
  ) async {
    final key = provider.key;
    try {
      final response = await _channel
          .invokeMapMethod<String, dynamic>('render', {
            'key': key,
            'path': path,
            'maxWidth': provider.enableResize ? provider.decodeMaxWidth : 0,
            'pixelLimit': pixelLimit,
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
      if (error.code == 'busy') {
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

  void setProtectedKeys(Set<String> keys) {
    if (setEquals(_protectedKeys, keys)) return;
    _protectedKeys = Set<String>.of(keys);
    unawaited(
      _channel
          .invokeMethod<void>('protect', {'keys': keys.toList(growable: false)})
          .catchError((_) {}),
    );
    notifyListeners();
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
    final events = StreamController<ImageChunkEvent>();
    try {
      await provider.load(events, () {});
    } finally {
      await events.close();
    }
    file = await CacheManager().findCache(cacheKey, duration);
  }
  return file?.path;
}
