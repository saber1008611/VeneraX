import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/context.dart';
import 'package:venera/foundation/res.dart';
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
  });

  /// 该漫画库对应的源 key，用来找到它在运行时注册的引擎。
  final String sourceKey;

  /// 页面标题（通常是「库名 · 文件夹名」）。
  final String title;

  /// 文件夹在云盘上的完整路径。
  final String root;

  @override
  State<RemoteLibraryFolderPage> createState() =>
      _RemoteLibraryFolderPageState();
}

class _RemoteLibraryFolderPageState extends State<RemoteLibraryFolderPage> {
  /// The list scrolls continuously and draws its own page chip, parked on the
  /// same row as the shell bar just left of it.
  final ComicListPagination _pagination = ComicListPagination();

  Future<Res<List<Comic>>> _loadPage(int page) async {
    final engine = WebDavLibraryEngines.find(widget.sourceKey);
    if (engine == null) {
      return Res.error('Cloud comic library is not available'.tl);
    }
    return engine.loadComicsInRoot(widget.root, page);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(20),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.only(left: 16, right: 16, bottom: 8),
            alignment: Alignment.centerLeft,
            child: Text(
              widget.root,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: context.colorScheme.onSurfaceVariant,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: ComicList(
              loadPage: _loadPage,
              forceContinuous: true,
              showPageSelector: false,
              pagination: _pagination,
              // Room for the floating bar so the last row is not covered.
              trailingSliver: SliverToBoxAdapter(
                child: SizedBox(height: 16 + context.padding.bottom),
              ),
            ),
          ),
          Positioned(
            right: NaviPane.floatingBarInset(context),
            bottom: NaviPane.floatingBarBottom(context, 40),
            child: ComicPageChip(pagination: _pagination),
          ),
        ],
      ),
    );
  }
}
