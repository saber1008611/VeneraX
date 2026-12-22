import 'package:flutter/material.dart';
import 'package:venera/foundation/context.dart';
import 'package:venera/pages/remote_library_folder_page.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/features/storage/storage.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/utils/translations.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';

final _storage = RemoteStorageAccounts.instance;

bool _isPageTitleUsedElsewhere(String title, RemoteLibrary library) =>
    _storage.libraries.any(
      (item) => item.id != library.id && item.name == title,
    ) ||
    ComicSourceManager().all().any(
      (source) =>
          source.key != library.sourceKey &&
          source.explorePages.any((page) => page.title == title),
    );

List<String> _explorePages() =>
    (appdata.settings['explore_pages'] as List? ?? const [])
        .whereType<String>()
        .toList();

String _defaultLibraryName(List<String> directories) {
  if (directories.isEmpty) return '';
  var path = directories.first;
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  final index = path.lastIndexOf('/');
  final name = index >= 0 ? path.substring(index + 1) : path;
  return name.trim().isEmpty ? 'Cloud Library' : name.trim();
}

void _showEditorMessage(BuildContext context, String message) {
  ScaffoldMessenger.maybeOf(
    context,
  )?.showSnackBar(SnackBar(content: Text(message)));
}

void _updatePageVisibility(RemoteLibrary library, RemoteLibrary? previous) {
  final pages = _explorePages();
  if (previous == null) {
    if (!pages.contains(library.name)) pages.add(library.name);
    appdata.settings['explore_pages'] = pages;
    return;
  }
  if (previous.name == library.name || !pages.contains(previous.name)) return;
  final index = pages.indexOf(previous.name);
  final oldTitleIsShared = _isPageTitleUsedElsewhere(previous.name, previous);
  final newTitleIsEnabled = pages.contains(library.name);
  if (!newTitleIsEnabled) {
    if (oldTitleIsShared) {
      pages.insert(index, library.name);
    } else {
      pages[index] = library.name;
    }
  } else if (!oldTitleIsShared) {
    pages.removeAt(index);
  }
  appdata.settings['explore_pages'] = pages;
}

void _removePageVisibility(RemoteLibrary library) {
  if (_isPageTitleUsedElsewhere(library.name, library)) return;
  final pages = _explorePages()..removeWhere((item) => item == library.name);
  appdata.settings['explore_pages'] = pages;
}

/// Only change the local library relation. Never issue a remote delete.
Future<void> removeLibraryRoot(RemoteLibrary library, String root) async {
  final current = RemoteComicLibraryRegistry.findBySourceKey(library.sourceKey);
  if (current == null ||
      current.id != library.id ||
      !current.directories.contains(root))
    return;
  final remaining = current.directories.where((path) => path != root).toList();
  if (remaining.isEmpty) {
    _removePageVisibility(current);
    await _storage.removeLibrary(current.id);
  } else {
    await _storage.saveLibrary(current.copyWith(directories: remaining));
  }
}

