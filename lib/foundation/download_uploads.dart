import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_saf/flutter_saf.dart';
import 'package:path/path.dart' as p;
import 'package:venera/network/download_webdav.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';
import 'package:venera/network/webdav.dart';
import 'package:venera/utils/io.dart';

import 'app.dart';
import 'comic_type.dart';
import 'download_cbz.dart';
import 'download_keepalive.dart';
import 'local.dart';
import 'image_translation/pre_translation_tasks.dart';
import 'image_translation/translated_download.dart';
import 'image_translation/translation_service.dart';

class CbzUpload {
  CbzUpload(this.record, {this.error});
  final Map<String, dynamic> record;
  String? error;
  String get name => record['name'];
  String get title => record['title'];
  String get digest => record['digest'];
  String get chapter => record['chapter'];
  Map<String, dynamic> toJson() => {'record': record, 'error': error};
}

WebDavEndpoint _endpoint(StorageAccount account) => WebDavEndpoint(
  url: account.authorization['url'] as String? ?? '',
  user: account.authorization['user'] as String? ?? '',
  password: account.authorization['password'] as String? ?? '',
);

String _target(StorageAccount account, String folder) {
  final ep = _endpoint(account);
  return downloadHash(jsonEncode([account.id, ep.url, ep.user, folder]));
}

/// Device-local opt-in only. Account secrets are always taken from the existing
/// account store. Never sync the delete switch or retarget queued files.
class DownloadUploads extends ChangeNotifier {
  static final instance = DownloadUploads();
  String get _path => p.join(App.dataPath, 'cbz_uploads.json');
  bool enabled = false;
  bool deleteAfter = false;
  bool blocked = false;
  String directory = '';
  String accountId = '';
  String _binding = '';
  String? notice;
  final jobs = <CbzUpload>[];
  CbzUpload? active;
  bool verifying = false;
  double progress = 0;
  DownloadWebDav? _client;
  int _generation = 0;
  bool _running = false;

  List<StorageAccount> get accounts => RemoteStorageAccounts.instance.accounts
      .where((a) => a.backend == StorageBackend.webdav)
      .toList();
  StorageAccount? get selected =>
      accounts.where((a) => a.id == accountId).firstOrNull;
  bool get configured {
    final account = selected;
    return account != null &&
        directory.isNotEmpty &&
        _binding == _target(account, directory);
  }

  String? get destinationKey => configured ? _binding : null;

  DownloadWebDav clientFor(String destination) {
    if (destinationKey != destination || blocked) {
      throw const UploadError('Upload stopped');
    }
    return DownloadWebDav(_endpoint(selected!));
  }

  void restore() {
    final file = File(_path);
    if (!file.existsSync()) return;
    try {
      final data = jsonDecode(file.readAsStringSync());
      directory = data['directory'];
      accountId = data['account'];
      _binding = data['target'];
      for (final item in data['jobs']) {
        jobs.add(CbzUpload(item['record'], error: item['error']));
      }
      deleteAfter = data['delete'] == true;
      enabled = data['enabled'] == true;
      unawaited(_pump());
    } catch (_) {
      enabled = deleteAfter = false;
      notice = 'Upload queue unavailable';
    }
  }

  bool _save() {
    try {
      writeStringAtomicSync(
        _path,
        jsonEncode({
          'enabled': enabled,
          'delete': deleteAfter,
          'directory': directory,
          'account': accountId,
          'target': _binding,
          'jobs': jobs,
        }),
      );
      return true;
    } catch (_) {
      enabled = deleteAfter = false;
      notice = 'Upload queue unavailable';
      return false;
    } finally {
      notifyListeners();
    }
  }

  void setBlocked(bool value) {
    blocked = value;
    if (value) {
      _stop();
    } else {
      unawaited(_pump());
    }
    notifyListeners();
  }

  void _stop() {
    _generation++;
    _client?.abort();
  }

  void configure(StorageAccount account, String folder) {
    _stop();
    for (final job in jobs) {
      job.record['delete'] = false;
    }
    accountId = account.id;
    directory = folder;
    _binding = _target(account, folder);
    enabled = deleteAfter = false;
    notice = null;
    _save();
  }

  void enable(bool value) {
    enabled = value && configured;
    if (!enabled) {
      _stop();
      setDeletion(false);
    }
    if (_save()) unawaited(_pump());
  }

