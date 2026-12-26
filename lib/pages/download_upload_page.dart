import 'package:flutter/material.dart';
import 'package:venera/features/storage/remote_directory_picker.dart';
import 'package:venera/features/storage/storage_accounts_page.dart';
import 'package:venera/foundation/download_uploads.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';
import 'package:venera/utils/translations.dart';

class DownloadUploadPage extends StatelessWidget {
  const DownloadUploadPage({super.key});
  static final _openPages = <NavigatorState>{};

  static Future<void> open(BuildContext context) async {
    final nav = Navigator.of(context, rootNavigator: true);
    if (!_openPages.add(nav)) return;
    try {
      await nav.push<void>(
        MaterialPageRoute(builder: (_) => const DownloadUploadPage()),
      );
    } finally {
      _openPages.remove(nav);
    }
  }

  Future<void> _pick(BuildContext context, StorageAccount account) async {
    final queue = DownloadUploads.instance;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    final result = await Navigator.of(context).push<List<String>>(
      MaterialPageRoute(
        builder: (_) => RemoteDirectoryPicker(
          store: WebDavFileStore(account),
          disposeStore: true,
          initialDirectories:
              queue.selected?.id == account.id && queue.configured
              ? [queue.directory]
              : const [],
        ),
      ),
    );
    if (result != null && result.length == 1 && context.mounted) {
      queue.configure(account, result.single);
    }
  }

  @override
  Widget build(BuildContext context) {
    final queue = DownloadUploads.instance;
    return Scaffold(
      appBar: AppBar(title: Text('WebDAV auto-upload'.tl)),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge([queue, RemoteStorageAccounts.instance]),
          builder: (context, _) {
            final ready = queue.configured;
            final jobs = List.of(queue.jobs);
            return ListView.builder(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 96),
              itemCount: jobs.length + 1,
              itemBuilder: (context, index) {
                if (index == 0) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ListTile(
                        title: Text('Upload folder'.tl),
                        subtitle: Text(
                          'Choose a WebDAV account and an existing folder. Changing the destination turns off auto-upload.'
                              .tl,
                        ),
                        trailing: IconButton(
                          icon: const Icon(Icons.manage_accounts_outlined),
                          tooltip: 'Storage accounts'.tl,
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => StorageAccountsPage(),
                            ),
                          ),
                        ),
                      ),
                      if (queue.accounts.isEmpty)
                        TextButton.icon(
                          icon: const Icon(Icons.add),
                          label: Text('Storage accounts'.tl),
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => StorageAccountsPage(),
                            ),
                          ),
                        ),
                      for (final account in queue.accounts)
                        Card(
                          child: ListTile(
                            leading: Icon(
                              account.id == queue.accountId && ready
                                  ? Icons.folder_open
                                  : Icons.cloud_outlined,
                            ),
                            title: Text(account.name),
                            subtitle: Text(
                              account.id == queue.accountId && ready
                                  ? queue.directory
                                  : 'Select Remote Directory'.tl,
                            ),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: () => _pick(context, account),
                          ),
                        ),
                      if (!ready && queue.accountId.isNotEmpty)
                        Text('Select the destination again'.tl),
                      SwitchListTile(
                        title: Text('Upload new downloads as CBZ'.tl),
                        subtitle: Text(
                          'One CBZ for a single chapter. Multiple chapters go into a folder named after the comic. Existing files are skipped.'
                              .tl,
                        ),
                        value: queue.enabled && ready,
                        onChanged: ready ? queue.enable : null,
                      ),
                      SwitchListTile(
                        title: Text('Delete local CBZ after verification'.tl),
                        subtitle: Text(
                          'Reads the full file back over the network and compares SHA-256. Conflicts and errors keep the local file. Applies to new tasks only.'
                              .tl,
                        ),
                        value: queue.deleteAfter && ready,
                        onChanged: queue.enabled && ready
                            ? queue.setDeletion
                            : null,
                      ),
                      const Divider(),
                      ListTile(
                        title: Text('Upload queue'.tl),
                        trailing: Text('${jobs.length}'),
                        subtitle: Text(
                          queue.blocked
                              ? 'Waiting for WiFi'.tl
                              : (queue.notice ??
                                        'Removing a task keeps both local and remote files.')
                                    .tl,
                        ),
                      ),
                    ],
                  );
                }
                final job = jobs[index - 1];
                final active = queue.active == job;
                return Card(
                  child: ListTile(
                    title: Text(
                      job.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          job.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (active) ...[
                          Text(
                            '${queue.verifying ? 'Verifying'.tl : 'Uploading'.tl} · ${(queue.progress * 100).floor()}%',
                          ),
                          LinearProgressIndicator(value: queue.progress),
                        ] else if (!queue.sameTarget(job))
                          Text('Destination changed'.tl)
                        else if (job.error != null)
                          Text(
                            job.error!.tl,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          )
                        else if (queue.waitingForTranslation(job))
                          Text('Waiting for on-device translation'.tl)
                        else
                          Text('Waiting'.tl),
                      ],
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (!active &&
                            job.error != null &&
                            queue.sameTarget(job))
                          IconButton(
                            tooltip: 'Retry'.tl,
                            onPressed: queue.enabled && ready
                                ? () => queue.retry(job)
                                : null,
                            icon: const Icon(Icons.refresh),
                          ),
                        IconButton(
                          tooltip: 'Remove from queue'.tl,
                          onPressed: () => queue.cancel(job),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}
