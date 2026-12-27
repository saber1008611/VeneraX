import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/comic_details_cache.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/download_uploads.dart';
import 'package:venera/foundation/image_translation/pre_translation_tasks.dart';
import 'package:venera/foundation/image_translation/translation_config.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/pages/settings/settings_page.dart';
import 'package:venera/foundation/image_translation/translation_service.dart';
import 'package:venera/foundation/image_translation/translation_store.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/foundation/read_later.dart';
import 'package:venera/pages/comic_details_page/comic_page.dart';
import 'package:venera/utils/translations.dart';

class _TranslationComicEntry {
  const _TranslationComicEntry({
    required this.sourceKey,
    required this.comicId,
    required this.title,
    required this.cover,
    this.translated,
  });

  final String sourceKey;
  final String comicId;
  final String title;
  final String cover;
  final StoredTranslationComic? translated;
}

final _metadataHydrationInFlight = <String>{};

/// Resolves missing titles, covers and chapter names for rows imported from a
/// database version that only stored page keys. The result is persisted so the
/// home card, the library page and the chapter picker all share the same data.
Future<void> hydrateTranslatedComicMetadata() async {
  for (var item in ImageTranslationService.translatedComics) {
    var storedChapters = TranslationStore().chaptersFor(
      item.sourceKey,
      item.comicId,
    );
    var needsChapterNames = storedChapters.any(
      (chapter) => chapter.identity.chapterTitle.isEmpty,
    );
    if (item.title.isNotEmpty && item.cover.isNotEmpty && !needsChapterNames) {
      continue;
    }
    var key = '${item.sourceKey}\u0000${item.comicId}';
    if (!_metadataHydrationInFlight.add(key)) continue;
    try {
      LocalComic? local;
      if (LocalManager().isInitialized) {
        local = LocalManager().find(
          item.comicId,
          ComicType.fromKey(item.sourceKey),
        );
      }
      if (local != null) {
        TranslationStore().updateComicMetadata(
          item.sourceKey,
          item.comicId,
          comicTitle: local.title,
          comicCover: local.cover,
          chapterTitles: local.chapters?.allChapters ?? {},
        );
        continue;
      }
      var cached = ComicDetailsCache().find(item.sourceKey, item.comicId);
      if (cached != null) {
        TranslationStore().updateComicMetadata(
          item.sourceKey,
          item.comicId,
          comicTitle: cached.title,
          comicCover: cached.cover,
          chapterTitles: cached.chapters?.allChapters ?? {},
        );
        continue;
      }
      var source = ComicSource.find(item.sourceKey);
      if (source?.loadComicInfo == null) {
        _metadataHydrationInFlight.remove(key);
        continue;
      }
      var details = (await source!.loadComicInfo!(item.comicId)).data;
      ComicDetailsCache().update(item.sourceKey, item.comicId, details);
      TranslationStore().updateComicMetadata(
        item.sourceKey,
        item.comicId,
        comicTitle: details.title,
        comicCover: details.cover,
        chapterTitles: details.chapters?.allChapters ?? {},
      );
    } catch (e, s) {
      _metadataHydrationInFlight.remove(key);
      debugPrint('Failed to hydrate translated comic metadata: $e\n$s');
    }
  }
}

class TranslatedComicsPage extends StatefulWidget {
  const TranslatedComicsPage({super.key});

  @override
  State<TranslatedComicsPage> createState() => _TranslatedComicsPageState();
}

