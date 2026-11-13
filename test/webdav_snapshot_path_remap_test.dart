import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';

/// 真机证据：旧库的根目录已改成 `/115/画师/`，但落库快照里仍写着
/// `/venera_comics/2_單行本.zip`（该目录在服务器上返回 404），
/// 于是章节与封面全部取不到。读取快照时必须把路径改写到当前根目录。
void main() {
  Map<String, dynamic> legacySnapshot() => jsonDecode('''
  {
    "formatVersion": 10,
    "title": "2_單行本",
    "archive": {
      "path": "/venera_comics/2_單行本.zip",
      "size": 122845268,
      "version": "v1",
      "inspected": true
    },
    "chapters": {},
    "chapterImages": {}
  }
  ''')
      as Map<String, dynamic>;

  test('旧锚点路径改写为当前根目录', () {
    final result = WebDavLibrarySource.debugRemapSnapshotPaths(
      legacySnapshot(),
      root: '/115/画师/',
      anchor: '/venera_comics/',
    );
    expect(
      (result['archive'] as Map)['path'],
      '/115/画师/2_單行本.zip',
    );
    expect((result['archive'] as Map)['size'], 122845268);
  });

  test('已在当前根目录下的路径保持原样', () {
    final json = {
      'archive': {'path': '/115/bika/foo.zip', 'size': 1},
    };
    final result = WebDavLibrarySource.debugRemapSnapshotPaths(
      json,
      root: '/115/bika/',
    );
    expect((result['archive'] as Map)['path'], '/115/bika/foo.zip');
  });

  test('没有锚点但指向别的目录时按文件名重建到当前根目录', () {
    final json = {
      'archive': {'path': '/160部高清漫画/bar.zip', 'size': 1},
    };
    final result = WebDavLibrarySource.debugRemapSnapshotPaths(
      json,
      root: '/115/画师/',
    );
    expect((result['archive'] as Map)['path'], '/115/画师/bar.zip');
  });

  test('合集多卷的归档路径同样被改写', () {
    final json = {
      'work': {
        'id': 'remote-work:abc',
        'volumes': [
          {
            'archive': {'path': '/venera_comics/vol1.zip', 'size': 2},
          },
        ],
      },
    };
    final result = WebDavLibrarySource.debugRemapSnapshotPaths(
      json,
      root: '/115/画师/',
      anchor: '/venera_comics/',
    );
    final volumes = (result['work'] as Map)['volumes'] as List;
    expect(
      ((volumes.first as Map)['archive'] as Map)['path'],
      '/115/画师/vol1.zip',
    );
  });

  test('原始快照对象不会被就地修改', () {
    final json = legacySnapshot();
    WebDavLibrarySource.debugRemapSnapshotPaths(
      json,
      root: '/115/画师/',
      anchor: '/venera_comics/',
    );
    expect((json['archive'] as Map)['path'], '/venera_comics/2_單行本.zip');
  });
}
