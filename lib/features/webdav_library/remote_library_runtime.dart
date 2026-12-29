/// Runtime wiring for cloud-drive comic libraries.
///
/// Ported from Venera-Plus (`lib/app_runtime/init.dart`) without behaviour
/// changes: it keeps one [WebDavLibraryEngine] per configured library, exposes
/// those engines as ordinary [ComicSource]s so explore, category, details,
/// history and the reader treat them like any other source, and re-registers
/// them whenever the storage accounts or the library list change.
library;

import 'dart:convert';

import 'local_folders.dart';

import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/network/proxy.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';

final _engines = <String, WebDavLibraryEngine>{};
String _configurationSignature = '';
bool _initialized = false;

String _signatureOf() => jsonEncode([
  for (final library in RemoteComicLibraryRegistry.read())
    [
      library.id,
      library.sourceKey,
      library.accountId,
      library.directories,
      library.name,
      library.autoRefresh,
      library.refreshIntervalMinutes,
      () {
        final account = RemoteStorageAccounts.instance.account(
          library.accountId,
        );
        return account == null
            ? null
            : [
                account.id,
                account.backend.name,
                account.driver,
                account.authorization,
              ];
      }(),
    ],
]);

/// Builds (or reuses) one engine per configured library and returns the comic
/// sources they expose.
List<ComicSource> remoteLibraryComicSources() {
  final active = <String>{};
  final result = <ComicSource>[];
  for (final library in RemoteComicLibraryRegistry.read()) {
    final account = RemoteStorageAccounts.instance.account(library.accountId);
    // A deleted or not-yet-authorized account must not make every source fail
    // to reload; the library reappears as soon as its account is back.
    if (account == null || !account.isConfigured) continue;
    active.add(library.sourceKey);
    final current = _engines[library.sourceKey];
    final engine = current != null && current.matches(library, account)
        ? current
        : WebDavLibraryEngine(
            library: library,
            store: RemoteStorageAccounts.instance.storeFor(library.accountId),
          );
    if (!identical(engine, current)) current?.cancel();
    _engines[library.sourceKey] = engine;
    WebDavLibraryEngines.replace(engine);
    result.add(engine.create());
  }
  for (final folder in LocalFolders.entries.value) {
    final library = folder.library;
    active.add(library.sourceKey);
    final engine = _engines.putIfAbsent(
      library.sourceKey,
      () => WebDavLibraryEngine(library: library, store: folder),
    );
    WebDavLibraryEngines.replace(engine);
    result.add(engine.create());
  }
  for (final key in _engines.keys.toList()) {
    if (!active.contains(key)) {
      _engines.remove(key)?.cancel();
      WebDavLibraryEngines.remove(key);
    }
  }
  return result;
}

