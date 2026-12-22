import 'dart:async';
import 'package:flutter/material.dart';
import 'package:venera/network/remote_storage/remote_read_scheduler.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/image_provider/cloud_grid_cover.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/utils/translations.dart';
import 'webdav_library_source.dart';

class FolderCoverJob extends ChangeNotifier {
  FolderCoverJob({required this.load, required this.prepare});

  final Future<Res<List<Comic>>> Function(int page) load;
  final Future<bool> Function(Comic comic) prepare;
  int total = 0, fetched = 0, skipped = 0, failed = 0;
  int get processed => fetched + skipped + failed;
  bool cancelled = false;
  bool started = false;
  bool error = false;
  bool done = false;
  final _clock = Stopwatch();

  void updateProgress({bool force = false}) {
    if (!force && _clock.isRunning && _clock.elapsedMilliseconds < 200) return;
    _clock
      ..reset()
      ..start();
    notifyListeners();
  }

  Future<void> run(VoidCallback notify) async {
    for (var page = 1; !cancelled; page++) {
      final result = await load(page);
      if (cancelled) return;
      if (result.error) throw StateError('Unable to load folder'.tl);
      final pages = result.subData as int? ?? page;
      if (result is LibraryComicPage) total = result.total;
      if (page >= pages) total = processed + result.data.length;
      notify();
      for (final comic in result.data) {
        if (cancelled) return;
        try {
          if (comic.cover.trim().isEmpty) throw StateError('Missing cover');
          bool created;
          try {
            created = await prepare(comic);
          } catch (_) {
            if (cancelled) return;
            await Future<void>.delayed(const Duration(milliseconds: 350));
            if (cancelled) return;
            created = await prepare(comic);
          }
          if (created) {
            fetched++;
          } else {
            skipped++;
          }
        } catch (_) {
          failed++;
        }
        if (!cancelled) notify();
      }
      if (page >= pages) break;
    }
  }
}

/// Independent of the home route. Only one batch is active across all roots.
class FolderCoverQueue extends ChangeNotifier {
  static final instance = FolderCoverQueue();
  final _jobs = <String, FolderCoverJob>{};
  bool _running = false;

  FolderCoverJob? operator [](String key) => _jobs[key];

  void fetch(String key, WebDavLibraryEngine engine, String root) {
    late final FolderCoverJob job;
    bool stop() {
      if (WebDavLibraryEngines.find(engine.library.sourceKey) != engine) {
        job.cancelled = true;
      }
      return job.cancelled;
    }

    job = FolderCoverJob(
      load: (page) async {
        if (stop()) return const Res([], subData: 1);
        return RemoteReadContext(
          priority: RemoteReadPriority.backgroundCover,
        ).run(() => engine.loadComicsInRoot(root, page, recheckEmpty: true));
      },
      prepare: (comic) => CloudGridCover.prepare(
        comic.cover,
        comic.sourceKey,
        comic.id,
        shouldStop: stop,
      ),
    );
    enqueue(key, job);
  }

  void enqueue(String key, FolderCoverJob job) {
    if (_jobs[key]?.done == false) return;
    _jobs[key] = job;
    notifyListeners();
    if (!_running) unawaited(_drain());
  }

  void cancel(String key) {
    final job = _jobs.remove(key);
    if (job == null) return;
    job.cancelled = true;
    notifyListeners();
  }

  void cancelAll() {
    for (final job in _jobs.values) {
      job.cancelled = true;
    }
    _jobs.clear();
    notifyListeners();
  }

  Future<void> _drain() async {
    _running = true;
    try {
      while (true) {
        final entry = _jobs.entries.where((e) => !e.value.started).firstOrNull;
        if (entry == null) return;
        final job = entry.value;
        job.started = true;
        job.updateProgress(force: true);
        try {
          await job.run(job.updateProgress);
        } catch (_) {
          job.error = true;
        }
        job.done = true;
        void remove() {
          if (_jobs[entry.key] != job) return;
          _jobs.remove(entry.key);
          notifyListeners();
        }

        if (!job.cancelled && (job.error || job.failed > 0)) {
          job.updateProgress(force: true);
          Timer(const Duration(seconds: 5), remove);
        } else {
          remove();
        }
      }
    } finally {
      _running = false;
    }
  }
}

class FolderCoverOverlay extends StatelessWidget {
  const FolderCoverOverlay({required this.folderKey, super.key});

  final String folderKey;

  @override
  Widget build(BuildContext context) {
    final queue = FolderCoverQueue.instance;
    return ListenableBuilder(
      listenable: queue,
      builder: (context, _) {
        final job = queue[folderKey];
        if (job == null) return const SizedBox.shrink();
        return RepaintBoundary(
          child: ListenableBuilder(
            listenable: job,
            builder: (context, _) {
              final label = !job.started
                  ? 'Waiting'.tl
                  : job.error
                  ? 'Unable to load folder'.tl
                  : job.done
                  ? "${'Failed'.tl} ${job.failed}"
                  : 'Fetching covers'.tl;
              return DecoratedBox(
                decoration: BoxDecoration(
                  color: const Color(0x99000000),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.cloud_download_outlined,
                            color: Colors.white,
                            size: 22,
                          ),
                          const SizedBox(height: 5),
                          Text(
                            label,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (job.total > 0 && !job.done) ...[
                            const SizedBox(height: 6),
                            SizedBox(
                              width: 80,
                              child: LinearProgressIndicator(
                                value: (job.processed / job.total).clamp(
                                  0.0,
                                  1.0,
                                ),
                                color: Colors.white,
                                backgroundColor: Colors.white30,
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '${job.processed} / ${job.total}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}
