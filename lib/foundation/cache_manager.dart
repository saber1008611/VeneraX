import 'dart:async';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/foundation/perf_probe.dart';
import 'package:venera/foundation/sqlite_connection.dart';
import 'package:venera/utils/io.dart';

import 'app.dart';
import 'cover_store.dart';

class CacheManager {
  static const directorySetting = 'comicCacheDirectory';

  static String get customDirectory =>
      (appdata.settings[directorySetting] as String? ?? '').trim();

  static String get configuredPath => customDirectory.isEmpty
      ? '${App.cachePath}/cache'
      : p.join(customDirectory, 'venera-cache', 'cache');

  static String get cachePath => instance?._cachePath ?? configuredPath;

  // Keep both paths fixed until restart, including during background writes.
  final String _cachePath;
  final String _dbPath;

  static String? startupPathError;

  /// Uses a dedicated child directory; the selected parent is never cleared.
  static String _prepareDirectory(String path) {
    if (!p.isAbsolute(path)) {
      throw const FileSystemException('An absolute directory path is required');
    }
    final parent = p.normalize(path);
    final root = p.join(parent, 'venera-cache');
    final images = p.join(root, 'cache');
    for (final dir in [root, images]) {
      if (FileSystemEntity.typeSync(dir, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FileSystemException('The cache directory cannot be a link');
      }
    }
    // Do not adopt an unrelated, populated folder with the same name.
    if (Directory(root).existsSync() &&
        !File(p.join(root, 'cache.db')).existsSync() &&
        Directory(root).listSync().isNotEmpty) {
      final entries = Directory(root).listSync();
      if (entries.length != 1 ||
          entries.single.path != images ||
          !Directory(images).existsSync() ||
          Directory(images).listSync().isNotEmpty) {
        throw const FileSystemException(
          'The cache directory is already in use',
        );
      }
    }
    Directory(images).createSync(recursive: true);
    final probe = Directory(root).createTempSync('.write-test-');
    try {
      File(p.join(probe.path, 'test')).writeAsStringSync('test', flush: true);
    } finally {
      probe.deleteSync(recursive: true);
    }
    return parent;
  }

  /// Saves a device-local preference without moving live cache files.
  static Future<void> setCustomDirectory(String path) async {
    CacheManager();
    final value = path.trim().isEmpty ? '' : _prepareDirectory(path.trim());
    final previous = customDirectory;
    appdata.settings[directorySetting] = value;
    try {
      await appdata.saveData(false);
    } catch (_) {
      appdata.settings[directorySetting] = previous;
      rethrow;
    }
  }

  static CacheManager? instance;

  late final DatabaseIsolate _db;

  late final Future<void> ready;

  bool _opened = false;

  int? _currentSize;

  /// size in bytes
  int get currentSize => _currentSize ?? 0;

  final covers = CoverStore(App.dataPath);
  final _coversReady = Completer<void>();
  int _coverGeneration = 0;
  int get coverGeneration => _coverGeneration;
  Future<void> _coverGate = Future<void>.value();

  Future<int> coverSize() async {
    await ready;
    await _coverGate;
    return covers.size();
  }

  Future<void> clearCovers() {
    _coverGeneration++;
    final pending = Future.wait([
      ready,
      _coverGate,
      for (final job in _writes.entries)
        if (CoverStore.owns(job.key)) job.value,
    ]);
    final clear = pending.then((_) => covers.clear());
    _coverGate = clear.catchError((Object _) {});
    return clear;
  }

  int dir = 0;

  int _limitSize = 2 * 1024 * 1024 * 1024;

  /// Scans the cache directory against the database. Runs after the worker is
  /// ready, so the UI isolate only performs async file IO.
  Future<int> _scanDir() async {
    final rows = await _db.select('SELECT dir, name FROM cache');
    final managed = <String>{
      for (final row in rows) '${row['dir']}/${row['name']}',
    };
    var totalSize = 0;
    final unmanaged = <String>[];
    await for (final entity in Directory(
      _cachePath,
    ).list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final segments = entity.uri.pathSegments;
      final name = segments.last;
      final dir = segments.elementAtOrNull(segments.length - 2) ?? '*';
      if (managed.contains('$dir/$name')) {
        totalSize += await entity.length();
      } else {
        unmanaged.add(entity.path);
      }
    }
    for (final filePath in unmanaged) {
      try {
        await File(filePath).delete();
      } catch (_) {}
    }
    return totalSize;
  }

  CacheManager._create(this._cachePath, this._dbPath) {
    Directory(_cachePath).createSync(recursive: true);
    ready = _open().catchError((Object error, StackTrace stack) {
      if (!_coversReady.isCompleted) _coversReady.complete();
      Log.error('Cache', 'Failed to open cache database: $error', stack);
    });
  }

  Future<void> _open() async {
    final worker = await DatabaseIsolate.spawn(
      _dbPath,
      walAutocheckpoint: 1000,
    );
    _db = worker;
    _opened = true;
    await _db.execute('''
      CREATE TABLE IF NOT EXISTS cache (
        key TEXT PRIMARY KEY NOT NULL,
        dir TEXT NOT NULL,
        name TEXT NOT NULL,
        expires INTEGER NOT NULL,
        type TEXT
      )
    ''');
    await _db.execute('''
      CREATE INDEX IF NOT EXISTS cache_file_location ON cache (dir, name)
    ''');
    final migrated = await covers.migrate(_db, _cachePath);
    if (migrated > 0) Log.info('Cache', 'Migrated covers: $migrated');
    // Page-cache cleanup can take seconds. Once legacy files have moved,
    // cover hits are independent of it.
    _coversReady.complete();
    _currentSize = await _scanDir();
    await checkCache();
  }

  /// Releases the background database connection. Only needed when the
  /// singleton is replaced (tests); the app keeps one manager per process.
  Future<void> close() async {
    try {
      await ready;
    } catch (_) {}
    if (!_opened) return;
    _opened = false;
    await _db.close();
  }

  /// Get the singleton instance of CacheManager.
  factory CacheManager() {
    if (instance != null) return instance!;
    startupPathError = null;
    if (customDirectory.isNotEmpty) {
      try {
        final parent = _prepareDirectory(customDirectory);
        final root = p.join(parent, 'venera-cache');
        return instance = CacheManager._create(
          p.join(root, 'cache'),
          p.join(root, 'cache.db'),
        );
      } catch (e) {
        startupPathError = e.toString();
        Log.error('Cache', 'Custom cache directory unavailable: $e');
      }
    }
    return instance = CacheManager._create(
      '${App.cachePath}/cache',
      '${App.dataPath}/cache.db',
    );
  }

  /// set cache size limit in MB
  void setLimitSize(int size) {
    _limitSize = size * 1024 * 1024;
  }

  final Map<String, Future<void>> _writes = {};

  /// Rewrites of one key share a destination and a temporary file. Serialize
  /// just that key while independent pages continue downloading in parallel.
  Future<void> writeCache(
    String key,
    List<int> data, [
    int duration = 7 * 24 * 60 * 60 * 1000,
  ]) {
    final previous = _writes[key] ?? Future<void>.value();
    final gate = _coverGate;
    final write = previous.then((_) async {
      if (CoverStore.owns(key)) {
        await _coversReady.future;
        await gate;
        await _writeAtomic(covers.file(key), data);
      } else {
        await _writeCache(key, data, duration);
      }
    });
    final settled = write.then<void>((_) {}, onError: (Object _) {});
    _writes[key] = settled;
    return write.whenComplete(() {
      if (identical(_writes[key], settled)) _writes.remove(key);
    });
  }

  Future<void> _writeCache(String key, List<int> data, int duration) async {
    // Startup cleanup must not classify a partially written file as an orphan.
    await ready;
    final name = md5.convert(key.codeUnits).toString();
    // Stable two-character shard: a rewrite of the same key lands on the same
    // path, so the hot path needs one UPSERT instead of SELECT + DELETE +
    // INSERT. Old rows keep their stored location and are cleaned on scan.
    final dir = name.substring(0, 2);
    final file = File('$_cachePath/$dir/$name');
    final previous = await _db.select(
      'SELECT dir, name FROM cache WHERE key = ? LIMIT 1',
      [key],
    );
    var oldSize = 0;
    File? obsolete;
    if (previous.isNotEmpty) {
      final oldDir = previous.first['dir'] as String;
      final oldName = previous.first['name'] as String;
      final oldPath = '$_cachePath/$oldDir/$oldName';
      if (oldPath != file.path) {
        final old = File(oldPath);
        if (await old.exists()) {
          oldSize = await old.length();
          obsolete = old;
        }
      } else if (await file.exists()) {
        oldSize = await file.length();
      }
    }
    await _writeAtomic(file, data);
    final expires = DateTime.now().millisecondsSinceEpoch + duration;
    await _db.execute(
      '''
      INSERT INTO cache (key, dir, name, expires, type)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(key) DO UPDATE SET
        dir = excluded.dir,
        name = excluded.name,
        expires = excluded.expires,
        type = excluded.type
    ''',
      [key, dir, name, expires, 'page'],
    );
    if (obsolete != null) {
      try {
        await obsolete.delete();
      } catch (_) {}
    }
    if (_currentSize != null) {
      _currentSize = _currentSize! - oldSize + data.length;
    }
    PerfProbe.mark('cache.write');
    checkCacheIfRequired();
  }

  // Write beside the destination, then rename over it. Native image decoders
  // must never see a partially written header, even during a refresh.
  static Future<void> _writeAtomic(File file, List<int> data) async {
    final part = File('${file.path}.part');
    try {
      await part.create(recursive: true);
      await part.writeAsBytes(data);
      await part.rename(file.path);
    } catch (_) {
      if (await part.exists()) {
        try {
          await part.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Find cache by key.
  /// If cache is expired, it will be deleted and return null.
  /// If cache is not found, it will return null.
  /// If cache is found, it will return the file, and update the expires time.
  Future<File?> findCache(
    String key, [
    int duration = 7 * 24 * 60 * 60 * 1000,
  ]) async {
    if (CoverStore.owns(key)) {
      await _coversReady.future;
      await _coverGate;
      return covers.find(key);
    }
    await ready;
    final res = await _db.select(
      'SELECT dir, name, expires FROM cache WHERE key = ? LIMIT 1',
      [key],
    );
    if (res.isEmpty) {
      return null;
    }
    final row = res.first;
    final dir = row['dir'] as String;
    final name = row['name'] as String;
    final expires = row['expires'] as int;
    final file = File('$_cachePath/$dir/$name');
    final now = DateTime.now().millisecondsSinceEpoch;
    if (expires < now) {
      await _removeEntry(key, dir, name);
      return null;
    }
    if (await file.exists()) {
      // Sliding expiry only needs to move while the entry is close to expiry;
      // rewriting it on every hit was a synchronous 10-14 ms UI stall.
      if (expires - now < duration ~/ 2) {
        unawaited(
          _db
              .execute('UPDATE cache SET expires = ? WHERE key = ?', [
                now + duration,
                key,
              ])
              .catchError((Object _) {}),
        );
      }
      return file;
    } else {
      await _db.execute('DELETE FROM cache WHERE key = ?', [key]);
    }
    return null;
  }

  Future<void> _removeEntry(String key, String dir, String name) async {
    final file = File('$_cachePath/$dir/$name');
    if (await file.exists()) {
      final size = await file.length();
      if (_currentSize != null) _currentSize = _currentSize! - size;
      try {
        await file.delete();
      } catch (_) {}
    }
    await _db.execute('DELETE FROM cache WHERE key = ?', [key]);
  }

  bool _isChecking = false;

  /// Check cache size and delete expired cache.
  /// Only check cache if current size is greater than limit size.
  void checkCacheIfRequired() {
    if (_currentSize != null && _currentSize! > _limitSize) {
      unawaited(
        checkCache().catchError((Object error, StackTrace stack) {
          Log.error('Cache', 'Failed to trim cache: $error', stack);
        }),
      );
    }
  }

  /// Check cache size and delete expired cache.
  /// If current size is greater than limit size,
  /// delete cache until current size is less than limit size.
  Future<void> checkCache() async {
    if (_isChecking) {
      return;
    }
    _isChecking = true;
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      final expired = await _db.select(
        'SELECT key, dir, name FROM cache WHERE expires < ?',
        [now],
      );
      for (final row in expired) {
        final dir = row['dir'] as String;
        final name = row['name'] as String;
        final file = File('$_cachePath/$dir/$name');
        if (await file.exists()) {
          final size = await file.length();
          if (_currentSize != null) _currentSize = _currentSize! - size;
          try {
            await file.delete();
          } catch (_) {}
        }
      }
      if (expired.isNotEmpty) {
        await _db.execute('DELETE FROM cache WHERE expires < ?', [now]);
      }

      while (_currentSize != null && _currentSize! > _limitSize) {
        final rows = await _db.select(
          'SELECT key, dir, name FROM cache ORDER BY expires ASC LIMIT 10',
        );
        if (rows.isEmpty) {
          // There are many files unmanaged by the cache manager.
          // Clear all cache.
          if (await Directory(_cachePath).exists()) {
            await Directory(_cachePath).delete(recursive: true);
          }
          Directory(_cachePath).createSync(recursive: true);
          break;
        }
        for (final row in rows) {
          final key = row['key'] as String;
          final dir = row['dir'] as String;
          final name = row['name'] as String;
          final file = File('$_cachePath/$dir/$name');
          if (await file.exists()) {
            final size = await file.length();
            try {
              await file.delete();
            } catch (_) {}
            _currentSize = _currentSize! - size;
          }
          await _db.execute('DELETE FROM cache WHERE key = ?', [key]);
          if (_currentSize! <= _limitSize) break;
        }
      }
    } finally {
      _isChecking = false;
    }
  }

  /// Delete cache by key.
  Future<void> delete(String key) async {
    if (CoverStore.owns(key)) {
      await _coversReady.future;
      await _coverGate;
      await _writes[key];
      await covers.file(key).deleteIfExists();
      return;
    }
    await ready;
    final res = await _db.select(
      'SELECT dir, name FROM cache WHERE key = ? LIMIT 1',
      [key],
    );
    if (res.isEmpty) {
      return;
    }
    await _removeEntry(
      key,
      res.first['dir'] as String,
      res.first['name'] as String,
    );
  }

  /// Deletes every cache entry whose key starts with [prefix], returning the
  /// number removed. Used to invalidate a scope of derived cache (e.g. all
  /// translated pages of one comic) without touching unrelated entries.
  Future<int> deleteByPrefix(String prefix) async {
    await ready;
    // A page that just finished rendering may still be writing when the
    // user removes its book. Wait only for writes belonging to this scope.
    await Future.wait([
      for (final entry in _writes.entries)
        if (entry.key.startsWith(prefix)) entry.value,
    ]);
    // SQLite LIKE is case insensitive for ASCII. Source IDs can differ by
    // case, and literal '%' and '_' are valid parts of chapter identifiers.
    final rows = await _db.select(
      'SELECT key, dir, name FROM cache WHERE instr(key, ?) = 1',
      [prefix],
    );
    for (final row in rows) {
      final dir = row['dir'] as String;
      final name = row['name'] as String;
      final file = File('$_cachePath/$dir/$name');
      if (await file.exists()) {
        if (_currentSize != null) {
          _currentSize = _currentSize! - await file.length();
        }
        try {
          await file.delete();
        } catch (_) {}
      }
    }
    if (rows.isNotEmpty) {
      await _db.execute('DELETE FROM cache WHERE instr(key, ?) = 1', [prefix]);
    }
    return rows.length;
  }

  /// Delete ordinary page and translation cache only.
  Future<void> clear() async {
    await ready;
    if (await Directory(_cachePath).exists()) {
      await Directory(_cachePath).delete(recursive: true);
    }
    Directory(_cachePath).createSync(recursive: true);
    await _db.execute('DELETE FROM cache');
    _currentSize = 0;
  }
}
