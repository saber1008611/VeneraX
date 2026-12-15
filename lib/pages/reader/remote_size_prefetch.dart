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
  /// path via [_preloadReaderPage].
  static const _maxPages = 8;

  static const _concurrency = 2;

  static bool get enabled => ReaderJitterProbe.flag('pagesize', fallback: true);

  static bool isRemoteKey(String key) =>
      key.startsWith(_prefix) || key.startsWith('remote-zip:');

  static Future<void> run(
    List<String> pageKeys, {
    required String? sourceKey,
    required String cid,
    required String eid,
    required bool Function() isCurrent,
    int startPage = 1,
  }) async {
    if (!enabled || pageKeys.isEmpty || !isRemoteKey(pageKeys.first)) return;

    // Resume near the saved position. Skip the visible page so its own
    // provider gets page priority, and never scan ahead to fill a quota.
    final first = startPage.clamp(0, pageKeys.length);
    final targets = pageKeys
        .skip(first)
        .take(_maxPages)
        .where(
          (key) => isRemoteKey(key) && ComicImage.knownPageSize(key) == null,
        )
        .toList();
    if (targets.isEmpty) return;

    var measured = 0;
    var next = 0;
    Future<void> worker() async {
      while (isCurrent() && next < targets.length) {
        final key = targets[next++];
        if (ComicImage.knownPageSize(key) != null) continue;
        await _preloadReaderPage(
          key,
          sourceKey,
          cid,
          eid,
          ImageLoadQueue.preload,
        );
        if (ComicImage.knownPageSize(key) != null) measured++;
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
