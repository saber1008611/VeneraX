import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/sqlite_connection.dart';

const webDavLibrarySnapshotFormatVersion = 10;

class WebDavLibraryCachedComic {
  const WebDavLibraryCachedComic({
    required this.id,
    required this.sortIndex,
    required this.title,
    required this.author,
    required this.tags,
    required this.cover,
    required this.snapshot,
    required this.remoteETag,
    required this.remoteModifiedAt,
    this.updatedAt = 0,
  });

  factory WebDavLibraryCachedComic.fromRow(Row row) {
    final tags = jsonDecode(row['tags'] as String);
    final snapshotText = row['snapshot_json'] as String?;
    return WebDavLibraryCachedComic(
      id: row['id'] as String,
      sortIndex: row['sort_index'] as int,
      title: row['title'] as String,
      author: row['author'] as String,
      tags: tags is List ? tags.whereType<String>().toList() : const [],
      cover: row['cover'] as String,
      snapshot: snapshotText == null
          ? null
          : Map<String, dynamic>.from(jsonDecode(snapshotText) as Map),
      remoteETag: row['remote_etag'] as String?,
      remoteModifiedAt: row['remote_modified_at'] as int?,
      updatedAt: row['updated_at'] as int? ?? 0,
    );
  }

  final String id;
  final int sortIndex;
  final String title;
  final String author;
  final List<String> tags;
  final String cover;
  final Map<String, dynamic>? snapshot;
  final String? remoteETag;
  final int? remoteModifiedAt;
  final int updatedAt;

  bool get isReady =>
      snapshot?['formatVersion'] == webDavLibrarySnapshotFormatVersion;
  bool shouldRetryMetadataScrape({
    required String scraperVersion,
    required int now,
  }) {
    if (!isReady || snapshot?['metadataFilePresent'] == true) return false;
    if (snapshot?['metadataScraperVersion'] != scraperVersion) return true;
    final status = snapshot?['metadataScrapeStatus'];
    if (status == 'pending') return true;
    if (status != 'failed') return false;
    final retryAt = snapshot?['metadataScrapeRetryAt'];
    return retryAt is! int || retryAt <= now;
  }

  bool hasSameRemoteVersion({String? eTag, int? modifiedAt}) {
    final hasVersion = (eTag?.isNotEmpty ?? false) || modifiedAt != null;
    if (!hasVersion) return false;
    return remoteETag == eTag && remoteModifiedAt == modifiedAt;
  }
}

class WebDavLibraryRemoteDirectory {
  const WebDavLibraryRemoteDirectory({
    required this.id,
    required this.sortIndex,
    this.eTag,
    this.modifiedAt,
  });

  final String id;
  final int sortIndex;
  final String? eTag;
  final int? modifiedAt;
}

/// The result of discovering one configured recognition directory.
///
/// `id` is intentionally the complete remote comic path for new libraries.
/// It is therefore independent of the directory through which it was found;
/// selecting both a parent and one of its children cannot create two comics.
class WebDavLibraryRootIndex {
  const WebDavLibraryRootIndex({
    required this.rootPath,
    required this.directories,
  });

  final String rootPath;
  final List<WebDavLibraryRemoteDirectory> directories;
}

class WebDavLibraryCache {
  WebDavLibraryCache._();

  static final instance = WebDavLibraryCache._();

  Database? _db;
  String? _dbPath;

  Database get _database {
    final path = '${App.dataPath}/webdav_library.db';
    if (_db != null && _dbPath == path) return _db!;
    _close();
    final db = DatabaseGateway.instance.openManaged(path);
    try {
      _initializeTables(db);
    } catch (_) {
      DatabaseGateway.instance.closeManaged(path);
      rethrow;
    }
    _dbPath = path;
    _db = db;
    return db;
  }