Future<void> showRemoteLibraryEditor(
  BuildContext context, {
  RemoteLibrary? initial,
  String? initialAccountId,
}) async {
  final nameController = TextEditingController(text: initial?.name ?? '');
  var nameEdited = nameController.text.trim().isNotEmpty;
  final existingAccount = initial == null
      ? null
      : _storage.account(initial.accountId);
  StorageAccount? account =
      existingAccount ??
      (initial == null
          ? _storage.account(initialAccountId ?? '') ??
                _storage.accounts.firstOrNull
          : null);
  var directories = initial?.directories ?? const <String>[];
  var autoRefresh = initial?.autoRefresh ?? true;
  var refreshIntervalMinutes = initial?.refreshIntervalMinutes ?? 360;
  final route = DialogRoute<RemoteLibrary>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setDialogState) => AlertDialog(
        icon: const Icon(Icons.create_new_folder_outlined),
        title: Text(
          initial == null ? 'Add Comic Library'.tl : 'Edit Comic Library'.tl,
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                controller: nameController,
                onChanged: (_) => nameEdited = true,
                decoration: InputDecoration(
                  labelText: 'Name'.tl,
                  filled: true,
                  prefixIcon: const Icon(Icons.collections_bookmark_outlined),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              RemoteLocationFields(
                accountId: account?.id ?? initial?.accountId,
                directories: directories,
                multiSelect: true,
                accountLocked: initial != null,
                onChanged: (value, selected) => setDialogState(() {
                  account = value;
                  directories = selected;
                  if (!nameEdited && selected.isNotEmpty) {
                    final suggestion = _defaultLibraryName(selected);
                    nameController.text = suggestion;
                    nameController.selection = TextSelection.collapsed(
                      offset: suggestion.length,
                    );
                  }
                }),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('Automatic library updates'.tl),
                value: autoRefresh,
                onChanged: (value) => setDialogState(() => autoRefresh = value),
              ),
              if (autoRefresh)
                DropdownButtonFormField<int>(
                  isExpanded: true,
                  initialValue: refreshIntervalMinutes,
                  decoration: InputDecoration(labelText: 'Update interval'.tl),
                  items: [
                    DropdownMenuItem(
                      value: 15,
                      child: Text('Every 15 minutes'.tl),
                    ),
                    DropdownMenuItem(value: 60, child: Text('Every hour'.tl)),
                    DropdownMenuItem(
                      value: 360,
                      child: Text('Every 6 hours'.tl),
                    ),
                    DropdownMenuItem(value: 1440, child: Text('Every day'.tl)),
                  ],
                  onChanged: (value) {
                    if (value != null) {
                      setDialogState(() => refreshIntervalMinutes = value);
                    }
                  },
                ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => context.pop(), child: Text('Cancel'.tl)),
          FilledButton(
            onPressed: () {
              var trimmed = nameController.text.trim();
              if (trimmed.isEmpty) {
                trimmed = _defaultLibraryName(directories);
                if (trimmed.isNotEmpty) {
                  nameController.text = trimmed;
                }
              }
              if (trimmed.isEmpty) {
                _showEditorMessage(
                  context,
                  'Enter a library name or select a folder'.tl,
                );
                return;
              }
              if (directories.isEmpty) {
                _showEditorMessage(context, 'Select at least one folder'.tl);
                return;
              }
              if (account == null) {
                _showEditorMessage(
                  context,
                  'Select a cloud storage account'.tl,
                );
                return;
              }
              final library = initial == null
                  ? RemoteComicLibraryRegistry.create(
                      accountId: account!.id,
                      directories: directories,
                      name: trimmed,
                    ).copyWith(
                      autoRefresh: autoRefresh,
                      refreshIntervalMinutes: refreshIntervalMinutes,
                    )
                  : initial.copyWith(
                      name: trimmed,
                      directories: directories,
                      autoRefresh: autoRefresh,
                      refreshIntervalMinutes: refreshIntervalMinutes,
                    );
              context.pop(library);
            },
            child: Text('Save'.tl),
          ),
        ],
      ),
    ),
  );
  final result = await Navigator.of(context, rootNavigator: true).push(route);
  route.completed.whenComplete(nameController.dispose);
  if (result == null) return;
  _updatePageVisibility(result, initial);
  await _storage.saveLibrary(result);
}

class RemoteLibrariesSliver extends StatefulWidget {
  const RemoteLibrariesSliver({super.key, this.selection, this.onSelect});
  final (String, String)? selection;
  final ValueChanged<(String, String)>? onSelect;

  @override
  State<RemoteLibrariesSliver> createState() => _RemoteLibrariesSliverState();
}

class _RemoteLibrariesSliverState extends State<RemoteLibrariesSliver> {
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _storage,
      builder: (context, _) {
        final libraries = _storage.libraries;
        if (libraries.isEmpty) {
          return SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text('No Remote Comic Libraries'.tl),
            ),
          );
        }
        return SliverList.builder(
          itemCount: libraries.length,
          itemBuilder: (context, index) {
            final library = libraries[index];
            return _LibraryCard(
              key: ValueKey(library.id),
              library: library,
              selection: widget.selection,
              onSelect: widget.onSelect,
            );
          },
        );
      },
    );
  }
}

class _LibraryCard extends StatefulWidget {
  const _LibraryCard({
    super.key,
    required this.library,
    this.selection,
    this.onSelect,
  });
  final (String, String)? selection;
  final ValueChanged<(String, String)>? onSelect;
  final RemoteLibrary library;

  @override
  State<_LibraryCard> createState() => _LibraryCardState();
}

class _LibraryCardState extends State<_LibraryCard> {
  bool _busy = false;
  bool _expanded = false;

