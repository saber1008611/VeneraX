import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:venera/foundation/appdata.dart';

import 'models.dart';
import 'openlist_rpc.dart';
import 'remote_file_store.dart';
import 'webdav_file_store.dart';
import '../webdav.dart';

const remoteStorageAccountsSetting = 'remoteStorageAccounts';
const remoteLibrariesSetting = 'remoteLibraries';

class RemoteStorageAccounts with ChangeNotifier {
  RemoteStorageAccounts({OpenListRpcClient? openListRpc})
    : _openListRpc = openListRpc;
  static final instance = RemoteStorageAccounts();
  OpenListRpcClient? _openListRpc;
  Future<void>? _initialization;
  String? _dataDir;
  String? _proxy;
  final _uuid = const Uuid();
  final _activeStores = <String, Set<RemoteFileStore>>{};

  void configureOpenList(
    OpenListRpcClient rpc, {
    String? dataDir,
    String? proxy,
  }) {
    _openListRpc = rpc;
    _dataDir = dataDir;
    _proxy = proxy;
  }

  /// Shared by background startup and operations requested before it completes.
  Future<void> ensureInitialized() {
    final pending = _initialization;
    if (pending != null) return pending;
    final dataDir = _dataDir;
    if (dataDir == null) return Future.value();
    return initialize(dataDir: dataDir, proxy: _proxy);
  }

  Future<void> initialize({required String dataDir, String? proxy}) {
    final rpc = _openListRpc;
    if (rpc == null) return Future.value();
    _dataDir = dataDir;
    _proxy = proxy;
    return _initialization ??= _initialize(rpc, dataDir, proxy).catchError((
      Object error,
    ) {
      _initialization = null;
      throw error;
    });
  }

  Future<void> _initialize(
    OpenListRpcClient rpc,
    String dataDir,
    String? proxy,
  ) async {
    _throwRpcError(
      await rpc.invoke('initialize', {
        'dataDir': dataDir,
        if (proxy != null && proxy.isNotEmpty)
          'proxy': proxy.contains('://') ? proxy : 'http://$proxy',
      }),
    );
    await _refreshNativeAccounts();
  }

  Future<void> updateProxy(String? proxy) async {
    _proxy = proxy;
    final rpc = _openListRpc;
    final dataDir = _dataDir;
    if (rpc == null || dataDir == null) return;
    await ensureInitialized();
    _throwRpcError(
      await rpc.invoke('initialize', {
        'dataDir': dataDir,
        if (proxy != null && proxy.isNotEmpty)
          'proxy': proxy.contains('://') ? proxy : 'http://$proxy',
      }),
    );
  }

  List<StorageAccount> get accounts => _readAccounts();
  List<RemoteLibrary> get libraries => _readLibraries();
  bool isNameInUse(String name, {String? excludingId}) => accounts.any(
    (account) =>
        account.id != excludingId &&
        _accountNameKey(account.name) == _accountNameKey(name),
  );
  String availableName(String name) => _availableAccountName(name, accounts);
  StorageAccount? account(String id) {
    for (final value in accounts) {
      if (value.id == id) return value;
    }
    return null;
  }