  void _initializeTables(Database db) {
    db.execute('''
      CREATE TABLE IF NOT EXISTS webdav_library_comics (
        config_key TEXT NOT NULL,
        id TEXT NOT NULL,
        sort_index INTEGER NOT NULL,
        title TEXT NOT NULL,
        author TEXT NOT NULL,
        tags TEXT NOT NULL,
        cover TEXT NOT NULL,
        snapshot_json TEXT,
        remote_etag TEXT,
        remote_modified_at INTEGER,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (config_key, id)
      );
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS webdav_library_root_membership (
        config_key TEXT NOT NULL,
        root_path TEXT NOT NULL,
        comic_id TEXT NOT NULL,
        PRIMARY KEY (config_key, root_path, comic_id)
      );
    ''');
    db.execute('''
      CREATE INDEX IF NOT EXISTS webdav_library_root_membership_comic
      ON webdav_library_root_membership(config_key, comic_id);
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS webdav_library_root_state (
        config_key TEXT NOT NULL,
        root_path TEXT NOT NULL,
        last_successful_sync INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        PRIMARY KEY (config_key, root_path)
      );
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS webdav_library_dir_listings (
        config_key TEXT NOT NULL,
        path TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        fetched_at INTEGER NOT NULL,
        PRIMARY KEY (config_key, path)
      );
    ''');
    db.execute('''
      CREATE INDEX IF NOT EXISTS webdav_library_dir_listings_age
      ON webdav_library_dir_listings(config_key, fetched_at);
    ''');
    db.execute('''
      CREATE INDEX IF NOT EXISTS webdav_library_comics_page
      ON webdav_library_comics(config_key, sort_index);
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS webdav_library_state (
        config_key TEXT PRIMARY KEY,
        last_successful_sync INTEGER NOT NULL DEFAULT 0,
        index_initialized INTEGER NOT NULL DEFAULT 0
      );
    ''');
    final stateColumns = db.select('PRAGMA table_info(webdav_library_state);');
    if (!stateColumns.any((row) => row['name'] == 'index_initialized')) {
      db.execute(
        'ALTER TABLE webdav_library_state ADD COLUMN index_initialized INTEGER NOT NULL DEFAULT 0;',
      );
    }
  }

  /// 返回该漫画所属的配置根目录（用于给每次文件访问定位正确的挂载根）。
  String? rootOfComic(String configKey, String comicId) {
    try {
      final rows = _database.select(
        'SELECT root_path FROM webdav_library_root_membership '
        'WHERE config_key = ? AND comic_id = ? LIMIT 1;',
        [configKey, comicId],
      );
      if (rows.isEmpty) return null;
      final value = rows.first['root_path'];
      return value is String && value.isNotEmpty ? value : null;
    } catch (_) {
      return null;
    }
  }

  // Live listings may have memberships without a snapshot. The count must
  // select the same ready comics as the grid, including overlapping roots.
  String _pageSource(bool hasRoots, List<String>? roots) => '''
    FROM webdav_library_comics c
    ${hasRoots ? 'INNER JOIN webdav_library_root_membership m ON m.config_key = c.config_key AND m.comic_id = c.id' : ''}
    WHERE c.config_key = ?
    AND c.snapshot_json IS NOT NULL
    ${roots == null ? '' : 'AND m.root_path IN (${List.filled(roots.length, '?').join(', ')})'}
  ''';

  // Avoid repeating a full join for every 20 books while scrolling one
  // indexed folder. Invalidate on changes to either side of the join.
  (String, String, int)? _lastFolderCount;

  int count(String configKey, {Iterable<String>? roots}) {
    final rootList = roots?.toList(growable: false);
    if (rootList != null && rootList.isEmpty) return 0;
    final db = _database;
    final root = rootList?.length == 1 ? rootList!.first : null;
    final last = _lastFolderCount;
    if (last != null && last.$1 == configKey && last.$2 == root) {
      return last.$3;
    }
    final hasRoots = rootList != null || _hasRootMembership(configKey);
    final column = hasRoots && root == null ? 'DISTINCT c.id' : '*';
    final result = db.select(
      'SELECT COUNT($column) AS count ${_pageSource(hasRoots, rootList)}',
      [configKey, ...?rootList],
    ).single['count'] as int;
    if (root != null) _lastFolderCount = (configKey, root, result);
    return result;
  }

