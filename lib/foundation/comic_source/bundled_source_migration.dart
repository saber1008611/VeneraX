import 'dart:io';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/services.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/log.dart';

const _knownSourceUpdates = <String, (String, String)>{
  'bakamh.js': (
    '3b5fabf585da2c4b71de4401ca48bf07f2681b1dbfb7b9d965f94f3f02fb1f56',
    'b2d283ed971f3e4b3b5575b61d89b4ff7fdad60d8784c124c4b517db8644c871',
  ),
  'copy_manga.js': (
    '5c5bd949d6f78ab3b75bcc98984d4d78b3570c4b03db01f2c5f4609c18483dc1',
    '8333ab899a4fff622805da27266680f913bbb268d03d3125b6c9c1deebef7d38',
  ),
  'copy_manga_hot.js': (
    '2cee30bc034cf338b1f0ff6a34911a5bb8c4399fc4d96fdffa26530c8d1afad1',
    '75df343e6b2c2c3982894d3b9decb898d2cd3dc8ae520afa01da57808081dc35',
  ),
  'dm5.js': (
    '94be753b694998dcdc7bdf4d0b3c55258e43d1e6c2a04422f2572beb1d147520',
    '94be753b694998dcdc7bdf4d0b3c55258e43d1e6c2a04422f2572beb1d147520',
  ),
  'jm.js': (
    'a468b890f1654d7543ecc57fe020fd2877cc4777f5aa1553c0c244bfa9b5f5e3',
    '5dbc453d164b815780b8d287d93feef7261ab9dfc185642a2a35855986c5cbdd',
  ),
  'komiic.js': (
    '3c6af79c2476b7a2e22f15419348068e15f875241490ee055501db86826073a3',
    'fd25474cb924158ba92f568f83ac2454c6579b30af8db92ee72e07180f122e01',
  ),
  'lizimh.js': (
    'b2dc863ad7cbe9d6f5c4b6e3a1432a65ccdbc64871eb2495d7b10424f6875310',
    '4b2e17f7b49d15d95c9e13e687e3965c0a64840ac03af5efa14c2c13e5171302',
  ),
  'manga_dex.js': (
    'eb697dc87cf1547306bad99ad3a0f3ca5288b29dd69e47c7bd7d12350a95ecab',
    '3fca30f2f61ed0aa89ccbe603397f72a7ea7409e1d8e709eb580f51ecacfbe9f',
  ),
  'mynos.js': (
    '3ce29742cfbe3592c7263cb718066cd236d0fbcb028462c8d4589ba41605ed0c',
    '232db5e03eeb81456fc0cd169112a15c1c774ae953733ba60b50bc3636dfa42e',
  ),
  'picacomic.js': (
    '24393534017be4a7dfaf00e4e12820b534e781256e72b1dd05115d216bc5a874',
    'f95f6a16ba8488c26487e840733295e89a7efbb00666756d906171dadf76bce9',
  ),
  'vomicmh.js': (
    '2e25a0233369336ddf04f4415d03b66e11984cfa38a35bdb55746aaf6d3c8b96',
    '4de4a9f9988b321b07b8e447b1a500093164706d5504954f41f00b8c3f337c7b',
  ),
  'wnacg.js': (
    '4c345400c01151bd17fa8c276a69312686674b1ecf32a11ff8c3ce6451cd224d',
    'b78b3ba6cf9211305aaed02b1bb53d55bd19868a318b59faed49c820811f6dea',
  ),
  'zaimanhua.js': (
    '6188faf985ee9bddb3646a5e3e56655f5c814f130175da7d07f61350dc4f5584',
    '205dd62584de11b2fbc955123586b92461b842f977b5c6929399032a0d846f7f',
  ),
  'zerobyw33.js': (
    '4b28a9970d70647a2138a5cf41f13f758793905c63e6145cb16f23aaf9a90631',
    'cf2a38c76b8b2abaee0562b410895807df67bcc33bcf8c24eeb484855e624945',
  ),
};