  Future<void> migrateLegacyWebDavLocations() async {
    final values = accounts;
    final legacyLibraryAccounts = libraries
        .where((library) => library.accountId.startsWith('legacy-'))
        .map((library) => library.accountId)
        .toSet();
    var changed = false;
    for (final (setting, locationKey, directory) in [
      ('webdav', 'syncRemoteLocation', '/VeneraPlus/'),
      (
        'backupWebdav',
        'backupRemoteLocation',
        appdata.settings['backupWebdavPath'] as String? ?? '/venera_backup/',
      ),
    ]) {
      final previousLocation = appdata.settings[locationKey];
      if (previousLocation is Map &&
          values.any((value) => value.id == previousLocation['accountId'])) {
        continue;
      }
      final raw = appdata.settings[setting];
      if (raw is! List ||
          raw.length != 3 ||
          raw.any((item) => item is! String)) {
        continue;
      }
      final endpoint = WebDavEndpoint(
        url: raw[0] as String,
        user: raw[1] as String,
        password: setting == 'backupWebdav'
            ? (raw[2] as String).trim()
            : raw[2] as String,
      );
      if (!endpoint.isValid) continue;
      StorageAccount? selected;
      for (final value in values.where(
        (a) => a.backend == StorageBackend.webdav,
      )) {
        if (setting == 'webdav' && legacyLibraryAccounts.contains(value.id)) {
          continue;
        }
        final existing = WebDavEndpoint(
          url: value.authorization['url'] as String? ?? '',
          user: value.authorization['user'] as String? ?? '',
          password: value.authorization['password'] as String? ?? '',
        );
        if (existing.url == endpoint.url &&
            existing.user == endpoint.user &&
            existing.password == endpoint.password) {
          selected = value;
          break;
        }
      }
      selected ??= StorageAccount(
        id:
            previousLocation is Map &&
                previousLocation['accountId'] is String &&
                (previousLocation['accountId'] as String).isNotEmpty
            ? previousLocation['accountId'] as String
            : _uuid.v4(),
        backend: StorageBackend.webdav,
        driver: 'webdav',
        name: setting == 'webdav' ? 'WebDAV同步' : 'WebDAV',
        authorization: {
          'url': endpoint.url,
          'user': endpoint.user,
          'password': endpoint.password,
        },
      );
      if (!values.any((a) => a.id == selected!.id)) values.add(selected);
      appdata.settings[locationKey] = RemoteLocation(
        accountId: selected.id,
        directory:
            previousLocation is Map && previousLocation['directory'] is String
            ? previousLocation['directory'] as String
            : directory,
      ).toJson();
      appdata.settings[setting] = const [];
      changed = true;
    }
    if (appdata.settings['legacyWebDavAccountNamesMigrated'] != true) {
      final syncLocation = appdata.settings['syncRemoteLocation'];
      for (var index = 0; index < values.length; index++) {
        final value = values[index];
        if (value.backend != StorageBackend.webdav || value.name != 'WebDAV') {
          continue;
        }
        final isLibrary = legacyLibraryAccounts.contains(value.id);
        final isSync =
            syncLocation is Map && syncLocation['accountId'] == value.id;
        if (!isLibrary && !isSync) continue;
        values[index] = value.copyWith(
          name: isLibrary ? 'WebDAV漫画库' : 'WebDAV同步',
        );
        if (isLibrary && isSync) {
          // The previous migration reused the library account for sync. Keep
          // the library identity and give the sync destination its own account.
          final syncAccount = StorageAccount(
            id: _uuid.v4(),
            backend: value.backend,
            driver: value.driver,
            name: 'WebDAV同步',
            authorization: value.authorization,
            status: value.status,
            statusMessage: value.statusMessage,
          );
          values.add(syncAccount);
          appdata.settings['syncRemoteLocation'] = {
            ...syncLocation,
            'accountId': syncAccount.id,
          };
        }
      }
      appdata.settings['legacyWebDavAccountNamesMigrated'] = true;
      changed = true;
    }
    if (!changed) return;
    appdata.settings[remoteStorageAccountsSetting] = values
        .map((value) => value.toJson())
        .toList();
    await appdata.saveData(false);
    notifyListeners();
  }

