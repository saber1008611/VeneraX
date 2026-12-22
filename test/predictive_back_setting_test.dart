import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app_page_route.dart';
import 'package:venera/foundation/appdata.dart';

/// Regression test for #194.
///
/// Android pages normally animate along with the system back gesture. Some
/// systems force that gesture on while shipping no animation of their own, so
/// the setting turns the effect off. With it off no route may claim the
/// gesture — that is what makes the framework fall back to a plain pop on
/// release instead of leaving the page frozen mid-drag.
void main() {
  tearDown(() {
    appdata.settings['enablePredictiveBack'] = true;
  });

  Future<bool> startBackGesture(WidgetTester tester) async {
    ByteData? reply;
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/backgesture',
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('startBackGesture', <String, dynamic>{
          'touchOffset': <double>[5.0, 300.0],
          'progress': 0.0,
          'swipeEdge': 0, // left
        }),
      ),
      (ByteData? data) => reply = data,
    );
    return const StandardMethodCodec().decodeEnvelope(reply!) as bool;
  }

  Future<void> pumpPushedRoute(WidgetTester tester) async {
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        home: const Scaffold(body: Text('home')),
      ),
    );
    navigatorKey.currentState!.push(
      AppPageRoute<void>(builder: (_) => const Scaffold(body: Text('pushed'))),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'a shell pop during predictive back leaves the pane interactive',
    (tester) async {
      final key = GlobalKey<NavigatorState>();
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Navigator(
            key: key,
            onGenerateRoute: (_) => AppPageRoute<void>(
              builder: (_) => Scaffold(
                body: TextButton(
                  onPressed: () => taps++,
                  child: const Text('pane'),
                ),
              ),
            ),
          ),
        ),
      );
      final nav = key.currentState!;
      for (final how in ['external', 'cancel', 'commit', 'replace']) {
        final page = AppPageRoute<void>(
          keepsShellBar: true,
          builder: (_) => const Scaffold(body: Text('list')),
        );
        nav.push(page);
        await tester.pumpAndSettle();
        page.handleStartBackGesture(progress: .9);
        page.handleUpdateBackGestureProgress(progress: .66);
        await tester.pump();
        expect(nav.userGestureInProgress, isTrue);
        if (how == 'cancel') {
          page.handleCancelBackGesture();
          await tester.pumpAndSettle();
          expect(nav.userGestureInProgress, isFalse);
          nav.pop();
        } else if (how == 'commit') {
          page.handleCommitBackGesture();
        } else if (how == 'replace') {
          nav.removeRoute(page);
        } else {
          nav.popUntil((r) => r.isFirst);
        }
        await tester.pumpAndSettle();
        expect(nav.userGestureInProgress, isFalse, reason: how);
        final before = taps;
        await tester.tap(find.text('pane'));
        expect(taps, before + 1, reason: how);
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('the pushed page takes over the back gesture by default', (
    tester,
  ) async {
    appdata.settings['enablePredictiveBack'] = true;
    await pumpPushedRoute(tester);

    expect(await startBackGesture(tester), isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
    'the back gesture is left to a plain pop when turned off (#194)',
    (tester) async {
      appdata.settings['enablePredictiveBack'] = false;
      await pumpPushedRoute(tester);

      expect(await startBackGesture(tester), isFalse);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