class _TranslatedComicsPageState extends State<TranslatedComicsPage>
    with SingleTickerProviderStateMixin {
  var keyword = '';
  final searchController = TextEditingController();
  late final TabController _tabController;

  bool get _showTranslated => _tabController.index == 0;

  @override
  void initState() {
    _tabController = TabController(length: 2, vsync: this)
      ..addListener(_onTabChanged);
    TranslationStore().addListener(_reload);
    ImageTranslationService.instance.addListener(_reload);
    unawaited(_hydrateMetadata());
    super.initState();
  }

  @override
  void dispose() {
    TranslationStore().removeListener(_reload);
    ImageTranslationService.instance.removeListener(_reload);
    _tabController
      ..removeListener(_onTabChanged)
      ..dispose();
    searchController.dispose();
    super.dispose();
  }

  void _reload() {
    if (mounted) setState(() {});
  }

  void _onTabChanged() {
    if (mounted && !_tabController.indexIsChanging) setState(() {});
  }

  Future<void> _hydrateMetadata() async {
    await hydrateTranslatedComicMetadata();
  }

  String _key(String sourceKey, String comicId) => '$sourceKey\u0000$comicId';

  Map<String, ({String title, String cover})> _knownMetadata() {
    var result = <String, ({String title, String cover})>{};
    void add(String sourceKey, String comicId, String title, String cover) {
      var key = _key(sourceKey, comicId);
      var old = result[key];
      result[key] = (
        title: title.isNotEmpty ? title : old?.title ?? '',
        cover: cover.isNotEmpty ? cover : old?.cover ?? '',
      );
    }

    if (HistoryManager().isInitialized) {
      for (var history in HistoryManager().getAll()) {
        add(history.sourceKey, history.id, history.title, history.cover);
      }
    }
    if (ReadLaterManager().isInitialized) {
      for (var item in ReadLaterManager().getAll()) {
        add(item.sourceKey, item.id, item.title, item.cover);
      }
    }
    if (LocalManager().isInitialized) {
      for (var comic in LocalManager().getComics(LocalSortType.defaultSort)) {
        add(comic.sourceKey, comic.id, comic.title, comic.cover);
      }
    }
    for (final task in PreTranslationTaskManager.instance.currentTasks) {
      add(task.sourceKey, task.cid, task.title, task.cover);
    }
    return result;
  }

  List<_TranslationComicEntry> get _allItems {
    var stored = ImageTranslationService.translatedComics;
    var byKey = <String, _TranslationComicEntry>{};
    var metadata = _knownMetadata();
    for (var item in stored) {
      var known = metadata[_key(item.sourceKey, item.comicId)];
      byKey[_key(item.sourceKey, item.comicId)] = _TranslationComicEntry(
        sourceKey: item.sourceKey,
        comicId: item.comicId,
        title: item.title.isNotEmpty ? item.title : known?.title ?? '',
        cover: item.cover.isNotEmpty ? item.cover : known?.cover ?? '',
        translated: item,
      );
    }
    for (var rawKey in ImageTranslationService.enabledComicKeys) {
      var separator = rawKey.lastIndexOf('@');
      if (separator <= 0 || separator == rawKey.length - 1) continue;
      var comicId = rawKey.substring(0, separator);
      var sourceKey = rawKey.substring(separator + 1);
      var key = _key(sourceKey, comicId);
      if (byKey.containsKey(key)) continue;
      var known = metadata[key];
      byKey[key] = _TranslationComicEntry(
        sourceKey: sourceKey,
        comicId: comicId,
        title: known?.title ?? '',
        cover: known?.cover ?? '',
      );
    }
    var query = keyword.trim().toLowerCase();
    return byKey.values.where((item) {
      if ((item.translated != null) != _showTranslated) return false;
      if (query.isEmpty) return true;
      var source = ComicSource.find(item.sourceKey)?.name ?? item.sourceKey;
      return item.title.toLowerCase().contains(query) ||
          item.comicId.toLowerCase().contains(query) ||
          source.toLowerCase().contains(query);
    }).toList()..sort((a, b) {
      var aTime =
          a.translated?.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      var bTime =
          b.translated?.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return bTime.compareTo(aTime);
    });
  }

  Comic _asComic(_TranslationComicEntry item) {
    var title = item.title.isEmpty ? item.comicId : item.title;
    return Comic(
      title,
      item.cover,
      item.comicId,
      ComicSource.find(item.sourceKey)?.name,
      const [],
      '',
      item.sourceKey,
      null,
      null,
    );
  }

  @override
  Widget build(BuildContext context) {
    var items = _allItems;
    var comics = items.map(_asComic).toList();
    return Scaffold(
      body: SmoothCustomScrollView(
        scrollbarTopPadding: context.padding.top + 56,
        slivers: [
          SliverAppbar(title: Text('Translation Library'.tl)),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: AppSearchField(
                controller: searchController,
                onChanged: (value) => setState(() => keyword = value),
              ),
            ),
          ),
          const SliverToBoxAdapter(child: LibraryTranslationProgress()),
          SliverToBoxAdapter(
            child: Material(
              child: AppTabBar(
                controller: _tabController,
                tabs: [
                  Tab(text: 'Translated'.tl),
                  Tab(text: 'Not translated'.tl),
                ],
              ),
            ),
          ),
          if (comics.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Text(
                  ImageTranslationService.translatedComics.isEmpty &&
                          ImageTranslationService.enabledComicKeys.isEmpty
                      ? 'No translation entries'.tl
                      : 'No matching items'.tl,
                  style: ts.s16,
                ),
              ),
            )
          else
            SliverGridComics(
              comics: comics,
              enableHero: false,
              hideBlocked: false,
              badgeBuilder: (comic) {
                var item = items.firstWhere(
                  (entry) =>
                      entry.comicId == comic.id &&
                      entry.sourceKey == comic.sourceKey,
                );
                return item.translated == null
                    ? 'Not translated'.tl
                    : '@count chapters'.tlParams({
                        'count': item.translated!.chapterCount,
                      });
              },
              onTap: (comic, _) => openTranslationReader(context, comic),
              menuBuilder: (comic) => translationLibraryMenu(context, comic),
            ),
        ],
      ),
    );
  }
}

