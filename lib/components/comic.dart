part of 'components.dart';

/// Collections whose cover warm-up has already been kicked off, so a list of
/// tiles rebuilding repeatedly fires one load per collection rather than one per
/// build. Not cleared: a successful warm-up writes a cover, and a failing one
/// would keep failing for the same reason.
final _warmingCollectionCovers = <String>{};

/// Marker colour for "already in a collection". Distinct from the favourite
/// (green), read-later (orange) and history (blue) badges so four states stay
/// tellable apart on one cover.
const _kCollectionStatusColor = Color(0xFF7E57C2);

/// Corner marker saying this comic already sits in at least one collection, so a
/// long list needn't be opened item by item to avoid filing something twice.
///
/// Watches the store instead of taking a flag captured at build time: filing a
/// comic from the very list showing it has to light up its marker with no
/// reload. Renders nothing when the comic is in no collection, so callers can
/// place it unconditionally.
class CollectionMemberMarker extends StatelessWidget {
  const CollectionMemberMarker({
    super.key,
    required this.sourceKey,
    required this.comicId,
    this.size = 13,
    this.padding = 3,
  });

  final String sourceKey;

  final String comicId;

  final double size;

  final double padding;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: ComicCollectionStore.changes,
      builder: (context, _) {
        if (!ComicCollectionStore.isMember(sourceKey, comicId)) {
          return const SizedBox.shrink();
        }
        return Container(
          padding: EdgeInsets.all(padding),
          decoration: BoxDecoration(
            color: _kCollectionStatusColor.toOpacity(0.9),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Icon(
            Icons.library_add_check_rounded,
            size: size,
            color: Colors.white,
          ),
        );
      },
    );
  }
}

/// Loads a collection's members once so their titles and covers land in the
/// store, then rebuilds the tiles that are waiting on it.
void _warmCollectionCover(String collectionId) {
  if (!_warmingCollectionCovers.add(collectionId)) return;
  Future.microtask(() async {
    final source = ComicSource.find(
      ComicCollectionStore.find(collectionId)?.sourceKey ?? '',
    );
    if (source?.loadComicInfo == null) return;
    try {
      // Going through the source rather than calling the loader directly keeps
      // this file free of a dependency on the collection source internals; the
      // load writes the member caches as a side effect, which is the point.
      await source!.loadComicInfo!(collectionId);
    } catch (e) {
      Log.error('ComicCollection', 'Cover warm-up failed: $e');
    }
    // cacheMemberInfo already pinged listeners if anything changed; nothing to
    // do here when the load found no new cover.
  });
}

/// Picks the loader for a comic's cover. Exposed for tests.
ImageProvider? findImageProvider(Comic comic) {
  ImageProvider image;
  // A collection's cover is resolved from the store, not from the passed-in
  // comic: a favourite or history row froze whatever the cover was when it was
  // recorded, which is empty when the collection was favourited before its
  // members had ever loaded. The store always holds the current one.
  if (ComicCollectionStore.isCollectionSourceKey(comic.sourceKey)) {
    final collection = ComicCollectionStore.find(comic.id);
    final cover = collection?.displayCover ?? comic.cover;
    if (cover.isEmpty) {
      // Nothing cached yet, which happens when a collection is favourited
      // before it has ever been opened. Warming it fills the member caches (and
      // so the cover) for the next build.
      if (collection != null && collection.members.isNotEmpty) {
        _warmCollectionCover(collection.id);
      }
      return null;
    }
    // The cover belongs to a member, so image loading has to go through the
    // collection's source to pick up that member's auth headers.
    return CachedImageProvider(
      cover,
      sourceKey: comic.sourceKey,
      cid: comic.id,
    );
  }
  if (comic is LocalComic) {
    // A queued download task merged into the grid has no directory on disk yet,
    // so its `cover` holds the remote url carried over from the list that
    // started it (see ImagesDownloadTask.toLocalComic) rather than a file name.
    if (comic.directory.isEmpty && comic.cover.isNotEmpty) {
      image = CachedImageProvider(
        comic.cover,
        sourceKey: comic.sourceKey,
        cid: comic.id,
      );
    } else {
      image = LocalComicImageProvider(comic);
    }
  } else if (comic is History) {
    image = HistoryImageProvider(comic);
  } else if (comic.sourceKey == 'local') {
    var localComic = LocalManager().find(comic.id, ComicType.local);
    if (localComic == null) {
      return null;
    }
    image = LocalComicImageProvider(localComic);
  } else {
    // Only this branch cannot recover from an empty cover: the downloader has
    // no url to fetch. Every branch above self-heals (local dir scan, history
    // re-fetch), so the check must not be hoisted out of here.
    final fallbackToLocalCover = comic is FavoriteItem;
    if (comic.cover.isEmpty && !fallbackToLocalCover) {
      return null;
    }
    image = CachedImageProvider(
      comic.cover,
      sourceKey: comic.sourceKey,
      cid: comic.id,
      fallbackToLocalCover: fallbackToLocalCover,
    );
  }
  return image;
}