  Future<StorageAccount> save(StorageAccount value) async {
    value = value.copyWith(name: value.name.trim());
    if (isNameInUse(value.name, excludingId: value.id)) {
      throw ArgumentError('An account with this name already exists.');
    }
    var account = value.id.isEmpty
        ? StorageAccount(
            id: _uuid.v4(),
            backend: value.backend,
            driver: value.driver,
            name: value.name,
            authorization: value.authorization,
            status: value.status,
            statusMessage: value.statusMessage,
          )
        : value;
    var previous = this.account(account.id);
    final replacesQuarkOpen =
        previous?.backend == StorageBackend.openlist &&
        account.backend == StorageBackend.openlist &&
        previous?.driver == 'QuarkOpen' &&
        account.driver == 'Quark';
    if (previous != null &&
        (previous.backend != account.backend ||
            previous.driver != account.driver) &&
        !replacesQuarkOpen) {
      throw ArgumentError(
        'Storage account backend and driver cannot be changed',
      );
    }
    RemoteStorageException? initializationError;
    if (account.backend == StorageBackend.openlist && _openListRpc != null) {
      try {
        await ensureInitialized();
      } on RemoteStorageException catch (error) {
        initializationError = error;
      }
    }
    if (previous != null &&
        previous.backend == StorageBackend.openlist &&
        initializationError == null &&
        jsonEncode(previous.authorization) ==
            jsonEncode(account.authorization)) {
      await _refreshNativeAccounts();
      final refreshed = this.account(account.id);
      if (refreshed != null) {
        previous = refreshed;
        account = refreshed.copyWith(
          name: account.name,
          status: account.status,
          statusMessage: account.statusMessage,
          clearStatusMessage: account.statusMessage == null,
        );
      }
    }
    if (previous != null &&
        (previous.driver != account.driver ||
            previous.backend != account.backend ||
            jsonEncode(previous.authorization) !=
                jsonEncode(account.authorization))) {
      await _cancelStores(account.id);
    }
    final values = accounts.where((item) => item.id != account.id).toList()
      ..add(account);
    appdata.settings[remoteStorageAccountsSetting] = values
        .map((item) => item.toJson())
        .toList();
    await appdata.saveData();
    final rpc = _openListRpc;
    if (account.backend == StorageBackend.openlist && rpc != null) {
      try {
        if (initializationError != null) throw initializationError;
        final response = await rpc.invoke('saveAccount', {
          'id': account.id,
          'driver': account.driver,
          'name': account.name,
          'addition': account.authorization,
        });
        _throwRpcError(response);
      } on RemoteStorageException catch (error) {
        final pending = account.copyWith(
          status: error.isAuthorizationFailure
              ? StorageAuthorizationStatus.invalid
              : StorageAuthorizationStatus.unknown,
          statusMessage: error.message,
        );
        appdata.settings[remoteStorageAccountsSetting] = [
          ...values
              .where((item) => item.id != pending.id)
              .map((item) => item.toJson()),
          pending.toJson(),
        ];
        await appdata.saveData(false);
        notifyListeners();
        return pending;
      }
    }
    notifyListeners();
    return account;
  }

  Future<void> remove(String id) async {
    final previous = account(id);
    if (previous?.backend == StorageBackend.openlist) {
      try {
        await ensureInitialized();
      } on RemoteStorageException {
        // Local removal remains possible when the native core is unavailable.
      }
    }
    await _cancelStores(id);
    final rpc = _openListRpc;
    if (previous?.backend == StorageBackend.openlist && rpc != null) {
      try {
        _throwRpcError(await rpc.invoke('cancelAccount', {'accountId': id}));
        _throwRpcError(await rpc.invoke('deleteAccount', {'id': id}));
      } catch (_) {}
    }
    appdata.settings[remoteStorageAccountsSetting] = accounts
        .where((item) => item.id != id)
        .map((item) => item.toJson())
        .toList();
    for (final key in const ['syncRemoteLocation', 'backupRemoteLocation']) {
      final value = appdata.settings[key];
      if (value is Map && value['accountId'] == id) {
        appdata.settings[key] = null;
      }
    }
    await appdata.saveData();
    notifyListeners();
  }

  RemoteFileStore storeFor(String accountId) {
    final value = account(accountId);
    if (value == null) {
      throw ArgumentError.value(
        accountId,
        'accountId',
        'Unknown storage account',
      );
    }
    final store = open(value);
    (_activeStores[accountId] ??= {}).add(store);
    return store;
  }

  void release(RemoteFileStore store) {
    _activeStores[store.account.id]?.remove(store);
  }

  /// Stops outstanding transfers and releases native OpenList drivers. The
  /// account manager remains reusable if this process later initializes again.
  Future<void> close() async {
    final stores = _activeStores.values.expand((items) => items).toList();
    _activeStores.clear();
    try {
      await Future.wait(stores.map((store) => store.cancelAll()));
    } finally {
      final rpc = _openListRpc;
      try {
        try {
          await _initialization;
        } on RemoteStorageException {
          // A failed initialization still needs its native resources closed.
        }
        if (rpc != null) _throwRpcError(await rpc.invoke('close', const {}));
      } finally {
        _initialization = null;
        _dataDir = null;
        _proxy = null;
      }
    }
  }

