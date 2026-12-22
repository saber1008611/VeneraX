import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/network/download.dart';

class _Task extends DownloadTask {
  _Task(int source, this.id) : comicType = ComicType(source);
  @override
  final String id;
  @override
  final ComicType comicType;
  @override
  bool isPaused = true;
  @override
  bool isError = false;
  int starts = 0;
  @override
  void resume() {
    starts++;
    isPaused = isError = false;
  }

  @override
  void pause() => isPaused = true;
  @override
  void cancel() => LocalManager().removeTask(this);
  @override
  Map<String, dynamic> toJson() => {'id': id};
  @override
  String get title => id;
  @override
  String? get cover => null;
  @override
  String get message => '';
  @override
  double get progress => 0;
  @override
  int get speed => 0;
  @override
  LocalComic toLocalComic() => throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  final manager = LocalManager();
  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('parallel-test-');
    App.dataPath = tmp.path;
    await appdata.init();
  });
  tearDown(() async {
    manager.cancelAll();
    manager.setNetworkBlocked(false);
    await manager.saveCurrentDownloadingTasks();
  });
  tearDownAll(() async {
    await appdata.saveData(false);
    await tmp.delete(recursive: true);
  });
  test(
    'two sources run independently, duplicate IDs only queue once per source',
    () {
      appdata.settings['maxParallelDownloads'] = 1;
      final a = List.generate(3, (i) => _Task(1, '$i'));
      final b = List.generate(3, (i) => _Task(2, '$i'));
      manager.addTasks([...a, ...b, _Task(1, '0')]);
      manager.addTask(_Task(2, '0'));
      expect(manager.downloadingTasks.length, 6);
      expect(a.map((t) => t.starts), [1, 0, 0]);
      expect(b.map((t) => t.starts), [1, 0, 0]);
      manager.pauseTask(a.first);
      expect(a[1].starts, 1);
      manager.resumeTask(a.first);
      expect(a.first.starts, 1);
      manager.removeTask(a[1]);
      expect(a.first.starts, 2);
      manager.moveToFirst(a.last);
      expect(a.last.starts, 1);
      expect(b.first.starts, 1);
      appdata.settings['maxParallelDownloads'] = 2;
      manager.updateDownloadLimit();
      expect(manager.downloadingTasks.where((t) => !t.isPaused), hasLength(4));
      manager.pauseAll();
      manager.resumeAll();
      expect(manager.downloadingTasks.where((t) => !t.isPaused), hasLength(4));
    },
  );
  test('network guard and manual pause also apply to retries', () {
    appdata.settings['maxParallelDownloads'] = 1;
    manager.setNetworkBlocked(true);
    final a = _Task(1, 'a')..isError = true;
    final b = _Task(2, 'b');
    manager.addTasks([a, b]);
    manager.resumeTask(a);
    manager.pauseTask(b);
    expect(a.starts, 0);
    manager.setNetworkBlocked(false);
    expect(a.starts, 1);
    expect(b.starts, 0);
    manager.resumeTask(b);
    expect(b.starts, 1);
  });
}