/// Converts the previous WebDAV comic library list (`webdavComicLibraries`)
/// into storage accounts plus cloud libraries, keeping every library's
/// `sourceKey` so favourites, history and read progress keep resolving.
///
/// Idempotent: the flag below is written once the conversion succeeded, and a
/// library whose source key is already known is left alone.
Future<void> _migrateLegacyLibraries() async {
  const flagKey = 'remoteComicLibraryListMigrated';
  if (appdata.settings[flagKey] == true) return;
  final storage = RemoteStorageAccounts.instance;
  final raw = appdata.settings['webdavComicLibraries'];
  final entries = <Map>[];
  if (raw is List) {
    entries.addAll(raw.whereType<Map>());
  } else {
    final single = appdata.settings['webdavComicLibrary'];
    if (single is List && single.length >= 3) {
      entries.add({
        'id': 'legacy',
        'sourceKey': 'webdav_library',
        'name': 'WebDAV',
        'url': single[0],
        'user': single[1],
        'pass': single[2],
        'root': single.length > 3 ? single[3] : '',
        'enabled': true,
      });
    }
  }
  for (final entry in entries) {
    final url = entry['url'] as String? ?? '';
    final user = entry['user'] as String? ?? '';
    final password = entry['pass'] as String? ?? '';
    if (url.isEmpty || user.isEmpty) continue;
    final sourceKey = (entry['sourceKey'] as String?)?.isNotEmpty == true
        ? entry['sourceKey'] as String
        : 'webdav_library';
    if (RemoteComicLibraryRegistry.findBySourceKey(sourceKey) != null) continue;
    try {
      StorageAccount? account;
      for (final candidate in storage.accounts) {
        if (candidate.backend != StorageBackend.webdav) continue;
        if (candidate.authorization['url'] == url &&
            candidate.authorization['user'] == user &&
            candidate.authorization['password'] == password) {
          account = candidate;
          break;
        }
      }
      account ??= await storage.save(
        StorageAccount(
          id: '',
          backend: StorageBackend.webdav,
          driver: 'webdav',
          name: storage.availableName(
            (entry['name'] as String?)?.isNotEmpty == true
                ? entry['name'] as String
                : 'WebDAV',
          ),
          authorization: {'url': url, 'user': user, 'password': password},
        ),
      );
      final root = entry['root'] as String? ?? '';
      await storage.saveLibrary(
        RemoteLibrary(
          id: (entry['id'] as String?)?.isNotEmpty == true
              ? 'legacy-${entry['id']}'
              : '',
          sourceKey: sourceKey,
          accountId: account.id,
          directories: [root.isEmpty ? '/' : root],
          name: (entry['name'] as String?)?.isNotEmpty == true
              ? entry['name'] as String
              : 'WebDAV',
          autoRefresh: entry['enabled'] as bool? ?? true,
          refreshIntervalMinutes: 360,
        ),
      );
    } catch (e, s) {
      Log.error('RemoteStorage migration', e, s);
    }
  }
  appdata.settings[flagKey] = true;
  await appdata.saveData(false);
}

/// Starts the storage runtime and hooks it into [ComicSourceManager].
///
/// Must run before `ComicSourceManager().init()` so the first source scan
/// already sees the libraries.
Future<void> initRemoteStorageRuntime() async {
  if (_initialized) return;
  _initialized = true;
  final storage = RemoteStorageAccounts.instance;
  try {
    storage.configureOpenList(
      EmbeddedOpenListRpc(),
      dataDir: '${App.dataPath}/openlist',
      proxy: await getProxy(),
    );
  } catch (e, s) {
    Log.error('RemoteStorage', e, s);
  }
  try {
    await RemoteComicLibraryRegistry.migrateLegacyWebDavLibrary();
  } catch (e, s) {
    Log.error('RemoteStorage', e, s);
  }
  try {
    await _migrateLegacyLibraries();
  } catch (e, s) {
    Log.error('RemoteStorage', e, s);
  }
  try {
    await LocalFolders.restore();
  } catch (error, stack) {
    Log.error('Local folders', error, stack);
  }
  LocalFolders.entries.addListener(ComicSourceManager().refreshRuntimeSources);
  ComicSourceManager.runtimeSourceProvider = remoteLibraryComicSources;
  _configurationSignature = _signatureOf();
  storage.addListener(_onStorageChanged);
}

void _onStorageChanged() {
  final signature = _signatureOf();
  if (signature == _configurationSignature) return;
  _configurationSignature = signature;
  ComicSourceManager().refreshRuntimeSources();
}

/// Releases library timers and closes the storage drivers.
Future<void> shutdownRemoteStorageRuntime() async {
  if (!_initialized) return;
  _initialized = false;
  LocalFolders.entries.removeListener(ComicSourceManager().refreshRuntimeSources);
  WebDavLibraryEngines.cancelAll();
  _engines.clear();
  RemoteStorageAccounts.instance.removeListener(_onStorageChanged);
  try {
    await RemoteStorageAccounts.instance.close();
  } catch (e, s) {
    Log.error('RemoteStorage', e, s);
  }
}

/// Runs the periodic library refresh check.
void checkRemoteLibrariesForAutomaticSync() =>
    WebDavLibraryEngines.checkAllAutomaticSync();