/// Cancel dependent uploads first. Removing a translation from the active
/// list wakes the WebDAV queue, including jobs with delete-after-upload set.
void stopLibraryTranslation(PreTranslationTask task) {
  final manager = PreTranslationTaskManager.instance;
  if (!manager.currentTasks.contains(task)) return;
  DownloadUploads.instance.cancelTranslations({task.id});
  manager.cancel(task.id);
}

Future<void> removeLibraryTranslation(String id, String source) async {
  final manager = PreTranslationTaskManager.instance;
  final ids = {
    for (final task in [...manager.currentTasks, ...manager.historyTasks])
      if (task.cid == id && task.sourceKey == source) task.id,
  };
  DownloadUploads.instance.cancelTranslations(
    ids,
    comicId: id,
    sourceKey: source,
  );
  for (final task in manager.currentTasks.toList()) {
    if (ids.contains(task.id)) manager.cancel(task.id);
  }
  manager.resetComicStatus(id, source);
  await ImageTranslationService.instance.removeFromLibrary(id, source);
}

void _confirmRemoval(BuildContext context, String id, String source) {
  showConfirmDialog(
    context: context,
    title: 'Remove from translation library'.tl,
    content:
        'Stop translation and linked uploads, turn translation off and delete all translations for this book. Original images are kept.'
            .tl,
    btnColor: context.colorScheme.error,
    onConfirm: () async {
      try {
        await removeLibraryTranslation(id, source);
        if (context.mounted) {
          context.showMessage(message: 'Translation results cleared'.tl);
        }
      } catch (error) {
        if (context.mounted) context.showMessage(message: error.toString());
      }
    },
  );
}

List<MenuEntry> translationLibraryMenu(BuildContext context, Comic comic) {
  final tasks = PreTranslationTaskManager.instance.currentTasks
      .where((t) => t.cid == comic.id && t.sourceKey == comic.sourceKey)
      .toList();
  return [
    if (tasks.isNotEmpty)
      MenuEntry(
        icon: Icons.stop_circle_outlined,
        text: 'Stop translation'.tl,
        onClick: () => tasks.forEach(stopLibraryTranslation),
      )
    else
      retranslateMenuEntry(context, comic),
    MenuEntry(
      icon: Icons.info_outline_rounded,
      text: 'Open comic details'.tl,
      onClick: () => context.to(
        () => ComicPage(
          id: comic.id,
          sourceKey: comic.sourceKey,
          title: comic.title,
          cover: comic.cover,
        ),
      ),
    ),
    MenuEntry(
      icon: Icons.delete_outline_rounded,
      text: 'Remove from translation library'.tl,
      color: context.colorScheme.error,
      onClick: () => _confirmRemoval(context, comic.id, comic.sourceKey),
    ),
  ];
}

/// Keep frequent stage updates local to the progress rows, away from the
/// cover grid and its metadata lookups.
class LibraryTranslationProgress extends StatelessWidget {
  const LibraryTranslationProgress({super.key, this.limit});

  final int? limit;