/// Upgrade only known versions. A personal release can opt into installing
/// the new source once, without enabling them for general builds.
Future<void> migrateBundledSources({
  bool installAdditions = const bool.fromEnvironment(
    'INSTALL_SOURCE_ADDITIONS',
  ),
}) async {
  if (!App.isWindows && !App.isAndroid) return;
  final scripts = Directory('${App.dataPath}/comic_source');
  Future<Uint8List> loadAsset(String name) async {
    final asset = await rootBundle.load('assets/source_updates/$name');
    return asset.buffer.asUint8List(asset.offsetInBytes, asset.lengthInBytes);
  }

  await migrateKnownSources(
    scripts: scripts,
    backups: Directory('${App.dataPath}/source_migration_backups/4.42.7'),
    knownUpdates: _knownSourceUpdates,
    loadUpdate: loadAsset,
  );
  await migrateKnownSources(
    scripts: scripts,
    backups: Directory('${App.dataPath}/source_migration_backups/4.43.2'),
    knownUpdates: {
      'jm.js': (
        '1f6a9640ce15dc14c4ea08f2cb7787cfdce9b74d40c5c6d25cf0593727eb6619',
        '5dbc453d164b815780b8d287d93feef7261ab9dfc185642a2a35855986c5cbdd',
      ),
      'mynos.js': (
        '2265aaa91a9ea0997dd75a07d2c6355d1b18096d04aa5469af5f4c90123cc147',
        '232db5e03eeb81456fc0cd169112a15c1c774ae953733ba60b50bc3636dfa42e',
      ),
      'zaimanhua.js': (
        '9d3cdd31888d2af04a565f5ee9c5389b821d14d21126fcfaaa4b3b1b3a904928',
        '205dd62584de11b2fbc955123586b92461b842f977b5c6929399032a0d846f7f',
      ),
      'bilimanga.js': (
        '',
        '5d843106275de3baed97e54213e48bba1e255b1057011992ca5a1badf308f086',
      ),
    },
    loadUpdate: loadAsset,
    // Also recognize official scripts installed from the repository or a
    // previous local release. Unrecognized bytes still belong to the user.
    previousHashes: const {
      'jm.js': {
        '0b1faffd5998e43dccd96593be894207c9f31cc10b12c0036f2c9734ff084852',
        '8393484b6e6f2e436c600c672e16bb7d544284349459c0fc198cfa4e3f5ed08e',
      },
      'mynos.js': {
        'b16f8e7c97f687f2125c9c7dd833f470b2bf699fe3e7d644b15ce9472928a207',
      },
      'zaimanhua.js': {
        '76548e1294e53f80acceff4bc765ad41ed1065ca345cc94c44ee4259d1b4c2da',
        'fb0b9311ac08dfe630ce30756090e19c05ad3814492a02324d1e201268c9833c',
      },
    },
    additions: installAdditions
        ? const {'bilimanga.js': 'bilimanga'}
        : const {},
  );
  await migrateKnownSources(
    scripts: scripts,
    backups: Directory('${App.dataPath}/source_migration_backups/4.43.5'),
    knownUpdates: {
      'hitomi.js': (
        '08aa8a6fb5dd29b9c3b0163bf826ef91ecc87e1c73082338c7ee5c4683780dd0',
        '79cf59309c9a9d159e75df0843f68c64ec61726378f0c2ebf684f5908542e182',
      ),
      'mynos.js': (
        '6e71254ad2b5a523acff448a35a343188551029137e8f93402a4ba6160ba3a28',
        '232db5e03eeb81456fc0cd169112a15c1c774ae953733ba60b50bc3636dfa42e',
      ),
    },
    loadUpdate: loadAsset,
  );
  await migrateKnownSources(
    scripts: scripts,
    backups: Directory('${App.dataPath}/source_migration_backups/4.43.9'),
    knownUpdates: {
      'mynos.js': (
        '2728ff0da400dcddb4422030f351c5249712ab52d3942abb612e36e5696cc309',
        '232db5e03eeb81456fc0cd169112a15c1c774ae953733ba60b50bc3636dfa42e',
      ),
    },
    loadUpdate: loadAsset,
  );
}