  List<WebDavLibraryCachedComic> page(
    String configKey, {
    required int page,
    required int pageSize,
    Iterable<String>? roots,
    bool includeSnapshot = true,
  }) {
    final offset = (page - 1) * pageSize;
    final rootList = roots?.toList(growable: false);
    if (rootList != null && rootList.isEmpty) return const [];
    final hasRoots = rootList != null || _hasRootMembership(configKey);
    // A single root has one membership per comic by primary key. Overlapping
    // roots still need deduplication before applying the page boundaries.
    final distinct = hasRoots && rootList?.length != 1;
    // Grid rows only need metadata. Keep the ready-snapshot predicate but
    // avoid copying and parsing every archive index and page list on scroll.
    final columns = includeSnapshot
        ? 'c.*'
        : 'c.id, c.sort_index, c.title, c.author, c.tags, c.cover, '
              'NULL AS snapshot_json, c.remote_etag, c.remote_modified_at, '
              'c.updated_at';
    return _database
        .select(
          '''
          SELECT ${distinct ? 'DISTINCT ' : ''}$columns
          ${_pageSource(hasRoots, rootList)}
          ORDER BY c.sort_index
          LIMIT ? OFFSET ?;
          ''',
          [configKey, ...?rootList, pageSize, offset],
        )
        .map(WebDavLibraryCachedComic.fromRow)
        .toList();
  }

  Map<String, WebDavLibraryCachedComic> all(String configKey) {
    return {
      for (final row in _database.select(
        'SELECT * FROM webdav_library_comics WHERE config_key = ?;',
        [configKey],
      ))
        row['id'] as String: WebDavLibraryCachedComic.fromRow(row),
    };
  }

  WebDavLibraryCachedComic? find(String configKey, String id) {
    final rows = _database.select(
      '''
      SELECT * FROM webdav_library_comics
      WHERE config_key = ? AND id = ?
      LIMIT 1;
      ''',
      [configKey, id],
    );
    return rows.isEmpty ? null : WebDavLibraryCachedComic.fromRow(rows.single);
  }

  ({String payload, int fetchedAt})? dirListing(
    String configKey,
    String path,
  ) {
    final rows = _database.select(
      '''
      SELECT payload_json, fetched_at FROM webdav_library_dir_listings
      WHERE config_key = ? AND path = ?
      LIMIT 1;
      ''',
      [configKey, path],
    );
    if (rows.isEmpty) return null;
    return (
      payload: rows.single['payload_json'] as String,
      fetchedAt: rows.single['fetched_at'] as int,
    );
  }

  void putDirListing(
    String configKey,
    String path,
    String payload,
    int fetchedAt,
  ) {
    _database.execute(
      '''
      INSERT INTO webdav_library_dir_listings(
        config_key, path, payload_json, fetched_at
      ) VALUES (?, ?, ?, ?)
      ON CONFLICT(config_key, path) DO UPDATE SET
        payload_json = excluded.payload_json,
        fetched_at = excluded.fetched_at;
      ''',
      [configKey, path, payload, fetchedAt],
    );
    _trimDirListings(configKey);
  }

  void removeDirListing(String configKey, {String? path}) {
    if (path == null) {
      _database.execute(
        'DELETE FROM webdav_library_dir_listings WHERE config_key = ?;',
        [configKey],
      );
      return;
    }
    _database.execute(
      '''
      DELETE FROM webdav_library_dir_listings
      WHERE config_key = ? AND path = ?;
      ''',
      [configKey, path],
    );
  }

