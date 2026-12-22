import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:venera/components/window_frame.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';
import 'package:venera/features/storage/remote_directory_picker.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/context.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';
import 'package:venera/pages/remote_libraries_page.dart';
import 'package:venera/utils/translations.dart';
import 'fake_library_store.dart';

class _LibraryEngine extends Fake implements WebDavLibraryEngine {
  @override
  final RemoteLibrary library = const RemoteLibrary(
    id: 'two',
    sourceKey: 'remote_library_two',
    accountId: 'demo',
    name: 'Library',
    directories: ['/Alpha/', '/Beta/'],
  );
  @override
  final syncStatus = ValueNotifier(
    const WebDavLibrarySyncStatus(isSyncing: false, lastSuccessfulSync: 0),
  );
  @override
  Map<String, String> get failedRoots => {};
  @override
  void cancel() => syncStatus.dispose();

  @override
  Future<Res<List<Comic>>> loadComicsInRoot(
    String root,
    int page, {
    bool recheckEmpty = false,
  }) async {
    final count = root == '/Alpha/' ? 8 : 3;
    return LibraryComicPage(
      List.generate(
        count,
        (i) => Comic(
          'Volume ${i + 1}',
          '',
          '$root$i',
          null,
          const [],
          '',
          library.sourceKey,
          null,
          null,
        ),
      ),
      1,
      count,
    );
  }
}

class _FaultPage extends StatefulWidget {
  @override
  State<_FaultPage> createState() => _FaultState();
}

class _FaultState extends LoadingState<_FaultPage, String> {
  int calls = 0;

  @override
  Future<Res<String>> loadData() async {
    if (++calls == 1) throw StateError('request failed');
    return const Res('ready');
  }

  @override
  Future<void> onDataLoaded() async {
    if (calls == 2) throw StateError('conversion failed');
  }