// Sample the scaled cover directly into its rounded rectangle. This avoids
// pushing an antialiased clip for every visible book on a dense shelf.
class _ShelfImage extends RawImage {
  _ShelfImage(RawImage child)
    : super(
        image: child.image,
        width: child.width,
        height: child.height,
        fit: BoxFit.cover,
        filterQuality: child.filterQuality,
      );

  @override
  RenderImage createRenderObject(BuildContext context) => _RenderShelfImage(
    image: image?.clone(),
    width: width,
    height: height,
    filterQuality: filterQuality,
  );
}

class _RenderShelfImage extends RenderImage {
  _RenderShelfImage({
    super.image,
    super.width,
    super.height,
    super.filterQuality,
  }) : super(fit: BoxFit.cover);

  @override
  void paint(PaintingContext context, Offset offset) {
    final frame = image;
    if (frame == null || size.isEmpty) return;
    final factor = math.max(
      size.width / frame.width,
      size.height / frame.height,
    );
    final matrix = Matrix4.identity()
      ..setEntry(0, 0, factor)
      ..setEntry(1, 1, factor)
      ..setEntry(0, 3, offset.dx + (size.width - frame.width * factor) / 2)
      ..setEntry(1, 3, offset.dy + (size.height - frame.height * factor) / 2);
    final shader = ui.ImageShader(
      frame,
      TileMode.clamp,
      TileMode.clamp,
      matrix.storage,
      filterQuality: filterQuality,
    );
    try {
      context.canvas.drawRRect(
        RRect.fromRectAndRadius(offset & size, const Radius.circular(8)),
        Paint()..shader = shader,
      );
    } finally {
      shader.dispose();
    }
  }
}

Widget comicCoverImage(ImageProvider? image, {bool shelf = false}) {
  Widget clip(Widget child) => shelf
      ? ClipRRect(borderRadius: BorderRadius.circular(8), child: child)
      : child;
  if (image == null) return clip(const ComicCoverPlaceholder());
  return LayoutBuilder(
    builder: (context, constraints) {
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final size = constraints.biggest;
      final sized = image is GridCover && size.isFinite && !size.isEmpty;
      final provider = sized
          ? (image as GridCover).forCover(
              (size.width * dpr).ceil(),
              (size.height * dpr).ceil(),
            )
          : image;
      final cover = Image(
        image: provider,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        filterQuality: FilterQuality.low,
        excludeFromSemantics: shelf,
        frameBuilder: (_, child, frame, _) {
          if (frame == null) return clip(const ComicCoverPlaceholder());
          if (!shelf) return child;
          return Semantics(
            image: true,
            child: child is RawImage && !child.invertColors
                ? _ShelfImage(child)
                : clip(child),
          );
        },
        errorBuilder: (_, _, _) =>
            clip(const ComicCoverPlaceholder(error: true)),
      );
      if (!sized) return cover;
      return _PendingCover(image: cover, shelf: shelf);
    },
  );
}

/// ImageCache retains a listener once a load starts, even if a grid cell
/// has already left the viewport. Queue *before* resolution during motion
/// and drop unmounted cells instead of starting stale disk/network work.
class _PendingCover extends StatefulWidget {
  const _PendingCover({required this.image, required this.shelf});

  final Image image;
  final bool shelf;

  @override
  State<_PendingCover> createState() => _PendingCoverState();
}

class _PendingCoverState extends State<_PendingCover> {
  static final _waiting = <_PendingCoverState>{};
  static int? _callback;
  static int _started = 0;
  bool _ready = false;

  // A cold first layout can build two entire viewports before the first
  // scroll notification. Share the same allowance with the queued cells.
  static bool get _hasRoom => _started < (CoverActivity.moving ? 1 : 4);

  static void _chargeStart() {
    if (_started++ == 0) {
      SchedulerBinding.instance.addPostFrameCallback((_) => _started = 0);
    }
  }

