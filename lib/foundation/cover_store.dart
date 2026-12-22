import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'sqlite_connection.dart';

/// Cover bytes live in application support, outside both the system cache and
/// the user-selectable page directory. The hash is the index: hits need no SQL,
/// expiry update or startup walk.
class CoverStore {
  CoverStore(this.dataPath);

  final String dataPath;
  static const prefix = 'cover:v1:';
  static const gridPrefix = 'grid256-v1:';

  static String gridKey(String original) => '$gridPrefix$original';

  static bool owns(String key) =>
      key.startsWith(prefix) || key.startsWith('$gridPrefix$prefix');

  String get path => p.join(dataPath, 'cover-cache-v1');

  static File _file(String root, String key) {
    final name = sha256.convert(utf8.encode(key)).toString();
    return File(p.join(root, name.substring(0, 2), name));
  }

  File file(String key) => _file(path, key);

  Future<File?> find(String key) async {
    final result = file(key);
    final stat = await result.stat();
    return stat.type == FileSystemEntityType.file && stat.size > 0
        ? result
        : null;
  }

  // Legacy favorite thumbnails and native widget previews are also cached
  // copies. Local comic directories and user-assigned cover files are not.
  List<String> get _locations => [
    path,
    p.join(dataPath, 'favorite_cover'),
    p.join(dataPath, 'reading_widget_covers'),
  ];

  Future<int> size() {
    final roots = _locations;
    return Isolate.run(() {
      var bytes = 0;
      for (final root in roots) {
        if (FileSystemEntity.typeSync(root, followLinks: false) !=
            FileSystemEntityType.directory) {
          continue;
        }
        for (final entry in Directory(
          root,
        ).listSync(recursive: true, followLinks: false)) {
          if (entry is File && !entry.path.endsWith('.part')) {
            bytes += entry.statSync().size;
          }
        }
      }
      return bytes;
    });
  }

  Future<void> clear() async {
    for (final root in _locations) {
      if (await FileSystemEntity.type(root, followLinks: false) ==
          FileSystemEntityType.directory) {
        await Directory(root).delete(recursive: true);
      }
    }
    final index = File(p.join(dataPath, 'reading_widget_covers.json'));
    if (await index.exists()) await index.delete();
  }

  // Prior to 4.40.34 thumbnail keys were URL@source[@comic], while page keys
  // always ended in @source@comic@episode. Do not guess ambiguous page keys.
  static String? _legacyKey(String key) {
    if (key.startsWith(gridPrefix)) {
      return gridKey('$prefix${key.substring(gridPrefix.length)}');
    }
    final separators = '@'.allMatches(key).length;
    if (separators == 1 || separators == 2) {
      return '$prefix$key';
    }
    return null;
  }

  /// Run before the old TTL/size sweep. A crash between rename and DELETE
  /// leaves a harmless stale row. Never replace a newer persistent copy.
  Future<int> migrate(DatabaseIsolate db, String oldRoot) async {
    var cursor = 0;
    var moved = 0;
    while (true) {
      final batch = await db.select(
        "SELECT rowid AS id, key, dir, name FROM cache "
        "WHERE rowid > ? AND type IS NULL AND instr(key, '@') > 0 "
        "ORDER BY rowid LIMIT 512",
        [cursor],
      );
      if (batch.isEmpty) return moved;
      cursor = batch.last['id'] as int;
      final imported = await _moveBatch(oldRoot, path, batch);
      moved += imported.length;
      await db.executeMany([
        for (final row in batch)
          if (imported.contains(row['id']))
            ('DELETE FROM cache WHERE rowid = ?', [row['id']])
          else if (_legacyKey(row['key'] as String) == null)
            ("UPDATE cache SET type = 'page' WHERE rowid = ?", [row['id']]),
      ]);
    }
  }

  static Future<Set<int>> _moveBatch(
    String oldRoot,
    String root,
    List<Map<String, Object?>> rows,
  ) => Isolate.run(() {
    final imported = <int>{};
    final shard = RegExp(r'^[a-zA-Z0-9_-]+$');
    for (final row in rows) {
      final key = _legacyKey(row['key'] as String);
      if (key == null) continue;
      final dir = row['dir'] as String;
      final name = row['name'] as String;
      if (!shard.hasMatch(dir) || !shard.hasMatch(name)) continue;
      final src = File(p.join(oldRoot, dir, name));
      final dst = _file(root, key);
      try {
        if (FileSystemEntity.typeSync(src.parent.path, followLinks: false) ==
            FileSystemEntityType.link) {
          continue;
        }
        if (FileSystemEntity.typeSync(src.path, followLinks: false) ==
                FileSystemEntityType.file &&
            src.lengthSync() > 0 &&
            (!dst.existsSync() || dst.lengthSync() == 0)) {
          dst.parent.createSync(recursive: true);
          try {
            src.renameSync(dst.path);
          } on FileSystemException {
            // Custom cache on another volume.
            src.copySync('${dst.path}.part').renameSync(dst.path);
          }
        }
        imported.add(row['id'] as int);
      } on FileSystemException {
        // Leave the original indexed so a later launch can retry.
      }
    }
    return imported;
  });
}