  @override
  Widget buildContent(BuildContext context, String data) => Text(data);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await AppTranslation.init();
    appdata.settings['language'] = 'en-US';
  });

  testWidgets('old dialog callbacks cannot pop the underlying route', (
    tester,
  ) async {
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: nav, home: const Text('home')),
    );
    nav.currentState!.push(
      MaterialPageRoute(builder: (_) => const Text('details')),
    );
    await tester.pumpAndSettle();
    late BuildContext dialog;
    showDialog<void>(
      context: nav.currentContext!,
      builder: (context) {
        dialog = context;
        return const AlertDialog(title: Text('confirm'));
      },
    );
    await tester.pumpAndSettle();
    dialog.pop();
    dialog.pop();
    await tester.pumpAndSettle();
    expect(find.text('details'), findsOneWidget);
    nav.currentContext!.pop();
    nav.currentContext!.pop();
    await tester.pumpAndSettle();
    expect(find.text('home'), findsOneWidget);
  });

  testWidgets('request and processing exceptions both lead to working retry', (
    tester,
  ) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: _FaultPage())));
    await tester.pumpAndSettle();
    final state = tester.state<_FaultState>(find.byType(_FaultPage));
    expect(find.textContaining('request failed'), findsOneWidget);
    state.retry();
    state.retry();
    await tester.pumpAndSettle();
    expect(find.textContaining('conversion failed'), findsOneWidget);
    expect(state.calls, 2);
    state.retry();
    await tester.pumpAndSettle();
    expect(find.text('ready'), findsOneWidget);
  });

  testWidgets('directory Done stays reachable above floating controls', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(340, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: key, home: const Text('home')),
    );
    final result = key.currentState!.push<List<String>>(
      MaterialPageRoute(
        builder: (_) => Stack(
          children: [
            RemoteDirectoryPicker(store: FakeLibraryStore({})),
            const Positioned(
              bottom: 12,
              right: 12,
              child: ColoredBox(
                color: Colors.red,
                child: SizedBox(width: 270, height: 62),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Checkbox));
    await tester.pump();
    expect(tester.getBottomLeft(find.text('Done')).dy, lessThan(90));
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(await result, ['/']);
    expect(find.text('home'), findsOneWidget);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets('wide library selects folders in place on $platform', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      try {
        tester.view.physicalSize = const Size(1152, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final mock = _LibraryEngine();
        WebDavLibraryEngines.replace(mock);
        addTearDown(() => WebDavLibraryEngines.remove(mock.library.sourceKey));
        appdata.settings[remoteLibrariesSetting] = [mock.library.toJson()];
        appdata.settings[remoteStorageAccountsSetting] = [
          const StorageAccount(
            id: 'demo',
            backend: StorageBackend.webdav,
            driver: 'webdav',
            name: 'Private NAS',
            authorization: {},
          ).toJson(),
        ];
        appdata.settings['showFavoriteStatusOnTile'] = false;
        appdata.settings['showReadLaterStatusOnTile'] = false;
        appdata.settings['showHistoryStatusOnTile'] = false;
        appdata.settings['showCollectionStatusOnTile'] = false;
        final calls = <String>[];
        const channel = MethodChannel('window_manager');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          return false;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(extensions: const [GlassTheme(GlassStyle.clear)]),
            builder: (_, child) => platform == TargetPlatform.windows
                ? WindowFrame(child!)
                : WorkspaceFrame(enabled: true, child: child!),
            home: const RemoteLibrariesPage(),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('8 books'), findsOneWidget);
        expect(find.text('Volume 1'), findsOneWidget);
        expect(tester.getTopLeft(find.text('Volume 1')).dx, greaterThan(375));
        await tester.tap(find.text('Beta'));
        await tester.pumpAndSettle();
        expect(find.text('3 books'), findsOneWidget);
        expect(find.byType(ComicTile), findsNWidgets(3));
        if (platform == TargetPlatform.windows) {
          final controls = find.byKey(const ValueKey('window-controls'));
          expect(controls, findsOneWidget);
          expect(
            find.descendant(of: controls, matching: find.byType(IconButton)),
            findsNWidgets(3),
          );
          expect(
            find.descendant(of: controls, matching: find.byType(Text)),
            findsNothing,
          );
          expect(find.text('Debug'), findsNothing);
          await tester.tap(
            find.descendant(
              of: find.byKey(const ValueKey('window-controls')),
              matching: find.byIcon(Icons.crop_square_rounded),
            ),
          );
          await tester.tap(
            find.descendant(
              of: find.byKey(const ValueKey('window-controls')),
              matching: find.byIcon(Icons.remove_rounded),
            ),
          );
          await tester.pumpAndSettle();
          expect(calls, containsAll(['maximize', 'minimize']));
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('window-controls')),
              matching: find.byIcon(Icons.close_rounded),
            ),
            findsOneWidget,
          );
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
  testWidgets(
    'narrow library card opens a folder and preserves library on cancel',
    (tester) async {
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      appdata.settings[remoteLibrariesSetting] = [
        const RemoteLibrary(
          id: 'one',
          sourceKey: 'remote_library_one',
          accountId: 'demo',
          name: 'Cloud collection',
          directories: ['/alpha/', '/beta/', '/long/path/gamma/', '/more/'],
        ).toJson(),
      ];
      await tester.pumpWidget(const MaterialApp(home: RemoteLibrariesPage()));
      await tester.pumpAndSettle();
      expect(find.text('Cloud collection'), findsOneWidget);
      await tester.tap(find.text('Show all 4 folders'));
      await tester.pumpAndSettle();
      expect(find.text('more'), findsOneWidget);
      await tester.ensureVisible(find.byIcon(Icons.delete_outline_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.delete_outline_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(RemoteStorageAccounts.instance.libraries.length, 1);
      await tester.tap(find.text('alpha'));
      await tester.pumpAndSettle();
      expect(find.text('Cloud collection · /alpha/'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
