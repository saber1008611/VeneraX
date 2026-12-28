import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'startup checks default off and an explicit choice survives reload',
    () async {
      final original = App.dataPath;
      final temp = await Directory.systemTemp.createTemp('venerax-startup-');
      App.dataPath = temp.path;
      addTearDown(() async {
        App.dataPath = original;
        await temp.delete(recursive: true);
      });

      const key = 'checkUpdateOnStart';
      await appdata.doInit();
      expect(appdata.settings[key], isFalse);

      final file = File('${temp.path}/appdata.json');
      await file.writeAsString(
        jsonEncode({
          'settings': {
            'deviceId': 'test',
            key: true,
            'touchedSettings': ['comicGridColumns'],
          },
          'searchHistory': <String>[],
        }),
      );
      await appdata.doInit();
      expect(appdata.settings[key], isFalse);
      expect(await file.exists(), isTrue);

      appdata.settings[key] = true;
      appdata.settings.markTouched(key);
      await appdata.saveData(false);
      appdata.settings[key] = false;
      appdata.settings['touchedSettings'] = <String>[];
      await appdata.doInit();
      expect(appdata.settings[key], isTrue);
      expect(appdata.settings['touchedSettings'], contains(key));
    },
  );
}
