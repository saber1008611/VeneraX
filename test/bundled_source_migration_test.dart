import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/comic_source/bundled_source_migration.dart';

void main() {
  late Directory temp;
  late Directory scripts;
  late Directory backups;
  final old = Uint8List.fromList([1, 2, 3, 4]);
  final next = Uint8List.fromList([4, 5, 6]);
  final custom = Uint8List.fromList([1, 2, 9]);
  String hash(Uint8List bytes) => sha256.convert(bytes).toString();
  File original(String name) => File('${scripts.path}/$name');
  File backup(String name) => File('${backups.path}/$name');
  int loads = 0;
  final entries = {
    'matched.js': (hash(old), hash(next)),
    'custom.js': (hash(old), hash(next)),
    'missing.js': (hash(old), hash(next)),
  };

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('vx-release-migration-');
    scripts = await Directory('${temp.path}/comic_source').create();
    backups = Directory('${temp.path}/backup');
    loads = 0;
  });
  tearDown(() async => await temp.delete(recursive: true));

  Future<void> run({Uint8List? update}) => migrateKnownSources(
    scripts: scripts,
    backups: backups,
    knownUpdates: entries,
    loadUpdate: (_) async {
      loads++;
      return update ?? next;
    },
  );

  test(
    'exact old bytes upgraded with backup; edited/missing files untouched; no rewrite on repeat',
    () async {
      await original('matched.js').writeAsBytes(old);
      await original('custom.js').writeAsBytes(custom);
      await run();
      expect(await original('matched.js').readAsBytes(), next);
      expect(await backup('matched.js').readAsBytes(), old);
      expect(await original('custom.js').readAsBytes(), custom);
      expect(await backup('custom.js').exists(), false);
      expect(await original('missing.js').exists(), false);
      expect(await backup('missing.js').exists(), false);
      expect(loads, 1);
      final changedAt = await original('matched.js').lastModified();
      await run();
      expect(await original('matched.js').lastModified(), changedAt);
      expect(await backup('matched.js').readAsBytes(), old);
      expect(loads, 1);
      expect(await File('${backups.path}/.complete').exists(), true);
      await original('matched.js').writeAsBytes(old); // user restores backup
      await original('missing.js').writeAsBytes(old); // user adds old source
      await run();
      expect(await original('matched.js').readAsBytes(), old);
      expect(await original('missing.js').readAsBytes(), old);
      expect(loads, 1);
    },
  );

  test(
    'invalid candidate rejected before modifying the existing script',
    () async {
      await original('matched.js').writeAsBytes(old);
      await run(update: custom);
      expect(await original('matched.js').readAsBytes(), old);
      expect(await backup('matched.js').exists(), false);
      expect(await File('${backups.path}/.complete').exists(), false);
      await run(); // valid candidate may safely retry prior failed migration.
      expect(await original('matched.js').readAsBytes(), next);
      expect(await File('${backups.path}/.complete').exists(), true);
    },
  );

  test('conflicting backup retained; original not updated', () async {
    await original('matched.js').writeAsBytes(old);
    await backups.create(recursive: true);
    await backup('matched.js').writeAsBytes(custom);
    await run();
    expect(await original('matched.js').readAsBytes(), old);
    expect(await backup('matched.js').readAsBytes(), custom);
    expect(await File('${backups.path}/.complete').exists(), false);
  });

  test(
    'additions are opt-in, skip duplicate keys and respect removal',
    () async {
      await original(
        'different.js',
      ).writeAsString('class Custom { key = "existing"; }');
      Future<void> upgrade() => migrateKnownSources(
        scripts: scripts,
        backups: backups,
        knownUpdates: {
          'new.js': ('', hash(next)),
          'renamed.js': ('', hash(next)),
          'disabled.js': ('', hash(next)),
        },
        additions: const {'new.js': 'new', 'renamed.js': 'existing'},
        loadUpdate: (_) async => next,
      );
      await upgrade();
      expect(await original('new.js').readAsBytes(), next);
      expect(await original('renamed.js').exists(), isFalse);
      expect(await original('disabled.js').exists(), isFalse);
      await original('new.js').delete();
      await upgrade();
      expect(await original('new.js').exists(), isFalse);
    },
  );
}