  void setDeletion(bool value) {
    deleteAfter = value && enabled;
    if (!deleteAfter) {
      for (final job in jobs) {
        job.record['delete'] = false;
      }
    }
    _save();
  }

  /// A stopped translation must never make a pending translated upload
  /// eligible, especially when its policy would remove the original file.
  void cancelTranslations(
    Set<String> taskIds, {
    String? comicId,
    String? sourceKey,
  }) {
    final type = sourceKey == null ? null : ComicType.fromKey(sourceKey).value;
    final linked = jobs.where((job) {
      final task = job.record['translationTask'];
      return task != null &&
          (taskIds.contains(task) ||
              (comicId != null &&
                  type != null &&
                  job.record['id'] == comicId &&
                  job.record['type'] == type));
    }).toList();
    if (linked.isEmpty) return;
    if (linked.contains(active)) _stop();
    jobs.removeWhere(linked.contains);
    _watchWaitingJobs();
    _save();
  }

  void cancel(CbzUpload job) {
    if (active == job) _stop();
    jobs.remove(job);
    _watchWaitingJobs();
    _save();
  }

  void retry(CbzUpload job) {
    if (job == active || job.record['target'] != _binding) return;
    job.error = null;
    if (_save()) unawaited(_pump());
  }

  bool sameTarget(CbzUpload job) => job.record['target'] == _binding;

  void enqueue(PackedDownload packed, {PreTranslationTask? translation}) {
    if (!enabled) return;
    final comic = packed.comic;
    for (final chapter in packed.chapters) {
      final job = CbzUpload({
        'target': _binding,
        'root': LocalManager().path,
        'id': comic.id,
        'type': comic.comicType.value,
        'title': comic.title,
        'created': comic.createdAt.millisecondsSinceEpoch,
        'book': comic.directory,
        'chapter': chapter.chapter,
        'name': chapter.fileName,
        'digest': chapter.digest,
        'delete': deleteAfter,
        if (translation != null) ...{
          'translationTask': translation.id,
          'scope': ImageTranslationService.chapterScopePrefix(
            comic.sourceKey,
            comic.id,
            comic.hasChapters ? chapter.chapter : '0',
            config: translation.config,
          ),
        },
      });
      if (!jobs.any(
        (j) =>
            j.digest == job.digest &&
            j.record['scope'] == job.record['scope'] &&
            sameTarget(j) &&
            j.record['book'] == comic.directory &&
            j.name == job.name,
      )) {
        jobs.add(job);
      }
    }
    if (_save()) unawaited(_pump());
  }