  Future<void> updateStatus(StorageAccount value) async {
    final current = account(value.id);
    if (current == null) return;
    final updated = current.copyWith(
      status: value.status,
      statusMessage: value.statusMessage,
      clearStatusMessage: value.statusMessage == null,
    );
    appdata.settings[remoteStorageAccountsSetting] = [
      ...accounts
          .where((item) => item.id != updated.id)
          .map((item) => item.toJson()),
      updated.toJson(),
    ];
    await appdata.saveData(false);
    notifyListeners();
  }

  RemoteFileStore open(StorageAccount account) {
    final delegate = switch (account.backend) {
      StorageBackend.local => throw UnsupportedError('Local folders are device-only'),
      StorageBackend.webdav => WebDavFileStore(account),
      StorageBackend.openlist => OpenListFileStore(
        account,
        _openListRpc ?? _UnavailableOpenListRpc(),
        waitForInitialization: ensureInitialized,
      ),
    };
    return _StatusTrackingStore(delegate, _recordResult);
  }

  Future<void> _recordResult(StorageAccount account, Object? error) async {
    final current = this.account(account.id);
    if (current == null) return;
    StorageAccount? updated;
    if (error == null && current.authorizationIsKnownInvalid) {
      updated = current.copyWith(
        status: StorageAuthorizationStatus.valid,
        clearStatusMessage: true,
      );
    } else if (error is RemoteStorageException &&
        error.isAuthorizationFailure) {
      updated = current.copyWith(
        status: StorageAuthorizationStatus.invalid,
        statusMessage: error.message,
      );
    }
    if (updated != null) await updateStatus(updated);
  }

  Future<void> _cancelStores(String accountId) async {
    final stores =
        _activeStores.remove(accountId)?.toList() ?? const <RemoteFileStore>[];
    await Future.wait(stores.map((store) => store.cancelAll()));
  }

  /// Called by app-data export plumbing. It obtains rotated native additions,
  /// then exports only account credentials rather than OpenList's database.
  Future<List<Map<String, dynamic>>> beforeExportSettings() async {
    if (!accounts.any((item) => item.backend == StorageBackend.openlist)) {
      return accounts.map((item) => item.toJson()).toList();
    }
    try {
      await ensureInitialized();
      await _refreshNativeAccounts();
    } on RemoteStorageException {
      // Keep ordinary local/WebDAV backup export available while a pending
      // OpenList account cannot be reached.
    }
    return accounts.map((item) => item.toJson()).toList();
  }

  Future<Map<String, Map<String, dynamic>>?> _readNativeAdditions() async {
    final rpc = _openListRpc;
    if (rpc == null) return null;
    final response = await rpc.invoke('accounts', const {});
    final data = response['data'];
    if (data is! Map || data['accounts'] is! List) return null;
    final additions = <String, Map<String, dynamic>>{};
    for (final item in data['accounts'] as List) {
      if (item is Map && item['id'] is String && item['addition'] is Map) {
        additions[item['id'] as String] = (item['addition'] as Map).map(
          (key, value) => MapEntry('$key', value),
        );
      }
    }
    return additions;
  }

  Future<void> _refreshNativeAccounts() async {
    final rpc = _openListRpc;
    if (rpc == null) return;
    final additions = await _readNativeAdditions();
    if (additions == null) return;
    final current = accounts;
    final localIds = current.map((item) => item.id).toSet();
    for (final nativeId in additions.keys.where(
      (id) => !localIds.contains(id),
    )) {
      try {
        await rpc.invoke('deleteAccount', {'id': nativeId});
      } catch (_) {}
    }
    var saved = false;
    for (final account in current.where((item) {
      final addition = additions[item.id];
      return item.backend == StorageBackend.openlist &&
          (addition == null ||
              (item.driver == '123 Open' &&
                  _tokenUpdatedAt(item.authorization) >
                      _tokenUpdatedAt(addition)));
    })) {
      try {
        _throwRpcError(
          await rpc.invoke('saveAccount', {
            'id': account.id,
            'driver': account.driver,
            'name': account.name,
            'addition': account.authorization,
          }),
        );
        saved = true;
      } on RemoteStorageException {
        // A pending native account must not make local or WebDAV snapshots
        // impossible to export. Its stored authorization remains available for
        // a later core initialization.
      }
    }
    final latest = saved
        ? await _readNativeAdditions() ?? additions
        : additions;
    final updated = current.map((account) {
      final addition = latest[account.id];
      return addition == null
          ? account
          : applyNativeAuthorization(account, addition);
    }).toList();
    appdata.settings[remoteStorageAccountsSetting] = updated
        .map((item) => item.toJson())
        .toList();
    await appdata.saveData(false);
  }