Future<void> migrateKnownSources({
  Map<String, String> additions = const {},
  Map<String, Set<String>> previousHashes = const {},
  required Directory scripts,
  required Directory backups,
  required Map<String, (String, String)> knownUpdates,
  required Future<Uint8List> Function(String) loadUpdate,
}) async {
  // Mark completed files (including intentional no-ops) individually. If one
  // file fails, later launches may retry only that file, never already handled
  // files a user might have manually restored from a backup.
  await backups.create(recursive: true);
  final completion = File('${backups.path}/.complete');
  if (await completion.exists()) return;
  var failed = false;
  for (final entry in knownUpdates.entries) {
    final name = entry.key;
    final marker = File('${backups.path}/.$name.complete');
    if (await marker.exists()) continue;
    try {
      await _migrateOneSource(
        scripts: scripts,
        backups: backups,
        additionKey: additions[name],
        previousHashes: previousHashes[name] ?? const {},
        name: name,
        oldHash: entry.value.$1,
        newHash: entry.value.$2,
        loadUpdate: loadUpdate,
      );
      await marker.create(exclusive: true);
    } catch (error, stack) {
      failed = true;
      Log.error('Source migration', error, stack);
    }
  }
  if (!failed) await completion.create(exclusive: true);
}

Future<void> _migrateOneSource({
  required Directory scripts,
  required Directory backups,
  required String name,
  required String? additionKey,
  required Set<String> previousHashes,
  required String oldHash,
  required String newHash,
  required Future<Uint8List> Function(String) loadUpdate,
}) async {
  if (oldHash == newHash) return;
  final file = File('${scripts.path}/$name');
  final type = await FileSystemEntity.type(file.path, followLinks: false);
  if (type == FileSystemEntityType.notFound && additionKey != null) {
    await scripts.create(recursive: true);
    final key = RegExp("""\\bkey\\s*=\\s*["']$additionKey["']""");
    await for (final other in scripts.list(followLinks: false)) {
      if (other is File &&
          other.path.endsWith('.js') &&
          key.hasMatch(await other.readAsString()))
        return;
    }
    final bytes = await loadUpdate(name);
    if (sha256.convert(bytes).toString() != newHash) {
      throw StateError('New source asset failed integrity check');
    }
    await file.create(exclusive: true);
    try {
      await file.writeAsBytes(bytes, flush: true);
    } catch (_) {
      await file.delete();
      rethrow;
    }
    return;
  }
  if (type != FileSystemEntityType.file || oldHash.isEmpty) {
    return; // Do not create an absent source or follow links.
  }
  final oldBytes = await file.readAsBytes();
  final actualHash = sha256.convert(oldBytes).toString();
  if (actualHash != oldHash && !previousHashes.contains(actualHash)) return;
  final nextBytes = await loadUpdate(name);
  if (sha256.convert(nextBytes).toString() != newHash) {
    throw StateError('Source update asset failed integrity check');
  }
  final backup = File('${backups.path}/$name');
  if (!await backup.exists()) {
    await backup.create(exclusive: true);
    await backup.writeAsBytes(oldBytes, flush: true);
  }
  if (sha256.convert(await backup.readAsBytes()).toString() != actualHash) {
    throw StateError('Source update backup differs from original');
  }
  final scratch = await scripts.createTemp('.source-migration-');
  try {
    final candidate = File('${scratch.path}/candidate');
    await candidate.writeAsBytes(nextBytes, flush: true);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        sha256.convert(await file.readAsBytes()).toString() != actualHash) {
      return; // The source changed since it was first read; preserve it.
    }
    await candidate.rename(file.path);
  } finally {
    final candidate = File('${scratch.path}/candidate');
    if (await candidate.exists()) await candidate.delete();
    if (await scratch.exists()) await scratch.delete();
  }
}
