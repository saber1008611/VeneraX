part of 'reader.dart';

class _CloudOpening {
  const _CloudOpening(this.details, this.chapter, this.pages, this.first);
  final ComicDetails details;
  final int chapter;
  final List<String> pages;
  final ReaderImageProvider first;

  Widget preview() => ClipRect(
    child: Image(
      image: first,
      fit: first.enableResize ? BoxFit.fitWidth : BoxFit.contain,
      alignment: first.enableResize ? Alignment.topCenter : Alignment.center,
      width: double.infinity,
      height: double.infinity,
      errorBuilder: (_, _, _) => const Center(child: Icon(Icons.broken_image)),
    ),
  );
}

extension _CloudContinuation on _ReaderState {
  bool get _canContinueCloud =>
      WebDavLibrarySource.isCloudLibrarySourceKey(type.sourceKey) &&
      visibleChapterFrom(chapter, 1) == null;

  Future<_CloudOpening?> _warmNextBook() =>
      _nextOpening ??= _prepareNextBook().catchError((Object error) {
        Log.warning('Reader', 'Cloud continuation failed: $error');
        _nextOpening = null;
        return null;
      });

  Future<_CloudOpening?> _prepareNextBook() async {
    final source = type.comicSource!;
    final old = cid;
    final next = await WebDavLibrarySource.nextComic(source.key, old);
    if (next == null || !mounted || old != cid) return null;
    final details = (await source.loadComicInfo!(next.id)).data;
    if (!mounted || old != cid) return null;
    final chapters = details.chapters;
    final index = chapters == null
        ? 0
        : ChapterOrderPrefs.orderedIndices(chapters, next.id, source.key).first;
    final ep = chapters?.ids.elementAt(index);
    final pages = (await source.loadComicPages!(next.id, ep).timeout(
      _readerCloudLibraryPageLoadTimeout,
    )).data;
    if (!mounted || old != cid || pages.isEmpty) return null;
    dynamic setting(String key) =>
        appdata.settings.getReaderSetting(next.id, source.key, key);
    final continuous = ReaderMode.fromKey(setting('readerMode')).isContinuous;
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final percent = setting('mergeDoublePageSize') as num? ?? 100;
    final first = ReaderImageProvider(
      pages.first,
      source.key,
      next.id,
      ep ?? '0',
      1,
      enableResize: continuous,
      preferRaw: continuous,
      decodeMaxWidth:
          (viewportWidth * dpr *
                  (percent / 100).clamp(.2, 3))
              .round(),
    );
    await precacheImage(first, context, onError: (_, _) {});
    return _CloudOpening(details, index + 1, pages, first);
  }

  bool _advanceCloud({bool Function()? stillAtEdge}) {
    if (!_canContinueCloud ||
        isLoading ||
        images == null ||
        _autoTurnInterrupted) {
      return false;
    }
    if (_switchingBook) return true;
    _switchingBook = true;
    final from = (cid, chapter, page);
    unawaited(() async {
      try {
        final next = await _warmNextBook();
        if (!mounted ||
            _autoTurnInterrupted ||
            !_readerRouteVisible ||
            from != (cid, chapter, page) ||
            stillAtEdge?.call() == false) {
          return;
        }
        if (next == null) {
          final message = _nextOpening == null
              ? 'Load failed'.tl
              : 'No next chapter'.tl;
          if (autoPageTurning) {
            stopAutoPageTurning(message: message);
          } else if (stillAtEdge == null) {
            context.showMessage(message: message);
          }
          return;
        }
        if (!AcnetUpscaler.instance.ownsSession(_enhancementSession)) return;
        final details = next.details;
        const repo = ComicStateRepository();
        final state = repo.load(type.sourceKey, details.id);
        repo.mirrorComicDetails(details);
        final nextBook = Reader(
          cid: details.id,
          type: type,
          name: details.title,
          author: details.findAuthor() ?? '',
          tags: details.plainTags,
          chapters: details.chapters,
          history:
              state.history ??
              History.fromModel(model: details, ep: 1, page: 1),
        );
        _flushHistory();
        _stopReadingTimer();
        stopVolumeEvent();
        _imageViewController = null;
        _manualScroll = false;
        _continuedBook = nextBook;
        _nextOpening = null;
        _openingCover = next;
        chapterOrder = _chapterSequence(nextBook);
        _hiddenChapters = _computeHiddenChapters();
        chapter = next.chapter;
        history = nextBook.history;
        images = next.pages;
        _syncLayoutChapter();
        _adaptiveLayout = null;
        mode = _preferredMode;
        _openingImage = 1;
        _turnedBack = false;
        _jumpToLastPageOnLoad = false;
        _pendingPage = null;
        _pageNotifier.value = 1;
        showOriginalPages = false;
        _readerMenuOpen = false;
        initImagesPerPage(1);
        ImageLoadQueue.noteVisible(null, 0);
        _enhancementSession = AcnetUpscaler.instance.beginReaderSession();
        _applyBookSettings();
        _syncReadingTimer();
        update();
      } finally {
        _switchingBook = false;
      }
    }());
    return true;
  }
}