  /// Capture before importing app-data because importing settings may replace
  /// the current value before credentials are merged.
  List<StorageAccount> captureLocalAccounts() => List.unmodifiable(accounts);

  /// Retains local credentials, except for newer synchronized 123 authorizations
  /// and replacements for explicitly invalid accounts.
  Future<void> mergeImportedSettings(
    Object? raw, {
    List<StorageAccount>? localBeforeImport,
  }) async {
    if (raw is! List) return;
    final incoming = raw
        .whereType<Map>()
        .map((item) => StorageAccount.fromJson(item))
        .where((item) => item.isConfigured)
        .toList();
    if (incoming.any((item) => item.backend == StorageBackend.openlist)) {
      try {
        await ensureInitialized();
      } on RemoteStorageException {
        // Imported credentials are retained for a later initialization.
      }
    }
    final local = localBeforeImport ?? accounts;
    final aliases = <String, String>{};
    final merged = mergeRemoteStorageAccounts(
      local,
      incoming,
      idAliases: aliases,
    );
    final replacedIds = aliases.entries
        .where((entry) => entry.key != entry.value)
        .map((entry) => entry.value)
        .toSet();
    final nativeUpdates = merged.where((value) {
      final existing = _accountById(local, value.id);
      return existing == null ||
          replacedIds.contains(value.id) ||
          (existing.backend == value.backend &&
              existing.driver == value.driver &&
              (existing.authorizationIsKnownInvalid ||
                  (value.driver == '123 Open' &&
                      jsonEncode(existing.authorization) !=
                          jsonEncode(value.authorization))));
    }).toList();
    for (final entry in aliases.entries.where(
      (entry) => entry.key != entry.value,
    )) {
      await _cancelStores(entry.key);
    }
    _remapAccountReferences(aliases);
    appdata.settings[remoteStorageAccountsSetting] = merged
        .map((item) => item.toJson())
        .toList();
    await appdata.saveData(false);
    final rpc = _openListRpc;
    if (rpc != null) {
      for (final value in nativeUpdates.where(
        (item) => item.backend == StorageBackend.openlist,
      )) {
        try {
          await _cancelStores(value.id);
          _throwRpcError(
            await rpc.invoke('saveAccount', {
              'id': value.id,
              'driver': value.driver,
              'name': value.name,
              'addition': value.authorization,
            }),
          );
        } catch (_) {
          // An unavailable core must not roll back the remaining app-data import.
        }
      }
      for (final entry in aliases.entries.where(
        (entry) => entry.key != entry.value,
      )) {
        final previous = _accountById([...local, ...incoming], entry.key);
        if (previous?.backend != StorageBackend.openlist) continue;
        try {
          _throwRpcError(
            await rpc.invoke('cancelAccount', {'accountId': entry.key}),
          );
          _throwRpcError(await rpc.invoke('deleteAccount', {'id': entry.key}));
        } catch (_) {
          // Local references remain valid while the core is unavailable.
        }
      }
    }
  }

  void _remapAccountReferences(Map<String, String> aliases) {
    for (final key in const ['syncRemoteLocation', 'backupRemoteLocation']) {
      final location = appdata.settings[key];
      if (location is Map && aliases.containsKey(location['accountId'])) {
        appdata.settings[key] = {
          ...location,
          'accountId': aliases[location['accountId']],
        };
      }
    }
    final libraries = appdata.settings[remoteLibrariesSetting];
    if (libraries is List) {
      appdata.settings[remoteLibrariesSetting] = [
        for (final library in libraries)
          if (library is Map && aliases.containsKey(library['accountId']))
            {...library, 'accountId': aliases[library['accountId']]}
          else
            library,
      ];
    }
  }

