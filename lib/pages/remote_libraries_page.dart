import 'package:flutter/material.dart';

import 'package:venera/foundation/context.dart';
import 'package:venera/features/storage/storage_accounts_page.dart';
import 'package:venera/features/webdav_library/remote_library_settings_page.dart';
import 'package:venera/network/remote_storage/accounts.dart';
import 'package:venera/utils/translations.dart';

/// Lists the cloud-drive comic libraries and lets the user add, edit or remove
/// them. Each library becomes an ordinary comic source, so it also shows up on
/// the explore and category pages.
class RemoteLibrariesPage extends StatelessWidget {
  const RemoteLibrariesPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('Cloud comic libraries'.tl),
        actions: [
          IconButton(
            tooltip: 'Storage accounts'.tl,
            icon: const Icon(Icons.person_outline),
            onPressed: () => context.to(() => StorageAccountsPage()),
          ),
          IconButton(
            tooltip: 'Add'.tl,
            icon: const Icon(Icons.add),
            onPressed: () async {
              if (RemoteStorageAccounts.instance.accounts.isEmpty) {
                context.showMessage(message: 'Add a storage account first'.tl);
                context.to(() => StorageAccountsPage());
                return;
              }
              await showRemoteLibraryEditor(context);
            },
          ),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Text(
                'Comic folders, ZIP/CBZ, image EPUB and PDF on a cloud drive '
                        'are read on demand.'
                    .tl,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ),
          const RemoteLibrariesSliver(),
          SliverPadding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.paddingOf(context).bottom + 16,
            ),
          ),
        ],
      ),
    );
  }
}
