part of 'reader.dart';

/// Learns a cloud-library chapter's page sizes before the sliver pins them.
///
/// Online sources arrive with almost every page already on disk, so
/// `ComicImage.measureChapterFromCache` knows their real ratios up front. A
/// remote work's pages are not cached yet: each page that is measured while
/// the reader is already scrolling changes `maxScrollExtent` and reflows the
/// whole list, which is the 20k–50k px extent jitter and the 33 ms stalls seen
/// in `ReaderExtent` / `ReaderStall`.
///
/// This prewarms a bounded prefix of the chapter at preload priority. The
/// bytes go into the normal image cache, so a later page build reuses them
/// instead of downloading twice, and `rememberPageSize` runs before the page
/// has a pinned layout, so it cannot trigger `layoutOutlier`.
///
/// Online sources are never touched: every key is checked for the cloud-library
/// prefix first. `pagesize=off` in `jitter_flags.txt` restores the old behaviour.
class RemoteSizePrefetch {
  RemoteSizePrefetch._();

  static const _prefix = 'remote-work-image:';

  /// At most this many pages per chapter. A remote chapter can hold hundreds
  /// of pages; prewarming all of them would compete with the pages the reader
  /// is actually about to show. The rest keep the existing measure-on-download
  /// path via `_learnImageSize`.
  static const _maxPages = 24;

  static const _concurrency = 3;

  static bool get enabled => ReaderJitterProbe.flag('pagesize', fallback: true);

  static bool isRemoteKey(String key) => key.startsWith(_prefix);

  static Future<void> run(
    List<String> pageKeys, {
    required String? sourceKey,
    required String cid,
    required String eid,
  }) async {
    if (!enabled || pageKeys.isEmpty || !isRemoteKey(pageKeys.first)) return;

    final targets = <String>[];
    for (final key in pageKeys) {
      if (ComicImage.knownPageSize(key) != null) continue;
      targets.add(key);
      if (targets.length >= _maxPages) break;
    }
    if (targets.isEmpty) return;

    var measured = 0;
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final index = next++;
        if (index >= targets.length) return;
        final key = targets[index];
        try {
          final stream = ImageDownloader.loadComicImage(
            key,
            sourceKey,
            cid,
            eid,
            priority: ImageLoadQueue.preload,
          );
          var noted = false;
          await for (final event in stream) {
            final bytes = event.imageBytes;
            if (bytes == null || noted) continue;
            noted = true;
            final size = ImageHeaderSize.parse(bytes);
            if (size != null && ComicImage.knownPageSize(key) == null) {
              ComicImage.rememberPageSize(key, size);
              measured++;
            }
          }
        } catch (_) {
          // Size is only an optimisation; the normal image path reports errors.
        }
      }
    }

    await Future.wait(List.generate(_concurrency, (_) => worker()));
    if (measured > 0) {
      Log.info(
        'ReaderSize',
        'source=remote-prefetch pages=$measured/${pageKeys.length} '
            'wanted=${targets.length}',
      );
    }
  }
}
