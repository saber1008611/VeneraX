import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/features/storage/storage_accounts_page.dart';
import 'package:venera/features/webdav_library/remote_library_settings_page.dart';
import 'package:venera/foundation/context.dart';
import 'package:venera/network/remote_storage/accounts.dart';
import 'remote_library_folder_page.dart';
import 'package:venera/utils/translations.dart';

class RemoteLibrariesPage extends StatefulWidget {
  const RemoteLibrariesPage({super.key, this.initial});
  final (String, String)? initial;

  @override
  State<RemoteLibrariesPage> createState() => _RemoteLibrariesPageState();
}

class _RemoteLibrariesPageState extends State<RemoteLibrariesPage> {
  bool _editing = false;
  late (String, String)? _selection = widget.initial;

  Future<void> _add() async {
    if (_editing) return;
    _editing = true;
    try {
      if (RemoteStorageAccounts.instance.accounts.isEmpty) {
        context.showMessage(message: 'Add a storage account first'.tl);
        await context.to(() => StorageAccountsPage());
        if (!mounted || RemoteStorageAccounts.instance.accounts.isEmpty) return;
      }
      await showRemoteLibraryEditor(context);
    } finally {
      _editing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        if (box.maxWidth < 840) return _libraries(context);
        final storage = RemoteStorageAccounts.instance;
        return ListenableBuilder(
          listenable: storage,
          builder: (context, _) {
            final libraries = storage.libraries;
            final folders = [
              for (final library in libraries)
                for (final path in library.directories)
                  (library.sourceKey, path),
            ];
            if (folders.isEmpty) return _libraries(context);
            final selected = folders.contains(_selection)
                ? _selection!
                : folders.first;
            final library = libraries.firstWhere(
              (l) => l.sourceKey == selected.$1,
            );
            return ColoredBox(
              color: workspaceColor(context),
              child: Row(
                children: [
                  SizedBox(
                    width: (box.maxWidth / 3).clamp(312, 420).toDouble(),
                    child: _libraries(context, selected),
                  ),
                  VerticalDivider(
                    width: 1,
                    thickness: .7,
                    color: context.colorScheme.outlineVariant,
                  ),
                  Expanded(
                    child: RemoteLibraryFolderPage(
                      key: ValueKey(selected),
                      embedded: true,
                      sourceKey: selected.$1,
                      root: selected.$2,
                      title: library.name,
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _libraries(BuildContext context, [(String, String)? selected]) {
    final colors = context.colorScheme;
    final text = Theme.of(context).textTheme;
    return Scaffold(
      backgroundColor: workspaceColor(context),
      appBar: AppBar(
        toolbarHeight: 64,
        titleSpacing: 4,
        centerTitle: false,
        backgroundColor: workspaceColor(context),
        automaticallyImplyLeading: false,
        leading: Navigator.of(context).canPop()
            ? Center(
                child: ToolbarCapsule(
                  child: IconButton(
                    icon: const Icon(
                      Icons.arrow_back_ios_new_rounded,
                      size: 20,
                    ),
                    onPressed: () => Navigator.maybePop(context),
                  ),
                ),
              )
            : null,
        title: Text(
          'Cloud comic libraries'.tl,
          style: text.titleMedium?.copyWith(fontWeight: FontWeight.w700),
        ),
        actions: [
          ToolbarCapsule(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: 'Storage accounts'.tl,
                  icon: const Icon(Icons.manage_accounts_outlined),
                  onPressed: () => context.to(() => StorageAccountsPage()),
                ),
                if (selected != null)
                  IconButton(
                    tooltip: 'Add Comic Library'.tl,
                    icon: const Icon(Icons.add_rounded),
                    onPressed: _add,
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: CustomScrollView(
              slivers: [
                if (selected == null)
                  SliverToBoxAdapter(
                    child: Container(
                      margin: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                      padding: const EdgeInsets.all(20),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(24),
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            colors.primaryContainer,
                            colors.tertiaryContainer,
                          ],
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.cloud_queue_rounded,
                                color: colors.onPrimaryContainer,
                                size: 30,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: ListenableBuilder(
                                  listenable: RemoteStorageAccounts.instance,
                                  builder: (_, _) {
                                    final libraries = RemoteStorageAccounts
                                        .instance
                                        .libraries;
                                    final folders = libraries.fold<int>(
                                      0,
                                      (n, l) => n + l.directories.length,
                                    );
                                    return Text(
                                      '@libraries libraries · @folders folders'
                                          .tlParams({
                                            'libraries': libraries.length,
                                            'folders': folders,
                                          }),
                                      style: text.titleMedium?.copyWith(
                                        fontWeight: FontWeight.w700,
                                        color: colors.onPrimaryContainer,
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Text(
                            'Comic folders, ZIP/CBZ, image EPUB and PDF on a cloud drive are read on demand.'
                                .tl,
                            style: text.bodyMedium?.copyWith(
                              color: colors.onPrimaryContainer,
                              height: 1.45,
                            ),
                          ),
                          const SizedBox(height: 16),
                          FilledButton.icon(
                            onPressed: _add,
                            icon: const Icon(Icons.add_rounded),
                            label: Text('Add Comic Library'.tl),
                          ),
                        ],
                      ),
                    ),
                  ),
                RemoteLibrariesSliver(
                  selection: selected,
                  onSelect: selected == null
                      ? null
                      : (value) => setState(() => _selection = value),
                ),
                SliverToBoxAdapter(
                  child: SizedBox(height: NaviPane.scrollBottom(context) + 16),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