  static void _schedule() {
    if (_waiting.isNotEmpty) {
      _callback ??= SchedulerBinding.instance.scheduleFrameCallback(_drain);
    }
  }

  static void _drain(Duration _) {
    _callback = null;
    final moving = CoverActivity.moving;
    final cache = PaintingBinding.instance.imageCache;
    var checks = math.min(_waiting.length, 4);
    while (checks-- > 0 && _hasRoom) {
      final cell = _waiting.first;
      final cached = cache.containsKey(cell.widget.image.image);
      if (moving && !cached) {
        if (cache.pendingImageCount >= 8) break;
        if (Scrollable.recommendDeferredLoadingForContext(cell.context)) {
          // A fast fling in one viewport must not block a second grid.
          _waiting.remove(cell);
          _waiting.add(cell);
          continue;
        }
      }
      _waiting.remove(cell);
      if (!cached) _chargeStart();
      cell.setState(() => cell._ready = true);
    }
    _schedule();
  }

  void _resolve() {
    _waiting.remove(this);
    // All GridCover implementations use the sized provider as the key.
    _ready = PaintingBinding.instance.imageCache.containsKey(widget.image.image);
    if (_ready) return;
    if (!CoverActivity.moving && _waiting.isEmpty && _hasRoom) {
      _chargeStart();
      _ready = true;
      return;
    }
    _waiting.add(this);
    _schedule();
  }

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(_PendingCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image.image != widget.image.image) _resolve();
  }

  @override
  void dispose() {
    _waiting.remove(this);
    if (_waiting.isEmpty && _callback != null) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(_callback!);
      _callback = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_ready) return widget.image;
    return widget.shelf
        ? const ClipRRect(
            borderRadius: BorderRadius.all(Radius.circular(8)),
            child: ComicCoverPlaceholder(),
          )
        : const ComicCoverPlaceholder();
  }
}

class ComicCoverPlaceholder extends StatelessWidget {
  const ComicCoverPlaceholder({super.key, this.error = false});

  final bool error;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.lerp(colors.surface, colors.primary, .24)!,
            Color.lerp(colors.surface, colors.tertiary, .12)!,
          ],
        ),
      ),
      child: Center(
        child: Icon(
          error ? Icons.broken_image_outlined : Icons.auto_stories_rounded,
          color: colors.primary.withValues(alpha: .65),
        ),
      ),
    );
  }
}

class ComicTile extends StatelessWidget {
  const ComicTile({
    super.key,
    required this.comic,
    this.enableLongPressed = true,
    this.enableContextMenu = true,
    this.coverOverlay,
    this.titleOnCover = false,
    this.badge,
    this.menuOptions,
    this.onTap,
    this.onLongPressed,
    this.onSecondaryPressed,
    this.heroID,
  });

  final Comic comic;

  final bool enableLongPressed;

  final bool enableContextMenu;
  final Widget? coverOverlay;
  final bool titleOnCover;

  final String? badge;

  final List<MenuEntry>? menuOptions;

  final VoidCallback? onTap;

  final VoidCallback? onLongPressed;
  final VoidCallback? onSecondaryPressed;

  final int? heroID;

  static final _chapterProgressLoads =
      <String, Future<ComicChapterProgressInfo>>{};

  bool get _isCollection =>
      ComicCollectionStore.isCollectionSourceKey(comic.sourceKey);

  /// Whether this tile should say that the comic is already filed into a
  /// collection. Never for a collection itself — collections cannot nest, so
  /// the two markers share the same corner.
  bool get _showCollectionStatus =>
      !_isCollection && appdata.settings['showCollectionStatusOnTile'] == true;

  /// Whether the tile shows a page count. Never for a collection: its members
  /// each have their own count, so a single number there would be meaningless.
  bool get _showPageCount =>
      !_isCollection && appdata.settings['showPageCountOnTile'] == true;