  @override
  Widget build(BuildContext context) {
    final manager = PreTranslationTaskManager.instance;
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) {
        final tasks = manager.currentTasks;
        if (tasks.isEmpty) return const SizedBox.shrink();
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final task in tasks.take(limit ?? tasks.length))
              _taskRow(context, task, manager.activityOf(task.id)),
          ],
        );
      },
    );
  }

  Widget _taskRow(
    BuildContext context,
    PreTranslationTask task,
    PreTranslationActivity? activity,
  ) {
    final fraction = (activity?.liveProgress(task) ?? task.progress).clamp(
      0.0,
      1.0,
    );
    final pages = activity?.liveProcessed(task) ?? task.done + task.failed;
    final paused = task.status == PreTranslationTaskStatus.paused;
    final status = paused ? 'Paused'.tl : 'Translating'.tl;
    final percent = (fraction * 100).floor();
    final progress = task.total == 0
        ? status
        : '$status  $percent% · $pages/${task.total}';
    return Padding(
      key: ValueKey('translation-task-${task.id}'),
      padding: const EdgeInsets.fromLTRB(16, 2, 8, 12),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  task.title.isEmpty ? task.cid : task.title,
                  style: Theme.of(context).textTheme.titleSmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 3),
                Text(
                  progress,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 6),
                LinearProgressIndicator(
                  value: task.total == 0 && !paused ? null : fraction,
                  minHeight: 4,
                  borderRadius: BorderRadius.circular(4),
                ),
              ],
            ),
          ),
          if (paused)
            IconButton(
              tooltip: 'Resume'.tl,
              icon: const Icon(Icons.play_circle_outline),
              onPressed: () =>
                  PreTranslationTaskManager.instance.resume(task.id),
            ),
          IconButton(
            tooltip: 'Stop translation'.tl,
            icon: const Icon(Icons.stop_circle_outlined),
            onPressed: () => stopLibraryTranslation(task),
          ),
          IconButton(
            tooltip: 'Remove from translation library'.tl,
            icon: const Icon(Icons.delete_outline_rounded),
            onPressed: () => _confirmRemoval(context, task.cid, task.sourceKey),
          ),
        ],
      ),
    );
  }
}

final _openingTranslation = <(String, String)>{};

/// Retain each chapter's most recent result even if the user has since changed
/// the default translator. Reading these scopes never schedules a paid job.
Map<String, String> storedTranslationScopes(String source, String id) {
  final scopes = <String, String>{};
  for (final row in TranslationStore().chaptersFor(source, id)) {
    scopes.putIfAbsent(row.identity.chapterId, () => row.identity.scopePrefix);
  }
  return scopes;
}

Future<void> openTranslationReader(BuildContext context, Comic comic) async {
  final key = (comic.sourceKey, comic.id);
  if (!_openingTranslation.add(key)) return;
  try {
    final type = ComicType.fromKey(comic.sourceKey);
    final local = LocalManager().find(comic.id, type);
    final scopes = storedTranslationScopes(comic.sourceKey, comic.id);
    final source = ComicSource.find(comic.sourceKey);
    if (local == null && source?.loadComicPages == null) {
      context.showMessage(message: 'Comic source not found'.tl);
      return;
    }
    final history =
        HistoryManager().find(comic.id, type) ??
        History.fromMap({
          'id': comic.id,
          'type': type.value,
          'title': comic.title,
          'cover': comic.cover,
          'ep': 1,
          'page': 1,
        });
    ComicDetails? details;
    if (local == null) {
      details = ComicDetailsCache().find(comic.sourceKey, comic.id);
      if (details == null && scopes.isEmpty && source?.loadComicInfo != null) {
        final res = await source!.loadComicInfo!(comic.id);
        if (res.error) throw res.errorMessage ?? 'Network error'.tl;
        details = res.data;
      }
    }
    if (!context.mounted) return;
    var chapters = local?.chapters ?? details?.chapters;
    if (chapters == null && scopes.keys.any((e) => e != '0')) {
      final entries = TranslationStore().chaptersFor(comic.sourceKey, comic.id);
      chapters = ComicChapters({
        for (final c in entries.reversed)
          c.identity.chapterId: c.identity.chapterTitle.isEmpty
              ? c.identity.chapterId
              : c.identity.chapterTitle,
      });
    }
    final ids = chapters?.ids.toList() ?? ['0'];
    int ep = history.ep > 0 ? history.ep : 1;
    if (chapters != null && chapters.isGrouped && history.group != null) {
      for (var i = 0; i < history.group! - 1 && i < chapters.groupCount; i++) {
        ep += chapters.getGroupByIndex(i).length;
      }
    }
    final active = ImageTranslationService.isEnabledForComic(
      comic.id,
      comic.sourceKey,
    );
    final useLocal =
        active && TranslationConfig.of(comic.id, comic.sourceKey).offline;
    final preferred = ids.indexWhere(
      (eid) =>
          scopes.containsKey(eid) &&
          (local == null ||
              !local.hasChapters ||
              local.downloadedChapters.contains(eid)),
    );
    final resume =
        ep <= ids.length &&
        (scopes.isEmpty || scopes.containsKey(ids[ep - 1])) &&
        (local == null ||
            !local.hasChapters ||
            local.downloadedChapters.contains(ids[ep - 1]));
    if (!resume) {
      final downloaded = ids.indexWhere(
        (id) => local?.downloadedChapters.contains(id) == true,
      );
      ep = preferred >= 0
          ? preferred + 1
          : downloaded >= 0
          ? downloaded + 1
          : 1;
    }
    final preferredPage = resume && history.page > 0 ? history.page : 1;
    final scope = ids.isEmpty ? null : scopes[ids[ep - 1]];
    final page = scope == null
        ? preferredPage
        : TranslationStore().readingPage(scope, preferredPage);
    final name = local?.title ?? details?.title ?? comic.title;
    history.title = name;
    if (comic.cover.isNotEmpty) history.cover = comic.cover;
    await App.rootContext.toReader(
      () => Reader(
        type: type,
        cid: comic.id,
        name: name,
        chapters: chapters,
        history: history,
        initialChapter: ep,
        initialPage: page,
        author: details?.findAuthor() ?? local?.subtitle ?? '',
        tags: details?.plainTags ?? local?.tags ?? const [],
        storedTranslations:
            useLocal &&
                scopes.values.every(
                  (s) => s.startsWith(
                    TranslationConfig.of(comic.id, comic.sourceKey).cachePrefix,
                  ),
                )
            ? null
            : scopes,
      ),
    );
  } catch (e) {
    if (context.mounted) context.showMessage(message: e.toString());
  } finally {
    _openingTranslation.remove(key);
  }
}

