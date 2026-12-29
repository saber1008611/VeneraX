import 'dart:ui' show FlutterView;

import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/context.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/utils/translations.dart';

/// 云盘漫画库里某个文件夹下的漫画列表。
///
/// 主页把库里配置的每个文件夹单独列出来，点进来就是这里的数据；数据来自该库
/// 已建立好的目录索引，按文件夹过滤后分页显示。
class RemoteLibraryFolderPage extends StatefulWidget {
  const RemoteLibraryFolderPage({
    super.key,
    required this.sourceKey,
    required this.title,
    required this.root,
    this.embedded = false,
  });

  /// 该漫画库对应的源 key，用来找到它在运行时注册的引擎。
  final String sourceKey;

  /// 页面标题（通常是「库名 · 文件夹名」）。
  final String title;

  /// 文件夹在云盘上的完整路径。
  final String root;
  final bool embedded;

  @override
  State<RemoteLibraryFolderPage> createState() =>
      _RemoteLibraryFolderPageState();
}

class _RemoteLibraryFolderPageState extends State<RemoteLibraryFolderPage> {
  /// The list scrolls continuously and draws its own page chip, parked on the
  /// same row as the shell bar just left of it.
  final ComicListPagination _pagination = ComicListPagination();
  late FlutterView _view;
  VoidCallback? _refresh;
  bool _refreshing = false;
  final _count = ValueNotifier<int?>(null);

  Future<void> _refreshFolder() async {
    if (_refreshing) return;
    final engine = WebDavLibraryEngines.find(widget.sourceKey);
    if (engine == null) {
      context.showMessage(message: 'Cloud comic library is not available'.tl);
      return;
    }
    setState(() => _refreshing = true);
    try {
      final result = await engine.synchronize(force: true);
      if (!mounted) return;
      if (result.error) {
        context.showMessage(message: 'Failed'.tl);
        return;
      }
      if (_controller.hasClients) _controller.jumpTo(0);
      _refresh?.call();
    } catch (_) {
      if (mounted) context.showMessage(message: 'Failed'.tl);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  late final _controller = ReaderScrollController(
    devicePixelRatio: () => _view.devicePixelRatio,
    refreshRate: () => _view.display.refreshRate,
    enabled: () => true,
    redistribute: () => true,
    brakeOnHold: true,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _view = View.of(context);
  }

  @override
  void dispose() {
    _count.dispose();
    _controller.dispose();
    _pagination.dispose();
    super.dispose();
  }

  Future<Res<List<Comic>>> _loadPage(int page) async {
    final engine = WebDavLibraryEngines.find(widget.sourceKey);
    if (engine == null) {
      return Res.error('Cloud comic library is not available'.tl);
    }
    final result = await engine.loadComicsInRoot(
      widget.root,
      page,
      recheckEmpty: true,
    );
    if (mounted && result is LibraryComicPage) _count.value = result.total;
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final text = Theme.of(context).textTheme;
    final folder =
        widget.root.split('/').where((s) => s.isNotEmpty).lastOrNull ??
        (widget.sourceKey.startsWith('remote_library_local_')
            ? widget.title
            : 'Root directory'.tl);
    return Scaffold(
      backgroundColor: workspaceColor(context),
      appBar: AppBar(
        automaticallyImplyLeading: !widget.embedded,
        toolbarHeight: 64,
        titleSpacing: widget.embedded ? 16 : 0,
        centerTitle: false,
        backgroundColor: workspaceColor(context),
        title: Row(
          children: [
            if (!widget.embedded)
              CircleAvatar(
                radius: 20,
                backgroundColor: colors.primaryContainer,
                foregroundColor: colors.onPrimaryContainer,
                child: const Icon(Icons.folder_open_rounded, size: 22),
              ),
            if (!widget.embedded) const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    folder,
                    style: text.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    widget.sourceKey.startsWith('remote_library_local_')
                        ? 'Local'.tl
                        : '${widget.title} · ${widget.root}',
                    style: text.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          ValueListenableBuilder(
            valueListenable: _count,
            builder: (context, count, _) => count == null
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: Text(
                      '@count books'.tlParams({'count': count}),
                      style: text.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
          ),
          ToolbarCapsule(
            child: IconButton(
              tooltip: 'Refresh'.tl,
              onPressed: _refreshing ? null : _refreshFolder,
              icon: _refreshing
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh_rounded),
            ),
          ),
          const SizedBox(width: 6),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: ScrollConfiguration(
              behavior: readerScrollBehavior,
              child: ComicList(
                controller: _controller,
                loadPage: _loadPage,
                refreshHandlerCallback: (refresh) => _refresh = refresh,
                forceContinuous: true,
                singleGrid: true,
                showPageSelector: false,
                pagination: _pagination,
                trailingSliver: NaviPane.maybeOf(context) == null
                    ? const SliverToBoxAdapter(child: SizedBox(height: 68))
                    : null,
              ),
            ),
          ),
          NaviPane.pageChip(context, ComicPageChip(pagination: _pagination)),
        ],
      ),
    );
  }
}