  Future<RemoteLibrary> saveLibrary(RemoteLibrary value) async {
    final id = value.id.isEmpty ? _uuid.v4() : value.id;
    final library = RemoteLibrary(
      id: id,
      sourceKey: value.sourceKey.isEmpty
          ? 'remote_library_$id'
          : value.sourceKey,
      accountId: value.accountId,
      directories: value.directories,
      name: value.name,
      autoRefresh: value.autoRefresh,
      refreshIntervalMinutes: value.refreshIntervalMinutes,
    ).normalized();
    final values = libraries.where((item) => item.id != library.id).toList()
      ..add(library);
    appdata.settings[remoteLibrariesSetting] = values
        .map((item) => item.toJson())
        .toList();
    await appdata.saveData(false);
    notifyListeners();
    return library;
  }

  Future<void> removeLibrary(String id) async {
    appdata.settings[remoteLibrariesSetting] = libraries
        .where((item) => item.id != id)
        .map((item) => item.toJson())
        .toList();
    await appdata.saveData(false);
    notifyListeners();
  }

  List<StorageAccount> _readAccounts() => _readList(
    appdata.settings[remoteStorageAccountsSetting],
    StorageAccount.fromJson,
  );
  List<RemoteLibrary> _readLibraries() => _readList(
    appdata.settings[remoteLibrariesSetting],
    RemoteLibrary.fromJson,
  );
}

/// Matches accounts by ID or by unique name within the same backend and driver.
/// 123 accounts take the newest complete authorization; other accounts retain
/// local credentials unless explicitly invalid.
List<StorageAccount> mergeRemoteStorageAccounts(
  Iterable<StorageAccount> local,
  Iterable<StorageAccount> incoming, {
  Map<String, String>? idAliases,
}) {
  final merged = <StorageAccount>[];
  final aliases = idAliases ?? <String, String>{};
  for (final value in [...local, ...incoming]) {
    var index = merged.indexWhere(
      (item) => item.id == (aliases[value.id] ?? value.id),
    );
    if (index < 0 && value.name.trim().isNotEmpty) {
      index = merged.indexWhere(
        (item) =>
            _accountNameKey(item.name) == _accountNameKey(value.name) &&
            item.backend == value.backend &&
            item.driver == value.driver,
      );
    }
    if (index < 0) {
      merged.add(value.copyWith(name: value.name.trim()));
      aliases[value.id] = value.id;
      continue;
    }
    final existing = merged[index];
    if (existing.backend != value.backend || existing.driver != value.driver) {
      continue;
    }
    // Both devices select the same survivor even when they import in reverse order.
    final id = existing.id.compareTo(value.id) <= 0 ? existing.id : value.id;
    for (final entry in aliases.entries.toList()) {
      if (entry.value == existing.id) aliases[entry.key] = id;
    }
    aliases[existing.id] = id;
    aliases[value.id] = id;
    final useIncoming = existing.driver == '123 Open'
        ? !value.authorizationIsKnownInvalid &&
              _hasActualAuthorization(value.authorization) &&
              (_tokenUpdatedAt(value.authorization) >
                      _tokenUpdatedAt(existing.authorization) ||
                  (existing.authorizationIsKnownInvalid &&
                      _tokenUpdatedAt(value.authorization) ==
                          _tokenUpdatedAt(existing.authorization) &&
                      _authorizationTokensChanged(
                        existing.authorization,
                        value.authorization,
                      )))
        : existing.authorizationIsKnownInvalid;
    if (useIncoming) {
      merged[index] = existing.copyWith(
        id: id,
        name: value.name.trim(),
        authorization: value.authorization,
        status: value.status,
        statusMessage: value.statusMessage,
        clearStatusMessage: value.statusMessage == null,
      );
    } else {
      merged[index] = existing.copyWith(id: id, name: value.name.trim());
    }
  }
  final named = <StorageAccount>[];
  for (final value in merged) {
    named.add(value.copyWith(name: _availableAccountName(value.name, named)));
  }
  return named;
}

String _accountNameKey(String name) => name.trim().toLowerCase();

String _availableAccountName(
  String preferredName,
  List<StorageAccount> values,
) {
  final name = preferredName.trim();
  bool used(String candidate) => values.any(
    (value) => _accountNameKey(value.name) == _accountNameKey(candidate),
  );
  if (!used(name)) return name;
  var number = 2;
  while (used('$name ($number)')) {
    number++;
  }
  return '$name ($number)';
}

StorageAccount? _accountById(Iterable<StorageAccount> values, String id) {
  for (final value in values) {
    if (value.id == id) return value;
  }
  return null;
}