MenuEntry retranslateMenuEntry(BuildContext context, Comic comic) => MenuEntry(
  icon: Icons.refresh_rounded,
  text: 'Re-translate'.tl,
  onClick: () {
    final source = comic.sourceKey;
    final id = comic.id;
    final manager = PreTranslationTaskManager.instance;
    final type = ComicType.fromKey(source);
    final scopes = storedTranslationScopes(source, id);
    final local = LocalManager().find(id, type);
    if (local == null && ComicSource.find(source)?.loadComicPages == null) {
      context.showMessage(message: 'Comic source not found'.tl);
      return;
    }
    final titles =
        local?.chapters?.allChapters ??
        ComicDetailsCache().find(source, id)?.chapters?.allChapters ??
        const <String, String>{};
    final ids = scopes.isNotEmpty
        ? scopes.keys
        : local?.hasChapters == true
        ? local!.downloadedChapters
        : titles.isEmpty
        ? ['0']
        : titles.keys;
    final config = TranslationConfig.of(id, source, localOnly: true);
    if (!ImageTranslationService.ready(config)) {
      context.to(() => TranslationModelsPage(sourceLang: config.sourceLang));
      return;
    }
    showConfirmDialog(
      context: context,
      title: 'Re-translate this comic?'.tl,
      content:
          'Re-translate these chapters locally? This replaces the current on-device translations.'
              .tl,
      onConfirm: () async {
        if (manager.runningTaskFor(id, source) != null) {
          context.showMessage(
            message: 'A pre-translation task is already running'.tl,
          );
          return;
        }
        if (!ImageTranslationService.ready(config)) return;
        ImageTranslationService.setLocalEnabled(id, source, true);
        await ImageTranslationService.instance.retranslate(id, source);
        manager.resetComicStatus(id, source);
        final task = manager.start(
          cid: id,
          sourceKey: source,
          comicType: type,
          title: comic.title,
          cover: comic.cover,
          chapters: [
            for (final eid in ids)
              PreTranslationChapter(
                eid: eid,
                title: titles[eid] ?? comic.title,
              ),
          ],
          localOnly: true,
        );
        App.rootContext.showMessage(
          message:
              (task == null
                      ? 'Configure AI translation first'
                      : 'Pre-translation started')
                  .tl,
        );
      },
    );
  },
);