  LocalComic _resolve(CbzUpload job) {
    final r = job.record;
    final manager = LocalManager();
    final comic = manager.find(r['id'], ComicType(r['type']));
    if (comic == null ||
        comic.comicType == ComicType.local ||
        comic.directory != r['book'] ||
        !safeDownloadName(comic.directory) ||
        manager.path != r['root'] ||
        !safeDownloadName(job.name) ||
        !job.name.endsWith('.cbz') ||
        comic.createdAt.millisecondsSinceEpoch != r['created'] ||
        (comic.hasChapters &&
            !comic.downloadedChapters.contains(job.chapter)) ||
        (comic.isSingleCbz
            ? comic.directory != job.name
            : !job.name.endsWith(DownloadCbz.suffix(job.chapter)))) {
      throw const UploadError('Local CBZ changed');
    }
    final file = File(
      comic.isSingleCbz ? comic.baseDir : p.join(comic.baseDir, job.name),
    );
    if (file is! AndroidFile) {
      final root = Directory(manager.path).resolveSymbolicLinksSync();
      final expected = p.join(
        root,
        comic.isSingleCbz ? '' : comic.directory,
        job.name,
      );
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          !p.equals(file.resolveSymbolicLinksSync(), expected) ||
          !p.isWithin(root, file.resolveSymbolicLinksSync())) {
        throw const UploadError('Local CBZ changed');
      }
    }
    return comic;
  }

  bool waitingForTranslation(CbzUpload job) {
    final id = job.record['translationTask'];
    return id != null &&
        PreTranslationTaskManager.instance.currentTasks.any(
          (task) => task.id == id,
        );
  }

  bool _watching = false;
  void _onTranslationChanged() {
    if (jobs.any(
      (job) =>
          job.error == null && sameTarget(job) && !waitingForTranslation(job),
    )) {
      unawaited(_pump());
    }
  }

  void _watchWaitingJobs() {
    final watch = jobs.any(
      (job) => job.error == null && waitingForTranslation(job),
    );
    if (watch == _watching) return;
    _watching = watch;
    final manager = PreTranslationTaskManager.instance;
    if (watch) {
      manager.addListener(_onTranslationChanged);
    } else {
      manager.removeListener(_onTranslationChanged);
    }
  }

  Future<void> _pump() async {
    if (_running || blocked || !enabled) return;
    _running = true;
    try {
      while (enabled && !blocked) {
        final job = jobs
            .where(
              (j) =>
                  j.error == null && sameTarget(j) && !waitingForTranslation(j),
            )
            .firstOrNull;
        if (job == null) break;
        active = job;
        progress = 0;
        verifying = false;
        final generation = _generation;
        bool allowed() =>
            _generation == generation &&
            enabled &&
            !blocked &&
            active == job &&
            sameTarget(job);
        // A crash mid-write must require manual retry, even after restarting.
        job.error = 'Upload interrupted';
        if (!_save()) break;
        DownloadKeepAlive.instance.refresh();
        Directory? work;
        try {
          if (!configured) {
            throw const UploadError('Select the destination again');
          }
          final comic = _resolve(job);
          final file = File(
            comic.isSingleCbz ? comic.baseDir : p.join(comic.baseDir, job.name),
          );
          var upload = (file, job.digest);
          final scope = job.record['scope'];
          if (job.record['translationTask'] != null || scope != null) {
            if (scope is! String) {
              throw const UploadError('Translation incomplete');
            }
            if (await cbzDigest(file) != job.digest) {
              throw const UploadError('Local CBZ changed');
            }
            final cache = await Directory(
              App.cachePath,
            ).create(recursive: true);
            work = await cache.createTemp('translated-upload-');
            upload = await translatedDownload(
              comic: comic,
              chapter: job.chapter,
              scope: scope,
              original: file,
              work: work,
              allowed: allowed,
            );
            if (!allowed()) throw const UploadError('Upload stopped');
          }
          final client = _client = DownloadWebDav(_endpoint(selected!));
          final verify = deleteAfter && job.record['delete'] == true;
          await client.create(
            file: upload.$1,
            digest: upload.$2,
            directory: directory,
            book: comic.isSingleCbz ? null : downloadName(comic.title),
            name: comic.isSingleCbz
                ? '${downloadName(comic.title)}.cbz'
                : job.name,
            verify: verify,
            allowed: allowed,
            progress: (fraction, reading) {
              if (verifying != reading ||
                  (fraction - progress).abs() >= 0.01 ||
                  fraction == 1) {
                progress = fraction;
                verifying = reading;
                notifyListeners();
              }
            },
          );
          if (!allowed()) throw const UploadError('Upload stopped');
          notice = 'Upload complete';
          if (verify && deleteAfter && job.record['delete'] == true) {
            if (await cbzDigest(file) != job.digest) {
              throw const UploadError('Local CBZ changed');
            }
            final current = _resolve(job);
            if (allowed() &&
                configured &&
                deleteAfter &&
                job.record['delete'] == true &&
                !DownloadCbz.inUse(current) &&
                !LocalManager().isDownloading(current.id, current.comicType)) {
              File(file.path).deleteSync();
              LocalManager().forgetUploadedChapter(current, job.chapter);
              if (scope is String) {
                try {
                  await ImageTranslationService.instance.discardRenderedScope(
                    scope,
                  );
                } catch (e) {
                  // The verified move already succeeded. Normal cache expiry
                  // can reclaim any remaining renders without repeating it.
                  debugPrint('Translated image cache cleanup failed: $e');
                }
              }
            } else {
              notice = 'Uploaded, local copy retained';
            }
          }
          jobs.remove(job);
        } catch (e) {
          job.error = e is UploadError ? e.message : 'Upload failed';
        } finally {
          await work?.deleteIgnoreError(recursive: true);
          active = null;
          _client = null;
          _save();
          DownloadKeepAlive.instance.refresh();
        }
      }
    } finally {
      _running = false;
      active = null;
      _watchWaitingJobs();
    }
  }
}