List<T> _readList<T>(
  Object? raw,
  T Function(Map<Object?, Object?> value) converter,
) {
  if (raw is! List) return <T>[];
  final values = <T>[];
  for (final item in raw) {
    if (item is Map) values.add(converter(item));
  }
  return values;
}

bool _hasActualAuthorization(Map<String, dynamic> value) {
  for (final key in const [
    'access_token',
    'refresh_token',
    'AccessToken',
    'RefreshToken',
  ]) {
    if ((value[key] as String? ?? '').isNotEmpty) return true;
  }
  return false;
}

StorageAccount applyNativeAuthorization(
  StorageAccount account,
  Map<String, dynamic> authorization,
) {
  if (account.driver == '123 Open' &&
      _tokenUpdatedAt(account.authorization) > _tokenUpdatedAt(authorization)) {
    return account;
  }
  final rotated =
      _hasActualAuthorization(authorization) &&
      _authorizationTokensChanged(account.authorization, authorization);
  return account.copyWith(
    authorization: authorization,
    status: rotated && account.authorizationIsKnownInvalid
        ? StorageAuthorizationStatus.unknown
        : account.status,
    clearStatusMessage: rotated && account.authorizationIsKnownInvalid,
  );
}

int _tokenUpdatedAt(Map<String, dynamic> authorization) =>
    (authorization['token_updated_at'] as num?)?.toInt() ?? 0;

bool _authorizationTokensChanged(
  Map<String, dynamic> previous,
  Map<String, dynamic> current,
) {
  for (final key in const [
    'access_token',
    'refresh_token',
    'AccessToken',
    'RefreshToken',
  ]) {
    final next = current[key] as String? ?? '';
    if (next.isNotEmpty && next != (previous[key] as String? ?? '')) {
      return true;
    }
  }
  return false;
}

class _StatusTrackingStore implements RemoteFileStore {
  _StatusTrackingStore(this._delegate, this._record);
  final RemoteFileStore _delegate;
  final Future<void> Function(StorageAccount account, Object? error) _record;
  @override
  StorageAccount get account => _delegate.account;
  Future<T> _run<T>(Future<T> Function() operation) async {
    try {
      final value = await operation();
      await _record(account, null);
      return value;
    } catch (error) {
      await _record(account, error);
      rethrow;
    }
  }

  @override
  Future<void> test() => _run(_delegate.test);
  @override
  Future<List<RemoteEntry>> list(String directory) =>
      _run(() => _delegate.list(directory));
  @override
  Future<RemoteEntry> stat(String path) => _run(() => _delegate.stat(path));
  @override
  Future<RemoteLink> link(String path) => _run(() => _delegate.link(path));
  @override
  Future<RemoteTextFile> readText(String path) =>
      _run(() => _delegate.readText(path));
  @override
  Future<RemoteWriteResult> writeText(
    String path,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  }) => _run(
    () => _delegate.writeText(
      path,
      content,
      createOnly: createOnly,
      ifMatch: ifMatch,
      ifUnmodifiedSince: ifUnmodifiedSince,
    ),
  );
  @override
  Future<void> upload(
    String localPath,
    String remotePath, {
    void Function(RemoteTransferProgress progress)? onProgress,
  }) => _run(
    () => _delegate.upload(localPath, remotePath, onProgress: onProgress),
  );
  @override
  Future<void> download(
    String remotePath,
    String localPath, {
    void Function(RemoteTransferProgress progress)? onProgress,
  }) => _run(
    () => _delegate.download(remotePath, localPath, onProgress: onProgress),
  );
  @override
  Future<void> mkdir(String path) => _run(() => _delegate.mkdir(path));
  @override
  Future<void> delete(String path) => _run(() => _delegate.delete(path));
  @override
  Future<void> cancel(String taskId) => _delegate.cancel(taskId);
  @override
  Future<void> cancelAll() => _delegate.cancelAll();
}

class _UnavailableOpenListRpc implements OpenListRpcClient {
  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async => {
    'error': {
      'code': 'unavailable',
      'message': 'OpenList native core is unavailable',
    },
  };
}

void _throwRpcError(Map<String, dynamic> response) {
  final error = response['error'];
  if (error is Map) {
    throw RemoteStorageException(
      error['message'] as String? ?? 'OpenList operation failed',
      code: error['code']?.toString(),
    );
  }
}