  void _trimDirListings(String configKey) {
    const maxRows = 3000;
    const maxAge = 30 * 24 * 60 * 60 * 1000;
    final now = DateTime.now().millisecondsSinceEpoch;
    _database.execute(
      '''
      DELETE FROM webdav_library_dir_listings
      WHERE config_key = ? AND fetched_at < ?;
      ''',
      [configKey, now - maxAge],
    );
    final count =
        _database.select(
              '''
              SELECT COUNT(*) AS count FROM webdav_library_dir_listings
              WHERE config_key = ?;
              ''',
              [configKey],
            ).single['count']
            as int;
    if (count <= maxRows) return;
    _database.execute(
      '''
      DELETE FROM webdav_library_dir_listings
      WHERE rowid IN (
        SELECT rowid FROM webdav_library_dir_listings
        WHERE config_key = ?
        ORDER BY fetched_at ASC
        LIMIT ?
      );
      ''',
      [configKey, count - maxRows],
    );
  }

  void replaceDirectoryIndex(
    String configKey,
    List<WebDavLibraryRemoteDirectory> directories,
  ) {
    _lastFolderCount = null;
    final db = _database;
    db.execute('BEGIN IMMEDIATE;');
    try {
      final remoteIds = directories.map((entry) => entry.id).toSet();
      final cachedIds = db
          .select(
            'SELECT id FROM webdav_library_comics WHERE config_key = ?;',
            [configKey],
          )
          .map((row) => row['id'] as String);
      for (final id in cachedIds) {
        if (!remoteIds.contains(id)) {
          db.execute(
            'DELETE FROM webdav_library_comics WHERE config_key = ? AND id = ?;',
            [configKey, id],
          );
        }
      }

      final now = DateTime.now().millisecondsSinceEpoch;
      for (final directory in directories) {
        db.execute(
          '''
          INSERT INTO webdav_library_comics (
            config_key, id, sort_index, title, author, tags, cover,
            snapshot_json, remote_etag, remote_modified_at, updated_at
          ) VALUES (?, ?, ?, ?, '', '[]', '', NULL, ?, ?, ?)
          ON CONFLICT(config_key, id) DO UPDATE SET
            sort_index = excluded.sort_index;
          ''',
          [
            configKey,
            directory.id,
            directory.sortIndex,
            directory.id,
            directory.eTag,
            directory.modifiedAt,
            now,
          ],
        );
      }
      db.execute(
        '''
        INSERT INTO webdav_library_state(
          config_key, last_successful_sync, index_initialized
        ) VALUES (?, 0, 1)
        ON CONFLICT(config_key) DO UPDATE SET index_initialized = 1;
        ''',
        [configKey],
      );
      db.execute('COMMIT;');
    } catch (_) {
      db.execute('ROLLBACK;');
      rethrow;
    }
  }

  /// Removes provisional directory rows left over from a first scan.
  ///
  /// The first pass inserts one row per remote directory so the list has
  /// something to show while it is being inspected. A directory whose books
  /// turned out to be archives (or a work with volumes) is registered under a
  /// different id, so those provisional rows stay behind with no snapshot and
  /// open with "No images found". A finished scan prunes them: no snapshot and
  /// no root membership pointing at them.
  void prunePlaceholders(String configKey) {
    _database.execute(
      '''
      DELETE FROM webdav_library_comics
      WHERE config_key = ?
        AND snapshot_json IS NULL
        AND id NOT IN (
          SELECT comic_id FROM webdav_library_root_membership WHERE config_key = ?
        );
      ''',
      [configKey, configKey],
    );
  }