  Future<void> _perform(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (_) {
      if (mounted) context.showMessage(message: 'Failed'.tl);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove() async {
    final library = widget.library;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(library.name),
        content: Text(
          'Remove this library? Cloud files and the account will be kept.'.tl,
        ),
        actions: [
          TextButton(onPressed: () => ctx.pop(), child: Text('Cancel'.tl)),
          FilledButton(
            onPressed: () => ctx.pop(true),
            child: Text('Delete'.tl),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    _removePageVisibility(library);
    await _storage.removeLibrary(library.id);
  }

  @override
  Widget build(BuildContext context) {
    final library = widget.library;
    final account = _storage.account(library.accountId);
    final engine = WebDavLibraryEngines.find(library.sourceKey);
    final colors = context.colorScheme;
    final roots = library.directories;
    final failures = engine?.failedRoots ?? const <String, String>{};
    final text = Theme.of(context).textTheme;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      elevation: 0,
      color: colors.brightness == Brightness.light
          ? const Color(0xe6ffffff)
          : colors.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: .55)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          ListTile(
            contentPadding: const EdgeInsetsDirectional.fromSTEB(16, 6, 8, 6),
            leading: CircleAvatar(
              backgroundColor: colors.secondaryContainer,
              foregroundColor: colors.onSecondaryContainer,
              child: const Icon(Icons.collections_bookmark_outlined),
            ),
            title: Text(
              library.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: text.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            subtitle: Text(
              account?.name ?? 'Cloud comic library is not available'.tl,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: _busy
                ? null
                : () => _perform(
                    () => showRemoteLibraryEditor(context, initial: library),
                  ),
            trailing: IconButton(
              tooltip: 'Edit Comic Library'.tl,
              icon: const Icon(Icons.edit_outlined, size: 20),
              onPressed: _busy
                  ? null
                  : () => _perform(
                      () => showRemoteLibraryEditor(context, initial: library),
                    ),
            ),
          ),
          const Divider(height: 1, indent: 16, endIndent: 16),
          for (final path in roots.take(_expanded ? roots.length : 3))
            ListTile(
              selected: widget.selection == (library.sourceKey, path),
              selectedTileColor: colors.primary.withValues(alpha: .1),
              dense: true,
              leading: Icon(
                failures.containsKey(path)
                    ? Icons.error_outline_rounded
                    : Icons.folder_rounded,
                color: failures.containsKey(path)
                    ? colors.error
                    : colors.primary,
              ),
              title: Text(
                path.split('/').where((s) => s.isNotEmpty).lastOrNull ??
                    'Root directory'.tl,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: text.bodyLarge,
              ),
              subtitle: Text(
                failures.containsKey(path) ? "${'Failed'.tl} · $path" : path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: _busy
                  ? null
                  : () => _perform(() async {
                      if (widget.onSelect != null) {
                        widget.onSelect!((library.sourceKey, path));
                        return;
                      }
                      await context.to(
                        () => RemoteLibraryFolderPage(
                          sourceKey: library.sourceKey,
                          title: library.name,
                          root: path,
                        ),
                        keepsShellBar: true,
                      );
                    }),
            ),
          if (roots.length > 3)
            TextButton.icon(
              icon: Icon(_expanded ? Icons.expand_less : Icons.expand_more),
              label: Text(
                _expanded
                    ? 'Collapse'.tl
                    : 'Show all @count folders'.tlParams({
                        'count': roots.length,
                      }),
              ),
              onPressed: () => setState(() => _expanded = !_expanded),
            ),
          ColoredBox(
            color: colors.surfaceContainer,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: 16, end: 6),
              child: Row(
                children: [
                  Expanded(
                    child: engine == null
                        ? Text(
                            'Cloud comic library is not available'.tl,
                            style: text.bodySmall,
                          )
                        : ValueListenableBuilder(
                            valueListenable: engine.syncStatus,
                            builder: (_, status, _) => Text(
                              status.isSyncing
                                  ? "${'Refreshing'.tl} · ${status.processed}/${status.total}"
                                  : status.lastSuccessfulSync > 0
                                  ? status.formattedLastSuccessfulSync
                                  : library.autoRefresh
                                  ? 'Automatic library updates'.tl
                                  : 'Manual'.tl,
                              style: text.bodySmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                  ),
                  IconButton(
                    tooltip: 'Refresh'.tl,
                    icon: const Icon(Icons.refresh_rounded, size: 21),
                    onPressed: engine == null || _busy
                        ? null
                        : () => _perform(() async {
                            final result = await engine.synchronize(
                              force: true,
                            );
                            if (mounted && result.error)
                              context.showMessage(message: 'Failed'.tl);
                          }),
                  ),
                  IconButton(
                    tooltip: 'Delete'.tl,
                    icon: const Icon(Icons.delete_outline_rounded, size: 21),
                    onPressed: _busy ? null : () => _perform(_remove),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
