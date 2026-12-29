import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

import 'package:flutter/foundation.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/features/comic_storage/comic_storage.dart';
import 'package:venera/features/webdav_library/webdav_library_cache.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:collection/collection.dart';
import 'package:venera/utils/ext.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/utils/translations.dart';
import 'package:venera/foundation/throttled_task_runner.dart';
import 'package:venera/network/webdav.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';
import 'local_folders.dart';
import 'remote_archive_comic.dart';
import 'package:venera/features/comic_storage/remote_mobi.dart';
import 'remote_comic_work.dart';
import 'package:webdav_client/webdav_client.dart' hide File;

class WebDavLibraryMetadataInput {
  const WebDavLibraryMetadataInput({
    required this.title,
    this.directoryTitle,
    this.fileNames = const [],
    this.authors = const [],
  });

  final String title;
  final String? directoryTitle;
  final Iterable<String> fileNames;
  final Iterable<String> authors;
}

typedef WebDavLibraryMetadataScraper =
    Future<ComicMetaData?> Function(WebDavLibraryMetadataInput input);

typedef WebDavLibraryMetadataSubjectHandler =
    FutureOr<void> Function({
      required String scopeId,
      required String sourceKey,
      required String comicId,
      required int subjectId,
    });

typedef WebDavLibraryMetadataWriteGuard =
    FutureOr<bool> Function(String libraryId, String comicId, int? subjectId);

const _webDavLibraryContextKey = #webDavLibraryContext;

/// Reserved operation context for the instance migration. Existing static
/// calls run without it and therefore continue to use the legacy settings.
class _WebDavLibraryContext {
  const _WebDavLibraryContext({
    required this.config,
    required this.state,
    required this.ops,
  });

  final WebDavLibraryConfig config;
  final _WebDavLibraryEngineState state;
  final WebDavLibraryOps ops;
}

/// Persistent library configuration.  The storage account itself is managed
/// by `remote_storage`; this registry owns only the comic-library relation.
/// Keeping this relation separate lets one account back several libraries.
class RemoteComicLibraryRegistry {
  RemoteComicLibraryRegistry._();

  static const settingsKey = 'remoteLibraries';

  /// Importers reset this only for snapshots containing a valid legacy WebDAV
  /// configuration and no `remoteLibraries` field.
  static const legacyMigrationKey = 'remoteComicLibraryLegacyMigrated';
  static const legacyAccountMigrationKey =
      'remoteComicLibraryLegacyAccountMigrated';

  static List<RemoteLibrary> read() {
    final value = appdata.settings[settingsKey];
    if (value is! List) return const [];
    return value
        .whereType<Map>()
        .map((item) => RemoteLibrary.fromJson(item))
        .where(
          (item) =>
              item.id.isNotEmpty &&
              item.sourceKey.isNotEmpty &&
              item.accountId.isNotEmpty &&
              item.directories.isNotEmpty,
        )
        .toList(growable: false);
  }

  static RemoteLibrary? findBySourceKey(String sourceKey) {
    for (final library in read()) {
      if (library.sourceKey == sourceKey) return library;
    }
    return null;
  }

  static Future<void> save(RemoteLibrary library) async {
    final normalized = library.normalized();
    if (normalized.id.isEmpty ||
        normalized.sourceKey.isEmpty ||
        normalized.accountId.isEmpty ||
        normalized.directories.isEmpty) {
      throw ArgumentError(
        'A comic library needs an id, source key, account and directory',
      );
    }
    final libraries = read().toList();
    final index = libraries.indexWhere((item) => item.id == normalized.id);
    if (index >= 0) {
      // IDs and source keys are immutable once a library exists.
      final existing = libraries[index];
      if (existing.sourceKey != normalized.sourceKey ||
          existing.accountId != normalized.accountId) {
        throw ArgumentError(
          'A library cannot change source or account identity',
        );
      }
      libraries[index] = normalized;
    } else {
      if (libraries.any((item) => item.sourceKey == normalized.sourceKey)) {
        throw ArgumentError('Comic library source key already exists');
      }
      libraries.add(normalized);
    }
    appdata.settings[settingsKey] = [
      for (final item in libraries) item.toJson(),
    ];
    await appdata.saveData(false);
  }

  static Future<void> remove(String libraryId) async {
    final libraries = read().where((item) => item.id != libraryId).toList();
    appdata.settings[settingsKey] = [
      for (final item in libraries) item.toJson(),
    ];
    await appdata.saveData(false);
  }

  /// Creates stable values once. Directory reordering and later edits only
  /// use [RemoteLibrary.copyWith], so they never create new comic identities.
  static RemoteLibrary create({
    required String accountId,
    required List<String> directories,
    required String name,
  }) {
    final seed = '${DateTime.now().microsecondsSinceEpoch}:$accountId:$name';
    final digest = sha256.convert(utf8.encode(seed)).toString();
    return RemoteLibrary(
      id: 'remote-library-$digest',
      sourceKey: 'remote_library_$digest',
      accountId: accountId,
      directories: directories,
      name: name,
    ).normalized();
  }

  /// Imports the old singleton WebDAV configuration as a library relation.
  /// The legacy source still serves it so its historical comic ids stay
  /// untouched; the stored relation makes it manageable beside new libraries.
  static Future<void> migrateLegacyWebDavLibrary() async {
    final storage = RemoteStorageAccounts.instance;
    final existing = findBySourceKey(WebDavLibrarySource.sourceKey);
    final legacy = WebDavLibraryConfig.fromSettings();
    if (existing != null) {
      if (appdata.settings[legacyAccountMigrationKey] == true) return;
      if (storage.account(existing.accountId) == null) {
        if (!legacy.isValid || existing.id != legacy.libraryId) return;
        StorageAccount? matching;
        for (final account in storage.accounts.where(
          (account) => account.backend == StorageBackend.webdav,
        )) {
          final endpoint = WebDavEndpoint(
            url: account.authorization['url'] as String? ?? '',
            user: account.authorization['user'] as String? ?? '',
            password: account.authorization['password'] as String? ?? '',
          );
          if (endpoint.url == legacy.url &&
              endpoint.user == legacy.user &&
              endpoint.password == legacy.pass) {
            matching = account;
            break;
          }
        }
        if (matching == null) {
          await storage.save(
            StorageAccount(
              id: existing.accountId,
              backend: StorageBackend.webdav,
              driver: 'webdav',
              name: storage.availableName('WebDAV漫画库'),
              authorization: {
                'url': legacy.url,
                'user': legacy.user,
                'password': legacy.pass,
              },
            ),
          );
        } else {
          await storage.saveLibrary(
            RemoteLibrary(
              id: existing.id,
              sourceKey: existing.sourceKey,
              accountId: matching.id,
              directories: existing.directories,
              name: existing.name,
              autoRefresh: existing.autoRefresh,
              refreshIntervalMinutes: existing.refreshIntervalMinutes,
            ),
          );
        }
      }
      appdata.settings[legacyAccountMigrationKey] = true;
      appdata.settings[legacyMigrationKey] = true;
      await appdata.saveData(false);
      return;
    }
    if (appdata.settings[legacyMigrationKey] == true) return;
    if (!legacy.isValid) {
      appdata.settings[legacyMigrationKey] = true;
      await appdata.saveData(false);
      return;
    }
    final accountId =
        'legacy-${sha256.convert(utf8.encode(jsonEncode([legacy.url, legacy.user.trim()])))}';
    if (RemoteStorageAccounts.instance.account(accountId) == null) {
      await RemoteStorageAccounts.instance.save(
        StorageAccount(
          id: accountId,
          backend: StorageBackend.webdav,
          driver: 'webdav',
          name: storage.availableName('WebDAV漫画库'),
          authorization: {
            'url': legacy.url,
            'user': legacy.user,
            'password': legacy.pass,
          },
        ),
      );
    }
    await RemoteStorageAccounts.instance.saveLibrary(
      RemoteLibrary(
        id: legacy.libraryId,
        sourceKey: WebDavLibrarySource.sourceKey,
        accountId: accountId,
        directories: [legacy.remotePath],
        name: WebDavLibrarySource.explorePageTitle,
        autoRefresh: appdata.settings['webdavComicLibraryAutoSync'] != false,
        refreshIntervalMinutes:
            (appdata.settings['webdavComicLibrarySyncIntervalMinutes'] as num?)
                ?.toInt() ??
            360,
      ),
    );
    appdata.settings[legacyMigrationKey] = true;
    appdata.settings[legacyAccountMigrationKey] = true;
    await appdata.saveData(false);
  }
}

enum WebDavLibraryFailureKind {
  preconditionFailed,
  authentication,
  transient,
  unsupported,
  other,
}

class WebDavLibraryException implements Exception {
  const WebDavLibraryException(
    this.message, {
    required this.kind,
    this.statusCode,
    this.path,
    this.cause,
  });

  final String message;
  final WebDavLibraryFailureKind kind;
  final int? statusCode;
  final String? path;
  final Object? cause;

  bool get isRetryable =>
      kind == WebDavLibraryFailureKind.preconditionFailed ||
      kind == WebDavLibraryFailureKind.transient;

  @override
  String toString() => message;
}

class WebDavPreconditionFailedException extends WebDavLibraryException {
  const WebDavPreconditionFailedException(String path)
    : super(
        'WebDAV resource changed before it could be written: $path',
        kind: WebDavLibraryFailureKind.preconditionFailed,
        statusCode: 412,
        path: path,
      );
}

class WebDavAuthenticationException extends WebDavLibraryException {
  const WebDavAuthenticationException(
    String path, {
    required super.statusCode,
    super.cause,
  }) : super(
         'WebDAV authentication or permission failed for $path',
         kind: WebDavLibraryFailureKind.authentication,
         path: path,
       );
}

class WebDavTransientException extends WebDavLibraryException {
  const WebDavTransientException(String path, {super.statusCode, super.cause})
    : super(
        'Temporary WebDAV failure for $path',
        kind: WebDavLibraryFailureKind.transient,
        path: path,
      );
}

class WebDavUnsupportedException extends WebDavLibraryException {
  const WebDavUnsupportedException(
    String path, {
    super.statusCode,
    String? message,
    super.cause,
  }) : super(
         message ?? 'The WebDAV server does not support safe writes for $path',
         kind: WebDavLibraryFailureKind.unsupported,
         path: path,
       );
}

class WebDavTextFile {
  const WebDavTextFile({required this.content, this.eTag, this.modifiedAt});

  final String content;
  final String? eTag;
  final int? modifiedAt;
}

class WebDavWriteResult {
  const WebDavWriteResult({this.eTag, this.modifiedAt});

  final String? eTag;
  final int? modifiedAt;
}

class WebDavLibraryConfig {
  WebDavLibraryConfig({
    required String url,
    required String user,
    required String pass,
    required String remotePath,
    this.remoteLibrary,
    this.remoteStore,
    this.legacyAnchor,
    this.legacyCacheKey,
  }) : endpoint = WebDavEndpoint(url: url, user: user, password: pass),
       remotePath = normalizeWebDavDirectoryPath(
         remotePath,
         fallback: '/venera_comics/',
       );

  final WebDavEndpoint endpoint;
  final String remotePath;
  final RemoteLibrary? remoteLibrary;
  final RemoteFileStore? remoteStore;
  final String? legacyAnchor;
  final String? legacyCacheKey;

  String get url => endpoint.url;

  String get user => endpoint.user;

  String get pass => endpoint.password;

  bool get isValid => endpoint.isValid || remoteStore != null;

  List<String> get directories => remoteLibrary?.directories ?? [remotePath];

  Map<String, String> get authHeaders => endpoint.authHeaders;

  String get cacheKey =>
      legacyCacheKey ??
      (remoteLibrary == null
          ? jsonEncode([url, user, remotePath])
          : 'remote-library:${remoteLibrary!.id}');

  String get archiveAccountKey => remoteStore != null
      ? 'remote-account:${remoteStore!.account.id}'
      : 'webdav-account:${sha256.convert(utf8.encode(jsonEncode([url, user])))}';

  String get libraryId {
    if (remoteLibrary != null) return remoteLibrary!.id;
    final identity = jsonEncode([url, user.trim(), remotePath]);
    return 'webdav:${sha256.convert(utf8.encode(identity))}';
  }

  String get configuredSourceKey =>
      remoteLibrary?.sourceKey ?? WebDavLibrarySource.sourceKey;

  factory WebDavLibraryConfig.forRemoteLibrary(
    RemoteLibrary library,
    RemoteFileStore store, {
    required String root,
    String? legacyAnchor,
    String? legacyCacheKey,
  }) => WebDavLibraryConfig(
    url: '',
    user: '',
    pass: '',
    remotePath: root,
    remoteLibrary: library,
    remoteStore: store,
    legacyAnchor: legacyAnchor,
    legacyCacheKey: legacyCacheKey,
  );

  String get connectionKey => jsonEncode([url, user, pass, remotePath]);

  static WebDavLibraryConfig fromSettings() {
    final current = Zone.current[_webDavLibraryContextKey];
    if (current is _WebDavLibraryContext) return current.config;
    final config = appdata.settings['webdavComicLibrary'];
    final path = appdata.settings['webdavComicLibraryPath'];
    try {
      if (config is List &&
          config.length == 3 &&
          config.every((value) => value is String)) {
        final values = config.cast<String>();
        return WebDavLibraryConfig(
          url: values[0],
          user: values[1],
          pass: values[2],
          remotePath: path is String ? path : '/venera_comics/',
        );
      }
      return WebDavLibraryConfig(
        url: '',
        user: '',
        pass: '',
        remotePath: path is String ? path : '/venera_comics/',
      );
    } on FormatException {
      return WebDavLibraryConfig(
        url: '',
        user: '',
        pass: '',
        remotePath: '/venera_comics/',
      );
    }
  }

  static Future<void> saveToSettings(WebDavLibraryConfig config) async {
    final previous = fromSettings();
    if (!config.isValid && config.user.isEmpty && config.pass.isEmpty) {
      appdata.settings['webdavComicLibrary'] = [];
    } else {
      appdata.settings['webdavComicLibrary'] = [
        config.url,
        config.user,
        config.pass,
      ];
    }
    appdata.settings['webdavComicLibraryPath'] = config.remotePath;
    await appdata.saveData(false);
    if (previous.connectionKey != config.connectionKey) {
      WebDavLibrarySource.onConfigurationChanged(previous);
    }
  }

  String childDirectoryPath(String name) {
    if (name.isEmpty) return legacyAnchor ?? remotePath;
    if (name.startsWith('/')) {
      return normalizeWebDavDirectoryPath(name, fallback: '/');
    }
    if (legacyAnchor != null) {
      return childDirectoryPathFrom(legacyAnchor!, name);
    }
    return childDirectoryPathFrom(remotePath, name);
  }

  String childFilePath(String parent, String name) {
    return joinWebDavFilePath(parent, name);
  }

  String childDirectoryPathFrom(String parent, String name) {
    return joinWebDavDirectoryPath(parent, name);
  }

  String fileUrl(String remoteFilePath) =>
      endpoint.fileUrl(WebDavLibrarySource._remapLegacyPath(this, remoteFilePath));
}

class WebDavLibraryEntry {
  const WebDavLibraryEntry({
    required this.name,
    required this.isDirectory,
    this.eTag,
    this.modifiedAt,
    this.size,
  });

  final String name;
  final bool isDirectory;
  final String? eTag;
  final int? modifiedAt;
  final int? size;
}

abstract class WebDavLibraryOps {
  Future<void> test(WebDavLibraryConfig config);

  Future<List<WebDavLibraryEntry>> readDir(
    WebDavLibraryConfig config,
    String remotePath,
  );

  Future<WebDavTextFile> readText(
    WebDavLibraryConfig config,
    String remotePath,
  );

  Future<WebDavWriteResult> writeText(
    WebDavLibraryConfig config,
    String remotePath,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  });
}

class _WebDavLibraryOps implements WebDavLibraryOps {
  final _clients = <String, Client>{};

  Client _client(WebDavLibraryConfig config) {
    return _clients.putIfAbsent(
      config.connectionKey,
      config.endpoint.createClient,
    );
  }

  @override
  Future<void> test(WebDavLibraryConfig config) async {
    await _client(config).readDir(config.remotePath);
  }

  @override
  Future<List<WebDavLibraryEntry>> readDir(
    WebDavLibraryConfig config,
    String remotePath,
  ) async {
    final entries = await _client(config).readDir(remotePath);
    return entries
        .where((entry) => entry.name != null)
        .map(
          (entry) => WebDavLibraryEntry(
            name: entry.name!,
            isDirectory: entry.isDir == true,
            eTag: entry.eTag?.isEmpty == true ? null : entry.eTag,
            modifiedAt: entry.mTime?.millisecondsSinceEpoch,
            size: entry.size,
          ),
        )
        .toList();
  }

  @override
  Future<WebDavTextFile> readText(
    WebDavLibraryConfig config,
    String remotePath,
  ) async {
    final client = _client(config);
    try {
      final response = await client.c.req<List<int>>(
        client,
        'GET',
        remotePath,
        optionsHandler: (options) => options.responseType = ResponseType.bytes,
      );
      _throwForStatus(response.statusCode, remotePath);
      return WebDavTextFile(
        content: utf8.decode(response.data ?? const [], allowMalformed: false),
        eTag: _header(response.headers.map, 'etag'),
        modifiedAt: _modifiedAt(response.headers.map),
      );
    } on DioException catch (error) {
      throw _classifyDioError(error, remotePath);
    }
  }

  @override
  Future<WebDavWriteResult> writeText(
    WebDavLibraryConfig config,
    String remotePath,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  }) async {
    if (createOnly && (ifMatch != null || ifUnmodifiedSince != null)) {
      throw ArgumentError(
        'createOnly cannot be combined with update preconditions',
      );
    }
    final client = _client(config);
    try {
      final response = await client.c.req<Object?>(
        client,
        'PUT',
        remotePath,
        data: Uint8List.fromList(utf8.encode(content)),
        optionsHandler: (options) {
          options.headers ??= {};
          options.headers!['content-type'] = 'application/json; charset=utf-8';
          if (createOnly) {
            options.headers!['if-none-match'] = '*';
          } else if (ifMatch != null) {
            options.headers!['if-match'] = ifMatch;
          } else if (ifUnmodifiedSince != null) {
            options.headers!['if-unmodified-since'] = HttpDate.format(
              DateTime.fromMillisecondsSinceEpoch(
                ifUnmodifiedSince,
                isUtc: true,
              ),
            );
          }
        },
      );
      _throwForStatus(response.statusCode, remotePath);
      return WebDavWriteResult(
        eTag: _header(response.headers.map, 'etag'),
        modifiedAt: _modifiedAt(response.headers.map),
      );
    } on DioException catch (error) {
      throw _classifyDioError(error, remotePath);
    }
  }

  static String? _header(Map<String, List<String>> headers, String name) {
    final values = headers[name];
    if (values == null || values.isEmpty || values.first.trim().isEmpty) {
      return null;
    }
    return values.first;
  }

  static int? _modifiedAt(Map<String, List<String>> headers) {
    final value = _header(headers, 'last-modified');
    if (value == null) return null;
    try {
      return HttpDate.parse(value).millisecondsSinceEpoch;
    } catch (_) {
      return null;
    }
  }

  static void _throwForStatus(int? statusCode, String path) {
    if (statusCode != null && statusCode >= 200 && statusCode < 300) return;
    if (statusCode == 412) throw WebDavPreconditionFailedException(path);
    if (statusCode == 401 || statusCode == 403) {
      throw WebDavAuthenticationException(path, statusCode: statusCode!);
    }
    if (statusCode == 405 || statusCode == 501) {
      throw WebDavUnsupportedException(path, statusCode: statusCode);
    }
    if (statusCode == null ||
        statusCode == 408 ||
        statusCode == 425 ||
        statusCode == 429 ||
        statusCode >= 500) {
      throw WebDavTransientException(path, statusCode: statusCode);
    }
    throw WebDavLibraryException(
      'WebDAV request failed with HTTP $statusCode for $path',
      kind: WebDavLibraryFailureKind.other,
      statusCode: statusCode,
      path: path,
    );
  }

  static WebDavLibraryException _classifyDioError(
    DioException error,
    String path,
  ) {
    final status = error.response?.statusCode;
    if (status == 412) return WebDavPreconditionFailedException(path);
    if (status == 401 || status == 403) {
      return WebDavAuthenticationException(
        path,
        statusCode: status!,
        cause: error,
      );
    }
    if (status == 405 || status == 501) {
      return WebDavUnsupportedException(path, statusCode: status, cause: error);
    }
    if (status == null ||
        status == 408 ||
        status == 425 ||
        status == 429 ||
        status >= 500) {
      return WebDavTransientException(path, statusCode: status, cause: error);
    }
    return WebDavLibraryException(
      'WebDAV request failed with HTTP $status for $path',
      kind: WebDavLibraryFailureKind.other,
      statusCode: status,
      path: path,
      cause: error,
    );
  }
}

class _RemoteFileStoreLibraryOps implements WebDavLibraryOps {
  const _RemoteFileStoreLibraryOps();

  RemoteFileStore _store(WebDavLibraryConfig config) {
    final store = config.remoteStore;
    if (store == null) throw StateError('Remote library store is unavailable');
    return store;
  }

  @override
  Future<void> test(WebDavLibraryConfig config) => _store(config).test();

  @override
  Future<List<WebDavLibraryEntry>> readDir(
    WebDavLibraryConfig config,
    String remotePath,
  ) async => (await _store(config).list(remotePath))
      .map(
        (entry) => WebDavLibraryEntry(
          name: entry.name,
          isDirectory: entry.isDirectory,
          eTag: entry.eTag,
          modifiedAt: entry.modifiedAt,
          size: entry.size,
        ),
      )
      .toList();

  @override
  Future<WebDavTextFile> readText(
    WebDavLibraryConfig config,
    String remotePath,
  ) async {
    final file = await _store(config).readText(remotePath);
    return WebDavTextFile(
      content: file.content,
      eTag: file.eTag,
      modifiedAt: file.modifiedAt,
    );
  }

  @override
  Future<WebDavWriteResult> writeText(
    WebDavLibraryConfig config,
    String remotePath,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  }) async {
    final isWebDav = _store(config).account.backend == StorageBackend.webdav;
    final result = await _store(config).writeText(
      remotePath,
      content,
      createOnly: isWebDav && createOnly,
      ifMatch: isWebDav ? ifMatch : null,
      ifUnmodifiedSince: isWebDav ? ifUnmodifiedSince : null,
    );
    return WebDavWriteResult(eTag: result.eTag, modifiedAt: result.modifiedAt);
  }
}

enum WebDavMetadataScrapeResult { matched, noMatch, notNeeded }

enum WebDavMetadataPendingFailure {
  none,
  authentication,
  transient,
  unsupported,
  conflict,
  rejected,
  invalidMetadata,
  other,
}

class WebDavMetadataPendingStatus {
  const WebDavMetadataPendingStatus({
    required this.libraryId,
    required this.comicId,
    required this.subjectId,
    required this.attempts,
    required this.lastAttemptAt,
    required this.nextRetryAt,
    required this.failure,
    required this.errorMessage,
  });

  final String libraryId;
  final String comicId;
  final int? subjectId;
  final int attempts;
  final int? lastAttemptAt;
  final int? nextRetryAt;
  final WebDavMetadataPendingFailure failure;
  final String? errorMessage;
}

class WebDavMetadataWriteRejectedException implements Exception {
  const WebDavMetadataWriteRejectedException();

  @override
  String toString() => 'The WebDAV metadata write is no longer current';
}

