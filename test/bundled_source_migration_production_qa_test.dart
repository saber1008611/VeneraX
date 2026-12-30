import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/comic_source/bundled_source_migration.dart';

/// Run against an immutable project copy of the previous official source
/// bytes, never against a live user profile.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const names = <String>[
    'bakamh.js', 'copy_manga.js', 'copy_manga_hot.js', 'dm5.js', 'jm.js',
    'komiic.js', 'lizimh.js', 'manga_dex.js', 'mynos.js', 'picacomic.js',
    'vomicmh.js', 'wnacg.js', 'zaimanhua.js', 'zerobyw33.js',
  ];
  final path = Platform.environment['VENERAX_OLD_SOURCE_FIXTURES'];
  if (path == null) {
    test('project fixture path is supplied', () {}, skip:
      'Set VENERAX_OLD_SOURCE_FIXTURES to an immutable previous official source checkout');
    return;
  }
  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    test('real bundled updates preserve project bytes, custom and missing files on $platform', () async {
      final savedPlatform = debugDefaultTargetPlatformOverride;
      final savedDataPath = App.dataPath;
      final temp = await Directory.systemTemp.createTemp('venerax-official-migration-qa-');
      try {
        debugDefaultTargetPlatformOverride = platform;
        App.dataPath = temp.path;
        final scripts = await Directory('${temp.path}/comic_source').create();
        final backups = Directory('${temp.path}/source_migration_backups/4.42.7');
        final fixture = Directory(path);
        final customName = platform == TargetPlatform.windows ? 'bakamh.js' : 'copy_manga.js';
        final absentName = platform == TargetPlatform.windows ? 'wnacg.js' : 'copy_manga_hot.js';
        final originals = <String, List<int>>{};
        final expected = <String, List<int>>{};
        for (final name in names) {
          final old = await File('${fixture.path}/$name').readAsBytes();
          final asset = await rootBundle.load('assets/source_updates/$name');
          final next = asset.buffer.asUint8List(asset.offsetInBytes, asset.lengthInBytes);
          final file = File('${scripts.path}/$name');
          if (name == absentName) continue;
          final bytes = name == customName ? [...old, 10, 32] : old;
          originals[name] = bytes;
          expected[name] = name == customName ? bytes : next;
          await file.writeAsBytes(bytes, flush: true);
        }
        await migrateBundledSources();
        var migrated = 0;
        final times = <String, DateTime>{};
        for (final name in names) {
          final file = File('${scripts.path}/$name');
          final backup = File('${backups.path}/$name');
          if (name == absentName) {
            expect(await file.exists(), isFalse, reason: name);
            expect(await backup.exists(), isFalse, reason: name);
            continue;
          }
          expect(await file.readAsBytes(), expected[name]!, reason: name);
          times[name] = await file.lastModified();
          if (name == customName || name == 'dm5.js') {
            expect(await backup.exists(), isFalse, reason: name);
          } else {
            expect(await backup.readAsBytes(), originals[name]!, reason: name);
            migrated++;
          }
        }
        expect(migrated, 11);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await migrateBundledSources();
        for (final name in times.keys) {
          expect(await File('${scripts.path}/$name').lastModified(), times[name], reason: 'repeat $name');
        }
        expect(await File('${scripts.path}/$absentName').exists(), isFalse);
        // Once the migration completed, manually restoring a backup is the user's choice.
        final restored = File('${scripts.path}/jm.js');
        await restored.writeAsBytes(originals['jm.js']!, flush: true);
        final restoredAt = await restored.lastModified();
        await migrateBundledSources();
        expect(await restored.readAsBytes(), originals['jm.js']!);
        expect(await restored.lastModified(), restoredAt);
        expect(await File('${backups.path}/jm.js').readAsBytes(), originals['jm.js']!);
      } finally {
        App.dataPath = savedDataPath;
        debugDefaultTargetPlatformOverride = savedPlatform;
        await temp.delete(recursive: true);
      }
    });
  }
}