  /// Corner marker drawn over the cover of a collection, in both display modes:
  /// the text badge only exists in detailed mode, and a cover marker is what
  /// makes a collection recognisable at a glance either way.
  Widget _buildCollectionMarker(BuildContext context, {double size = 13}) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: Colors.black.toOpacity(0.55),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Icon(
        Icons.library_books_outlined,
        size: size,
        color: Colors.white,
      ),
    );
  }

  Widget _buildCollectionStatusMarker({double size = 13}) =>
      CollectionMemberMarker(
        sourceKey: comic.sourceKey,
        comicId: comic.id,
        size: size,
      );

  void _onTap() {
    if (onTap != null) {
      onTap!();
      return;
    }
    if (WebDavLibrarySource.isCloudLibrarySourceKey(comic.sourceKey)) {
      App.mainNavigatorKey?.currentContext?.toReader(
        () => ReaderWithLoading(
          id: comic.id,
          sourceKey: comic.sourceKey,
          detailsIfMultiple: true,
          listCover: comic.cover,
        ),
      );
      return;
    }
    App.mainNavigatorKey?.currentContext?.to(
      () => ComicPage(
        id: comic.id,
        sourceKey: comic.sourceKey,
        cover: comic.cover,
        title: comic.title,
        heroID: heroID,
      ),
    );
  }

  void _onLongPressed(context) {
    if (onLongPressed != null) {
      onLongPressed!();
      return;
    }
    onLongPress(context);
  }

  void onLongPress(BuildContext context) {
    var renderBox = context.findRenderObject() as RenderBox;
    var size = renderBox.size;
    var location = renderBox.localToGlobal(
      Offset((size.width - 242) / 2, size.height / 2),
    );
    showMenu(location, context);
  }

  void onSecondaryTap(TapDownDetails details, BuildContext context) {
    if (onSecondaryPressed != null) {
      onSecondaryPressed!();
      return;
    }
    showMenu(details.globalPosition, context);
  }

  void showMenu(Offset location, BuildContext context) {
    if (!enableContextMenu) return;
    final type = ComicType.fromKey(comic.sourceKey);
    final source = ComicSource.find(comic.sourceKey);
    final history = HistoryManager().find(comic.id, type);
    final isFavorite = LocalFavoritesManager().isExist(comic.id, type);
    final isReadLater = ReadLaterManager().isExist(comic.id, type);
    final progress = history == null
        ? null
        : 'Chapter @chapter · Page @page'.tlParams({
            'chapter': math.max(1, history.ep),
            'page': math.max(1, history.page),
          });
    final navigatorContext = App.mainNavigatorKey?.currentContext ?? context;
    final local = const ComicStateRepository()
        .load(comic.sourceKey, comic.id)
        .localComic;
    final downloaded = local != null;
    showMenuX(
      context,
      location,
      [
        if (source?.loadComicInfo != null || local != null || _isCollection)
          MenuEntry(
            action: MenuAction.read,
            role: MenuEntryRole.primary,
            icon: Icons.menu_book_outlined,
            text: history == null ? 'Read'.tl : 'Continue reading'.tl,
            subtitle: progress,
            onClick: () {
              if (local != null) {
                local.read();
              } else {
                navigatorContext.toReader(
                  () => ReaderWithLoading(
                    id: comic.id,
                    sourceKey: comic.sourceKey,
                  ),
                );
              }
            },
          ),
        MenuEntry(
          action: MenuAction.details,
          icon: Icons.chrome_reader_mode_outlined,
          text: 'Details'.tl,
          onClick: () {
            navigatorContext.to(
              () => ComicPage(
                id: comic.id,
                sourceKey: comic.sourceKey,
                cover: comic.cover,
                title: comic.title,
              ),
            );
          },
        ),
        MenuEntry(
          group: MenuGroup.more,
          icon: Icons.copy,
          text: 'Copy Title'.tl,
          onClick: () {
            Clipboard.setData(ClipboardData(text: comic.title));
            App.rootContext.showMessage(message: 'Title copied'.tl);
          },
        ),
        MenuEntry(
          action: MenuAction.favorite,
          group: MenuGroup.organize,
          role: MenuEntryRole.quick,
          isSelected: isFavorite,
          icon: isFavorite ? Icons.favorite : Icons.favorite_border,
          text: isFavorite ? 'Add to another folder'.tl : 'Add to favorites'.tl,
          compactText: isFavorite ? 'Favorited'.tl : 'Add to favorites'.tl,
          onClick: () {
            addFavorite([comic]);
          },
        ),
        // A collection cannot hold another collection, so the entry is hidden
        // rather than shown and refused.
        if (!ComicCollectionStore.isCollectionSourceKey(comic.sourceKey))
          MenuEntry(
            action: MenuAction.collection,
            group: MenuGroup.organize,
            icon: Icons.library_books_outlined,
            text: 'Add to collection'.tl,
            onClick: () => showAddToCollectionDialog(context, [comic]),
          ),
        MenuEntry(
          action: MenuAction.readLater,
          group: MenuGroup.organize,
          role: MenuEntryRole.quick,
          isSelected: isReadLater,
          icon: isReadLater
              ? Icons.bookmark_remove_outlined
              : Icons.watch_later_outlined,
          text: isReadLater ? 'Remove from read later'.tl : 'Read later'.tl,
          compactText: isReadLater ? 'In read later'.tl : 'Read later'.tl,
          onClick: () async {
            final added = await ReadLaterManager().toggle(comic);
            App.rootContext.showMessage(
              message: added
                  ? 'Added to read later'.tl
                  : 'Removed from read later'.tl,
            );
          },
        ),
        if (source != null && source.loadComicInfo != null)
          MenuEntry(
            action: MenuAction.download,
            role: MenuEntryRole.quick,
            icon: downloaded ? Icons.download_done : Icons.download_outlined,
            text: downloaded ? 'Downloaded'.tl : 'Download'.tl,
            isSelected: downloaded,
            onClick: () async {
              if (LocalManager().isDownloading(comic.id, type)) {
                App.rootContext.showMessage(
                  message: 'The comic is downloading'.tl,
                );
                return;
              }
              if (LocalManager().isDownloaded(comic.id, type)) {
                App.rootContext.showMessage(
                  message: 'The comic is downloaded'.tl,
                );
                return;
              }
              if (!await ensureDownloadStorageWritable()) return;
              LocalManager().addTask(
                ImagesDownloadTask(
                  source: source,
                  comicId: comic.id,
                  comicTitle: comic.title,
                  comicCover: comic.cover,
                ),
              );
              App.rootContext.showMessage(message: 'Download started'.tl);
            },
          ),
        // Cross-source linking and migration are meaningless for a collection: it
        // has no upstream source, and "migrating" it would search other sources
        // for its name and rebind it, silently discarding the grouping. Members
        // are still individually migratable from their own tiles.
        if (!_isCollection)
          MenuEntry(
            group: MenuGroup.source,
            icon: Icons.hub_outlined,
            text: 'Linked entries'.tl,
            onClick: () => showRelatedSourcesDialog(context, comic),
          ),
        if (!_isCollection)
          MenuEntry(
            action: MenuAction.migrate,
            group: MenuGroup.source,
            icon: Icons.move_up_outlined,
            text: 'Migrate Source'.tl,
            onClick: () => showSourceMigrationDialog(
              context,
              favoriteItemFromComic(comic),
            ),
          ),
        MenuEntry(
          group: MenuGroup.more,
          icon: Icons.block,
          text: 'Block'.tl,
          onClick: () => block(context),
        ),
        ...?menuOptions,
      ],
      title: comic.title,
      subtitle:
          source?.name ?? (comic.sourceKey == 'local' ? 'Local'.tl : null),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: ColoredBox(
          color: context.colorScheme.surfaceContainerHigh,
          child: buildImage(context),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final comicType = ComicType.fromKey(comic.sourceKey);
    var isFavorite = appdata.settings['showFavoriteStatusOnTile']
        ? LocalFavoritesManager().isExist(comic.id, comicType)
        : false;
    var isReadLater = appdata.settings['showReadLaterStatusOnTile']
        ? ReadLaterManager().isExist(comic.id, comicType)
        : false;
    final showHistoryOnTile = appdata.settings['showHistoryStatusOnTile'];
    final history = showHistoryOnTile
        ? HistoryManager().find(comic.id, comicType)
        : null;
    final tileHistory = showHistoryOnTile ? history : null;
    if (tileHistory?.page == 0) {
      tileHistory!.page = 1;
    }

    // Only the grid (brief) card exists: the wide horizontal row layout and its
    // setting were removed.
    Widget child = _buildBriefMode(context, tileHistory);

    if (!isFavorite && !isReadLater && tileHistory == null) {
      return child;
    }

    return Stack(
      children: [
        Positioned.fill(child: child),
        Positioned(
          left: 6,
          top: 8,
          child: Container(
            height: 24,
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(4)),
            clipBehavior: Clip.antiAlias,
            child: Row(
              children: [
                if (isFavorite)
                  Container(
                    height: 24,
                    width: 24,
                    color: Colors.green,
                    child: const Icon(
                      Icons.bookmark_rounded,
                      size: 16,
                      color: Colors.white,
                    ),
                  ),
                if (isReadLater)
                  Container(
                    height: 24,
                    width: 24,
                    color: Colors.orange,
                    child: const Icon(
                      Icons.watch_later_rounded,
                      size: 15,
                      color: Colors.white,
                    ),
                  ),
                if (tileHistory != null)
                  Container(
                    height: 24,
                    color: Colors.blue.toOpacity(0.9),
                    constraints: const BoxConstraints(minWidth: 24),
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: CustomPaint(
                      painter: _ReadingHistoryPainter(
                        tileHistory.page,
                        tileHistory.maxPage,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildEpisodeBadge(
    BuildContext context,
    ComicChapterProgressInfo chapterProgress,
    double maxWidth,
    History? history,
  ) {
    final syncBadge = _buildEpisodeBadgeContent(
      context,
      chapterProgress,
      maxWidth,
    );
    if (history == null ||
        comic.sourceKey == 'local' ||
        (chapterProgress.currentTitle != null &&
            chapterProgress.latestTitle != null) ||
        ComicSource.find(comic.sourceKey)?.loadComicInfo == null) {
      return syncBadge;
    }
    return FutureBuilder(
      future: _loadChapterProgress(chapterProgress, history),
      builder: (context, snapshot) {
        final asyncProgress = snapshot.data;
        if (asyncProgress == null || !asyncProgress.hasAny) {
          return syncBadge;
        }
        return _buildEpisodeBadgeContent(context, asyncProgress, maxWidth);
      },
    );
  }

  Future<ComicChapterProgressInfo> _loadChapterProgress(
    ComicChapterProgressInfo initialProgress,
    History history,
  ) {
    final key = [
      comic.sourceKey,
      comic.id,
      history.group ?? 0,
      history.ep,
      history.time.millisecondsSinceEpoch,
    ].join('\u0001');
    final cached = _chapterProgressLoads[key];
    if (cached != null) {
      return cached;
    }
    final future = _fetchChapterProgress(initialProgress, history);
    _chapterProgressLoads[key] = future;
    if (_chapterProgressLoads.length > 96) {
      _chapterProgressLoads.remove(_chapterProgressLoads.keys.first);
    }
    return future;
  }

  Future<ComicChapterProgressInfo> _fetchChapterProgress(
    ComicChapterProgressInfo initialProgress,
    History history,
  ) async {
    final source = ComicSource.find(comic.sourceKey);
    final loadComicInfo = source?.loadComicInfo;
    if (loadComicInfo == null) {
      return initialProgress;
    }
    try {
      final res = await loadComicInfo(comic.id);
      final details = res.dataOrNull;
      if (details == null) {
        return initialProgress;
      }
      const repository = ComicStateRepository();
      repository.mirrorComicDetails(details);
      final progress = repository.chapterProgressFromDetails(details, history);
      return progress.hasAny ? progress : initialProgress;
    } catch (e, s) {
      Log.error('Comic tile chapter progress', e, s);
      return initialProgress;
    }
  }

  Widget _buildEpisodeBadgeContent(
    BuildContext context,
    ComicChapterProgressInfo chapterProgress,
    double maxWidth,
  ) {
    if (!chapterProgress.hasAny) {
      return const SizedBox();
    }
    final fontSize = maxWidth < 80
        ? 8.0
        : maxWidth < 150
        ? 10.0
        : 12.0;
    final lines = [
      if (chapterProgress.currentTitle != null)
        '${'Current'.tl}: ${chapterProgress.currentTitle}',
      if (chapterProgress.latestTitle != null)
        '${'Latest'.tl}: ${chapterProgress.latestTitle}',
    ];
    return Container(
      constraints: BoxConstraints(maxWidth: maxWidth),
      margin: const EdgeInsets.fromLTRB(2, 0, 2, 2),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.blue.toOpacity(0.72),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final line in lines)
            Text(
              line,
              style: TextStyle(
                color: Colors.white,
                fontSize: fontSize,
                fontWeight: FontWeight.w600,
                height: 1.2,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
        ],
      ),
    );
  }

  Widget buildImage(BuildContext context) {
    // A collection's cover comes from the store, which fills in asynchronously
    // the first time its members load. Listening here is what turns a blank
    // cover into the real one without the user leaving the page.
    if (_isCollection) {
      return ListenableBuilder(
        listenable: ComicCollectionStore.changes,
        builder: (context, _) => _buildImageNow(context),
      );
    }
    return _buildImageNow(context);
  }

  Widget _buildImageNow(BuildContext context) {
    final image = findImageProvider(comic);
    return comicCoverImage(image);
  }

  Widget _buildBriefMode(
    BuildContext context,
    History? history,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        Widget image = !_isCollection
            ? comicCoverImage(findImageProvider(comic), shelf: true)
            : ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: buildImage(context),
              );

        if (heroID != null) {
          image = Hero(tag: "cover$heroID", child: image);
        }

        final overlayTitle = titleOnCover && useWorkspaceFrame(context) && constraints.maxWidth >= 85;
        if (overlayTitle) {
          // Avoid a blurred shadow and full-tile gradient behind every
          // cover. Only the title area needs a contrast layer.
          final titleStyle = TextStyle(
            fontSize: constraints.maxWidth < 125 ? 12 : 14,
            color: Colors.white,
            height: 1.22,
            fontWeight: FontWeight.w600,
          );
          image = Stack(
            fit: StackFit.expand,
            children: [
              image,
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: DecoratedBox(
                  decoration: const BoxDecoration(
                    borderRadius: BorderRadius.vertical(bottom: Radius.circular(8)),
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: [0, .45, 1],
                      colors: [Color(0x00000000), Color(0x87000000), Color(0xD9000000)],
                    ),
                  ),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(8, 24, 8, history == null ? 9 : 25),
                    child: Text(
                      comic.title.replaceAll('\n', ' '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: titleStyle,
                    ),
                  ),
                ),
              ),
            ],
          );
        }

        return InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: _onTap,
          onLongPress: enableLongPressed ? () => _onLongPressed(context) : null,
          onSecondaryTapDown: (detail) => onSecondaryTap(detail, context),
          child: Column(
            children: [
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(child: image),
                    // Top-right for the same reason as detailed mode: the outer
                    // Stack's status badges own the top-left corner.
                    if (_isCollection)
                      Positioned(
                        right: 4,
                        top: 4,
                        child: _buildCollectionMarker(
                          context,
                          size: constraints.maxWidth < 80 ? 10 : 13,
                        ),
                      )
                    else if (_showCollectionStatus)
                      Positioned(
                        right: 4,
                        top: 4,
                        child: _buildCollectionStatusMarker(
                          size: constraints.maxWidth < 80 ? 10 : 13,
                        ),
                      ),
                    if (!overlayTitle) Align(
                      alignment: Alignment.bottomRight,
                      child: (() {
                        final subtitle = comic.subtitle
                            ?.replaceAll('\n', '')
                            .trim();
                        final text = comic.description.isNotEmpty
                            ? comic.description.split('|').join('\n')
                            : (subtitle?.isNotEmpty == true ? subtitle : null);
                        final fortSize = constraints.maxWidth < 80
                            ? 8.0
                            : constraints.maxWidth < 150
                            ? 10.0
                            : 12.0;

                        var lines = text == null
                            ? <String>[]
                            : text.split('\n');
                        lines.removeWhere((e) => e.trim().isEmpty);
                        if (lines.length > 3) {
                          lines = lines.sublist(0, 3);
                        }
                        final pageCount = _showPageCount
                            ? const ComicStateRepository().quickPageCountFor(
                                comic,
                              )
                            : null;
                        // Prepended after the description was already trimmed to
                        // its 3 lines, so the count adds a line instead of
                        // costing one. Sources that already spell the count into
                        // the description would otherwise say it twice.
                        if (pageCount != null &&
                            !lines.any((e) => e.containsNumber(pageCount))) {
                          lines.insert(0, '${pageCount}P');
                        }

                        if (lines.isEmpty) {
                          return const SizedBox();
                        }

                        var children = <Widget>[];
                        for (var line in lines) {
                          children.add(
                            Container(
                              margin: const EdgeInsets.fromLTRB(2, 0, 2, 2),
                              padding: constraints.maxWidth < 80
                                  ? const EdgeInsets.fromLTRB(3, 1, 3, 1)
                                  : constraints.maxWidth < 150
                                  ? const EdgeInsets.fromLTRB(4, 2, 4, 2)
                                  : const EdgeInsets.fromLTRB(5, 2, 5, 2),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(8),
                                color: Colors.black.toOpacity(0.5),
                              ),
                              constraints: BoxConstraints(
                                maxWidth: constraints.maxWidth,
                              ),
                              child: Text(
                                line,
                                style: TextStyle(
                                  fontWeight: FontWeight.w500,
                                  fontSize: fortSize,
                                  color: Colors.white,
                                ),
                                textAlign: TextAlign.right,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          );
                        }
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: children,
                        );
                      })(),
                    ),
                    if (history != null)
                      Positioned(
                        left: 2,
                        bottom: 2,
                        child: _ChapterBadge(
                          tile: this,
                          history: history,
                          maxWidth: constraints.maxWidth * .72,
                        ),
                      ),
                    if (coverOverlay != null)
                      Positioned.fill(child: IgnorePointer(child: coverOverlay)),
                  ],
                ),
              ),
              if (!overlayTitle) Padding(
                padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
                child: Text(
                  comic.title.replaceAll('\n', ''),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
              ),
            ],
          ).paddingHorizontal(6).paddingVertical(8),
        );
      },
    );
  }

  void block(BuildContext comicTileContext) {
    // A list item usually carries only a title and a cover — most sources fill
    // in tags on the detail request. Pull whatever tags the app already knows
    // (favorites / local library / mirrored details) so the picker isn't
    // limited to title fragments; without this, blocking by tag was impossible
    // from a search result.
    var knownTags = const ComicStateRepository().displayInfoFor(comic).tags;
    showBlockDialog(
      title: comic.title,
      subtitle: comic.subtitle,
      tags: knownTags.isEmpty ? (comic.tags ?? const []) : knownTags,
      onBlocked: () {
        if (!comicTileContext.mounted) return;
        final list = comicTileContext.findAncestorStateOfType<ComicListState>();
        if (list != null && list._continuous) {
          list._refilter();
          return;
        }
        comicTileContext
            .findAncestorStateOfType<_SliverGridComicsState>()
            ?.update();
      },
    );
  }
}

// Query chapter metadata only for tiles which survive the scroll. Defer
// the badge alone so neither the cover nor the title has to be rebuilt.
class _ChapterBadge extends StatelessWidget {
  const _ChapterBadge({
    required this.tile,
    required this.history,
    required this.maxWidth,
  });

  final ComicTile tile;
  final History history;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    Widget badge() => tile._buildEpisodeBadge(
      context,
      const ComicStateRepository().chapterProgressFor(tile.comic, history),
      maxWidth,
      history,
    );
    if (!CoverActivity.moving) return badge();
    return FutureBuilder<void>(
      future: CoverActivity.idle,
      builder: (_, snapshot) => snapshot.connectionState == ConnectionState.done
          ? badge()
          : const SizedBox.shrink(),
    );
  }
}