class WebDavLibrarySyncStatus {
  const WebDavLibrarySyncStatus({
    required this.isSyncing,
    required this.lastSuccessfulSync,
    this.processed = 0,
    this.total = 0,
    this.failed = 0,
    this.errorMessage,
  });

  final bool isSyncing;
  final int lastSuccessfulSync;
  final int processed;
  final int total;
  final int failed;
  final String? errorMessage;

  String get formattedLastSuccessfulSync {
    if (lastSuccessfulSync <= 0) return '';
    final time = DateTime.fromMillisecondsSinceEpoch(lastSuccessfulSync);
    String twoDigits(int value) => value.toString().padLeft(2, '0');
    return '${time.year}-${twoDigits(time.month)}-${twoDigits(time.day)} '
        '${twoDigits(time.hour)}:${twoDigits(time.minute)}';
  }
}

class _WebDavLibrarySyncRun {
  const _WebDavLibrarySyncRun({
    required this.configurationIdentity,
    required this.generation,
    required this.indexReady,
    required this.complete,
  });

  final String configurationIdentity;
  final int generation;
  final Future<Res<bool>> indexReady;
  final Future<Res<bool>> complete;
}

class _WebDavSynchronizationObsoleteException implements Exception {
  const _WebDavSynchronizationObsoleteException();
}

class _WebDavLibraryEngineState {
  final snapshotCache = <String, _WebDavComicSnapshot>{};
  final snapshotInFlight = <String, Future<_WebDavComicSnapshot>>{};
  final snapshotContexts = <String, RemoteReadContext>{};
  final archiveReaders = <String, RemoteRangeReader>{};
  final archiveTokens = <CancelToken>{};
  final workVolumeLoads =
      <
        String,
        ({RemoteReadContext context, Future<RemoteArchiveComic> future})
      >{};
  final contentVersion = ValueNotifier<int>(0);
  final syncStatus = ValueNotifier<WebDavLibrarySyncStatus>(
    const WebDavLibrarySyncStatus(isSyncing: false, lastSuccessfulSync: 0),
  );
  final metadataPendingVersion = ValueNotifier<int>(0);
  _WebDavLibrarySyncRun? syncRun;
  int syncGeneration = 0;
  Timer? autoSyncTimer;
  Timer? metadataRetryTimer;
  final metadataWriteTails = <String, Future<void>>{};
  int metadataPayloadSequence = 0;
  bool disposed = false;
}

class WebDavLibrarySource {
  const WebDavLibrarySource._();

  static const sourceKey = 'webdav_library';

  /// Whether [key] names a cloud library source. Their page lists come from the
  /// archive index. PDF page counts can require several successive range
  /// requests, so allow longer than for a small JSON response.
  static bool isCloudLibrarySourceKey(String? key) =>
      key != null && (key == sourceKey || key.startsWith('remote_library_'));

  /// Live folder mode is the default.  The indexed scanner is kept behind an
  /// internal switch so an existing library can still be diagnosed or rolled
  /// back without changing the user-facing library configuration.
  @visibleForTesting
  static bool? liveModeOverride;
  static bool get _localFolder =>
      (Zone.current[_webDavLibraryContextKey] as _WebDavLibraryContext?)
          ?.config.remoteStore is LocalFolderStore;

  static bool get isLiveMode => _localFolder ||
      (liveModeOverride ?? appdata.settings['webdavComicLibraryIndexedMode'] != true);
  static String get _activeSourceKey =>
      (Zone.current[_webDavLibraryContextKey] as _WebDavLibraryContext?)
          ?.config
          .configuredSourceKey ??
      sourceKey;
  static String get activeSourceKey => _activeSourceKey;
  static const explorePageTitle = 'WebDAV Library';
  static const pageSize = 20;
  static const _dirListingFreshMs = 10 * 60 * 1000;
  static const _coverKeyPrefix = 'webdav-cover:';

  /// Encoded cover and archive keys are resolved by the thumbnail loader.
  /// They are not relative file names, even when they contain no slash.
  static bool isEncodedImageKey(String key) =>
      key.startsWith(_coverKeyPrefix) ||
      key.startsWith(remoteArchiveImagePrefix) ||
      key.startsWith(remoteComicWorkImagePrefix);

  static const rootChapterId = '__root__';
  static const rootChapterTitle = 'Images';
  static const _metadataFileName = 'metadata.json';
  static const _metadataChapterPrefix = '__cbz_range_';
  static const _maxDiscoveryDepth = 8;
  static const _maxDiscoveryDirectories = 2000;
  /// 两次目录读取之间的最小间隔（毫秒）。云盘（尤其是 115 / 夸克这类转存后端）
  /// 对密集请求非常敏感，扫描过快会直接触发风控，因此这里做串行 + 固定间隔。
  static const int scanIntervalMilliseconds = 260;
  static DateTime? _lastDirectoryReadAt;
  static Future<void> _directoryReadChain = Future<void>.value();
  @visibleForTesting
  static int? discoveryDirectoryLimitOverride;
  @visibleForTesting
  static int Function() metadataNowProvider = () =>
      DateTime.now().millisecondsSinceEpoch;
  static const _maxMetadataMergeAttempts = 3;
  static const _maxMetadataRetryAttempts = 4;
  static const _defaultScraperVersion = '2';
  static const _metadataPendingKey = 'webdavMetadataPending';
  static String get _metadataPendingStorageKey {
    final config = WebDavLibraryConfig.fromSettings();
    return config.configuredSourceKey == sourceKey
        ? _metadataPendingKey
        : '$_metadataPendingKey:${config.libraryId}';
  }

  static const _autoSyncCheckInterval = Duration(minutes: 15);

  static final _legacyState = _WebDavLibraryEngineState();
  static _WebDavLibraryEngineState get _state =>
      (Zone.current[_webDavLibraryContextKey] as _WebDavLibraryContext?)
          ?.state ??
      _legacyState;
  static bool get _isEngineContext =>
      Zone.current[_webDavLibraryContextKey] is _WebDavLibraryContext;
  static Map<String, _WebDavComicSnapshot> get _snapshotCache =>
      _state.snapshotCache;
  static Map<String, Future<_WebDavComicSnapshot>> get _snapshotInFlight =>
      _state.snapshotInFlight;
  static ValueNotifier<int> get contentVersion => _state.contentVersion;
  static ValueNotifier<WebDavLibrarySyncStatus> get syncStatus =>
      _state.syncStatus;
  static ValueNotifier<int> get metadataPendingVersion =>
      _state.metadataPendingVersion;
  static final _cache = WebDavLibraryCache.instance;
  static final _dirListings = <String, _WebDavDirListing>{};
  // Browsing another folder or preparing its covers should not force a
  // full re-sort on the next page. A refresh replaces the listing object.
  static final _sortedFolders = <(String, _WebDavDirListing), List<Comic>>{};
  static final _dirListingInFlight =
      <String, Future<List<WebDavLibraryEntry>>>{};
  static final _dirReadLimiter = _AsyncLimiter(4);
  static final _coverCache = <(String, String), _WebDavResolvedCover>{};
  static final _coverInFlight = <(String, String), Future<String?>>{};
  static final _coverLimiter = _AsyncLimiter(2);
  @visibleForTesting
  static bool coverPrefetchEnabled = true;
  static final _archiveAccounts =
      <String, ({RemoteReadScheduler scheduler, RemoteRangeCache cache})>{};
  @visibleForTesting
  static RemoteReadScheduler Function()? archiveSchedulerFactory;

  static ({RemoteReadScheduler scheduler, RemoteRangeCache cache})
  _archiveAccount(WebDavLibraryConfig config) => _archiveAccounts.putIfAbsent(
    config.archiveAccountKey,
    () => (
      scheduler: archiveSchedulerFactory?.call() ?? RemoteReadScheduler(),
      cache: RemoteRangeCache(),
    ),
  );
  static WebDavLibraryOps _ops = _WebDavLibraryOps();
  static WebDavLibraryOps get _activeOps =>
      (Zone.current[_webDavLibraryContextKey] as _WebDavLibraryContext?)?.ops ??
      _ops;
  static _WebDavLibrarySyncRun? get _syncRun => _state.syncRun;
  static set _syncRun(_WebDavLibrarySyncRun? value) => _state.syncRun = value;
  static int get _syncGeneration => _state.syncGeneration;
  static set _syncGeneration(int value) => _state.syncGeneration = value;
  static Timer? get _autoSyncTimer => _state.autoSyncTimer;
  static set _autoSyncTimer(Timer? value) => _state.autoSyncTimer = value;
  static Timer? get _metadataRetryTimer => _state.metadataRetryTimer;
  static set _metadataRetryTimer(Timer? value) =>
      _state.metadataRetryTimer = value;
  static Map<String, Future<void>> get _metadataWriteTails =>
      _state.metadataWriteTails;
  static WebDavLibraryMetadataScraper? _metadataScraper;
  static bool Function()? _metadataScrapingEnabled;
  static String _metadataScraperVersion = _defaultScraperVersion;
  static WebDavLibraryMetadataWriteGuard? _metadataWriteGuard;
  static WebDavLibraryMetadataSubjectHandler? _metadataSubjectHandler;
  static int get _metadataPayloadSequence => _state.metadataPayloadSequence;
  static set _metadataPayloadSequence(int value) =>
      _state.metadataPayloadSequence = value;

  static String get currentLibraryId =>
      WebDavLibraryConfig.fromSettings().libraryId;

  static List<WebDavMetadataPendingStatus> get metadataPendingStatuses =>
      _pendingMetadataWrites()
          .map((pending) => pending.status)
          .toList(growable: false);

  static void configureMetadataScraper(
    WebDavLibraryMetadataScraper? scraper, {
    bool Function()? isEnabled,
    String scraperVersion = _defaultScraperVersion,
  }) {
    _metadataScraper = scraper;
    _metadataScrapingEnabled = isEnabled;
    _metadataScraperVersion = scraperVersion.trim().isEmpty
        ? _defaultScraperVersion
        : scraperVersion.trim();
  }

  static void configureMetadataSubjectHandler(
    WebDavLibraryMetadataSubjectHandler? handler,
  ) {
    _metadataSubjectHandler = handler;
  }

  static void _notifyMetadataSubject(
    WebDavLibraryConfig config,
    String comicId,
    int? subjectId,
  ) {
    final handler = _metadataSubjectHandler;
    if (handler == null ||
        subjectId == null ||
        subjectId <= 0 ||
        _state.disposed) {
      return;
    }
    unawaited(
      Future.sync(
        () => handler(
          scopeId: config.libraryId,
          sourceKey: _activeSourceKey,
          comicId: comicId,
          subjectId: subjectId,
        ),
      ).catchError((Object error, StackTrace stackTrace) {
        Log.error('WebDAV metadata binding', error, stackTrace);
      }),
    );
  }

  static void configureMetadataWriteGuard(
    WebDavLibraryMetadataWriteGuard? guard,
  ) {
    _metadataWriteGuard = guard;
  }

  static bool get _canScrapeMetadata =>
      !_localFolder &&
      _metadataScraper != null &&
      (_metadataScrapingEnabled == null || _metadataScrapingEnabled!());

  static WebDavLibraryOps get ops => _ops;

  static set ops(WebDavLibraryOps value) {
    _ops = value;
    _clearMemoryCaches();
  }

  static void resetOps() {
    _ops = _WebDavLibraryOps();
    _clearMemoryCaches();
  }

  static void _clearMemoryCaches() {
    for (final token in _state.archiveTokens.toList()) {
      token.cancel('Remote library closed');
    }
    _state.archiveTokens.clear();
    _state.archiveReaders.clear();
    _snapshotCache.clear();
    _snapshotInFlight.clear();
    _state.snapshotContexts.clear();
    _state.workVolumeLoads.clear();
    _sortedFolders.clear();
    _dirListings.clear();
    _coverCache.clear();
  }

  static void _invalidateSynchronization() {
    _syncGeneration++;
    _syncRun = null;
  }

  static void _resetSyncStatusForCurrentConfiguration() {
    final config = WebDavLibraryConfig.fromSettings();
    syncStatus.value = WebDavLibrarySyncStatus(
      isSyncing: false,
      lastSuccessfulSync: config.isValid
          ? _cache.lastSuccessfulSync(config.cacheKey)
          : 0,
    );
  }

  static void onConfigurationChanged(WebDavLibraryConfig previous) {
    _invalidateSynchronization();
    _metadataRetryTimer?.cancel();
    _metadataRetryTimer = null;
    _clearMemoryCaches();
    _ops = _WebDavLibraryOps();
    _resetSyncStatusForCurrentConfiguration();
    final current = WebDavLibraryConfig.fromSettings();
    if (previous.isValid && previous.cacheKey != current.cacheKey) {
      _cache.clear(previous.cacheKey);
    }
    contentVersion.value++;
    initializeMetadataRetry();
  }

  static void onSettingsImported() {
    _invalidateSynchronization();
    _metadataRetryTimer?.cancel();
    _metadataRetryTimer = null;
    _clearMemoryCaches();
    _ops = _WebDavLibraryOps();
    _resetSyncStatusForCurrentConfiguration();
    contentVersion.value++;
    initializeMetadataRetry();
  }

  static void initializeAutoSync() {
    updateSyncStatusFromCache();
    if (isLiveMode) return;
    _autoSyncTimer ??= Timer.periodic(
      _autoSyncCheckInterval,
      (_) => checkForAutomaticSync(),
    );
    checkForAutomaticSync();
  }

  static void updateSyncStatusFromCache() {
    if (syncStatus.value.isSyncing) return;
    final config = WebDavLibraryConfig.fromSettings();
    if (!config.isValid) return;
    final lastSync = _cache.lastSuccessfulSync(config.cacheKey);
    if (syncStatus.value.lastSuccessfulSync == lastSync) return;
    syncStatus.value = WebDavLibrarySyncStatus(
      isSyncing: false,
      lastSuccessfulSync: lastSync,
    );
  }

  static void checkForAutomaticSync() {
    updateSyncStatusFromCache();
    if (isLiveMode) return;
    final config = WebDavLibraryConfig.fromSettings();
    if (!config.isValid ||
        appdata.settings['webdavComicLibraryAutoSync'] != true) {
      return;
    }
    final interval =
        (appdata.settings['webdavComicLibrarySyncIntervalMinutes'] as num?)
            ?.round() ??
        360;
    final lastSync = _cache.lastSuccessfulSync(config.cacheKey);
    final elapsed = DateTime.now().millisecondsSinceEpoch - lastSync;
    if (lastSync == 0 ||
        elapsed >= Duration(minutes: interval).inMilliseconds) {
      unawaited(synchronize());
    }
  }

  @visibleForTesting
  static void resetCacheForTesting() {
    _syncRun = null;
    _syncGeneration++;
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
    _metadataRetryTimer?.cancel();
    _metadataRetryTimer = null;
    _metadataWriteTails.clear();
    _metadataPayloadSequence = 0;
    _metadataWriteGuard = null;
    discoveryDirectoryLimitOverride = null;
    metadataNowProvider = () => DateTime.now().millisecondsSinceEpoch;
    _clearMemoryCaches();
    _archiveAccounts.clear();
    _cache.resetForTesting();
    appdata.implicitData.remove(_metadataPendingKey);
    metadataPendingVersion.value++;
    syncStatus.value = const WebDavLibrarySyncStatus(
      isSyncing: false,
      lastSuccessfulSync: 0,
    );
    contentVersion.value++;
  }

  static ComicSource create() {
    return ComicSource(
      'WebDAV Library',
      _activeSourceKey,
      null,
      null,
      null,
      null,
      [
        ExplorePageData(
          explorePageTitle,
          ExplorePageType.multiPageComicList,
          loadComics,
          null,
          null,
          null,
          changeListenable: contentVersion,
          onRefresh: () async {
            await synchronize(force: true);
          },
        ),
      ],
      null,
      null,
      loadComicInfo,
      null,
      loadComicPages,
      getImageLoadingConfig,
      getThumbnailLoadingConfig,
      '',
      '',
      '',
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      false,
      false,
      null,
      null,
    );
  }

