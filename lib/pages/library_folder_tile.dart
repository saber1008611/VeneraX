import 'package:flutter/material.dart';
import 'package:venera/foundation/context.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';
import 'package:venera/pages/remote_libraries_page.dart';
import 'package:venera/features/webdav_library/folder_covers.dart';
import 'package:venera/features/webdav_library/remote_library_settings_page.dart';
import 'package:venera/pages/remote_library_folder_page.dart';
import 'package:venera/utils/translations.dart';
import 'package:venera/features/webdav_library/local_folders.dart';
import 'package:venera/utils/io.dart';

bool _pickingFolder = false;

void _openLocal(BuildContext context, LocalFolderStore folder) {
  context.to(
    () => RemoteLibraryFolderPage(
      sourceKey: folder.library.sourceKey,
      title: folder.name,
      root: '/',
    ),
    keepsShellBar: true,
  );
}

Future<void> pickLocalFolder(BuildContext context) async {
  if (_pickingFolder) return;
  _pickingFolder = true;
  try {
    final dir = await DirectoryPicker().pickDirectory(persistent: true);
    if (dir == null) return;
    final folder = await LocalFolders.add(dir.path);
    if (context.mounted) _openLocal(context, folder);
  } catch (error) {
    if (context.mounted) context.showMessage(message: error.toString());
  } finally {
    _pickingFolder = false;
  }
}

class LibraryFolderTile extends StatefulWidget {
  const LibraryFolderTile({
    super.key,
    required this.library,
    required this.root,
    this.local,
  });
  final RemoteLibrary library;
  final String root;
  final LocalFolderStore? local;

  @override
  State<LibraryFolderTile> createState() => _LibraryFolderTileState();
}

class _LibraryFolderTileState extends State<LibraryFolderTile> {
  (String, int, Future<Comic?>)? _cover;
  String get title => widget.local?.name ?? _folderName(widget.root);

  /// 取路径最后一段作为文件夹显示名（`/115/画师/` → `画师`）。
  static String _folderName(String root) {
    var path = root;
    while (path.length > 1 && path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    final index = path.lastIndexOf('/');
    final name = index >= 0 ? path.substring(index + 1) : path;
    return name.isEmpty ? '/' : name;
  }

  static String _rowKey(RemoteLibrary library, String root) =>
      '${library.id}\u0000$root';

  Future<Comic?>? _coverFor(RemoteLibrary library, String root) {
    final engine = WebDavLibraryEngines.find(library.sourceKey);
    if (engine == null) return null;
    final key = _rowKey(library, root);
    final version = engine.contentVersion.value;
    final cached = _cover;
    if (cached != null && cached.$1 == key && cached.$2 == version) {
      return cached.$3;
    }
    Future<Comic?> load() async {
      try {
        final result = await engine.loadComicsInRoot(root, 1);
        if (result.success) {
          for (final comic in result.data) {
            if (comic.cover.trim().isNotEmpty) return comic;
          }
        }
      } catch (_) {
        // Cover loading is best-effort; the folder itself still opens.
      }
      return null;
    }

    final future = load();
    _cover = (key, version, future);
    return future;
  }

  void _fetch(RemoteLibrary library, String root) {
    if (!mounted) return;
    final engine = WebDavLibraryEngines.find(library.sourceKey);
    if (engine == null) {
      context.showMessage(message: 'Cloud comic library is not available'.tl);
      return;
    }
    FolderCoverQueue.instance.fetch(_rowKey(library, root), engine, root);
  }

  Future<void> _remove(RemoteLibrary library, String root) async {
    if (!mounted) return;
    final action = (widget.local == null ? 'Delete' : 'Remove').tl;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => ContentDialog(
        title: action,
        content: Text(
          [
            widget.local?.root ?? root,
            if (widget.local != null)
              'Remove this folder from Local? Files will be kept.'.tl
            else
              (library.directories.length == 1
                      ? 'Remove the last folder and this library? Cloud files and the account will be kept.'
                      : 'Remove this folder from the library? Cloud files will be kept.')
                  .tl,
          ].join('\n\n'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text('Cancel'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(action),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      if (widget.local != null) {
        await LocalFolders.remove(widget.local!);
      } else {
        await removeLibraryRoot(library, root);
      }
      FolderCoverQueue.instance.cancel(_rowKey(library, root));
    } catch (_) {
      if (mounted) context.showMessage(message: 'Failed'.tl);
    }
  }

  void _menu(BuildContext tile, RemoteLibrary library, String root) {
    final box = tile.findRenderObject() as RenderBox;
    final key = _rowKey(library, root);
    final queue = FolderCoverQueue.instance;
    final job = queue[key];
    showMenuX(tile, box.localToGlobal(box.size.center(Offset.zero)), [
      if (job != null && !job.done)
        MenuEntry(
          text: 'Cancel cover fetching'.tl,
          subtitle: 'Fetched @new · Skipped @skip · Failed @failed'.tlParams({
            'new': job.fetched,
            'skip': job.skipped,
            'failed': job.failed,
          }),
          icon: Icons.stop_circle_outlined,
          onClick: () {
            if (queue[key] == job) queue.cancel(key);
          },
        )
      else
        MenuEntry(
          text: 'Fetch covers slowly'.tl,
          subtitle: 'One cover at a time'.tl,
          icon: Icons.hourglass_empty,
          onClick: () => _fetch(library, root),
        ),
      MenuEntry(
        text: (widget.local == null ? 'Delete' : 'Remove').tl,
        icon: widget.local == null
            ? Icons.delete_outline
            : Icons.folder_off_outlined,
        destructive: true,
        onClick: () => _remove(library, root),
      ),
    ], title: title);
  }

  @override
  Widget build(BuildContext context) {
    final library = widget.library;
    final root = widget.root;
    final wide = MediaQuery.sizeOf(context).width >= 840;
    return FutureBuilder<Comic?>(
      key: ValueKey(_rowKey(library, root)),
      future: _coverFor(library, root),
      builder: (context, snapshot) {
        final comic = Comic(
          title,
          snapshot.data?.cover ?? '',
          snapshot.data?.id ?? root,
          null,
          const [],
          '',
          library.sourceKey,
          null,
          null,
        );
        return ComicTile(
          comic: comic,
          heroID: Object.hash('remote-library', this, library.id, root),
          coverOverlay: Stack(
            fit: StackFit.expand,
            children: [
              if (comic.cover.isEmpty)
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: context.colorScheme.secondaryContainer,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    Icons.folder_rounded,
                    size: 48,
                    color: context.colorScheme.onSecondaryContainer,
                  ),
                ),
              PositionedDirectional(
                start: 6,
                top: 6,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: const Color(0xB0202633),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Padding(
                    padding: EdgeInsets.all(5),
                    child: Icon(
                      Icons.folder_rounded,
                      color: Colors.white,
                      size: 16,
                    ),
                  ),
                ),
              ),
              FolderCoverOverlay(folderKey: _rowKey(library, root)),
            ],
          ),
          enableContextMenu: false,
          onLongPressed: () => _menu(context, library, root),
          onSecondaryPressed: () => _menu(context, library, root),
          onTap: widget.local != null
              ? () => _openLocal(context, widget.local!)
              : () => context.to(
                  () => wide
                      ? RemoteLibrariesPage(initial: (library.sourceKey, root))
                      : RemoteLibraryFolderPage(
                          sourceKey: library.sourceKey,
                          title: library.name,
                          root: root,
                        ),
                  keepsShellBar: true,
                ),
        );
      },
    );
  }
}