  /// Replaces only one recognition directory's membership.  Cached comic rows
  /// are deliberately retained when a root is removed or fails: this keeps
  /// old comic ids, history and bindings available if the root is added back.
  void replaceRootDirectoryIndex(
    String configKey,
    WebDavLibraryRootIndex index,
  ) {
    _lastFolderCount = null;
    _liveMemberships.clear();
    final db = _database;
    db.execute('BEGIN IMMEDIATE;');
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      db.execute(
        'DELETE FROM webdav_library_root_membership WHERE config_key = ? AND root_path = ?;',
        [configKey, index.rootPath],
      );
      for (final directory in index.directories) {
        db.execute(
          '''
          INSERT INTO webdav_library_comics (
            config_key, id, sort_index, title, author, tags, cover,
            snapshot_json, remote_etag, remote_modified_at, updated_at
          ) VALUES (?, ?, ?, ?, '', '[]', '', NULL, ?, ?, ?)
          ON CONFLICT(config_key, id) DO UPDATE SET
            sort_index = excluded.sort_index,
            remote_etag = excluded.remote_etag,
            remote_modified_at = excluded.remote_modified_at,
            updated_at = excluded.updated_at;
          ''',
          [
            configKey,
            directory.id,
            directory.sortIndex,
            directory.id,
            directory.eTag,
            directory.modifiedAt,
            now,
          ],
        );
        db.execute(
          '''
          INSERT INTO webdav_library_root_membership(config_key, root_path, comic_id)
          VALUES (?, ?, ?);
          ''',
          [configKey, index.rootPath, directory.id],
        );
      }
      db.execute(
        '''
        INSERT INTO webdav_library_root_state(
          config_key, root_path, last_successful_sync, last_error
        ) VALUES (?, ?, ?, NULL)
        ON CONFLICT(config_key, root_path) DO UPDATE SET
          last_successful_sync = excluded.last_successful_sync,
          last_error = NULL;
        ''',
        [configKey, index.rootPath, now],
      );
      db.execute('COMMIT;');
    } catch (_) {
      db.execute('ROLLBACK;');
      rethrow;
    }
  }

  void addRootMembership(String configKey, String rootPath, String comicId) {
    _lastFolderCount = null;
    _database.execute(
      '''
      INSERT OR IGNORE INTO webdav_library_root_membership(config_key, root_path, comic_id)
      VALUES (?, ?, ?);
      ''',
      [configKey, rootPath, comicId],
    );
  }

  // A repeated visit to a live page should not start a write transaction.
  // Remember only successfully registered identities, never the covers.
  final _liveMemberships = <(String, String, String)>{};

  void addPageMemberships(String configKey, Map<String, String> rootsById) {
    if (rootsById.isEmpty) return;
    final db = _database;
    final missing = <(String, String, String)>[];
    for (final pair in rootsById.entries) {
      final key = (configKey, pair.value, pair.key);
      if (!_liveMemberships.contains(key)) missing.add(key);
    }
    if (missing.isEmpty) return;
    final rows = List.filled(missing.length, '(?, ?, ?)').join(', ');
    db.execute(
      'INSERT OR IGNORE INTO webdav_library_root_membership'
      '(config_key, root_path, comic_id) VALUES $rows',
      [
        for (final key in missing) ...[key.$1, key.$2, key.$3],
      ],
    );
    _lastFolderCount = null;
    _liveMemberships.addAll(missing);
    while (_liveMemberships.length > 2048) {
      _liveMemberships.remove(_liveMemberships.first);
    }
  }

  void markRootFailure(String configKey, String rootPath, String error) {
    _database.execute(
      '''
      INSERT INTO webdav_library_root_state(
        config_key, root_path, last_successful_sync, last_error
      ) VALUES (?, ?, 0, ?)
      ON CONFLICT(config_key, root_path) DO UPDATE SET
        last_error = excluded.last_error;
      ''',
      [configKey, rootPath, error],
    );
  }

  void markRootSuccess(String configKey, String rootPath, int timestamp) {
    _database.execute(
      '''
      INSERT INTO webdav_library_root_state(
        config_key, root_path, last_successful_sync, last_error
      ) VALUES (?, ?, ?, NULL)
      ON CONFLICT(config_key, root_path) DO UPDATE SET
        last_successful_sync = excluded.last_successful_sync,
        last_error = NULL;
      ''',
      [configKey, rootPath, timestamp],
    );
  }

  Map<String, String> rootFailures(String configKey) {
    return {
      for (final row in _database.select(
        '''
        SELECT root_path, last_error FROM webdav_library_root_state
        WHERE config_key = ? AND last_error IS NOT NULL;
        ''',
        [configKey],
      ))
        row['root_path'] as String: row['last_error'] as String,
    };
  }

  /// Membership is intentionally not deleted for a removed root.  It is not
  /// visible unless the caller selects that root, and makes a later re-add
  /// immediately recover the former identity/cache even if its first refresh
  /// fails.
  void removeRootsExcept(String configKey, Set<String> selectedRoots) {}

  bool _hasRootMembership(String configKey) => _database.select(
    'SELECT 1 FROM webdav_library_root_membership WHERE config_key = ? LIMIT 1;',
    [configKey],
  ).isNotEmpty;

  void upsertSnapshot(String configKey, WebDavLibraryCachedComic comic) {
    _lastFolderCount = null;
    _database.execute(
      '''
      INSERT INTO webdav_library_comics (
        config_key, id, sort_index, title, author, tags, cover,
        snapshot_json, remote_etag, remote_modified_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(config_key, id) DO UPDATE SET
        sort_index = excluded.sort_index,
        title = excluded.title,
        author = excluded.author,
        tags = excluded.tags,
        cover = excluded.cover,
        snapshot_json = excluded.snapshot_json,
        remote_etag = excluded.remote_etag,
        remote_modified_at = excluded.remote_modified_at,
        updated_at = excluded.updated_at;
      ''',
      [
        configKey,
        comic.id,
        comic.sortIndex,
        comic.title,
        comic.author,
        jsonEncode(comic.tags),
        comic.cover,
        comic.snapshot == null ? null : jsonEncode(comic.snapshot),
        comic.remoteETag,
        comic.remoteModifiedAt,
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
  }

  /// Keeps the comic row (and its metadata/history identity) but forces the
  /// next details request to rebuild the snapshot from the live folder.
  void invalidateSnapshots(String configKey) {
    _lastFolderCount = null;
    _database.execute(
      '''
      UPDATE webdav_library_comics
      SET snapshot_json = NULL
      WHERE config_key = ?;
      ''',
      [configKey],
    );
  }

  int lastSuccessfulSync(String configKey) {
    final rows = _database.select(
      'SELECT last_successful_sync FROM webdav_library_state WHERE config_key = ?;',
      [configKey],
    );
    return rows.isEmpty ? 0 : rows.single['last_successful_sync'] as int;
  }

  bool hasDirectoryIndex(String configKey) {
    final rows = _database.select(
      'SELECT index_initialized FROM webdav_library_state WHERE config_key = ?;',
      [configKey],
    );
    return rows.isNotEmpty && rows.single['index_initialized'] == 1;
  }

  void setLastSuccessfulSync(String configKey, int timestamp) {
    _database.execute(
      '''
      INSERT INTO webdav_library_state(config_key, last_successful_sync, index_initialized)
      VALUES (?, ?, 1)
      ON CONFLICT(config_key) DO UPDATE SET
        last_successful_sync = excluded.last_successful_sync,
        index_initialized = 1;
      ''',
      [configKey, timestamp],
    );
  }

  void clear(String configKey) {
    _lastFolderCount = null;
    _liveMemberships.clear();
    final db = _database;
    db.execute('BEGIN IMMEDIATE;');
    try {
      db.execute('DELETE FROM webdav_library_comics WHERE config_key = ?;', [
        configKey,
      ]);
      db.execute(
        'DELETE FROM webdav_library_dir_listings WHERE config_key = ?;',
        [configKey],
      );
      db.execute('DELETE FROM webdav_library_state WHERE config_key = ?;', [
        configKey,
      ]);
      db.execute('COMMIT;');
    } catch (_) {
      db.execute('ROLLBACK;');
      rethrow;
    }
  }

  void resetForTesting() => _close();

  void _close() {
    _lastFolderCount = null;
    _liveMemberships.clear();
    final path = _dbPath;
    if (path != null) DatabaseGateway.instance.closeManaged(path);
    _db = null;
    _dbPath = null;
  }
}