  static Future<Res<bool>> testConnection(WebDavLibraryConfig config) async {
    if (!config.isValid) {
      return const Res.error('Invalid WebDAV comic library configuration');
    }
    try {
      await _activeOps.test(config);
      return const Res(true);
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  static final _rootSyncAttempts = <String>{};

  static Future<Res<List<Comic>>> loadComics(int page) =>
      _loadComics(page, null);

  /// 列出某个漫画库中指定目录下的漫画。
  ///
  /// 主页把库里配置的每个文件夹单独列出来，点进去显示的就是这里的数据；
  /// [roots] 为空时使用库里配置的全部目录（发现页的行为）。
  static Future<Res<List<Comic>>> loadComicsInRoot(String root, int page) =>
      _loadComics(page, [root]);

  /// Resolve a neighbour in the same order and with the same root mapping
  /// as the library grid. Do not enumerate chapters or decode other covers.
  static Future<Comic?> nextComic(String source, String id) {
    final engine = WebDavLibraryEngines.find(source);
    if (engine != null) return engine.nextComic(id);
    if (source != sourceKey) return Future.value();
    return _after(id, (page) => _loadComics(page, null));
  }

  static Future<Comic?> _after(
    String id,
    Future<Res<List<Comic>>> Function(int) load,
  ) async {
    var found = false;
    for (var page = 1; ; page++) {
      final result = await load(page);
      for (final comic in result.data) {
        if (found && comic.id != id) return comic;
        if (comic.id == id) found = true;
      }
      if (result.data.isEmpty || page >= (result.subData as int? ?? 1)) break;
    }
    if (!found) throw StateError('Comic not found in library');
    return null;
  }

  static Future<Res<List<Comic>>> _loadComics(
    int page,
    List<String>? roots, {
    bool recheckEmpty = false,
  }) async {
    final config = WebDavLibraryConfig.fromSettings();
    if (!config.isValid) {
      return const Res.error('Invalid WebDAV comic library configuration');
    }
    try {
      if (page < 1) return const Res([], subData: 1);
      if (isLiveMode) {
        return await _loadLiveComics(config, page, roots,
            recheckEmpty: recheckEmpty && page == 1);
      }
      final indexResult = await _ensureIndex(config);
      if (indexResult.error) {
        return Res.error(indexResult.errorMessage!);
      }
      final effectiveRoots = roots ?? config.remoteLibrary?.directories;
      var count = _cache.count(config.cacheKey, roots: effectiveRoots);
      if (count == 0 && roots != null && page <= 1) {
        // 目录索引里还没有这个文件夹的内容（之前只同步过其它目录），
        // 补一次同步再读，避免主页的文件夹入口点进去是空的。
        final attemptKey = '${config.cacheKey}|${roots.join(',')}';
        if (_rootSyncAttempts.add(attemptKey)) {
          final syncResult = await synchronize();
          if (syncResult.error) {
            return Res.error(syncResult.errorMessage!);
          }
          count = _cache.count(config.cacheKey, roots: effectiveRoots);
        }
      }
      final maxPage = count == 0 ? 1 : (count + pageSize - 1) ~/ pageSize;
      if (page > maxPage) return Res([], subData: maxPage);
      final comics = _cache
          .page(
            config.cacheKey,
            page: page,
            pageSize: pageSize,
            roots: effectiveRoots,
            includeSnapshot: false,
          )
          .map(
            (comic) => Comic(
              comic.title,
              comic.cover,
              comic.id,
              null,
              comic.tags,
              '',
              _activeSourceKey,
              null,
              null,
            ),
          )
          .toList();
      if (!_isEngineContext) checkForAutomaticSync();
      return LibraryComicPage(comics, maxPage, count);
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  /// Live mode lists only the configured folder's direct children.  A child
  /// directory is shown as one comic; when it contains several archives the
  /// details page aggregates them into volumes without touching the full
  /// library index.
  static Future<Res<List<Comic>>> _loadLiveComics(
    WebDavLibraryConfig config,
    int page,
    List<String>? roots, {
    required bool recheckEmpty,
  }) async {
    final effectiveRoots = roots ?? config.directories;
    final byId = <String, Comic>{};
    final rootById = <String, String>{};
    _WebDavDirListing? singleListing;
    Object? firstError;
    var succeeded = 0;
    for (final root in effectiveRoots) {
      try {
        final entries = await _readDirCached(config, root,
            recheckEmpty: recheckEmpty);
        succeeded++;
        if (effectiveRoots.length == 1) {
          final listing = _dirListings[_dirListingKey(config, root)];
          if (listing != null && identical(listing.entries, entries)) {
            singleListing = listing;
            final key = (_activeSourceKey, listing);
            final previous = _sortedFolders.remove(key);
            if (previous != null) {
              _sortedFolders[key] = previous;
              return _livePage(config, previous, page, (_) => root);
            }
          }
        }
        for (final entry in _liveListingEntries(entries)) {
          final path = entry.isDirectory
              ? config.childDirectoryPathFrom(root, entry.name)
              : config.childFilePath(root, entry.name);
          final id = _stableComicPath(config, path);
          final store = config.remoteStore;
          final title = entry.isDirectory
              ? store is LocalFolderStore ? store.displayName(entry.name) : entry.name
              : comicFileStem(entry.name);
          final cover = _virtualCoverKey(
            entry.isDirectory ? 'dir' : 'archive',
            path,
          );
          byId[id] = Comic(
            title,
            cover,
            id,
            null,
            const [],
            '',
            _activeSourceKey,
            null,
            null,
          );
          rootById[id] = root;
        }
        _cache.markRootSuccess(config.cacheKey, root, DateTime.now().millisecondsSinceEpoch);
      } catch (error) {
        firstError ??= error;
        _cache.markRootFailure(config.cacheKey, root, error.toString());
        Log.warning('WebDAV Library', 'Failed to list live folder $root: $error');
      }
    }
    if (succeeded == 0 && firstError != null) {
      return Res.error(firstError.toString());
    }
    final comics = byId.values.toList()
      ..sort((a, b) {
        final byTitle = compareComicFileNames(a.title, b.title);
        return byTitle != 0 ? byTitle : compareComicFileNames(a.id, b.id);
      });
    if (singleListing != null) {
      _sortedFolders[(_activeSourceKey, singleListing)] = comics;
      if (_sortedFolders.length > 3) {
        _sortedFolders.remove(_sortedFolders.keys.first);
      }
    }
    return _livePage(config, comics, page, (id) => rootById[id]!);
  }

  static Res<List<Comic>> _livePage(
    WebDavLibraryConfig config,
    List<Comic> comics,
    int page,
    String Function(String) rootFor,
  ) {
    final maxPage = comics.isEmpty
        ? 1
        : (comics.length + pageSize - 1) ~/ pageSize;
    if (page > maxPage) return Res([], subData: maxPage);
    final offset = (page - 1) * pageSize;
    final slice = comics.skip(offset).take(pageSize).toList(growable: false);
    if (config.remoteLibrary != null) {
      _cache.addPageMemberships(config.cacheKey, {
        for (final comic in slice) comic.id: rootFor(comic.id),
      });
    }
    return LibraryComicPage(slice, maxPage, comics.length);
  }

  static Iterable<WebDavLibraryEntry> _liveListingEntries(
    List<WebDavLibraryEntry> entries,
  ) sync* {
    // The caller sorts the combined list by title and ID. Avoid sorting the
    // same large directory twice, keeping directory/archive precedence.
    for (final entry in entries) {
      if (entry.isDirectory && !_isIgnoredEntry(entry.name)) yield entry;
    }
    yield* _archiveFiles(entries, sorted: false);
  }

  static String _dirListingKey(WebDavLibraryConfig config, String path) =>
      jsonEncode([config.cacheKey, path]);

  /// Reads a directory through the live listing cache.
  ///
  /// Within [_dirListingFreshMs] the cached answer is returned immediately.
  /// After that the cached answer is still returned while a background refresh
  /// runs, and a failed refresh falls back to the last good answer.  This is
  /// deliberately separate from the page list used by the reader: a stale page
  /// list would silently drop pages, so `loadComicPages` reads that folder
  /// fresh.
  static Future<List<WebDavLibraryEntry>> _readDirCached(
    WebDavLibraryConfig config,
    String path, {
    bool force = false,
    bool allowStale = true,
    bool backgroundRefresh = true,
    bool recheckEmpty = false,
  }) async {
    final key = _dirListingKey(config, path);
    // A transient empty response must not trap a folder on a blank page for
    // ten minutes. Only explicit opens/retries ask for a fresh directory.
    bool needsRefresh(List<WebDavLibraryEntry> entries) =>
        recheckEmpty && !entries.any((entry) => entry.isDirectory
            ? !_isIgnoredEntry(entry.name)
            : entry.size != 0 &&
                !isIgnoredComicStorageEntry(entry.name) &&
                isRemoteComicArchive(entry.name));
    final now = DateTime.now().millisecondsSinceEpoch;
    final memory = _dirListings[key];
    if (!force && memory != null) {
      if (needsRefresh(memory.entries)) {
        return _fetchDirListing(config, path, key, allowStale: false);
      }
      if (now - memory.fetchedAt <= _dirListingFreshMs) return memory.entries;
      if (backgroundRefresh) _refreshDirInBackground(config, path, key);
      if (allowStale) return memory.entries;
    }
    if (!force && config.remoteStore is! LocalFolderStore) {
      final disk = _cache.dirListing(config.cacheKey, path);
      if (disk != null) {
        final entries = _decodeDirEntries(disk.payload);
        _dirListings[key] = _WebDavDirListing(entries, disk.fetchedAt);
        if (needsRefresh(entries)) {
          return _fetchDirListing(config, path, key, allowStale: false);
        }
        if (now - disk.fetchedAt <= _dirListingFreshMs) return entries;
        if (backgroundRefresh) _refreshDirInBackground(config, path, key);
        if (allowStale) return entries;
      }
    }
    return _fetchDirListing(config, path, key, allowStale: allowStale);
  }

  static void _refreshDirInBackground(
    WebDavLibraryConfig config,
    String path,
    String key,
  ) {
    if (_dirListingInFlight.containsKey(key)) return;
    unawaited(
      _fetchDirListing(
        config,
        path,
        key,
        allowStale: true,
      ).then<void>((_) {}, onError: (_, _) {}),
    );
  }

  static Future<List<WebDavLibraryEntry>> _fetchDirListing(
    WebDavLibraryConfig config,
    String path,
    String key, {
    required bool allowStale,
  }) {
    final existing = _dirListingInFlight[key];
    if (existing != null) return existing;
    final raw = _dirReadLimiter.run(
      () => _readDirectoryWithRetry(config, path),
    );
    late final Future<List<WebDavLibraryEntry>> future;
    future = raw.then<List<WebDavLibraryEntry>>(
      (entries) {
        final fetchedAt = DateTime.now().millisecondsSinceEpoch;
        _dirListings[key] = _WebDavDirListing(entries, fetchedAt);
        // Disk listings only benefit network libraries. Local directories
        // remain in the same memory cache without encoding every page twice.
        if (config.remoteStore is! LocalFolderStore) {
          _cache.putDirListing(
            config.cacheKey,
            path,
            _encodeDirEntries(entries),
            fetchedAt,
          );
        }
        return entries;
      },
    ).catchError((Object error) async {
      final memory = _dirListings[key];
      if (allowStale && memory != null) {
        Log.warning(
          'WebDAV Library',
          'Live listing refresh failed for $path, using cache: $error',
        );
        return memory.entries;
      }
      if (config.remoteStore is LocalFolderStore) throw error;
      final disk = _cache.dirListing(config.cacheKey, path);
      if (allowStale && disk != null) {
        Log.warning(
          'WebDAV Library',
          'Live listing refresh failed for $path, using disk cache: $error',
        );
        return _decodeDirEntries(disk.payload);
      }
      throw error;
    }).whenComplete(() {
      if (identical(_dirListingInFlight[key], future)) {
        _dirListingInFlight.remove(key);
      }
    });
    _dirListingInFlight[key] = future;
    return future;
  }

  static Future<List<WebDavLibraryEntry>> _readDirectoryWithRetry(
    WebDavLibraryConfig config,
    String path,
  ) async {
    try {
      return List<WebDavLibraryEntry>.from(
        await _activeOps.readDir(config, path),
      );
    } catch (error) {
      Log.warning(
        'WebDAV Library',
        'Directory read failed on $path, retrying once: $error',
      );
      await Future<void>.delayed(const Duration(milliseconds: 600));
      return List<WebDavLibraryEntry>.from(
        await _activeOps.readDir(config, path),
      );
    }
  }

  static Future<List<WebDavLibraryEntry>> _readDirForBuild(
    WebDavLibraryConfig config,
    String path,
  ) => isLiveMode
      ? _readDirCached(config, path)
      : _activeOps.readDir(config, path);

  static String _encodeDirEntries(List<WebDavLibraryEntry> entries) =>
      jsonEncode([
        for (final entry in entries)
          [
            entry.name,
            entry.isDirectory,
            entry.eTag,
            entry.modifiedAt,
            entry.size,
          ],
      ]);

  static List<WebDavLibraryEntry> _decodeDirEntries(String payload) {
    try {
      final value = jsonDecode(payload);
      if (value is! List) return const [];
      return [
        for (final item in value)
          if (item is List && item.length >= 2)
            WebDavLibraryEntry(
              name: item[0] as String,
              isDirectory: item[1] as bool,
              eTag: item.length > 2 ? item[2] as String? : null,
              modifiedAt: item.length > 3 ? item[3] as int? : null,
              size: item.length > 4 ? item[4] as int? : null,
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  static void _clearDirListings(
    WebDavLibraryConfig config, {
    String? path,
  }) {
    _dirListings.removeWhere((key, listing) {
      try {
        final value = jsonDecode(key);
        if (value is! List || value.length < 2) return false;
        if (value[0] != config.cacheKey) return false;
        if (path != null && value[1] != path) return false;
        _sortedFolders.remove((_activeSourceKey, listing));
        return true;
      } catch (_) {
        return false;
      }
    });
    _cache.removeDirListing(config.cacheKey, path: path);
  }

  static String _virtualCoverKey(String kind, String path) =>
      '$_coverKeyPrefix${base64Url.encode(utf8.encode(jsonEncode([kind, path])))}';

  static ({String kind, String path})? _parseVirtualCoverKey(String key) {
    if (!key.startsWith(_coverKeyPrefix)) return null;
    try {
      final value = jsonDecode(
        utf8.decode(base64Url.decode(key.substring(_coverKeyPrefix.length))),
      );
      if (value is! List ||
          value.length != 2 ||
          value[0] is! String ||
          value[1] is! String) {
        return null;
      }
      return (kind: value[0] as String, path: value[1] as String);
    } catch (_) {
      return null;
    }
  }

  static Future<Res<bool>> _ensureIndex(WebDavLibraryConfig config) async {
    if (_state.disposed) {
      return const Res.error('Remote comic library is closed');
    }
    if (_cache.hasDirectoryIndex(config.cacheKey)) {
      if (!_isEngineContext) checkForAutomaticSync();
      return const Res(true);
    }
    return (await _startSynchronization(config: config).indexReady);
  }

  static Future<Res<bool>> synchronize({bool force = false}) {
    if (_state.disposed) {
      return Future.value(const Res.error('Remote comic library is closed'));
    }
    final config = WebDavLibraryConfig.fromSettings();
    if (!config.isValid) {
      return Future.value(
        const Res.error('Invalid WebDAV comic library configuration'),
      );
    }
    if (isLiveMode) return _synchronizeLive(config);
    return _startSynchronization(config: config, force: force).complete;
  }

  /// Refreshes the configured folders in live mode without building an index.
  /// Only the folder listings and snapshots for this library are discarded;
  /// other libraries keep their caches.
  static Future<Res<bool>> _synchronizeLive(WebDavLibraryConfig config) async {
    if (_state.disposed) {
      return const Res.error('Remote comic library is closed');
    }
    final previousLastSync = _cache.lastSuccessfulSync(config.cacheKey);
    syncStatus.value = WebDavLibrarySyncStatus(
      isSyncing: true,
      lastSuccessfulSync: previousLastSync,
    );
    _clearDirListings(config);
    _snapshotCache.clear();
    final cacheKey = config.cacheKey;
    _coverCache.removeWhere((key, _) => key.$1 == cacheKey);
    _cache.invalidateSnapshots(config.cacheKey);
    Res<bool>? failure;
    for (final root in config.directories) {
      try {
        await _readDirCached(
          config,
          root,
          force: true,
          allowStale: false,
          backgroundRefresh: false,
        );
        _cache.markRootSuccess(
          config.cacheKey,
          root,
          DateTime.now().millisecondsSinceEpoch,
        );
      } catch (error) {
        failure ??= Res.error(error.toString());
        _cache.markRootFailure(config.cacheKey, root, error.toString());
        Log.warning(
          'WebDAV Library',
          'Live refresh failed for $root: $error',
        );
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (failure == null) _cache.setLastSuccessfulSync(config.cacheKey, now);
    syncStatus.value = WebDavLibrarySyncStatus(
      isSyncing: false,
      lastSuccessfulSync: failure == null
          ? now
          : _cache.lastSuccessfulSync(config.cacheKey),
      errorMessage: failure?.errorMessage,
    );
    contentVersion.value++;
    return failure ?? const Res(true);
  }

  static _WebDavLibrarySyncRun _startSynchronization({
    required WebDavLibraryConfig config,
    bool force = false,
  }) {
    final configurationIdentity = _configurationIdentity(config);
    final current = _syncRun;
    if (current != null &&
        current.generation == _syncGeneration &&
        current.configurationIdentity == configurationIdentity) {
      return current;
    }

    final indexReady = Completer<Res<bool>>();
    late final _WebDavLibrarySyncRun run;
    final complete = Future<Res<bool>>.microtask(
      () => _runSynchronization(config, run, indexReady, force: force),
    );
    run = _WebDavLibrarySyncRun(
      configurationIdentity: configurationIdentity,
      generation: _syncGeneration,
      indexReady: indexReady.future,
      complete: complete,
    );
    _syncRun = run;
    unawaited(
      complete.whenComplete(() {
        if (identical(_syncRun, run)) {
          _syncRun = null;
        }
      }),
    );
    return run;
  }

  static String _configurationIdentity(WebDavLibraryConfig config) =>
      jsonEncode([config.url, config.user, config.pass, config.remotePath]);

  /// 旧版把路径锚定在 [WebDavLibraryConfig.legacyAnchor]（例如 `/venera_comics/`），
  /// 而实际挂载根是 [WebDavLibraryConfig.remotePath]（例如 `/115/画师/`）。
  /// 已落库的旧快照里存的是锚点路径，直接访问会 404，
  /// 因此读取时统一把锚点前缀换成真实根目录。
  static String _remapLegacyPath(WebDavLibraryConfig config, String path) {
    final root = config.remotePath;
    if (root.isEmpty) return path;
    if (path == root || path.startsWith(root)) return path;
    final anchor = config.legacyAnchor;
    if (anchor != null && anchor.isNotEmpty && path.startsWith(anchor)) {
      final suffix = path.substring(anchor.length);
      return root.endsWith('/') ? '$root$suffix' : '$root/$suffix';
    }
    if (!path.startsWith('/')) return path;
    // 旧配置遗留的绝对路径（例如锚点 /venera_comics/ 时代落库的快照）：
    // 它不属于当前根目录，按文件名重建到当前根目录下。
    final name = path.split('/').where((part) => part.isNotEmpty).lastOrNull;
    if (name == null || name.isEmpty) return path;
    return root.endsWith('/') ? '$root$name' : '$root/$name';
  }

  static String _archivePath(WebDavLibraryConfig config, String id) => _remapLegacyPath(
    config,
    id.startsWith('/') ? id : config.childFilePath(config.remotePath, id),
  );

  /// 快照里烘焙的是扫描当时的绝对路径。库根目录改过（或旧锚点已失效）后，
  /// 这些路径会指向不存在的目录，表现为「章节加载失败 / 没有封面」。
  /// 因此每次读快照都把归档路径改写回当前根目录。
  static _WebDavComicSnapshot _normalizeSnapshot(
    WebDavLibraryConfig config,
    _WebDavComicSnapshot snapshot,
  ) {
    final json = snapshot.toJson();
    if (!_remapArchivePaths(config, json)) return snapshot;
    return _WebDavComicSnapshot.fromJson(json);
  }

  static bool _remapArchivePaths(WebDavLibraryConfig config, Object? node) {
    var changed = false;
    if (node is Map) {
      for (final entry in node.entries.toList(growable: false)) {
        final value = entry.value;
        if (entry.key == 'path' && value is String) {
          final remapped = _remapLegacyPath(config, value);
          if (remapped != value) {
            node[entry.key] = remapped;
            changed = true;
          }
          continue;
        }
        if (_remapArchivePaths(config, value)) changed = true;
      }
    } else if (node is List) {
      for (final item in node) {
        if (_remapArchivePaths(config, item)) changed = true;
      }
    }
    return changed;
  }

  static bool _isArchiveId(String id) =>
      !id.endsWith('/') && isRemoteComicArchive(id);

  /// 供测试直接校验快照路径改写（真实快照里 archive.path 指向已失效的旧锚点）。
  @visibleForTesting
  static Map<String, dynamic> debugRemapSnapshotPaths(
    Map<String, dynamic> json, {
    required String root,
    String? anchor,
  }) {
    final config = WebDavLibraryConfig(
      url: '',
      user: '',
      pass: '',
      remotePath: root,
      legacyAnchor: anchor,
    );
    final copy = jsonDecode(jsonEncode(json)) as Map<String, dynamic>;
    _remapArchivePaths(config, copy);
    return copy;
  }

  static ({String directory, String fileName, String title}) _metadataTarget(
    WebDavLibraryConfig config,
    String id,
  ) {
    if (id.startsWith(remoteComicWorkPrefix)) {
      final location = RemoteComicWork.location(id);
      return (
        directory: location.directory,
        fileName: location.family == null
            ? _metadataFileName
            : '${location.family}.metadata.json',
        title: location.family ?? _directoryName(location.directory),
      );
    }
    if (_isArchiveId(id)) {
      final path = _archivePath(config, id);
      final slash = path.lastIndexOf('/');
      return (
        directory: path.substring(0, slash + 1),
        fileName: '${path.substring(slash + 1)}.metadata.json',
        title: comicFileStem(path),
      );
    }
    return (
      directory: config.childDirectoryPath(id),
      fileName: _metadataFileName,
      title: _directoryName(id),
    );
  }

  static String _stableComicPath(WebDavLibraryConfig config, String id) {
    if (id.startsWith(remoteComicWorkPrefix)) return id;
    if (config.remoteLibrary == null) return id;
    final fullPath = _isArchiveId(id)
        ? _archivePath(config, id)
        : id.startsWith('/')
        ? normalizeWebDavDirectoryPath(id, fallback: '/')
        : config.childDirectoryPathFrom(config.remotePath, id);
    final anchor = config.legacyAnchor;
    if (anchor == null) return fullPath;
    if (fullPath.startsWith(anchor)) {
      return fullPath.substring(anchor.length).replaceFirst(RegExp(r'/$'), '');
    }
    return fullPath;
  }

  static void _replaceRootAwareIndex(
    WebDavLibraryConfig config,
    List<WebDavLibraryRemoteDirectory> directories,
  ) {
    if (config.remoteLibrary == null) {
      _cache.replaceDirectoryIndex(config.cacheKey, directories);
      return;
    }
    _cache.replaceRootDirectoryIndex(
      config.cacheKey,
      WebDavLibraryRootIndex(
        rootPath: config.remotePath,
        directories: directories,
      ),
    );
  }

  static bool _isSynchronizationCurrent(_WebDavLibrarySyncRun run) {
    if (!identical(_syncRun, run) || run.generation != _syncGeneration) {
      return false;
    }
    final current = WebDavLibraryConfig.fromSettings();
    return current.isValid &&
        _configurationIdentity(current) == run.configurationIdentity;
  }

  static void _throwIfSynchronizationObsolete(_WebDavLibrarySyncRun run) {
    if (!_isSynchronizationCurrent(run)) {
      throw const _WebDavSynchronizationObsoleteException();
    }
  }

  static Res<bool> _completeObsoleteSynchronization(
    Completer<Res<bool>> indexReady,
  ) {
    const result = Res<bool>(true);
    if (!indexReady.isCompleted) indexReady.complete(result);
    return result;
  }

  static Future<Res<bool>> _runSynchronization(
    WebDavLibraryConfig config,
    _WebDavLibrarySyncRun run,
    Completer<Res<bool>> indexReady, {
    required bool force,
  }) async {
    final configKey = config.cacheKey;
    final previousLastSync = _cache.lastSuccessfulSync(configKey);
    final hadDirectoryIndex = _cache.hasDirectoryIndex(configKey);
    try {
      _throwIfSynchronizationObsolete(run);
      syncStatus.value = WebDavLibrarySyncStatus(
        isSyncing: true,
        lastSuccessfulSync: previousLastSync,
      );
      final rootEntries = List<WebDavLibraryEntry>.from(
        await _activeOps.readDir(config, config.remotePath),
      );
      _throwIfSynchronizationObsolete(run);
      final previous = _cache.all(configKey);
      final provisionalDirectories = _sortedDirectories(rootEntries);
      if (!hadDirectoryIndex) {
        final provisionalIndex = [
          for (var index = 0; index < provisionalDirectories.length; index++)
            WebDavLibraryRemoteDirectory(
              id: _stableComicPath(config, provisionalDirectories[index].name),
              sortIndex: index,
              eTag: provisionalDirectories[index].eTag,
              modifiedAt: provisionalDirectories[index].modifiedAt,
            ),
        ];
        _replaceRootAwareIndex(config, provisionalIndex);
      }
      _throwIfSynchronizationObsolete(run);
      if (!indexReady.isCompleted) {
        indexReady.complete(const Res(true));
      }
      contentVersion.value++;
      var discoveredCount = 0;
      var total = 0;
      var processed = 0;
      var failed = 0;
      final scrapeCheckTime = metadataNowProvider();
      final discovered = await _discoverComicDirectories(
        config,
        rootEntries: rootEntries,
        syncRun: run,
        onPreview: (comicId, cover) {
          _throwIfSynchronizationObsolete(run);
          final id = _stableComicPath(config, comicId);
          final cached = _cache.find(configKey, id);
          if (cached?.isReady == true) return;
          _cache.upsertSnapshot(
            configKey,
            WebDavLibraryCachedComic(
              id: id,
              sortIndex: cached?.sortIndex ?? discoveredCount,
              title: _directoryName(id),
              author: cached?.author ?? '',
              tags: cached?.tags ?? const [],
              cover: cover,
              snapshot: cached?.snapshot,
              remoteETag: cached?.remoteETag,
              remoteModifiedAt: cached?.remoteModifiedAt,
            ),
          );
          if (config.remoteLibrary != null) {
            _cache.addRootMembership(configKey, config.remotePath, id);
          }
          contentVersion.value++;
        },
        onDiscovered: (comic) async {
          _throwIfSynchronizationObsolete(run);
          final id = _stableComicPath(config, comic.id);
          final cached = previous[id];
          final directory = WebDavLibraryRemoteDirectory(
            id: id,
            sortIndex: cached?.sortIndex ?? discoveredCount,
            eTag: comic.eTag,
            modifiedAt: comic.modifiedAt,
          );
          discoveredCount++;
          if (comic.archiveFile != null || comic.work != null) {
            final snapshot = await _loadSnapshot(
              config,
              id,
              forceRefresh: true,
              summaryOnly: true,
              remoteDirectory: directory,
              archiveFile: comic.archiveFile,
              work: comic.work,
              rootEntries: comic.entries,
              syncRun: run,
            );
            _throwIfSynchronizationObsolete(run);
            _notifyMetadataSubject(config, id, snapshot.bangumiSubjectId);
            if (config.remoteLibrary != null) {
              _cache.addRootMembership(configKey, config.remotePath, id);
            }
            contentVersion.value++;
            return;
          }
          final shouldRefresh =
              force ||
              !hadDirectoryIndex ||
              cached == null ||
              !cached.isReady ||
              (_canScrapeMetadata &&
                  cached.shouldRetryMetadataScrape(
                    scraperVersion: _metadataScraperVersion,
                    now: scrapeCheckTime,
                  )) ||
              !cached.hasSameRemoteVersion(
                eTag: directory.eTag,
                modifiedAt: directory.modifiedAt,
              );
          if (!shouldRefresh) {
            _notifyMetadataSubject(
              config,
              id,
              cached.snapshot?['bangumiSubjectId'] as int?,
            );
            if (config.remoteLibrary != null) {
              _cache.addRootMembership(configKey, config.remotePath, id);
            }
            return;
          }
          total++;
          try {
            final snapshot = await _loadSnapshot(
              config,
              id,
              forceRefresh: true,
              summaryOnly: true,
              remoteDirectory: directory,
              rootEntries: comic.entries.isEmpty ? null : comic.entries,
              childEntries: comic.childEntries,
              syncRun: run,
            );
            _throwIfSynchronizationObsolete(run);
            _notifyMetadataSubject(config, id, snapshot.bangumiSubjectId);
            if (config.remoteLibrary != null) {
              _cache.addRootMembership(configKey, config.remotePath, id);
            }
          } on _WebDavSynchronizationObsoleteException {
            rethrow;
          } catch (e) {
            failed++;
            Log.warning('WebDAV Library', 'Failed to inspect $id: $e');
          } finally {
            processed++;
            if (_isSynchronizationCurrent(run)) {
              contentVersion.value++;
              syncStatus.value = WebDavLibrarySyncStatus(
                isSyncing: true,
                lastSuccessfulSync: previousLastSync,
                processed: processed,
                total: total,
                failed: failed,
              );
            }
          }
        },
      );
      _throwIfSynchronizationObsolete(run);
      final remoteDirectories = <WebDavLibraryRemoteDirectory>[
        for (var index = 0; index < discovered.length; index++)
          WebDavLibraryRemoteDirectory(
            id: _stableComicPath(config, discovered[index].id),
            sortIndex: index,
            eTag: discovered[index].eTag,
            modifiedAt: discovered[index].modifiedAt,
          ),
      ];
      _replaceRootAwareIndex(config, remoteDirectories);
      // The first scan inserts a provisional row per directory; drop the ones
      // the finished scan replaced with a work/archive entry so the cloud list
      // does not show empty entries that open with "No images found".
      if (config.remoteLibrary != null) {
        _cache.prunePlaceholders(configKey);
      }
      contentVersion.value++;

      _throwIfSynchronizationObsolete(run);
      final now = DateTime.now().millisecondsSinceEpoch;
      _cache.setLastSuccessfulSync(configKey, now);
      syncStatus.value = WebDavLibrarySyncStatus(
        isSyncing: false,
        lastSuccessfulSync: now,
        processed: processed,
        total: total,
        failed: failed,
      );
      contentVersion.value++;
      return const Res(true);
    } on _WebDavSynchronizationObsoleteException {
      return _completeObsoleteSynchronization(indexReady);
    } catch (e, s) {
      if (!_isSynchronizationCurrent(run)) {
        return _completeObsoleteSynchronization(indexReady);
      }
      Log.error('WebDAV Library Sync', e, s);
      final result = Res<bool>.error(e.toString());
      if (config.remoteLibrary != null) {
        _cache.markRootFailure(configKey, config.remotePath, e.toString());
      } else if (!hadDirectoryIndex) {
        if (config.remoteLibrary == null) {
          _cache.replaceDirectoryIndex(configKey, const []);
        }
      }
      if (!indexReady.isCompleted) {
        indexReady.complete(result);
      }
      syncStatus.value = WebDavLibrarySyncStatus(
        isSyncing: false,
        lastSuccessfulSync: previousLastSync,
        errorMessage: e.toString(),
      );
      return result;
    }
  }

  static Future<Res<ComicDetails>> loadComicInfo(String id) async {
    final config = WebDavLibraryConfig.fromSettings();
    if (!config.isValid) {
      return const Res.error('Invalid WebDAV comic library configuration');
    }
    try {
      final snapshot = await _loadSnapshot(config, id);
      _notifyMetadataSubject(config, id, snapshot.bangumiSubjectId);
      final archiveDisplay = snapshot.archive == null
          ? null
          : _archiveChapterDisplay(snapshot.archive!);
      return Res(
        ComicDetails.fromJson({
          'title': snapshot.title,
          'subtitle': null,
          'cover': snapshot.cover,
          'description': snapshot.description,
          'tags': snapshot.detailTags,
          'chapters':
              snapshot.work?.chapters ??
              archiveDisplay?.titles ??
              (snapshot.chapters.length == 1 &&
                      snapshot.chapters.containsKey(rootChapterId)
                  ? null
                  : snapshot.chapters),
          'chapterGroups': archiveDisplay?.groups,
          'chapterPageCounts':
              snapshot.work?.pageCounts ?? snapshot.archive?.chapterPageCounts,
          'sourceKey': _activeSourceKey,
          'comicId': id,
          'externalIds': {
            if (snapshot.bangumiSubjectId != null)
              'bangumi': snapshot.bangumiSubjectId.toString(),
          },
          'thumbnails': null,
          'recommend': null,
          'isFavorite': false,
          'subId': null,
          'likesCount': null,
          'isLiked': null,
          'commentCount': null,
          'uploader': null,
          'uploadTime': null,
          'updateTime': null,
          'url': null,
          'maxPage': snapshot.pageCount,
        }),
      );
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  static Future<Res<WebDavMetadataScrapeResult>> retryMetadataScrape(
    String id,
  ) async {
    final config = WebDavLibraryConfig.fromSettings();
    if (!config.isValid) {
      return const Res.error('Invalid WebDAV comic library configuration');
    }
    if (_metadataScraper == null) {
      return const Res.error('Metadata scraping is unavailable');
    }
    try {
      final snapshot = await _loadSnapshot(
        config,
        id,
        forceRefresh: true,
        forceMetadataScrape: true,
      );
      _notifyMetadataSubject(config, id, snapshot.bangumiSubjectId);
      contentVersion.value++;
      return switch (snapshot.metadataScrapeStatus) {
        'matched' => const Res(WebDavMetadataScrapeResult.matched),
        'noMatch' => const Res(WebDavMetadataScrapeResult.noMatch),
        'notNeeded' => const Res(WebDavMetadataScrapeResult.notNeeded),
        _ => Res.error(
          snapshot.metadataScrapeError ?? 'Metadata scraping is unavailable',
        ),
      };
    } catch (error) {
      return Res.error(error.toString());
    }
  }

  static ({Map<String, String> titles, Map<String, String> groups})
  _archiveChapterDisplay(RemoteArchiveComic archive) {
    final titles = Map<String, String>.from(archive.chapterTitles);
    if (archive.metadata?.chapters?.isNotEmpty == true) {
      return (titles: titles, groups: const {});
    }
    final rootTitle = titles[rootChapterId];
    if (rootTitle == 'Full book' || rootTitle == 'Images') {
      titles[rootChapterId] = rootTitle!.tl;
    }
    final groups = <String, String>{};
    for (final entry in titles.entries) {
      if (!entry.key.startsWith('dir:')) continue;
      final slash = entry.value.lastIndexOf('/');
      if (slash > 0) groups[entry.key] = entry.value.substring(0, slash);
    }
    if (groups.isEmpty) return (titles: titles, groups: const {});
    for (final id in titles.keys) {
      groups.putIfAbsent(id, () => 'Other chapters'.tl);
    }
    final grouped = <String, List<String>>{};
    for (final id in titles.keys) {
      grouped.putIfAbsent(groups[id]!, () => []).add(id);
    }
    if (!listEquals(
      grouped.values.expand((ids) => ids).toList(),
      titles.keys.toList(),
    )) {
      return (titles: titles, groups: const {});
    }
    return (titles: titles, groups: groups);
  }

  static Future<Res<List<String>>> loadComicPages(String id, String? ep) async {
    final config = WebDavLibraryConfig.fromSettings();
    if (!config.isValid) {
      return const Res.error('Invalid WebDAV comic library configuration');
    }
    try {
      if (id.startsWith(remoteComicWorkPrefix)) {
        final snapshot = await _loadSnapshot(config, id);
        return await _workPages(config, snapshot, ep);
      }
      if (_isArchiveId(id)) {
        final snapshot = await _loadSnapshot(config, id);
        return _archivePages(snapshot, ep);
      }
      final comicPath = config.childDirectoryPath(id);
      if (ep != null &&
          ep != rootChapterId &&
          !ep.startsWith(_metadataChapterPrefix)) {
        // Work volume ids are complete archive paths.  Resolve them through
        // the snapshot; plain chapter folders are read fresh below so opening
        // a history entry does not build every sibling chapter first.
        if (isRemoteComicArchive(ep)) {
          final snapshot = await _loadSnapshot(config, id);
          if (snapshot.work != null) {
            return await _workPages(config, snapshot, ep);
          }
          if (snapshot.archive != null) return _archivePages(snapshot, ep);
          return const Res.error('Comic volume is unavailable');
        }
        final path = config.childDirectoryPathFrom(comicPath, ep);
        if (!isLiveMode) {
          final snapshot = await _loadSnapshot(config, id);
          final cachedImages = snapshot.chapterImages[ep];
          if (cachedImages != null) {
            return Res([
              for (final name in cachedImages)
                config.childFilePath(path, name),
            ]);
          }
        }
        final entries = List<WebDavLibraryEntry>.from(
          await _activeOps.readDir(config, path),
        );
        final files = _imageEntries(entries)
            .where((entry) => !isNamedComicCover(entry.name))
            .map((entry) => config.childFilePath(path, entry.name))
            .toList();
        if (files.isEmpty) {
          return const Res.error('No images found in the WebDAV chapter');
        }
        return Res(files);
      }
      final snapshot = await _loadSnapshot(config, id);
      if (snapshot.work != null) {
        return await _workPages(config, snapshot, ep);
      }
      if (snapshot.archive != null) return _archivePages(snapshot, ep);
      final rootImages = isLiveMode
          ? _imageEntries(
              List<WebDavLibraryEntry>.from(
                await _activeOps.readDir(config, comicPath),
              ),
            ).where((entry) => !isNamedComicCover(entry.name)).toList()
          : snapshot.rootImages;
      final metadataChapter = ep == null ? null : snapshot.metadataChapters[ep];
      if (metadataChapter != null) {
        final files = rootImages
            .sublist(metadataChapter.start - 1, metadataChapter.end)
            .map((entry) => config.childFilePath(comicPath, entry.name))
            .toList();
        return Res(files);
      }
      if (ep?.startsWith(_metadataChapterPrefix) == true) {
        return const Res.error('Invalid WebDAV metadata chapter');
      }
      if (ep == null || ep == rootChapterId) {
        final files = rootImages
            .map((entry) => config.childFilePath(comicPath, entry.name))
            .toList();
        if (files.isEmpty) {
          return const Res.error('No images found in the WebDAV chapter');
        }
        return Res(files);
      }
      return const Res.error('No images found in the WebDAV chapter');
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  static Future<Res<List<String>>> _workPages(
    WebDavLibraryConfig config,
    _WebDavComicSnapshot snapshot,
    String? ep,
  ) async {
    final work = snapshot.work;
    if (work == null || work.volumes.isEmpty) {
      return const Res.error('Comic volume is unavailable');
    }
    final volume = work.volume(ep ?? work.volumes.first.id);
    if (volume == null) {
      return const Res.error('Comic volume is unavailable');
    }
    final archive = await _loadWorkVolume(config, snapshot, volume.id);
    final pages = archive.isPdf
        ? [
            for (var page = 1; page <= (archive.pdfPageCount ?? 0); page++)
              'pdf:$page',
          ]
        : archive.epubPages ??
              archive.chapterImages.values.expand((pages) => pages).toList();
    if (pages.isEmpty) {
      return const Res.error('No images found in the comic volume');
    }
    return Res([for (final page in pages) work.imageKey(volume, page)]);
  }

  static Res<List<String>> _archivePages(
    _WebDavComicSnapshot snapshot,
    String? ep,
  ) {
    final archive = snapshot.archive;
    if (archive == null) {
      return const Res.error('Remote archive is unavailable');
    }
    final chapter =
        ep ??
        (archive.chapters.length == 1
            ? archive.chapters.keys.single
            : rootChapterId);
    final images = archive.chapterImages[chapter];
    if (images == null || images.isEmpty) {
      return const Res.error('No images found in the archive chapter');
    }
    return Res(images.map(archive.imageKey).toList());
  }

  static Future<_WebDavComicSnapshot> _loadSnapshot(
    WebDavLibraryConfig config,
    String id, {
    bool forceRefresh = false,
    bool summaryOnly = false,
    bool forceMetadataScrape = false,
    WebDavLibraryRemoteDirectory? remoteDirectory,
    WebDavLibraryEntry? archiveFile,
    RemoteComicWork? work,
    CancelToken? cancelToken,
    List<WebDavLibraryEntry>? rootEntries,
    Map<String, List<WebDavLibraryEntry>>? childEntries,
    _WebDavLibrarySyncRun? syncRun,
  }) async {
    final memoryKey = jsonEncode([config.cacheKey, id]);
    if (!forceRefresh) {
      final memoryCached = _snapshotCache[memoryKey];
      if (memoryCached != null &&
          (summaryOnly || memoryCached.chaptersInspected)) {
        return memoryCached;
      }
      final diskCached = _cache.find(config.cacheKey, id);
      final diskFresh =
          !isLiveMode ||
          diskCached == null ||
          DateTime.now().millisecondsSinceEpoch - diskCached.updatedAt <=
              _dirListingFreshMs;
      if (diskCached?.isReady == true && diskFresh) {
        final snapshot = _normalizeSnapshot(
          config,
          _WebDavComicSnapshot.fromJson(diskCached!.snapshot!),
        );
        _snapshotCache[memoryKey] = snapshot;
        if (summaryOnly || snapshot.chaptersInspected) return snapshot;
      }
    }

    final inFlight = _snapshotInFlight[memoryKey];
    if (inFlight != null) {
      _state.snapshotContexts[memoryKey]?.promote(
        RemoteReadContext.current.priority,
      );
      _WebDavComicSnapshot? snapshot;
      try {
        snapshot = await inFlight;
      } catch (error) {
        final retryArchive =
            _isArchiveId(id) &&
            !_state.disposed &&
            cancelToken?.isCancelled != true &&
            (forceRefresh ||
                error is DioException && CancelToken.isCancel(error));
        if (!retryArchive) rethrow;
      }
      if (!forceRefresh &&
          snapshot != null &&
          (summaryOnly || snapshot.chaptersInspected)) {
        return snapshot;
      }
      if (identical(_snapshotInFlight[memoryKey], inFlight)) {
        _snapshotInFlight.remove(memoryKey);
        _state.snapshotContexts.remove(memoryKey);
      }
      return _loadSnapshot(
        config,
        id,
        forceRefresh: forceRefresh,
        summaryOnly: summaryOnly,
        forceMetadataScrape: forceMetadataScrape,
        archiveFile: archiveFile,
        work: work,
        cancelToken: cancelToken,
        syncRun: syncRun,
      );
    }
    final context = RemoteReadContext.current;
    _state.snapshotContexts[memoryKey] = context;
    final future = context.run(() async {
      final existing = _cache.find(config.cacheKey, id);
      final previousSnapshot = existing?.snapshot == null
          ? null
          : _normalizeSnapshot(
              config,
              _WebDavComicSnapshot.fromJson(existing!.snapshot!),
            );
      var aggregate = work ?? previousSnapshot?.work;
      var workEntries = rootEntries;
      if (aggregate == null && id.startsWith(remoteComicWorkPrefix)) {
        final restored = await _restoreWork(config, id);
        aggregate = restored.work;
        workEntries = restored.entries;
      }
      final snapshot = aggregate != null
          ? await _buildWorkSnapshot(
              config,
              aggregate,
              previousSnapshot: previousSnapshot,
              forceMetadataScrape: forceMetadataScrape,
              rootEntries: workEntries,
              syncRun: syncRun,
            )
          : _isArchiveId(id)
          ? await _buildArchiveSnapshot(
              config,
              id,
              summaryOnly: summaryOnly,
              forceMetadataScrape: forceMetadataScrape,
              previousSnapshot: previousSnapshot,
              file: archiveFile,
              rootEntries: rootEntries,
              cancelToken: cancelToken,
              syncRun: syncRun,
            )
          : isLiveMode && config.remoteLibrary != null
          ? await _buildLiveSnapshot(
              config,
              id,
              rootEntries: rootEntries,
              childEntries: childEntries,
              previousSnapshot: previousSnapshot,
              summaryOnly: summaryOnly,
              forceMetadataScrape: forceMetadataScrape,
              syncRun: syncRun,
            )
          : await _buildSnapshot(
              config,
              id,
              rootEntries: rootEntries,
              childEntries: childEntries,
              previousSnapshot: previousSnapshot,
              summaryOnly: summaryOnly,
              forceMetadataScrape: forceMetadataScrape,
              syncRun: syncRun,
            );
      if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
      _cache.upsertSnapshot(
        config.cacheKey,
        WebDavLibraryCachedComic(
          id: id,
          sortIndex: remoteDirectory?.sortIndex ?? existing?.sortIndex ?? 0,
          title: snapshot.title,
          author: snapshot.author,
          tags: snapshot.tags,
          cover: snapshot.cover,
          snapshot: snapshot.toJson(),
          remoteETag: remoteDirectory?.eTag ?? existing?.remoteETag,
          remoteModifiedAt:
              remoteDirectory?.modifiedAt ?? existing?.remoteModifiedAt,
        ),
      );
      _snapshotCache[memoryKey] = snapshot;
      return snapshot;
    });
    _snapshotInFlight[memoryKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_snapshotInFlight[memoryKey], future)) {
        _snapshotInFlight.remove(memoryKey);
        _state.snapshotContexts.remove(memoryKey);
      }
    }
  }

  @visibleForTesting
  static Dio Function()? archiveDioFactory;

  static RemoteRangeReader _archiveReader(
    WebDavLibraryConfig config,
    RemoteArchiveComic archive,
  ) {
    final key = jsonEncode([config.cacheKey, archive.path, archive.version]);
    final account = _archiveAccount(config);
    final local = config.remoteStore;
    return _state.archiveReaders.putIfAbsent(
      key,
      () => RemoteRangeReader(
        size: archive.size,
        localRead: local is LocalFolderStore
            ? (offset, length) => local.range(archive.path, offset, length)
            : null,
        scheduler: account.scheduler,
        cache: account.cache,
        readOnly: true,
        cacheKey: jsonEncode([archive.path, archive.version]),
        link: () async => config.remoteStore != null
            ? config.remoteStore!.link(archive.path)
            : RemoteLink(
                url: config.fileUrl(archive.path),
                headers: config.authHeaders,
              ),
        dio: archiveDioFactory?.call(),
      ),
    );
  }

  static List<WebDavLibraryEntry> _archiveFiles(
    List<WebDavLibraryEntry> entries, {
    bool sorted = true,
  }) {
    final files = entries
        .where(
          (entry) =>
              !entry.isDirectory &&
              !isIgnoredComicStorageEntry(entry.name) &&
              isRemoteComicArchive(entry.name),
        )
        .toList();
    // Zero-byte archives cannot be opened at all (the server reports length 0
    // for them), so they are kept out of the chapter list instead of failing
    // when the reader asks for the first page.
    final readable = files.where((entry) => entry.size != 0).toList();
    if (readable.length != files.length) {
      Log.info(
        'WebDAV Library',
        'Skipping ${files.length - readable.length} empty archive file(s)',
      );
    }
    if (sorted) readable.sort((a, b) => compareComicFileNames(a.name, b.name));
    return readable;
  }

  static RemoteComicVolume _archiveVolume(
    WebDavLibraryConfig config,
    WebDavLibraryEntry file,
    String parent, {
    String edition = '',
  }) {
    return RemoteComicVolume(
      archive: RemoteArchiveComic(
        path: config.childFilePath(
          config.childDirectoryPath(parent),
          file.name,
        ),
        size: file.size ?? 0,
        eTag: file.eTag,
        modifiedAt: file.modifiedAt,
      ),
      // 章节名直接使用原文件名（去掉扩展名），不再改写成「第01卷」这类解析结果。
      title: comicFileStem(file.name),
      edition: edition,
    );
  }

  static Future<({RemoteComicWork work, List<WebDavLibraryEntry> entries})>
  _restoreWork(WebDavLibraryConfig config, String id) async {
    final location = RemoteComicWork.location(id);
    final directory = config.childDirectoryPath(location.directory);
    final entries = await _readDirForBuild(config, directory);
    final family = location.family;
    final familyKey = family == null ? null : remoteComicSeriesKey(family);
    final children = family == null
        ? _sortedDirectories(entries)
        : const <WebDavLibraryEntry>[];
    if (family == null && !_hasMetadataFile(entries) && !isLiveMode) {
      children.removeWhere(
        (child) => !isRemoteComicEditionDirectory(child.name),
      );
    }
    final volumes = <RemoteComicVolume>[];
    for (final file in _archiveFiles(entries)) {
      if (familyKey != null) {
        final name = RemoteComicVolumeName.parse(file.name);
        final series = name.series.isEmpty
            ? _directoryName(directory)
            : name.series;
        if (!name.numbered || remoteComicSeriesKey(series) != familyKey) {
          continue;
        }
      }
      volumes.add(
        _archiveVolume(
          config,
          file,
          directory,
          edition: children.isEmpty ? '' : _directoryName(directory),
        ),
      );
    }
    for (final child in children) {
      final childDirectory = config.childDirectoryPathFrom(
        directory,
        child.name,
      );
      final childEntries = await _readDirForBuild(config, childDirectory);
      for (final file in _archiveFiles(childEntries)) {
        volumes.add(
          _archiveVolume(config, file, childDirectory, edition: child.name),
        );
      }
    }
    if (volumes.isEmpty) {
      throw const FormatException('Comic volumes are unavailable');
    }
    return (
      work: RemoteComicWork(
        directory: directory,
        title: family ?? _directoryName(directory),
        family: family,
        volumes: sortRemoteComicVolumes(volumes),
      ),
      entries: entries,
    );
  }

  static Future<_WebDavComicSnapshot> _buildWorkSnapshot(
    WebDavLibraryConfig config,
    RemoteComicWork work, {
    _WebDavComicSnapshot? previousSnapshot,
    bool forceMetadataScrape = false,
    List<WebDavLibraryEntry>? rootEntries,
    _WebDavLibrarySyncRun? syncRun,
  }) async {
    work.retainIndexes(previousSnapshot?.work);
    final entries =
        rootEntries ?? await _readDirForBuild(config, work.directory);
    if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
    final inherited = work.volumes
        .map((volume) => volume.archive.metadata)
        .whereType<ComicMetaData>()
        .firstOrNull;
    var metadata = await _readMetadata(
      config,
      work.directory,
      entries,
      fileName: work.metadataFileName,
      fallback: ComicMetaData(
        title: work.title,
        author: inherited?.author ?? '',
        tags: inherited?.tags ?? const [],
        description: inherited?.description ?? '',
      ),
    );
    if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
    var metadataPresent = metadata != null;
    var status = metadataPresent
        ? 'notNeeded'
        : previousSnapshot?.metadataScrapeStatus ?? 'pending';
    var scraperVersion = metadataPresent
        ? ''
        : previousSnapshot?.metadataScraperVersion ?? '';
    var attemptedAt = previousSnapshot?.metadataScrapeAttemptedAt;
    var retryAt = previousSnapshot?.metadataScrapeRetryAt;
    var error = previousSnapshot?.metadataScrapeError;
    if (_shouldAttemptMetadataScrape(
      previousSnapshot: previousSnapshot,
      metadataFilePresent: metadataPresent,
      scraperVersion: _metadataScraperVersion,
      now: metadataNowProvider(),
      automaticScrapingEnabled: _canScrapeMetadata,
      forceMetadataScrape: forceMetadataScrape,
    )) {
      final workDirectoryName = _directoryName(work.directory);
      final fileNames = <String>{
        for (final volume in work.volumes) ...[
          _directoryName(volume.archive.path),
          if (volume.archive.index case final index?)
            for (final entry in index.entries) _directoryName(entry.name),
          if (volume.archive.epubPages case final pages?)
            for (final page in pages) _directoryName(page),
        ],
      }.toList(growable: false);
      final authors = _metadataAuthors([
        inherited?.author,
        for (final volume in work.volumes) ...[
          volume.archive.metadata?.author,
          volume.archive.embeddedMetadata?.author,
        ],
      ]);
      final scraped = await _scrapeMissingMetadata(
        config,
        work.id,
        work.directory,
        pageCount: null,
        fileName: work.metadataFileName,
        input: WebDavLibraryMetadataInput(
          title: work.title,
          directoryTitle: workDirectoryName.isEmpty ? null : workDirectoryName,
          fileNames: fileNames,
          authors: authors,
        ),
        syncRun: syncRun,
        forceMetadataScrape: forceMetadataScrape,
      );
      metadata = scraped.metadata ?? metadata;
      metadataPresent = scraped.filePresent;
      status = scraped.status;
      scraperVersion = _metadataScraperVersion;
      attemptedAt = scraped.attemptedAt;
      retryAt = scraped.retryAt;
      error = scraped.error;
    }
    final namedCover = _findNamedCover(entries);
    return _WebDavComicSnapshot(
      work: work,
      title: metadata?.title ?? work.title,
      author: metadata?.author ?? inherited?.author ?? '',
      description: metadata?.description ?? inherited?.description ?? '',
      tags: metadata?.tags ?? inherited?.tags ?? const [],
      cover: namedCover == null
          ? work.imageKey(work.volumes.first)
          : config.childFilePath(work.directory, namedCover.name),
      chapters: {for (final volume in work.volumes) volume.id: volume.title},
      chapterImages: const {},
      metadataChapters: const {},
      rootImages: const [],
      bangumiSubjectId: metadata?.bangumiSubjectId,
      metadataFilePresent: metadataPresent,
      metadataScrapeStatus: status,
      metadataScraperVersion: scraperVersion,
      metadataScrapeAttemptedAt: attemptedAt,
      metadataScrapeRetryAt: retryAt,
      metadataScrapeError: error,
    );
  }

  static Future<RemoteArchiveComic> _loadWorkVolume(
    WebDavLibraryConfig config,
    _WebDavComicSnapshot snapshot,
    String volumeId, {
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    final work = snapshot.work!;
    final volume = work.volume(volumeId);
    if (volume == null) {
      throw const FormatException('Comic volume is unavailable');
    }
    if (volume.archive.isInspected) return volume.archive;
    final state = _state;
    final key = jsonEncode([config.cacheKey, work.id, volumeId]);
    final pending = state.workVolumeLoads[key];
    if (pending != null) {
      pending.context.promote(RemoteReadContext.current.priority);
      try {
        return await (cancelToken == null
            ? pending.future
            : Future.any([
                pending.future,
                cancelToken.whenCancel.then<RemoteArchiveComic>(
                  (error) => throw error,
                ),
              ]));
      } on DioException catch (error) {
        if (!CancelToken.isCancel(error) ||
            cancelToken?.isCancelled == true ||
            state.disposed) {
          rethrow;
        }
        if (state.workVolumeLoads[key]?.future == pending.future) {
          state.workVolumeLoads.remove(key);
        }
        return _loadWorkVolume(
          config,
          snapshot,
          volumeId,
          cancelToken: cancelToken,
        );
      }
    }
    final context = RemoteReadContext.current;
    final future = context.run(() async {
      final member = await _buildArchiveSnapshot(
        config,
        volumeId,
        summaryOnly: false,
        scrapeMetadata: false,
        previousArchive: volume.archive,
        cancelToken: cancelToken,
      );
      if (state.disposed) throw StateError('Remote library is closed');
      final memoryKey = jsonEncode([config.cacheKey, work.id]);
      final current = _snapshotCache[memoryKey];
      final currentWork = current?.work;
      final currentVolume = currentWork?.volume(volumeId);
      // The snapshot object can be replaced while a slow archive index is
      // being built (a metadata write refresh, the cover path, or a second
      // snapshot load racing this one). The volume id is the stable part, so
      // resolve by it instead of requiring object identity: reopening the
      // reader used to fail here even though the volume had not changed.
      if (currentWork != null && currentVolume == null) {
        throw const FormatException(
          'Comic volume is unavailable. Reopen the comic',
        );
      }
      volume.archive = member.archive!;
      currentVolume?.archive = member.archive!;
      final targetSnapshot = currentWork != null ? current! : snapshot;
      final targetWork = currentWork ?? work;
      final cached = _cache.find(config.cacheKey, targetWork.id);
      _cache.upsertSnapshot(
        config.cacheKey,
        WebDavLibraryCachedComic(
          id: targetWork.id,
          sortIndex: cached?.sortIndex ?? 0,
          title: targetSnapshot.title,
          author: targetSnapshot.author,
          tags: targetSnapshot.tags,
          cover: targetSnapshot.cover,
          snapshot: targetSnapshot.toJson(),
          remoteETag: cached?.remoteETag,
          remoteModifiedAt: cached?.remoteModifiedAt,
        ),
      );
      return volume.archive;
    });
    final load = (context: context, future: future);
    state.workVolumeLoads[key] = load;
    try {
      return await future;
    } finally {
      if (state.workVolumeLoads[key]?.future == future) {
        state.workVolumeLoads.remove(key);
      }
    }
  }

  static Future<_WebDavComicSnapshot> _buildArchiveSnapshot(
    WebDavLibraryConfig config,
    String id, {
    required bool summaryOnly,
    bool scrapeMetadata = true,
    bool forceMetadataScrape = false,
    _WebDavComicSnapshot? previousSnapshot,
    WebDavLibraryEntry? file,
    RemoteArchiveComic? previousArchive,
    List<WebDavLibraryEntry>? rootEntries,
    CancelToken? cancelToken,
    _WebDavLibrarySyncRun? syncRun,
  }) async {
    final path = _archivePath(config, id);
    final target = _metadataTarget(config, id);
    final previous = previousArchive ?? previousSnapshot?.archive;
    var siblings = rootEntries;
    if (!summaryOnly) {
      if (config.remoteStore != null) {
        final state = _state;
        final token = cancelToken ?? CancelToken();
        state.archiveTokens.add(token);
        final RemoteEntry entry;
        try {
          entry = await _archiveAccount(config).scheduler.run(() {
            if (state.disposed) throw StateError('Remote library is closed');
            return config.remoteStore!.stat(path);
          }, cancelToken: token);
        } finally {
          state.archiveTokens.remove(token);
        }
        file = WebDavLibraryEntry(
          name: entry.name,
          isDirectory: false,
          size: entry.size,
          eTag: entry.eTag,
          modifiedAt: entry.modifiedAt,
        );
      } else {
        siblings ??= await _readDirForBuild(config, target.directory);
        file = siblings.firstWhere(
          (entry) => !entry.isDirectory && entry.name == _directoryName(path),
        );
      }
    }
    final size = file?.size ?? previous?.size ?? 0;
    var archive =
        previous != null &&
            previous.matches(
              size: size,
              eTag: file?.eTag,
              modifiedAt: file?.modifiedAt,
            )
        ? previous
        : RemoteArchiveComic(
            path: path,
            size: size,
            eTag: file?.eTag,
            modifiedAt: file?.modifiedAt,
          );
    archive = archive.withMetadata(null);
    if (!summaryOnly && !archive.isInspected) {
      if (size <= 0) {
        throw const FormatException('Remote archive file size is unavailable');
      }
      final token = cancelToken ?? CancelToken();
      final state = _state;
      state.archiveTokens.add(token);
      try {
        if (token.isCancelled) throw token.cancelError!;
        if (state.disposed) throw StateError('Remote library is closed');
        final reader = _archiveReader(config, archive);
        archive = await archive.inspect(
          (offset, length) => reader.read(offset, length, cancelToken: token),
          cancelToken: token,
        );
        if (token.isCancelled) throw token.cancelError!;
      } finally {
        state.archiveTokens.remove(token);
      }
    }
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    _ensureMetadataContextActive();
    siblings ??= await _readDirForBuild(config, target.directory);
    if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
    final sidecarPresent = _hasMetadataFile(
      siblings,
      fileName: target.fileName,
    );
    final sidecar = await _readMetadata(
      config,
      target.directory,
      siblings,
      fileName: target.fileName,
      pageCount: archive.pageCount,
      fallback:
          archive.embeddedMetadata ??
          ComicMetaData(title: target.title, author: '', tags: const []),
    );
    if (sidecar != null) archive = archive.withMetadata(sidecar);
    var metadataPresent = sidecarPresent || archive.embeddedMetadata != null;
    var status = metadataPresent
        ? 'notNeeded'
        : (previousSnapshot?.metadataScrapeStatus ?? 'pending');
    var scraperVersion = metadataPresent
        ? ''
        : (previousSnapshot?.metadataScraperVersion ?? '');
    int? attemptedAt = previousSnapshot?.metadataScrapeAttemptedAt;
    int? retryAt = previousSnapshot?.metadataScrapeRetryAt;
    String? error = previousSnapshot?.metadataScrapeError;
    if (scrapeMetadata &&
        !summaryOnly &&
        _shouldAttemptMetadataScrape(
          previousSnapshot:
              previousSnapshot?.metadataFilePresent == true && !metadataPresent
              ? null
              : previousSnapshot,
          metadataFilePresent: metadataPresent,
          scraperVersion: _metadataScraperVersion,
          now: metadataNowProvider(),
          automaticScrapingEnabled: _canScrapeMetadata,
          forceMetadataScrape: forceMetadataScrape,
        )) {
      final archiveDirectoryName = _directoryName(target.directory);
      final fileNames = <String>{
        _directoryName(path),
        if (archive.index case final index?)
          for (final entry in index.entries)
            if (!_isIgnoredEntry(entry.name)) _directoryName(entry.name),
        if (archive.epubPages case final pages?)
          for (final page in pages) _directoryName(page),
      }.toList(growable: false);
      final authors = _metadataAuthors([
        archive.embeddedMetadata?.author,
        archive.metadata?.author,
      ]);
      final scraped = await _scrapeMissingMetadata(
        config,
        id,
        target.directory,
        pageCount: archive.pageCount,
        fileName: target.fileName,
        input: WebDavLibraryMetadataInput(
          title: target.title,
          directoryTitle: archiveDirectoryName.isEmpty
              ? null
              : archiveDirectoryName,
          fileNames: fileNames,
          authors: authors,
        ),
        syncRun: syncRun,
        forceMetadataScrape: forceMetadataScrape,
      );
      if (scraped.metadata != null) {
        archive = archive.withMetadata(scraped.metadata);
      }
      metadataPresent = scraped.filePresent;
      status = scraped.status;
      scraperVersion = _metadataScraperVersion;
      attemptedAt = scraped.attemptedAt;
      retryAt = scraped.retryAt;
      error = scraped.error;
    }
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    _ensureMetadataContextActive();
    final meta = archive.metadata;
    return _WebDavComicSnapshot(
      archive: archive,
      title: archive.title,
      author: meta?.author ?? '',
      description: meta?.description ?? '',
      tags: meta?.tags ?? const [],
      cover: archive.imageKey(),
      chapters: archive.chapters,
      chaptersInspected: archive.isInspected,
      chapterImages: archive.chapterImages,
      metadataChapters: const {},
      rootImages: const [],
      bangumiSubjectId: meta?.bangumiSubjectId,
      metadataFilePresent: metadataPresent,
      metadataScrapeStatus: status,
      metadataScraperVersion: scraperVersion,
      metadataScrapeAttemptedAt: attemptedAt,
      metadataScrapeRetryAt: retryAt,
      metadataScrapeError: error,
    );
  }

  static Future<Uint8List> _loadArchiveImage(
    String imageKey,
    CancelToken token,
  ) async {
    final config = WebDavLibraryConfig.fromSettings();
    late final RemoteArchiveComic archive;
    late final ({String path, String version, String? entry}) key;
    if (imageKey.startsWith(remoteComicWorkImagePrefix)) {
      final workKey = RemoteComicWork.parseImageKey(imageKey);
      final snapshot = await _loadSnapshot(
        config,
        workKey.work,
        cancelToken: token,
      );
      archive = await _loadWorkVolume(
        config,
        snapshot,
        workKey.volume,
        cancelToken: token,
      );
      key = RemoteArchiveComic.parseImageKey(
        workKey.image ?? archive.imageKey(),
      )!;
    } else {
      key = RemoteArchiveComic.parseImageKey(imageKey)!;
      final path = key.path;
      final anchor = config.legacyAnchor ?? config.remotePath;
      final id = config.remoteLibrary != null && config.legacyAnchor == null
          ? path
          : path.startsWith(anchor)
          ? path.substring(anchor.length)
          : path;
      final snapshot = await _loadSnapshot(config, id, cancelToken: token);
      final indexed = snapshot.archive;
      if (indexed == null) {
        throw const FormatException('Remote archive is unavailable');
      }
      archive = indexed;
    }
    if (token.isCancelled) throw token.cancelError!;
    if (!archive.isInspected ||
        (key.entry != null && key.version != archive.version)) {
      throw const FormatException(
        'Remote archive changed. Refresh the comic library',
      );
    }
    final entryName = key.entry ?? archive.coverEntry;
    final state = _state;
    if (state.disposed) throw StateError('Remote library is closed');
    state.archiveTokens.add(token);
    try {
      final reader = _archiveReader(config, archive);
      if (archive.isPdf) {
        final match = RegExp(
          r'^pdf:([1-9][0-9]*)$',
        ).firstMatch(entryName ?? '');
        final page = int.tryParse(match?.group(1) ?? '');
        final pageCount = archive.pdfPageCount;
        if (page == null || pageCount == null || page > pageCount) {
          throw const FormatException('PDF page is missing');
        }
        return await RemotePdfReader.renderPage(
          size: archive.size,
          read: (offset, length) =>
              reader.read(offset, length, cancelToken: token),
          sourceName: 'remote-pdf:${archive.version}',
          pageNumber: page,
          expectedPageCount: archive.pdfPageCount,
          cancelToken: token,
        );
      }
      if (archive.isMobi) {
        final pages = archive.mobiPages;
        if (pages == null || pages.isEmpty) {
          throw const FormatException('MOBI file has no images');
        }
        // 封面可能来自 EXTH，也可能根本没有：没有时退回第一页，别把空 key
        // 当成错误抛到图片加载层。
        final range =
            RemoteMobiIndex.parsePage(entryName ?? '') ??
            RemoteMobiIndex.parsePage(pages.first);
        if (range == null) {
          throw const FormatException('MOBI page is missing');
        }
        final window = archive.mobiWindow(range);
        final bytes = await reader.read(window.$1, window.$2, cancelToken: token);
        final start = range.$1 - window.$1;
        return Uint8List.sublistView(bytes, start, start + range.$2);
      }
      final entry = archive.index!.entryNamed(entryName);
      if (entry == null) {
        throw const FormatException('Archive image entry is missing');
      }
      return await archive.index!.readEntry(
        entry,
        (offset, length) => reader.read(offset, length, cancelToken: token),
      );
    } finally {
      state.archiveTokens.remove(token);
    }
  }

  /// Builds a details snapshot from the live folder, aggregating several
  /// archives in the same comic directory into one work with volumes.
  ///
  /// This is the live-mode replacement for discovery.  It only inspects the
  /// comic directory and its direct children, never the whole library.
  static Future<_WebDavComicSnapshot> _buildLiveSnapshot(
    WebDavLibraryConfig config,
    String id, {
    List<WebDavLibraryEntry>? rootEntries,
    Map<String, List<WebDavLibraryEntry>>? childEntries,
    _WebDavComicSnapshot? previousSnapshot,
    bool summaryOnly = false,
    bool forceMetadataScrape = false,
    _WebDavLibrarySyncRun? syncRun,
  }) async {
    final comicPath = config.childDirectoryPath(id);
    final entries = List<WebDavLibraryEntry>.from(
      rootEntries ?? await _readDirCached(config, comicPath),
    );
    final children = <String, List<WebDavLibraryEntry>>{...?childEntries};
    final directories = _sortedDirectories(entries);
    if (directories.isNotEmpty) {
      await runThrottledTasks(
        directories,
        concurrency: 4,
        throttleEvery: 0,
        run: (directory) async {
          if (children.containsKey(directory.name)) return;
          final path = config.childDirectoryPathFrom(
            comicPath,
            directory.name,
          );
          children[directory.name] = List<WebDavLibraryEntry>.from(
            await _readDirForBuild(config, path),
          );
        },
      );
    }
    final work = _liveWorkFromEntries(config, id, entries, children);
    if (work != null) {
      final snapshot = await _buildWorkSnapshot(
        config,
        work,
        previousSnapshot: previousSnapshot,
        forceMetadataScrape: forceMetadataScrape,
        rootEntries: entries,
        syncRun: syncRun,
      );
      // Image keys carry the work id, so make that id resolvable without a
      // second directory walk (and keep it across restarts).
      _cache.upsertSnapshot(
        config.cacheKey,
        WebDavLibraryCachedComic(
          id: work.id,
          sortIndex: 0,
          title: snapshot.title,
          author: snapshot.author,
          tags: snapshot.tags,
          cover: snapshot.cover,
          snapshot: snapshot.toJson(),
          remoteETag: null,
          remoteModifiedAt: null,
        ),
      );
      _snapshotCache[jsonEncode([config.cacheKey, work.id])] = snapshot;
      return snapshot;
    }
    return _buildSnapshot(
      config,
      id,
      rootEntries: entries,
      childEntries: children,
      previousSnapshot: previousSnapshot,
      summaryOnly: summaryOnly,
      forceMetadataScrape: forceMetadataScrape,
      syncRun: syncRun,
    );
  }

  static RemoteComicWork? _liveWorkFromEntries(
    WebDavLibraryConfig config,
    String id,
    List<WebDavLibraryEntry> entries,
    Map<String, List<WebDavLibraryEntry>> children,
  ) {
    if (_imageEntries(
      entries,
    ).any((entry) => !isNamedComicCover(entry.name))) {
      return null;
    }
    final childDirectories = _sortedDirectories(entries);
    if (childDirectories.length != children.length) return null;
    for (final child in childDirectories) {
      final childEntries = children[child.name];
      if (childEntries == null) return null;
      if (_sortedDirectories(childEntries).isNotEmpty) return null;
      if (_imageEntries(
        childEntries,
      ).any((entry) => !isNamedComicCover(entry.name))) {
        return null;
      }
    }

    final direct = _archiveFiles(entries);
    final comicPath = config.childDirectoryPath(id);
    final volumes = <RemoteComicVolume>[
      for (final file in direct)
        _archiveVolume(
          config,
          file,
          id,
          edition: _directoryName(comicPath),
        ),
    ];
    for (final child in childDirectories) {
      final files = _archiveFiles(children[child.name]!);
      if (files.isEmpty) continue;
      final childId = _joinRelativeDirectoryPath(id, child.name);
      volumes.addAll([
        for (final file in files)
          _archiveVolume(config, file, childId, edition: child.name),
      ]);
    }
    if (volumes.isEmpty) return null;
    return RemoteComicWork(
      directory: comicPath,
      title: _directoryName(comicPath),
      volumes: sortRemoteComicVolumes(volumes),
    );
  }

  static Future<_WebDavComicSnapshot> _buildSnapshot(
    WebDavLibraryConfig config,
    String id, {
    List<WebDavLibraryEntry>? rootEntries,
    Map<String, List<WebDavLibraryEntry>>? childEntries,
    _WebDavComicSnapshot? previousSnapshot,
    bool summaryOnly = false,
    bool forceMetadataScrape = false,
    _WebDavLibrarySyncRun? syncRun,
  }) async {
    final comicPath = config.childDirectoryPath(id);
    final entries = List<WebDavLibraryEntry>.from(
      rootEntries ?? await _readDirForBuild(config, comicPath),
    );
    if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
    final rootImages = _imageEntries(
      entries,
    ).where((entry) => !isNamedComicCover(entry.name)).toList();
    final directories =
        entries
            .where((entry) => entry.isDirectory)
            .where((entry) => !_isIgnoredEntry(entry.name))
            .toList()
          ..sort((a, b) => compareComicFileNames(a.name, b.name));
    var metadataFilePresent = _hasMetadataFile(entries);
    var metadataScrapeStatus = metadataFilePresent
        ? 'notNeeded'
        : (previousSnapshot?.metadataScrapeStatus ?? 'pending');
    var metadataScraperVersion = metadataFilePresent
        ? ''
        : (previousSnapshot?.metadataScraperVersion ?? '');
    int? metadataScrapeAttemptedAt =
        previousSnapshot?.metadataScrapeAttemptedAt;
    int? metadataScrapeRetryAt = previousSnapshot?.metadataScrapeRetryAt;
    String? metadataScrapeError = previousSnapshot?.metadataScrapeError;
    var metadata = await _readMetadata(
      config,
      comicPath,
      entries,
      pageCount: directories.isEmpty ? rootImages.length : null,
    );
    if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);

    final inspectedChapterEntries = <String, List<WebDavLibraryEntry>>{
      ...?childEntries,
    };

    final metadataChapters = <String, ComicChapter>{};
    final chapterMap = <String, String>{};
    var chaptersInspected = true;
    final namedCover = _findNamedCover(entries);
    String? coverPath = namedCover == null
        ? null
        : config.childFilePath(comicPath, namedCover.name);
    if (rootImages.isNotEmpty) {
      coverPath ??= config.childFilePath(comicPath, rootImages.first.name);
    }
    if (directories.isNotEmpty) {
      for (final directory in directories) {
        var chapterEntries = inspectedChapterEntries[directory.name];
        if (chapterEntries == null) {
          if (summaryOnly && coverPath != null) {
            chaptersInspected = false;
            continue;
          }
          final chapterPath = config.childDirectoryPathFrom(
            comicPath,
            directory.name,
          );
          try {
            chapterEntries = List<WebDavLibraryEntry>.from(
              await _readDirForBuild(config, chapterPath),
            );
            if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
            inspectedChapterEntries[directory.name] = chapterEntries;
          } on _WebDavSynchronizationObsoleteException {
            rethrow;
          } catch (e) {
            if (syncRun != null) rethrow;
            Log.warning(
              'WebDAV Library',
              'Failed to inspect chapter directory at $chapterPath: $e',
            );
          }
        }
        final hasReadablePages =
            chapterEntries != null &&
            _imageEntries(
              chapterEntries,
            ).any((entry) => !isNamedComicCover(entry.name));
        if (hasReadablePages) {
          chapterMap[directory.name] = directory.name;
          if (coverPath == null) {
            final coverEntry =
                _findNamedCover(chapterEntries) ??
                _imageEntries(
                  chapterEntries,
                ).firstWhere((entry) => !isNamedComicCover(entry.name));
            coverPath = config.childFilePath(
              config.childDirectoryPathFrom(comicPath, directory.name),
              coverEntry.name,
            );
          }
        }
      }
      if (rootImages.isNotEmpty) {
        chapterMap[rootChapterId] = rootChapterTitle;
      }
    }

    final shouldScrape =
        chaptersInspected &&
        _shouldAttemptMetadataScrape(
          previousSnapshot: previousSnapshot,
          metadataFilePresent: metadataFilePresent,
          scraperVersion: _metadataScraperVersion,
          now: metadataNowProvider(),
          automaticScrapingEnabled: _canScrapeMetadata,
          forceMetadataScrape: forceMetadataScrape,
        );
    if (shouldScrape) {
      if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
      final dirName = _directoryName(id);
      final fileNames = <String>{
        for (final entry in entries)
          if (!entry.isDirectory && !_isIgnoredEntry(entry.name)) entry.name,
        for (final dir in directories) dir.name,
        for (final chapterEntries in inspectedChapterEntries.values)
          for (final entry in chapterEntries)
            if (!entry.isDirectory && !_isIgnoredEntry(entry.name)) entry.name,
      }.toList(growable: false);
      final authors = _metadataAuthors([
        previousSnapshot?.author,
        metadata?.author,
      ]);
      final scraped = await _scrapeMissingMetadata(
        config,
        id,
        comicPath,
        pageCount: directories.isEmpty ? rootImages.length : null,
        input: WebDavLibraryMetadataInput(
          title: dirName,
          directoryTitle: dirName.isEmpty ? null : dirName,
          fileNames: fileNames,
          authors: authors,
        ),
        syncRun: syncRun,
        forceMetadataScrape: forceMetadataScrape,
      );
      if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
      metadata = scraped.metadata ?? metadata;
      metadataFilePresent = scraped.filePresent;
      metadataScrapeStatus = scraped.status;
      metadataScraperVersion = _metadataScraperVersion;
      metadataScrapeAttemptedAt = scraped.attemptedAt;
      metadataScrapeRetryAt = scraped.retryAt;
      metadataScrapeError = scraped.error;
    }

    if (directories.isEmpty && metadata?.chapters?.isNotEmpty == true) {
      for (var index = 0; index < metadata!.chapters!.length; index++) {
        final chapter = metadata.chapters![index];
        final chapterId = '$_metadataChapterPrefix$index';
        metadataChapters[chapterId] = chapter;
        chapterMap[chapterId] = chapter.title;
      }
    } else if (directories.isEmpty && rootImages.isNotEmpty) {
      chapterMap[rootChapterId] = rootChapterTitle;
    }
    if (chapterMap.isEmpty && chaptersInspected) {
      throw const FormatException(
        'No images found in the WebDAV comic directory',
      );
    }

    final metadataTitle = metadata?.title.trim() ?? '';
    return _WebDavComicSnapshot(
      title: metadataTitle.isEmpty ? _directoryName(id) : metadataTitle,
      author: metadata?.author ?? '',
      tags: metadata?.tags ?? const [],
      description: metadata?.description ?? '',
      cover: coverPath ?? '',
      chapters: chapterMap,
      chaptersInspected: chaptersInspected,
      chapterImages: {
        for (final entry in inspectedChapterEntries.entries)
          if (chapterMap.containsKey(entry.key))
            entry.key: _imageEntries(entry.value)
                .where((image) => !isNamedComicCover(image.name))
                .map((image) => image.name)
                .toList(),
      },
      metadataChapters: metadataChapters,
      rootImages: rootImages,
      bangumiSubjectId: metadata?.bangumiSubjectId,
      metadataFilePresent: metadataFilePresent,
      metadataScrapeStatus: metadataScrapeStatus,
      metadataScraperVersion: metadataScraperVersion,
      metadataScrapeAttemptedAt: metadataScrapeAttemptedAt,
      metadataScrapeRetryAt: metadataScrapeRetryAt,
      metadataScrapeError: metadataScrapeError,
    );
  }

  static int _nextMetadataPayloadSequence() {
    for (final pending in _pendingMetadataWrites()) {
      if (pending.sequence > _metadataPayloadSequence) {
        _metadataPayloadSequence = pending.sequence;
      }
    }
    return ++_metadataPayloadSequence;
  }

  static Future<void> writeMetadata(
    String id,
    ComicMetaData metadata, {
    String? expectedLibraryId,
    int? expectedSubjectId,
  }) async {
    final config = WebDavLibraryConfig.fromSettings();
    if (!config.isValid) {
      throw StateError('Invalid WebDAV comic library configuration');
    }
    final pending = _WebDavPendingMetadataWrite(
      libraryId: expectedLibraryId ?? config.libraryId,
      comicId: id,
      subjectId: expectedSubjectId ?? metadata.bangumiSubjectId,
      metadata: metadata,
      sequence: _nextMetadataPayloadSequence(),
    );
    try {
      await _writeMetadataNow(config, pending);
    } on WebDavMetadataWriteRejectedException {
      await _removePendingMetadataWrite(pending);
      rethrow;
    } catch (error, stackTrace) {
      await _recordPendingMetadataWrite(pending, error);
      Error.throwWithStackTrace(error, stackTrace);
    }
    await _removePendingMetadataWrite(pending);
    await _refreshSnapshotAfterMetadataWrite(config, id);
  }

  static Future<void> _writeMetadataNow(
    WebDavLibraryConfig config,
    _WebDavPendingMetadataWrite pending,
  ) async {
    await _ensureMetadataWriteCurrent(config, pending);
    final target = _metadataTarget(config, pending.comicId);
    final memoryKey = jsonEncode([config.cacheKey, pending.comicId]);
    final cached = _cache.find(config.cacheKey, pending.comicId);
    final archive = _isArchiveId(pending.comicId)
        ? (_snapshotCache[memoryKey]?.archive ??
              (cached?.isReady == true
                  ? _normalizeSnapshot(
                      config,
                      _WebDavComicSnapshot.fromJson(cached!.snapshot!),
                    ).archive
                  : null))
        : null;
    await _runMetadataWrite(config, pending.comicId, () async {
      for (var attempt = 0; attempt < _maxMetadataMergeAttempts; attempt++) {
        await _ensureMetadataWriteCurrent(config, pending);
        final entries = List<WebDavLibraryEntry>.from(
          await _activeOps.readDir(config, target.directory),
        );
        final pageCount = pending.comicId.startsWith(remoteComicWorkPrefix)
            ? null
            : _isArchiveId(pending.comicId)
            ? archive?.pageCount
            : _metadataPageCount(entries);
        final metadataEntry = entries.firstWhereOrNull(
          (entry) =>
              !entry.isDirectory &&
              entry.name.toLowerCase() == target.fileName.toLowerCase(),
        );
        final metadataPath = config.childFilePath(
          target.directory,
          metadataEntry?.name ?? target.fileName,
        );
        try {
          if (metadataEntry == null) {
            final document = _mergeMetadataDocument(
              archive?.embeddedMetadata?.toJson() ?? const {},
              pending.metadata,
              fallbackTitle: target.title,
              pageCount: pageCount,
            );
            await _ensureMetadataWriteCurrent(config, pending);
            await _activeOps.writeText(
              config,
              metadataPath,
              _encodeMetadataDocument(document),
              createOnly: true,
            );
          } else {
            final current = await _activeOps.readText(config, metadataPath);
            final document = _mergeMetadataDocument(
              {
                ...?archive?.embeddedMetadata?.toJson(),
                ..._decodeMetadataDocument(current.content),
              },
              pending.metadata,
              fallbackTitle: target.title,
              pageCount: pageCount,
            );
            final strongETag = _strongETag(current.eTag);
            if (strongETag == null && current.modifiedAt == null) {
              throw WebDavUnsupportedException(
                metadataPath,
                message:
                    'The WebDAV server returned no strong ETag or '
                    'Last-Modified validator for $metadataPath',
              );
            }
            await _ensureMetadataWriteCurrent(config, pending);
            await _activeOps.writeText(
              config,
              metadataPath,
              _encodeMetadataDocument(document),
              ifMatch: strongETag,
              ifUnmodifiedSince: strongETag == null ? current.modifiedAt : null,
            );
          }
          return;
        } on WebDavPreconditionFailedException {
          if (attempt + 1 >= _maxMetadataMergeAttempts) rethrow;
        }
      }
    });
  }

  static String? _strongETag(String? eTag) {
    final candidate = eTag?.trim();
    if (candidate == null ||
        candidate.isEmpty ||
        candidate.toLowerCase().startsWith('w/')) {
      return null;
    }
    return candidate;
  }

  static Future<void> _ensureMetadataWriteCurrent(
    WebDavLibraryConfig config,
    _WebDavPendingMetadataWrite pending,
  ) async {
    _ensureMetadataContextActive();
    if (config.libraryId != pending.libraryId ||
        WebDavLibraryConfig.fromSettings().libraryId != pending.libraryId) {
      throw const WebDavMetadataWriteRejectedException();
    }
    final guard = _metadataWriteGuard;
    if (guard != null &&
        !await Future.sync(
          () => guard(pending.libraryId, pending.comicId, pending.subjectId),
        )) {
      throw const WebDavMetadataWriteRejectedException();
    }
  }

  static void _ensureMetadataContextActive() {
    if (_state.disposed) {
      throw const WebDavMetadataWriteRejectedException();
    }
  }

  static Map<String, dynamic> _decodeMetadataDocument(String content) {
    final decoded = jsonDecode(content);
    if (decoded is! Map) {
      throw const FormatException('metadata.json must contain an object');
    }
    return Map<String, dynamic>.from(decoded);
  }

  static Map<String, dynamic> _mergeMetadataDocument(
    Map<String, dynamic> current,
    ComicMetaData metadata, {
    required String fallbackTitle,
    required int? pageCount,
  }) {
    List<ComicChapter>? chapters = metadata.chapters;
    final currentChapters = current['chapters'];
    if (currentChapters == null) {
      if (current.containsKey('chapters')) chapters = null;
    } else if (currentChapters is List) {
      try {
        final parsed = currentChapters.map((chapter) {
          if (chapter is! Map) {
            throw const FormatException(
              'metadata.chapters entries must be objects',
            );
          }
          return ComicChapter.fromJson(Map<String, dynamic>.from(chapter));
        }).toList();
        final candidate = ComicMetaData(
          title: metadata.title,
          author: metadata.author,
          tags: metadata.tags,
          description: metadata.description,
          chapters: parsed,
          bangumiSubjectId: metadata.bangumiSubjectId,
        );
        candidate.validateChapterRanges(pageCount: pageCount);
        chapters = parsed;
      } on FormatException {
        // Preserve only a structurally valid chapter list. Other corrupt
        // metadata fields must not make valid ranges disappear on update.
      }
    }
    final currentSubjectId = current['bangumiSubjectId'];
    final merged = ComicMetaData(
      title: metadata.title.trim().isEmpty ? fallbackTitle : metadata.title,
      author: metadata.author,
      tags: metadata.tags,
      description: metadata.description,
      chapters: chapters,
      bangumiSubjectId:
          metadata.bangumiSubjectId ??
          (currentSubjectId is int && currentSubjectId > 0
              ? currentSubjectId
              : null),
    );
    merged.validateChapterRanges(pageCount: pageCount);
    final result = <String, dynamic>{...current, ...merged.toJson()};
    if (merged.bangumiSubjectId == null) {
      result.remove('bangumiSubjectId');
    }
    return result;
  }

  static Future<void> _refreshSnapshotAfterMetadataWrite(
    WebDavLibraryConfig config,
    String id,
  ) async {
    if (_state.disposed) return;
    final memoryKey = jsonEncode([config.cacheKey, id]);
    final inFlight = _snapshotInFlight[memoryKey];
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {}
    }
    _snapshotCache.remove(memoryKey);
    try {
      await _loadSnapshot(config, id, forceRefresh: true);
      contentVersion.value++;
    } catch (error, stackTrace) {
      Log.error('WebDAV metadata cache refresh', error, stackTrace);
    }
  }

  static Future<
    ({
      ComicMetaData? metadata,
      bool filePresent,
      String status,
      int? attemptedAt,
      int? retryAt,
      String? error,
    })
  >
  _scrapeMissingMetadata(
    WebDavLibraryConfig config,
    String id,
    String comicPath, {
    required int? pageCount,
    String fileName = _metadataFileName,
    required WebDavLibraryMetadataInput input,
    _WebDavLibrarySyncRun? syncRun,
    bool forceMetadataScrape = false,
  }) async {
    final scraper = _metadataScraper;
    if (scraper == null || (!forceMetadataScrape && !_canScrapeMetadata)) {
      return (
        metadata: null,
        filePresent: false,
        status: 'pending',
        attemptedAt: null,
        retryAt: null,
        error: null,
      );
    }
    final attemptedAt = metadataNowProvider();
    try {
      final scraped = await scraper(input);
      if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
      if (scraped == null) {
        return (
          metadata: null,
          filePresent: false,
          status: 'noMatch',
          attemptedAt: attemptedAt,
          retryAt: null,
          error: null,
        );
      }
      scraped.validateChapterRanges(pageCount: pageCount);
      return await _runMetadataWrite(config, id, () async {
        final latestEntries = List<WebDavLibraryEntry>.from(
          await _activeOps.readDir(config, comicPath),
        );
        if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
        if (_hasMetadataFile(latestEntries, fileName: fileName)) {
          return (
            metadata: await _readMetadata(
              config,
              comicPath,
              latestEntries,
              fileName: fileName,
              pageCount:
                  _isArchiveId(id) || id.startsWith(remoteComicWorkPrefix)
                  ? pageCount
                  : _metadataPageCount(latestEntries),
            ),
            filePresent: true,
            status: 'notNeeded',
            attemptedAt: attemptedAt,
            retryAt: null,
            error: null,
          );
        }
        try {
          if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
          await _activeOps.writeText(
            config,
            config.childFilePath(comicPath, fileName),
            _encodeMetadata(scraped),
            createOnly: true,
          );
          if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
          return (
            metadata: scraped,
            filePresent: true,
            status: 'matched',
            attemptedAt: attemptedAt,
            retryAt: null,
            error: null,
          );
        } on WebDavPreconditionFailedException {
          final refreshedEntries = List<WebDavLibraryEntry>.from(
            await _activeOps.readDir(config, comicPath),
          );
          if (syncRun != null) _throwIfSynchronizationObsolete(syncRun);
          if (!_hasMetadataFile(refreshedEntries, fileName: fileName)) rethrow;
          return (
            metadata: await _readMetadata(
              config,
              comicPath,
              refreshedEntries,
              fileName: fileName,
              pageCount:
                  _isArchiveId(id) || id.startsWith(remoteComicWorkPrefix)
                  ? pageCount
                  : _metadataPageCount(refreshedEntries),
            ),
            filePresent: true,
            status: 'notNeeded',
            attemptedAt: attemptedAt,
            retryAt: null,
            error: null,
          );
        }
      });
    } on _WebDavSynchronizationObsoleteException {
      rethrow;
    } catch (error) {
      Log.warning(
        'WebDAV Library',
        'Failed to scrape metadata for $id: $error',
      );
      return (
        metadata: null,
        filePresent: false,
        status: 'failed',
        attemptedAt: attemptedAt,
        retryAt: attemptedAt + const Duration(minutes: 15).inMilliseconds,
        error: error.toString(),
      );
    }
  }

  static Future<T> _runMetadataWrite<T>(
    WebDavLibraryConfig config,
    String id,
    Future<T> Function() action,
  ) async {
    final key = jsonEncode([config.cacheKey, id]);
    final previous = _metadataWriteTails[key];
    final done = Completer<void>();
    _metadataWriteTails[key] = done.future;
    try {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {}
      }
      _ensureMetadataContextActive();
      return await action();
    } finally {
      done.complete();
      if (identical(_metadataWriteTails[key], done.future)) {
        _metadataWriteTails.remove(key);
      }
    }
  }

  static int? _metadataPageCount(List<WebDavLibraryEntry> entries) {
    if (entries.any(
      (entry) => entry.isDirectory && !_isIgnoredEntry(entry.name),
    )) {
      return null;
    }
    return _imageEntries(
      entries,
    ).where((entry) => !isNamedComicCover(entry.name)).length;
  }

  static List<String> _metadataAuthors(Iterable<String?> rawAuthors) {
    final result = <String>{};
    for (final raw in rawAuthors) {
      if (raw == null || raw.trim().isEmpty) continue;
      for (final part in raw.split(RegExp(r'[,，;；/、]'))) {
        final trimmed = part.trim();
        if (trimmed.isNotEmpty) {
          result.add(trimmed);
        }
      }
    }
    return result.toList(growable: false);
  }

  static String _encodeMetadata(ComicMetaData metadata) =>
      _encodeMetadataDocument(metadata.toJson());

  static String _encodeMetadataDocument(Map<String, dynamic> metadata) =>
      '${const JsonEncoder.withIndent('  ').convert(metadata)}\n';

  static Future<ComicMetaData?> _readMetadata(
    WebDavLibraryConfig config,
    String comicPath,
    List<WebDavLibraryEntry> entries, {
    int? pageCount,
    String fileName = _metadataFileName,
    ComicMetaData? fallback,
  }) async {
    final metadataEntry = entries.firstWhereOrNull(
      (entry) =>
          !entry.isDirectory &&
          entry.name.toLowerCase() == fileName.toLowerCase(),
    );
    if (metadataEntry == null) return null;

    final metadataPath = config.childFilePath(comicPath, metadataEntry.name);
    try {
      final file = await _activeOps.readText(config, metadataPath);
      final metadata = ComicMetaData.fromJson({
        ...?fallback?.toJson(),
        ..._decodeMetadataDocument(file.content),
      });
      metadata.validateChapterRanges(pageCount: pageCount);
      return metadata;
    } catch (error) {
      Log.warning(
        'WebDAV Library',
        'Ignoring invalid metadata at $metadataPath: $error',
      );
      return null;
    }
  }

  static void initializeMetadataRetry() {
    unawaited(retryPendingMetadata(force: true));
  }

  static Future<void> retryPendingMetadata({bool force = false}) async {
    if (_state.disposed) return;
    _metadataRetryTimer?.cancel();
    _metadataRetryTimer = null;
    final config = WebDavLibraryConfig.fromSettings();
    if (!config.isValid) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final pending in _pendingMetadataWrites()) {
      if (pending.libraryId != config.libraryId ||
          (!force &&
              (pending.attempts >= _maxMetadataRetryAttempts ||
                  pending.nextRetryAt == null ||
                  pending.nextRetryAt! > now))) {
        continue;
      }
      try {
        await _writeMetadataNow(config, pending);
        await _removePendingMetadataWrite(pending);
        await _refreshSnapshotAfterMetadataWrite(config, pending.comicId);
      } on WebDavMetadataWriteRejectedException {
        await _removePendingMetadataWrite(pending);
      } catch (error) {
        await _recordPendingMetadataWrite(pending, error);
      }
    }
    _scheduleMetadataRetry();
  }

  static List<_WebDavPendingMetadataWrite> _pendingMetadataWrites() {
    final raw = appdata.implicitData[_metadataPendingStorageKey];
    if (raw is! Map) return const [];
    final result = <_WebDavPendingMetadataWrite>[];
    for (final value in raw.values) {
      if (value is! Map) continue;
      try {
        result.add(
          _WebDavPendingMetadataWrite.fromJson(
            Map<String, dynamic>.from(value),
          ),
        );
      } catch (_) {
        continue;
      }
    }
    return result;
  }

  static Future<void> _recordPendingMetadataWrite(
    _WebDavPendingMetadataWrite pending,
    Object error,
  ) async {
    final failure = _metadataPendingFailure(error);
    final key = _pendingMetadataKey(pending.libraryId, pending.comicId);
    final raw = appdata.implicitData[_metadataPendingStorageKey];
    final entries = <String, dynamic>{
      if (raw is Map)
        for (final entry in raw.entries)
          if (entry.key is String) entry.key as String: entry.value,
    };
    final existingRaw = entries[key];
    _WebDavPendingMetadataWrite? existing;
    if (existingRaw is Map) {
      try {
        existing = _WebDavPendingMetadataWrite.fromJson(
          Map<String, dynamic>.from(existingRaw),
        );
      } catch (_) {}
    }
    if (existing != null && existing.sequence > pending.sequence) return;
    final attempts =
        (existing != null &&
            existing.sequence == pending.sequence &&
            existing.subjectId == pending.subjectId)
        ? existing.attempts + 1
        : pending.attempts + 1;
    final now = DateTime.now().millisecondsSinceEpoch;
    final shouldRetry =
        attempts < _maxMetadataRetryAttempts &&
        (failure == WebDavMetadataPendingFailure.transient ||
            failure == WebDavMetadataPendingFailure.conflict ||
            failure == WebDavMetadataPendingFailure.other);
    final retryDelay = Duration(minutes: 1 << (attempts - 1).clamp(0, 3));
    final updated = pending.copyWith(
      attempts: attempts,
      lastAttemptAt: now,
      nextRetryAt: shouldRetry ? now + retryDelay.inMilliseconds : null,
      failure: failure,
      errorMessage: error.toString(),
    );
    entries[key] = updated.toJson();
    appdata.implicitData[_metadataPendingStorageKey] = entries;
    await appdata.writeImplicitData();
    metadataPendingVersion.value++;
    _scheduleMetadataRetry();
  }

  static Future<void> _removePendingMetadataWrite(
    _WebDavPendingMetadataWrite pending,
  ) async {
    final raw = appdata.implicitData[_metadataPendingStorageKey];
    if (raw is! Map) return;
    final key = _pendingMetadataKey(pending.libraryId, pending.comicId);
    final current = raw[key];
    if (current is Map) {
      try {
        final stored = _WebDavPendingMetadataWrite.fromJson(
          Map<String, dynamic>.from(current),
        );
        if (stored.sequence > pending.sequence) return;
      } catch (_) {}
    }
    final entries = <String, dynamic>{
      for (final entry in raw.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
    if (entries.remove(key) == null) return;
    appdata.implicitData[_metadataPendingStorageKey] = entries;
    await appdata.writeImplicitData();
    metadataPendingVersion.value++;
    _scheduleMetadataRetry();
  }

  static WebDavMetadataPendingFailure _metadataPendingFailure(Object error) {
    if (error is WebDavAuthenticationException) {
      return WebDavMetadataPendingFailure.authentication;
    }
    if (error is WebDavTransientException) {
      return WebDavMetadataPendingFailure.transient;
    }
    if (error is WebDavUnsupportedException) {
      return WebDavMetadataPendingFailure.unsupported;
    }
    if (error is WebDavPreconditionFailedException) {
      return WebDavMetadataPendingFailure.conflict;
    }
    if (error is FormatException) {
      return WebDavMetadataPendingFailure.invalidMetadata;
    }
    return WebDavMetadataPendingFailure.other;
  }

  static String _pendingMetadataKey(String libraryId, String comicId) =>
      jsonEncode([libraryId, comicId]);

  static void _scheduleMetadataRetry() {
    _metadataRetryTimer?.cancel();
    _metadataRetryTimer = null;
    final libraryId = WebDavLibraryConfig.fromSettings().libraryId;
    final due = _pendingMetadataWrites()
        .where(
          (pending) =>
              pending.libraryId == libraryId &&
              pending.attempts < _maxMetadataRetryAttempts &&
              pending.nextRetryAt != null,
        )
        .map((pending) => pending.nextRetryAt!)
        .fold<int?>(null, (earliest, value) {
          return earliest == null || value < earliest ? value : earliest;
        });
    if (due == null) return;
    final delay = Duration(
      milliseconds: (due - DateTime.now().millisecondsSinceEpoch).clamp(
        0,
        const Duration(days: 1).inMilliseconds,
      ),
    );
    _metadataRetryTimer = Timer(delay, () {
      _metadataRetryTimer = null;
      unawaited(retryPendingMetadata());
    });
  }

  static bool _shouldAttemptMetadataScrape({
    required _WebDavComicSnapshot? previousSnapshot,
    required bool metadataFilePresent,
    required String scraperVersion,
    required int now,
    required bool automaticScrapingEnabled,
    bool forceMetadataScrape = false,
  }) {
    if (metadataFilePresent) return false;
    if (!automaticScrapingEnabled && !forceMetadataScrape) return false;
    if (forceMetadataScrape) return true;
    if (previousSnapshot == null) return true;
    if (previousSnapshot.metadataScraperVersion != scraperVersion) return true;

    switch (previousSnapshot.metadataScrapeStatus) {
      case 'pending':
        return true;
      case 'noMatch':
      case 'matched':
      case 'notNeeded':
        return false;
      case 'failed':
        final retryAt = previousSnapshot.metadataScrapeRetryAt;
        return retryAt == null || retryAt <= now;
      default:
        return true;
    }
  }

  static bool _looksLikeChapterName(String name) {
    final normalized = name.trim().toLowerCase();
    return RegExp(
      r'^(?:'
      r'\d+(?:[._-]\d+)?|'
      r'第?\s*(?:\d+|[零〇一二三四五六七八九十百两兩]+)\s*(?:话|話|章|卷|册|冊|回|集)(?:[\s._:—–~\[-].*)?|'
      r'\d+\s+第?\s*(?:\d+|[零〇一二三四五六七八九十百两兩]+)\s*(?:话|話|章|卷|册|冊|回|集)?(?:[\s._:—–~\[-].*)?|'
      r'卷\s*(?:\d+|[零〇一二三四五六七八九十百两兩]+)(?:[\s._:—–~\[-].*)?|'
      r'全\s*(?:\d+|[零〇一二三四五六七八九十百两兩]+)\s*(?:卷|册|冊|部|篇)(?:[\s._:—–~\[-].*)?|'
      r'(?:上|中|下|全)\s*(?:卷|册|冊|部|篇)(?:[\s._:—–~\[-].*)?|'
      r'(?:单行本|單行本)\s*\d+(?:[\s._:—–~\[-].*)?|'
      r'(?:ch(?:apter)?|ep(?:isode)?|vol(?:ume)?)\.?\s*\d+(?:[._-]\d+)?(?:[\s._:—–~\[-].*)?|'
      r'序章|终章|終章|番外(?:合集)?|外传|外傳|后日谈|後日談|后记|後記|短篇(?:集)?|特别篇(?:合集)?|附录|附錄|'
      r'prologue|epilogue|extra|extras|bonus|special|omake|side\s*story'
      r')$',
      caseSensitive: false,
    ).hasMatch(normalized);
  }

  /// 串行 + 限速地读取一个目录：任意时刻只允许一个 PROPFIND 在飞，
  /// 两次读取之间至少间隔 [scanIntervalMilliseconds]；失败后退避重试一次。
  static Future<List<WebDavLibraryEntry>> _readDirectoryThrottled(
    WebDavLibraryConfig config,
    String path,
    _WebDavLibrarySyncRun syncRun,
  ) async {
    Future<List<WebDavLibraryEntry>> read() =>
        _activeOps.readDir(config, path).then(List<WebDavLibraryEntry>.from);

    final previous = _directoryReadChain;
    final gate = Completer<void>();
    _directoryReadChain = gate.future;
    await previous;
    try {
      final last = _lastDirectoryReadAt;
      if (last != null) {
        final elapsed = DateTime.now().difference(last).inMilliseconds;
        final wait = scanIntervalMilliseconds - elapsed;
        if (wait > 0) {
          await Future<void>.delayed(Duration(milliseconds: wait));
        }
      }
      _lastDirectoryReadAt = DateTime.now();
      try {
        final entries = await read();
        _throwIfSynchronizationObsolete(syncRun);
        return entries;
      } catch (error) {
        Log.warning(
          'WebDAV Library',
          'Directory read failed on $path, retrying once: $error',
        );
        await Future<void>.delayed(const Duration(milliseconds: 900));
        final entries = await read();
        _throwIfSynchronizationObsolete(syncRun);
        return entries;
      }
    } finally {
      if (!gate.isCompleted) gate.complete();
    }
  }

  static Future<List<_WebDavDiscoveredDirectory>> _discoverComicDirectories(
    WebDavLibraryConfig config, {
    required List<WebDavLibraryEntry> rootEntries,
    required _WebDavLibrarySyncRun syncRun,
    required void Function(String id, String cover) onPreview,
    required Future<void> Function(_WebDavDiscoveredDirectory) onDiscovered,
  }) async {
    final result = <_WebDavDiscoveredDirectory>[];
    final seenArchives = <String>{};
    var inspectedDirectories = 0;
    final maxDirectories =
        discoveryDirectoryLimitOverride ?? _maxDiscoveryDirectories;
    final publishedWorks = <String, _WebDavDiscoveredDirectory>{};
    final directoryEntries = <String, List<WebDavLibraryEntry>>{};

    Future<List<WebDavLibraryEntry>> readDirectory(String id, int depth) async {
      final path = config.childDirectoryPath(id);
      final cached = directoryEntries[path];
      if (cached != null) return cached;
      if (depth > _maxDiscoveryDepth ||
          inspectedDirectories >= maxDirectories) {
        throw FormatException('WebDAV comic discovery limit reached at $id');
      }
      inspectedDirectories++;
      // 云盘服务商普遍对短时间内的密集请求做限流，因此每次目录读取之间强制留出间隔，
      // 并允许一次退避重试，避免单个目录的瞬时失败毁掉整个根目录的扫描结果。
      final entries = List<WebDavLibraryEntry>.from(
        await _readDirectoryThrottled(config, path, syncRun),
      );
      _throwIfSynchronizationObsolete(syncRun);
      directoryEntries[path] = entries;
      return entries;
    }

    Future<_WebDavDiscoveredDirectory> publishWork(
      RemoteComicWork work,
      List<WebDavLibraryEntry> entries,
    ) async {
      final published = publishedWorks[work.id];
      if (published != null) return published;
      for (final volume in work.volumes) {
        seenArchives.add(volume.id);
      }
      final comic = _WebDavDiscoveredDirectory(
        id: work.id,
        entries: entries,
        work: work,
      );
      await onDiscovered(comic);
      publishedWorks[work.id] = comic;
      return comic;
    }

    bool homogeneous(List<WebDavLibraryEntry> files) {
      if (files.isEmpty) return false;
      final names = files
          .map((file) => RemoteComicVolumeName.parse(file.name))
          .toList();
      return names.every((name) => name.numbered) &&
          names
                  .map((name) => remoteComicSeriesKey(name.series))
                  .where((name) => name.isNotEmpty)
                  .toSet()
                  .length <=
              1;
    }

    Future<_WebDavDiscoveredDirectory?> directoryWork(
      String id,
      List<WebDavLibraryEntry> entries,
      int depth,
    ) async {
      if (_imageEntries(
        entries,
      ).any((entry) => !isNamedComicCover(entry.name))) {
        return null;
      }
      final marked = _hasMetadataFile(entries);
      final children = _sortedDirectories(entries);
      if (children.isEmpty ||
          !marked &&
              !children.every(
                (child) => isRemoteComicEditionDirectory(child.name),
              )) {
        return null;
      }
      final direct = _archiveFiles(entries);
      if (direct.isNotEmpty && !marked && !homogeneous(direct)) return null;
      final volumes = [
        for (final file in direct)
          _archiveVolume(
            config,
            file,
            id,
            edition: _directoryName(config.childDirectoryPath(id)),
          ),
      ];
      for (final child in children) {
        final childId = _joinRelativeDirectoryPath(id, child.name);
        final childEntries = await readDirectory(childId, depth + 1);
        final files = _archiveFiles(childEntries);
        if (_sortedDirectories(childEntries).isNotEmpty ||
            _imageEntries(
              childEntries,
            ).any((entry) => !isNamedComicCover(entry.name))) {
          return null;
        }
        if (files.isEmpty) continue;
        if (!marked && !homogeneous(files)) return null;
        volumes.addAll([
          for (final file in files)
            _archiveVolume(config, file, childId, edition: child.name),
        ]);
      }
      if (volumes.length < 2) return null;
      final work = RemoteComicWork(
        directory: config.childDirectoryPath(id),
        title: _directoryName(config.childDirectoryPath(id)),
        volumes: sortRemoteComicVolumes(volumes),
      );
      return publishWork(work, entries);
    }

    Future<List<_WebDavDiscoveredDirectory>> archives(
      List<WebDavLibraryEntry> entries,
      String parent,
    ) async {
      final files = _archiveFiles(entries);
      // 一个目录里的压缩包就是同一部作品的各卷：全部放进同一个详情，按文件名自然
      // 排序。目录里还有子目录时也一样——否则这些卷会被当成一部部独立的书冒到
      // 上一层去。库根目录例外：根下散放的压缩包各自是一本书，硬合成一条就会造出
      // 以库名命名的假合集。
      if (files.length >= 2 &&
          parent.isNotEmpty &&
          !_imageEntries(
            entries,
          ).any((entry) => !isNamedComicCover(entry.name))) {
        final work = RemoteComicWork(
          directory: config.childDirectoryPath(parent),
          title: _directoryName(config.childDirectoryPath(parent)),
          volumes: sortRemoteComicVolumes([
            for (final file in files) _archiveVolume(config, file, parent),
          ]),
        );
        return [await publishWork(work, entries)];
      }
      final comics = <_WebDavDiscoveredDirectory>[];
      for (final file in files) {
        _throwIfSynchronizationObsolete(syncRun);
        final archiveId = _joinRelativeDirectoryPath(parent, file.name);
        if (!seenArchives.add(
          config.childFilePath(config.childDirectoryPath(parent), file.name),
        )) {
          continue;
        }
        final comic = _WebDavDiscoveredDirectory(
          id: archiveId,
          entries: entries,
          eTag: file.eTag,
          modifiedAt: file.modifiedAt,
          archiveFile: file,
        );
        await onDiscovered(comic);
        comics.add(comic);
      }
      return comics;
    }

    final rootWork = await directoryWork('', rootEntries, -1);
    if (rootWork != null) return [rootWork];
    result.addAll(await archives(rootEntries, ''));

    bool hasReadableImages(List<WebDavLibraryEntry> entries) => _imageEntries(
      entries,
    ).any((entry) => !isNamedComicCover(entry.name));

    // 目录里只有 rar/7z/tar/txt 这类当前读不了的格式时，不要把它当成一部漫画
    // 登记（打开才会报 "No images found"），只记一条日志后跳过。mobi/azw3 不在
    // 这里：它们已经能按卷/单本读出来。
    void logUnsupportedFormats(String id, List<WebDavLibraryEntry> entries) {
      const unsupported = {'rar', '7z', 'tar', 'txt'};
      final skipped = [
        for (final entry in entries)
          if (!entry.isDirectory &&
              unsupported.contains(comicFileExtension(entry.name)))
            entry.name,
      ];
      if (skipped.isEmpty) return;
      Log.info(
        'WebDAV Library',
        'Skipping "$id": ${skipped.length} unsupported file(s), '
        'first is "${skipped.first}"',
      );
    }

    Future<List<_WebDavDiscoveredDirectory>> scan({
      required WebDavLibraryEntry directory,
      required String id,
      required List<WebDavLibraryEntry> entries,
      required int depth,
      required bool preserveFallback,
    }) async {
      _throwIfSynchronizationObsolete(syncRun);
      final work = await directoryWork(id, entries, depth);
      if (work != null) return [work];
      // 目录里只有压缩包时，目录本身只是容器：多个压缩包属于同一部作品，合成一条
      // 合集记录。否则同一部作品会以「文件夹」和每个「压缩包」各一条记录的形式
      // 出现在书库里，用户看到的就是一堆重复条目。
      final directArchives = _archiveFiles(entries);
      if (directArchives.length > 1 &&
          !_hasMetadataFile(entries) &&
          _sortedDirectories(entries).isEmpty &&
          !_imageEntries(
            entries,
          ).any((entry) => !isNamedComicCover(entry.name))) {
        final container = RemoteComicWork(
          directory: config.childDirectoryPath(id),
          title: _directoryName(config.childDirectoryPath(id)),
          volumes: sortRemoteComicVolumes([
            for (final file in directArchives) _archiveVolume(config, file, id),
          ]),
        );
        return [await publishWork(container, entries)];
      }
      final archiveComics = await archives(entries, id);
      final chapterArchives = <_WebDavDiscoveredDirectory>[];
      final version = _directoryContentVersion(directory, entries);
      Future<List<_WebDavDiscoveredDirectory>> current({
        Map<String, List<WebDavLibraryEntry>> childEntries = const {},
      }) async {
        final comic = _WebDavDiscoveredDirectory(
          id: id,
          entries: entries,
          childEntries: childEntries,
          eTag: version.eTag,
          modifiedAt: version.modifiedAt,
        );
        await onDiscovered(comic);
        return [comic, ...archiveComics, ...chapterArchives];
      }

      if (_hasMetadataFile(entries) ||
          _imageEntries(
            entries,
          ).any((entry) => !isNamedComicCover(entry.name))) {
        return current();
      }
      final childDirectories = _sortedDirectories(entries);
      if (childDirectories.isEmpty) {
        if (archiveComics.isNotEmpty) return archiveComics;
        if (preserveFallback && hasReadableImages(entries)) return current();
        logUnsupportedFormats(id, entries);
        return const [];
      }

      if (depth >= _maxDiscoveryDepth) {
        Log.warning(
          'WebDAV Library',
          'Discovery depth limit reached while inspecting $id',
        );
        throw FormatException(
          'WebDAV comic discovery depth limit reached at $id',
        );
      }

      if (inspectedDirectories >= maxDirectories) {
        Log.warning(
          'WebDAV Library',
          'Discovery inspection limit reached while inspecting $id',
        );
        throw FormatException(
          'WebDAV comic discovery directory limit reached at $id',
        );
      }
      final children =
          <
            ({
              WebDavLibraryEntry directory,
              String id,
              List<WebDavLibraryEntry> entries,
            })
          >[];
      final childEntriesMap = <String, List<WebDavLibraryEntry>>{};
      final nested = <_WebDavDiscoveredDirectory>[...archiveComics];
      var isCategory = false;
      final namedCover = _findNamedCover(entries);
      var hasPreview = namedCover != null;
      if (namedCover != null) {
        onPreview(
          id,
          config.childFilePath(config.childDirectoryPath(id), namedCover.name),
        );
      }
      for (final child in childDirectories) {
        final childId = _joinRelativeDirectoryPath(id, child.name);
        final childPath = config.childDirectoryPath(childId);
        final childEntries = await readDirectory(childId, depth + 1);
        _throwIfSynchronizationObsolete(syncRun);
        children.add((directory: child, id: childId, entries: childEntries));
        childEntriesMap[child.name] = childEntries;
        final childArchives = await archives(childEntries, childId);
        chapterArchives.addAll(childArchives);
        nested.addAll(childArchives);
        final pages = _imageEntries(
          childEntries,
        ).where((entry) => !isNamedComicCover(entry.name));
        isCategory =
            isCategory ||
            _hasMetadataFile(childEntries) ||
            (pages.isEmpty &&
                childEntries.any(
                  (entry) =>
                      !entry.isDirectory && isRemoteComicArchive(entry.name),
                )) ||
            _sortedDirectories(childEntries).isNotEmpty ||
            (!_looksLikeChapterName(child.name) && pages.isNotEmpty);
        if (!isCategory && !hasPreview && pages.isNotEmpty) {
          final cover = _findNamedCover(childEntries) ?? pages.first;
          onPreview(id, config.childFilePath(childPath, cover.name));
          hasPreview = true;
        }
        if (isCategory) {
          for (final pending in children) {
            nested.addAll(
              await scan(
                directory: pending.directory,
                id: pending.id,
                entries: pending.entries,
                depth: depth + 1,
                preserveFallback: false,
              ),
            );
          }
          children.clear();
        }
      }

      if (!isCategory) {
        final childrenWithImages = children.where(
          (child) => _imageEntries(
            child.entries,
          ).any((entry) => !isNamedComicCover(entry.name)),
        );

        if (childrenWithImages.isNotEmpty) {
          final allImagesLookLikeChapters = childrenWithImages.every(
            (child) => _looksLikeChapterName(child.directory.name),
          );
          if (allImagesLookLikeChapters) {
            Log.info(
              'WebDAV Library',
              'Treating "$id" as comic root because all image child directories match chapter naming',
            );
            return current(childEntries: childEntriesMap);
          }
        } else if (childDirectories.every(
          (child) => _looksLikeChapterName(child.name),
        )) {
          Log.info(
            'WebDAV Library',
            'Treating "$id" as comic root because all child directory names match chapter naming',
          );
          return current(childEntries: childEntriesMap);
        }
      }

      if (nested.isNotEmpty) return nested;
      if (preserveFallback && hasReadableImages(entries)) return current();
      logUnsupportedFormats(id, entries);
      return const [];
    }

    final failedDirectories = <String>{};
    await runThrottledTasks(
      _sortedDirectories(rootEntries),
      concurrency: 2,
      throttleEvery: 0,
      run: (directory) async {
        _throwIfSynchronizationObsolete(syncRun);
        final id = directory.name;
        try {
          final entries = await readDirectory(id, 0);
          _throwIfSynchronizationObsolete(syncRun);

          result.addAll(
            await scan(
              directory: directory,
              id: id,
              entries: entries,
              depth: 0,
              preserveFallback: true,
            ),
          );
          _throwIfSynchronizationObsolete(syncRun);
        } on _WebDavSynchronizationObsoleteException {
          rethrow;
        } catch (error, stackTrace) {
          // 单个子目录失败（限流 / 临时网络错误）时跳过它，不要毁掉整个根目录的结果。
          Log.warning(
            'WebDAV Library',
            'Skipping directory "$id": $error\n$stackTrace',
          );
          failedDirectories.add(id);
        }
      },
    );

    if (failedDirectories.isNotEmpty) {
      Log.warning(
        'WebDAV Library',
        'Skipped ${failedDirectories.length} director${failedDirectories.length == 1 ? 'y' : 'ies'} during scan: ${failedDirectories.take(5).join(', ')}',
      );
    }

    final unique = {
      for (final comic in result) comic.id: comic,
    }.values.toList();
    // 合集记录已经代表了它所有的卷。同一部作品如果既生成了合集、又在上级目录的
    // 归档扫描里各生成一条卷记录，书库里就会出现「合集 + 每个卷」两份重复条目，
    // 因此这里把属于某个合集的卷记录剔除掉。
    final volumePaths = <String>{
      for (final comic in unique)
        if (comic.work != null)
          for (final volume in comic.work!.volumes) volume.id,
    };
    final listed = volumePaths.isEmpty
        ? unique
        : unique
              .where(
                (comic) =>
                    comic.work != null ||
                    comic.archiveFile == null ||
                    !volumePaths.contains(_archivePath(config, comic.id)),
              )
              .toList();
    listed.sort(
      (a, b) =>
          compareComicFileNames(a.work?.title ?? a.id, b.work?.title ?? b.id),
    );
    return listed;
  }

  static ({String? eTag, int? modifiedAt}) _directoryContentVersion(
    WebDavLibraryEntry directory,
    List<WebDavLibraryEntry> entries,
  ) {
    final trackedEntries = entries
        .where((entry) => !_isIgnoredEntry(entry.name))
        .toList();
    final hasReliableValidators =
        trackedEntries.isNotEmpty &&
        trackedEntries.every(
          (entry) => entry.eTag?.isNotEmpty == true || entry.modifiedAt != null,
        );
    if (!hasReliableValidators) return (eTag: null, modifiedAt: null);
    final sorted = List<WebDavLibraryEntry>.from(trackedEntries)
      ..sort((a, b) => compareComicFileNames(a.name, b.name));
    final identity = jsonEncode([
      directory.eTag,
      directory.modifiedAt,
      for (final entry in sorted)
        [entry.name, entry.isDirectory, entry.eTag, entry.modifiedAt],
    ]);
    return (
      eTag: 'venera:${sha256.convert(utf8.encode(identity))}',
      modifiedAt: null,
    );
  }

  static List<WebDavLibraryEntry> _sortedDirectories(
    List<WebDavLibraryEntry> entries,
  ) {
    return entries
        .where((entry) => entry.isDirectory)
        .where((entry) => !_isIgnoredEntry(entry.name))
        .toList()
      ..sort((a, b) => compareComicFileNames(a.name, b.name));
  }

  static bool _hasMetadataFile(
    List<WebDavLibraryEntry> entries, {
    String fileName = _metadataFileName,
  }) {
    return entries.any(
      (entry) =>
          !entry.isDirectory &&
          entry.name.toLowerCase() == fileName.toLowerCase(),
    );
  }

  static String _joinRelativeDirectoryPath(String parent, String name) {
    return parent.isEmpty ? name : '$parent/$name';
  }

  static String _directoryName(String id) {
    final normalized = id.endsWith('/') ? id.substring(0, id.length - 1) : id;
    final separator = normalized.lastIndexOf('/');
    final name = separator < 0 ? normalized : normalized.substring(separator + 1);
    if (!name.startsWith('@local-')) return name;
    final store = (Zone.current[_webDavLibraryContextKey] as _WebDavLibraryContext?)?.config.remoteStore;
    return store is LocalFolderStore ? store.displayName(name) : name;
  }

  static Future<Map<String, dynamic>> getImageLoadingConfig(
    String imageKey,
    String comicId,
    String epId,
  ) async {
    // 空 key 说明这条记录没有封面/图片，拼出来的地址只会是服务器根目录，直接拒绝。
    if (imageKey.trim().isEmpty) return <String, dynamic>{};
    final config = WebDavLibraryConfig.fromSettings();
    final resolved = imageKey.startsWith(_coverKeyPrefix)
        ? await _resolveCoverKey(config, imageKey)
        : imageKey;
    if (resolved == null || resolved.trim().isEmpty) return <String, dynamic>{};
    return _imageLoadingConfigForKey(config, resolved);
  }

  static Future<Map<String, dynamic>> getThumbnailLoadingConfig(
    String imageKey,
    String? comicId,
  ) async {
    if (imageKey.trim().isEmpty) return <String, dynamic>{};
    final config = WebDavLibraryConfig.fromSettings();
    final resolved = imageKey.startsWith(_coverKeyPrefix)
        ? await _resolveCoverKey(config, imageKey)
        : imageKey;
    if (resolved == null || resolved.trim().isEmpty) return <String, dynamic>{};
    return _imageLoadingConfigForKey(config, resolved, thumbnail: true);
  }

  static Future<Map<String, dynamic>> _imageLoadingConfigForKey(
    WebDavLibraryConfig config,
    String imageKey, {
    bool thumbnail = false,
  }) async {
    if (imageKey.startsWith(remoteArchiveImagePrefix) ||
        imageKey.startsWith(remoteComicWorkImagePrefix)) {
      final zone = Zone.current;
      Future<Uint8List> loadBytes(CancelToken token) {
        final priority = RemoteReadContext.current;
        return zone.run(
          () => priority.run(() => _loadArchiveImage(imageKey, token)),
        );
      }

      return {'loadBytes': loadBytes};
    }
    final store = config.remoteStore;
    if (store is LocalFolderStore) {
      Future<Uint8List> loadBytes(CancelToken token) async {
        if (token.isCancelled) throw token.cancelError!;
        final data = await store.bytes(imageKey);
        if (token.isCancelled) throw token.cancelError!;
        return data;
      }
      return {'loadBytes': loadBytes};
    }
    if (thumbnail && imageKey.startsWith('cover.')) {
      return {'headers': config.authHeaders};
    }
    if (config.remoteStore != null) {
      final link = await config.remoteStore!.link(imageKey);
      return {'url': link.url, 'headers': link.headers};
    }
    return {'url': config.fileUrl(imageKey), 'headers': config.authHeaders};
  }

  static Future<String?> _resolveCoverKey(
    WebDavLibraryConfig config,
    String key,
  ) {
    // Virtual keys encode only kind and path. Two libraries can have
    // identical paths but different covers. Look up before parsing the key.
    final cacheKey = (config.cacheKey, key);
    final now = DateTime.now().millisecondsSinceEpoch;
    final cached = _coverCache[cacheKey];
    if (cached != null) {
      final ttl = cached.missing ? 60 * 1000 : _dirListingFreshMs;
      if (now - cached.fetchedAt <= ttl) {
        return Future.value(cached.missing ? null : cached.key);
      }
    }
    final existing = _coverInFlight[cacheKey];
    if (existing != null) return existing;
    final parsed = _parseVirtualCoverKey(key);
    if (parsed == null) return Future.value();
    late final Future<String?> future;
    future = _coverLimiter
        .run(() => _resolveCoverKeyUncached(config, parsed))
        .then<String?>((resolved) {
          _coverCache[cacheKey] = _WebDavResolvedCover(
            resolved,
            DateTime.now().millisecondsSinceEpoch,
            missing: resolved == null,
          );
          return resolved;
        })
        .whenComplete(() {
          if (identical(_coverInFlight[cacheKey], future)) {
            _coverInFlight.remove(cacheKey);
          }
        });
    _coverInFlight[cacheKey] = future;
    return future;
  }

  static Future<String?> _resolveCoverKeyUncached(
    WebDavLibraryConfig config,
    ({String kind, String path}) parsed,
  ) async {
    if (parsed.kind == 'dir') {
      final entries = await _readDirCached(config, parsed.path);
      final direct = _coverFileIn(entries);
      if (direct != null) {
        return config.childFilePath(parsed.path, direct.name);
      }
      for (final child in _sortedDirectories(entries).take(6)) {
        final childPath = config.childDirectoryPathFrom(
          parsed.path,
          child.name,
        );
        final childEntries = await _readDirCached(config, childPath);
        final cover = _coverFileIn(childEntries);
        if (cover != null) {
          return config.childFilePath(childPath, cover.name);
        }
      }
      final archives = _archiveFiles(entries);
      if (archives.isNotEmpty) {
        return _resolveCoverKeyUncached(config, (
          kind: 'archive',
          path: config.childFilePath(parsed.path, archives.first.name),
        ));
      }
      return null;
    }
    if (parsed.kind == 'archive') {
      final id = _stableComicPath(config, parsed.path);
      return _archiveCoverKey(config, id);
    }
    return null;
  }

  /// Resolves an archive cover without running metadata scraping.  Cover
  /// requests must not turn a folder scroll into a metadata job.
  static Future<String?> _archiveCoverKey(
    WebDavLibraryConfig config,
    String id,
  ) async {
    final memoryKey = jsonEncode([config.cacheKey, id]);
    _WebDavComicSnapshot? previous = _snapshotCache[memoryKey];
    if (previous == null) {
      final cached = _cache.find(config.cacheKey, id);
      if (cached?.isReady == true) {
        previous = _normalizeSnapshot(
          config,
          _WebDavComicSnapshot.fromJson(cached!.snapshot!),
        );
      }
    }
    if (previous != null && previous.cover.trim().isNotEmpty) {
      return previous.cover;
    }
    final snapshot = await _buildArchiveSnapshot(
      config,
      id,
      summaryOnly: false,
      scrapeMetadata: false,
      previousSnapshot: previous,
    );
    _snapshotCache[memoryKey] = snapshot;
    _cache.upsertSnapshot(
      config.cacheKey,
      WebDavLibraryCachedComic(
        id: id,
        sortIndex: 0,
        title: snapshot.title,
        author: snapshot.author,
        tags: snapshot.tags,
        cover: snapshot.cover,
        snapshot: snapshot.toJson(),
        remoteETag: null,
        remoteModifiedAt: null,
      ),
    );
    final cover = snapshot.cover.trim();
    return cover.isEmpty ? null : cover;
  }

  static WebDavLibraryEntry? _coverFileIn(
    List<WebDavLibraryEntry> entries,
  ) {
    // Only the first natural-order match matters. Picking the minimum
    // avoids sorting the whole chapter twice for each uncached thumbnail.
    WebDavLibraryEntry? first;
    WebDavLibraryEntry? named;
    for (final entry in entries) {
      final name = entry.name;
      if (entry.isDirectory ||
          isIgnoredComicStorageEntry(name) ||
          !isComicImageFileName(name)) {
        continue;
      }
      if (isNamedComicCover(name)) {
        if (named == null || compareComicFileNames(name, named.name) < 0) {
          named = entry;
        }
      } else if (named == null &&
          (first == null || compareComicFileNames(name, first.name) < 0)) {
        first = entry;
      }
    }
    return named ?? first;
  }

  static List<WebDavLibraryEntry> _imageEntries(
    List<WebDavLibraryEntry> entries,
  ) {
    return sortedComicImageEntries(
      entries.where((entry) => !entry.isDirectory),
      nameOf: (entry) => entry.name,
    );
  }

  static WebDavLibraryEntry? _findNamedCover(List<WebDavLibraryEntry> entries) {
    return findNamedComicCover(
      _imageEntries(entries),
      nameOf: (entry) => entry.name,
    );
  }

  static bool _isIgnoredEntry(String name) {
    return isIgnoredComicStorageEntry(name) || isComicArchiveFileName(name);
  }
}

/// Keep the exact item count alongside the existing page count. The last
/// page can be partial, so multiplying page count by page size overstates it.
class LibraryComicPage extends Res<List<Comic>> {
  const LibraryComicPage(List<Comic> comics, int pages, this.total)
      : super(comics, subData: pages);
  final int total;
}

/// Per-library owner for the established directory/metadata engine.  The
/// legacy static API remains a facade over its implicit legacy state, while
/// each remote library has isolated synchronization, snapshot and write tails.
class WebDavLibraryEngine {
  factory WebDavLibraryEngine({
    required RemoteLibrary library,
    required RemoteFileStore store,
  }) {
    final legacy = library.sourceKey == WebDavLibrarySource.sourceKey
        ? WebDavLibraryConfig.fromSettings()
        : null;
    final context = _WebDavLibraryContext(
      config: WebDavLibraryConfig.forRemoteLibrary(
        library,
        store,
        root: library.directories.first,
        legacyAnchor: legacy?.remotePath,
        legacyCacheKey: legacy?.cacheKey,
      ),
      state: _WebDavLibraryEngineState(),
      ops: const _RemoteFileStoreLibraryOps(),
    );
    return WebDavLibraryEngine._(library, context, store);
  }

  WebDavLibraryEngine._(this.library, this._context, this._store);

  final RemoteLibrary library;
  final _WebDavLibraryContext _context;
  final RemoteFileStore _store;
  Timer? _autoRefreshTimer;
  bool _cancelled = false;
  late final _contexts = <String, _WebDavLibraryContext>{
    _context.config.remotePath: _context,
  };

  T _run<T>(T Function() action) =>
      runZoned(action, zoneValues: {_webDavLibraryContextKey: _context});

  _WebDavLibraryContext _contextFor(String root) => _contexts.putIfAbsent(
    root,
    () => _WebDavLibraryContext(
      config: WebDavLibraryConfig.forRemoteLibrary(
        library,
        _context.config.remoteStore!,
        root: root,
        legacyAnchor: _context.config.legacyAnchor,
        legacyCacheKey: _context.config.legacyCacheKey,
      ),
      state: _context.state,
      ops: const _RemoteFileStoreLibraryOps(),
    ),
  );

  T _runFor<T>(String root, T Function() action) => runZoned(
    action,
    zoneValues: {_webDavLibraryContextKey: _contextFor(root)},
  );

  /// 列出该漫画库中某个目录下的漫画（主页的文件夹入口使用）。
  Future<Res<List<Comic>>> loadComicsInRoot(
    String root,
    int page, {
    bool recheckEmpty = false,
  }) => _runFor(root, () => WebDavLibrarySource._loadComics(
    page, [root], recheckEmpty: recheckEmpty,
  ));

  ValueNotifier<int> get contentVersion => _context.state.contentVersion;
  ValueNotifier<WebDavLibrarySyncStatus> get syncStatus =>
      _context.state.syncStatus;
  String get libraryId => library.id;
  Map<String, String> get failedRoots =>
      WebDavLibraryCache.instance.rootFailures(_context.config.cacheKey);

  bool matches(RemoteLibrary other, StorageAccount account) =>
      library.id == other.id &&
      library.accountId == other.accountId &&
      library.name == other.name &&
      library.directories.toString() == other.directories.toString() &&
      library.autoRefresh == other.autoRefresh &&
      library.refreshIntervalMinutes == other.refreshIntervalMinutes &&
      _store.account.backend == account.backend &&
      _store.account.driver == account.driver &&
      jsonEncode(_store.account.authorization) ==
          jsonEncode(account.authorization);

  String? get statusMessage {
    final failed = failedRoots.keys.toList()..sort();
    if (failed.isEmpty) return null;
    return 'Failed directories: ${failed.join(', ')}';
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _autoRefreshTimer?.cancel();
    _autoRefreshTimer = null;
    _run(() {
      _context.state.disposed = true;
      WebDavLibrarySource._clearMemoryCaches();
      WebDavLibrarySource._invalidateSynchronization();
      WebDavLibrarySource._metadataRetryTimer?.cancel();
      WebDavLibrarySource._metadataRetryTimer = null;
    });
    unawaited(() async {
      try {
        await _store.cancelAll();
      } catch (error, stackTrace) {
        Log.warning('Remote library cancellation', '$error\n$stackTrace');
      }
    }());
    RemoteStorageAccounts.instance.release(_store);
  }

  void initializeAutoRefresh() {
    _autoRefreshTimer?.cancel();
    _autoRefreshTimer = null;
    if (WebDavLibrarySource.isLiveMode) return;
    if (!library.autoRefresh) return;
    final interval = Duration(
      minutes: library.refreshIntervalMinutes.clamp(5, 24 * 60),
    );
    _autoRefreshTimer = Timer.periodic(interval, (_) {
      unawaited(synchronize());
    });
  }

  void checkForAutomaticSync() {
    if (WebDavLibrarySource.isLiveMode) return;
    if (_cancelled || !library.autoRefresh) return;
    final lastSync = WebDavLibraryCache.instance.lastSuccessfulSync(
      _context.config.cacheKey,
    );
    final elapsed = DateTime.now().millisecondsSinceEpoch - lastSync;
    if (lastSync == 0 ||
        elapsed >=
            Duration(
              minutes: library.refreshIntervalMinutes.clamp(5, 24 * 60),
            ).inMilliseconds) {
      unawaited(synchronize());
    }
  }

  void initializeMetadataRetry() =>
      _run(WebDavLibrarySource.initializeMetadataRetry);

  ComicSource create() {
    initializeAutoRefresh();
    return ComicSource(
      library.name,
      library.sourceKey,
      null,
      null,
      null,
      null,
      [
        ExplorePageData(
          library.name,
          ExplorePageType.multiPageComicList,
          (page) => _run(() => WebDavLibrarySource.loadComics(page)),
          null,
          null,
          null,
          changeListenable: contentVersion,
          statusMessage: () => statusMessage,
          onRefresh: () async => synchronize(force: true),
        ),
      ],
      null,
      null,
      (id) => _comicInfo(id),
      null,
      (id, episode) => _comicPages(id, episode),
      (key, comicId, episode) => _imageConfig(key, comicId, episode),
      (key, comicId) => _thumbnailConfig(key, comicId),
      '',
      '',
      '',
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      false,
      false,
      null,
      null,
    );
  }

  /// 漫画所在的实际根目录：优先用索引里记录的归属根目录，找不到才退回第一个目录。
  /// 之前所有访问都用 `library.directories.first`，导致挂在其它目录下的漫画
  /// 取图/取章节时会拼错远端路径（表现为 WebDAV request failed）。
  String _rootForComic(String? comicId) {
    final id = comicId;
    if (id != null && id.isNotEmpty) {
      final root = WebDavLibraryCache.instance.rootOfComic(
        _context.config.cacheKey,
        id,
      );
      if (root != null && root.isNotEmpty) return root;
      final path = id.startsWith(remoteComicWorkPrefix)
          ? RemoteComicWork.location(id).directory
          : id.startsWith('/')
          ? id
          : null;
      if (path != null) {
        final normalized = normalizeWebDavDirectoryPath(path, fallback: '/');
        final roots = List<String>.from(library.directories)
          ..sort((a, b) => b.length.compareTo(a.length));
        for (final candidate in roots) {
          if (normalized == candidate || normalized.startsWith(candidate)) {
            return candidate;
          }
        }
      }
    }
    return _context.config.remotePath;
  }

  Future<Comic?> nextComic(String id) async {
    final root = _rootForComic(id);
    final next = await WebDavLibrarySource._after(
      id, (page) => loadComicsInRoot(root, page),
    );
    if (next != null || _cancelled) return _cancelled ? null : next;
    final roots = library.directories;
    final index = roots.indexOf(root);
    if (index < 0) return null;
    for (final following in roots.skip(index + 1)) {
      if (_cancelled) return null;
      final result = await loadComicsInRoot(following, 1);
      for (final comic in result.data) {
        if (comic.id != id) return comic;
      }
    }
    return null;
  }

  Future<Res<ComicDetails>> _comicInfo(String id) =>
      _runFor(_rootForComic(id), () => WebDavLibrarySource.loadComicInfo(id));

  Future<Res<List<String>>> _comicPages(String id, String? episode) => _runFor(
    _rootForComic(id),
    () => WebDavLibrarySource.loadComicPages(id, episode),
  );

  Future<Map<String, dynamic>> _imageConfig(
    String key,
    String? comicId,
    String? episode,
  ) => _runFor(
    _rootForComic(comicId),
    () => WebDavLibrarySource.getImageLoadingConfig(
      key,
      comicId ?? '',
      episode ?? '',
    ),
  );

  Future<Map<String, dynamic>> _thumbnailConfig(String key, String? comicId) =>
      _runFor(
        _rootForComic(comicId),
        () => WebDavLibrarySource.getThumbnailLoadingConfig(key, comicId ?? ''),
      );

  Future<Res<bool>> synchronize({bool force = false}) async {
    if (_store is LocalFolderStore || WebDavLibrarySource.isLiveMode) {
      return _run(() => WebDavLibrarySource.synchronize(force: force));
    }
    Res<bool>? failure;
    for (final root in library.directories) {
      final result = await _runFor(
        root,
        () => WebDavLibrarySource.synchronize(force: force),
      );
      if (result.error) failure ??= result;
    }
    if (failure != null) contentVersion.value++;
    return failure ?? const Res(true);
  }

  Future<void> writeMetadata(String comicId, ComicMetaData metadata) =>
      _run(() => WebDavLibrarySource.writeMetadata(comicId, metadata));

  Future<Res<WebDavMetadataScrapeResult>> retryMetadataScrape(String comicId) =>
      _run(() => WebDavLibrarySource.retryMetadataScrape(comicId));
}

class WebDavLibraryEngines {
  WebDavLibraryEngines._();

  static final _bySourceKey = <String, WebDavLibraryEngine>{};

  static WebDavLibraryEngine? find(String sourceKey) => _bySourceKey[sourceKey];

  static Future<void> refreshAll() async {
    for (final engine in _bySourceKey.values) {
      await engine.synchronize();
    }
  }

  static void checkAllAutomaticSync() {
    for (final engine in _bySourceKey.values) {
      engine.checkForAutomaticSync();
    }
  }

  static void initializeAllMetadataRetry() {
    for (final engine in _bySourceKey.values) {
      engine.initializeMetadataRetry();
    }
  }

  static void cancelAll() {
    for (final engine in _bySourceKey.values) {
      engine.cancel();
    }
    _bySourceKey.clear();
  }

  static void replace(WebDavLibraryEngine engine) {
    final old = _bySourceKey[engine.library.sourceKey];
    if (!identical(old, engine)) old?.cancel();
    _bySourceKey[engine.library.sourceKey] = engine;
  }

  static void remove(String sourceKey) =>
      _bySourceKey.remove(sourceKey)?.cancel();
}

class _WebDavDiscoveredDirectory {
  const _WebDavDiscoveredDirectory({
    required this.id,
    required this.entries,
    this.childEntries = const {},
    this.eTag,
    this.modifiedAt,
    this.archiveFile,
    this.work,
  });

  final String id;
  final List<WebDavLibraryEntry> entries;
  final Map<String, List<WebDavLibraryEntry>> childEntries;
  final String? eTag;
  final int? modifiedAt;
  final WebDavLibraryEntry? archiveFile;
  final RemoteComicWork? work;
}

class _WebDavPendingMetadataWrite {
  static const _unset = Object();

  const _WebDavPendingMetadataWrite({
    required this.libraryId,
    required this.comicId,
    required this.subjectId,
    required this.metadata,
    required this.sequence,
    this.attempts = 0,
    this.lastAttemptAt,
    this.nextRetryAt,
    this.failure = WebDavMetadataPendingFailure.none,
    this.errorMessage,
  });

  factory _WebDavPendingMetadataWrite.fromJson(Map<String, dynamic> json) {
    final libraryId = json['libraryId'];
    final comicId = json['comicId'];
    final subjectId = json['subjectId'];
    final rawMetadata = json['metadata'];
    if (libraryId is! String ||
        libraryId.isEmpty ||
        comicId is! String ||
        comicId.isEmpty ||
        (subjectId != null && (subjectId is! int || subjectId <= 0)) ||
        rawMetadata is! Map) {
      throw const FormatException('Invalid pending WebDAV metadata write');
    }
    final failureName = json['failure'];
    final failure = WebDavMetadataPendingFailure.values.firstWhere(
      (value) => value.name == failureName,
      orElse: () => WebDavMetadataPendingFailure.other,
    );
    return _WebDavPendingMetadataWrite(
      libraryId: libraryId,
      comicId: comicId,
      subjectId: subjectId as int?,
      metadata: ComicMetaData.fromJson(Map<String, dynamic>.from(rawMetadata)),
      sequence: (json['sequence'] as num?)?.toInt() ?? 0,
      attempts: (json['attempts'] as num?)?.toInt() ?? 0,
      lastAttemptAt: (json['lastAttemptAt'] as num?)?.toInt(),
      nextRetryAt: (json['nextRetryAt'] as num?)?.toInt(),
      failure: failure,
      errorMessage: json['errorMessage'] as String?,
    );
  }

  final String libraryId;
  final String comicId;
  final int? subjectId;
  final ComicMetaData metadata;
  final int sequence;
  final int attempts;
  final int? lastAttemptAt;
  final int? nextRetryAt;
  final WebDavMetadataPendingFailure failure;
  final String? errorMessage;

  WebDavMetadataPendingStatus get status => WebDavMetadataPendingStatus(
    libraryId: libraryId,
    comicId: comicId,
    subjectId: subjectId,
    attempts: attempts,
    lastAttemptAt: lastAttemptAt,
    nextRetryAt: nextRetryAt,
    failure: failure,
    errorMessage: errorMessage,
  );

  _WebDavPendingMetadataWrite copyWith({
    int? attempts,
    int? lastAttemptAt,
    Object? nextRetryAt = _unset,
    WebDavMetadataPendingFailure? failure,
    String? errorMessage,
  }) => _WebDavPendingMetadataWrite(
    libraryId: libraryId,
    comicId: comicId,
    subjectId: subjectId,
    metadata: metadata,
    sequence: sequence,
    attempts: attempts ?? this.attempts,
    lastAttemptAt: lastAttemptAt ?? this.lastAttemptAt,
    nextRetryAt: identical(nextRetryAt, _unset)
        ? this.nextRetryAt
        : nextRetryAt as int?,
    failure: failure ?? this.failure,
    errorMessage: errorMessage ?? this.errorMessage,
  );

  Map<String, dynamic> toJson() => {
    'libraryId': libraryId,
    'comicId': comicId,
    'subjectId': subjectId,
    'metadata': metadata.toJson(),
    'sequence': sequence,
    'attempts': attempts,
    'lastAttemptAt': lastAttemptAt,
    'nextRetryAt': nextRetryAt,
    'failure': failure.name,
    'errorMessage': errorMessage,
  };
}

class _WebDavComicSnapshot {
  const _WebDavComicSnapshot({
    required this.title,
    required this.author,
    required this.description,
    required this.tags,
    required this.cover,
    required this.chapters,
    this.chaptersInspected = true,
    required this.chapterImages,
    required this.metadataChapters,
    required this.rootImages,
    required this.bangumiSubjectId,
    required this.metadataFilePresent,
    required this.metadataScrapeStatus,
    required this.metadataScraperVersion,
    required this.metadataScrapeAttemptedAt,
    required this.metadataScrapeRetryAt,
    required this.metadataScrapeError,
    this.archive,
    this.work,
  });

  final String title;
  final String author;
  final String description;
  final List<String> tags;
  final String cover;
  final Map<String, String> chapters;
  final bool chaptersInspected;
  final Map<String, List<String>> chapterImages;
  final Map<String, ComicChapter> metadataChapters;
  final List<WebDavLibraryEntry> rootImages;
  final int? bangumiSubjectId;
  final bool metadataFilePresent;
  final String metadataScrapeStatus;
  final String metadataScraperVersion;
  final int? metadataScrapeAttemptedAt;
  final int? metadataScrapeRetryAt;
  final String? metadataScrapeError;
  final RemoteArchiveComic? archive;
  final RemoteComicWork? work;

  factory _WebDavComicSnapshot.fromJson(Map<String, dynamic> json) {
    final chapters = json['chapters'];
    final chapterImages = json['chapterImages'] as Map?;
    final metadataChapters = json['metadataChapters'];
    final rootImages = json['rootImages'];
    final metadataFilePresent = json['metadataFilePresent'] == true;
    return _WebDavComicSnapshot(
      title: json['title'] as String,
      work: json['work'] is Map
          ? RemoteComicWork.fromJson(
              Map<String, dynamic>.from(json['work'] as Map),
            )
          : null,
      archive: json['archive'] is Map
          ? RemoteArchiveComic.fromJson(
              Map<String, dynamic>.from(json['archive'] as Map),
            )
          : null,
      author: json['author'] as String? ?? '',
      description: json['description'] as String? ?? '',
      tags: (json['tags'] as List?)?.whereType<String>().toList() ?? const [],
      cover: json['cover'] as String? ?? '',
      chaptersInspected: json['chaptersInspected'] != false,
      chapterImages: {
        if (chapterImages != null)
          for (final entry in chapterImages.entries)
            entry.key as String: List<String>.from(entry.value),
      },
      chapters: chapters is Map
          ? chapters.map(
              (key, value) => MapEntry(key.toString(), value.toString()),
            )
          : const {},
      metadataChapters: metadataChapters is Map
          ? metadataChapters.map(
              (key, value) => MapEntry(
                key.toString(),
                ComicChapter.fromJson(Map<String, dynamic>.from(value as Map)),
              ),
            )
          : const {},
      rootImages: rootImages is List
          ? rootImages
                .whereType<Map>()
                .map(
                  (entry) => WebDavLibraryEntry(
                    name: entry['name'] as String,
                    isDirectory: false,
                    eTag: entry['eTag'] as String?,
                    modifiedAt: entry['modifiedAt'] as int?,
                  ),
                )
                .toList()
          : const [],
      bangumiSubjectId: json['bangumiSubjectId'] as int?,
      metadataFilePresent: metadataFilePresent,
      metadataScrapeStatus:
          json['metadataScrapeStatus'] as String? ??
          (metadataFilePresent ? 'notNeeded' : 'pending'),
      metadataScraperVersion: json['metadataScraperVersion'] as String? ?? '',
      metadataScrapeAttemptedAt: json['metadataScrapeAttemptedAt'] as int?,
      metadataScrapeRetryAt: json['metadataScrapeRetryAt'] as int?,
      metadataScrapeError: json['metadataScrapeError'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    'formatVersion': webDavLibrarySnapshotFormatVersion,
    if (archive != null) 'archive': archive!.toJson(),
    if (work != null) 'work': work!.toJson(),
    'title': title,
    'author': author,
    'description': description,
    'tags': tags,
    'cover': cover,
    'chapters': chapters,
    'chaptersInspected': chaptersInspected,
    'chapterImages': chapterImages,
    'metadataChapters': metadataChapters.map(
      (key, value) => MapEntry(key, value.toJson()),
    ),
    'bangumiSubjectId': bangumiSubjectId,
    'metadataFilePresent': metadataFilePresent,
    'metadataScrapeStatus': metadataScrapeStatus,
    'metadataScraperVersion': metadataScraperVersion,
    'metadataScrapeAttemptedAt': metadataScrapeAttemptedAt,
    'metadataScrapeRetryAt': metadataScrapeRetryAt,
    'metadataScrapeError': metadataScrapeError,
    'rootImages': [
      for (final entry in rootImages)
        {
          'name': entry.name,
          'eTag': entry.eTag,
          'modifiedAt': entry.modifiedAt,
        },
    ],
  };

  int? get pageCount {
    if (work != null) return null;
    if (archive != null) return archive!.pageCount;
    if (!chaptersInspected) return null;
    return rootImages.length +
        chapterImages.values.fold<int>(
          0,
          (total, images) => total + images.length,
        );
  }

  Map<String, List<String>> get detailTags => {
    if (author.trim().isNotEmpty) '作者': [author],
    if (tags.isNotEmpty) '标签': tags,
  };
}

class _WebDavDirListing {
  const _WebDavDirListing(this.entries, this.fetchedAt);

  final List<WebDavLibraryEntry> entries;
  final int fetchedAt;
}

class _WebDavResolvedCover {
  const _WebDavResolvedCover(this.key, this.fetchedAt, {this.missing = false});

  final String? key;
  final int fetchedAt;
  final bool missing;
}

class _AsyncLimiter {
  _AsyncLimiter(this.maxConcurrent);

  final int maxConcurrent;
  int _active = 0;
  final _waiters = <Completer<void>>[];

  Future<T> run<T>(Future<T> Function() action) async {
    if (_active >= maxConcurrent) {
      final waiter = Completer<void>();
      _waiters.add(waiter);
      await waiter.future;
    }
    _active++;
    try {
      return await action();
    } finally {
      _active--;
      if (_waiters.isNotEmpty) {
        _waiters.removeAt(0).complete();
      }
    }
  }
}