class _ReadingHistoryPainter extends CustomPainter {
  final int page;
  final int? maxPage;

  const _ReadingHistoryPainter(this.page, this.maxPage);

  @override
  void paint(Canvas canvas, Size size) {
    if (maxPage == null) {
      // 在中央绘制page
      final textPainter = TextPainter(
        text: TextSpan(
          text: "$page",
          style: TextStyle(fontSize: size.width * 0.8, color: Colors.white),
        ),
        textDirection: TextDirection.ltr,
      );
      textPainter.layout();
      textPainter.paint(
        canvas,
        Offset(
          (size.width - textPainter.width) / 2,
          (size.height - textPainter.height) / 2,
        ),
      );
    } else if (page == maxPage) {
      // 在中央绘制勾
      final paint = Paint()
        ..color = Colors.white
        ..strokeWidth = 2
        ..style = PaintingStyle.stroke;
      canvas.drawLine(
        Offset(size.width * 0.2, size.height * 0.5),
        Offset(size.width * 0.45, size.height * 0.75),
        paint,
      );
      canvas.drawLine(
        Offset(size.width * 0.45, size.height * 0.75),
        Offset(size.width * 0.85, size.height * 0.3),
        paint,
      );
    } else {
      // 在左上角绘制page, 在右下角绘制maxPage
      final textPainter = TextPainter(
        text: TextSpan(
          text: "$page",
          style: TextStyle(fontSize: size.width * 0.8, color: Colors.white),
        ),
        textDirection: TextDirection.ltr,
      );
      textPainter.layout();
      textPainter.paint(canvas, const Offset(0, 0));
      final textPainter2 = TextPainter(
        text: TextSpan(
          text: "/$maxPage",
          style: TextStyle(fontSize: size.width * 0.5, color: Colors.white),
        ),
        textDirection: TextDirection.ltr,
      );
      textPainter2.layout();
      textPainter2.paint(
        canvas,
        Offset(
          size.width - textPainter2.width,
          size.height - textPainter2.height,
        ),
      );
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) {
    return oldDelegate is! _ReadingHistoryPainter ||
        oldDelegate.page != page ||
        oldDelegate.maxPage != maxPage;
  }
}
