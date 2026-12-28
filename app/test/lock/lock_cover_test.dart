import 'dart:async';

import 'package:docker_mobile/main.dart';
import 'package:docker_mobile/src/connect/pair_flow.dart';
import 'package:docker_mobile/src/lock/app_lock.dart';
import 'package:docker_mobile/src/lock/unlocker.dart';
import 'package:docker_mobile/src/phone/phone.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/state/server_status.dart';
import 'package:docker_mobile/src/state/theme_provider.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/last_seen_store.dart';
import 'package:docker_mobile/src/storage/lock_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/storage/settings_store.dart';
import 'package:docker_mobile/src/ui/pairing/pair_screen.dart';
import 'package:docker_mobile/src/ui/profiles_screen.dart';
import 'package:docker_mobile/src/ui/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_session.dart';
import '../support/fake_unlocker.dart';

class _FakePhone extends Phone {
  final hidden = <bool>[];
  @override
  Future<bool> hideInRecents(bool hide) async {
    hidden.add(hide);
    return hide;
  }
}

class _App {
  final unlocker = FakeUnlocker();
  final lifecycle = ManualLifecycleSource();
  final phone = _FakePhone();
  final links = StreamController<String>();
  final store = InMemoryLockStore(const LockSettings(on: true, after: Duration.zero));
  late ProviderContainer container;

  Future<void> pump(WidgetTester tester, {bool open = true}) async {
    final profiles = InMemoryProfileStore();
    await profiles.add(const ConnectionProfile(id: 'a', name: 'my-server', kind: ConnectionKind.agent,
        agent: AgentCredentials(baseUri: 'https://h:1', token: 't')));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        profileStoreProvider.overrideWithValue(profiles),
        settingsStoreProvider.overrideWithValue(InMemorySettingsStore()),
        lastSeenStoreProvider.overrideWithValue(InMemoryLastSeenStore()),
        portProbeProvider.overrideWithValue((_, _, _) async => true),
        lockStoreProvider.overrideWithValue(store),
        unlockerProvider.overrideWithValue(unlocker),
        lifecycleSourceProvider.overrideWithValue(lifecycle),
        phoneProvider.overrideWithValue(phone),
        openedLinksProvider.overrideWithValue(links.stream),
      ],
      child: const DockerMobileApp(),
    ));
    await tester.pumpAndSettle();
    container = ProviderScope.containerOf(tester.element(find.byType(PairLinkHost, skipOffstage: false)));
    if (open) await answer(tester, UnlockResult.unlocked);
  }

  Future<void> answer(WidgetTester tester, UnlockResult result) async {
    await tester.runAsync(() => unlocker.answer(result));
    await tester.pumpAndSettle();
  }

  Future<void> lock(WidgetTester tester) async {
    for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused, AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      lifecycle.emit(s);
    }
    await tester.pumpAndSettle();
    expect(container.read(appLockProvider).locked, isTrue);
  }
}

void main() {
  void expectCovered(WidgetTester tester, List<String> texts) {
    expect(find.text('Docker Mobile is locked').hitTestable(), findsOneWidget);
    for (final text in texts) {
      expect(find.text(text), findsNothing, reason: text);
      expect(find.text(text, skipOffstage: false), findsWidgets, reason: 'still there: $text');
      expect(find.semantics.byLabel(RegExp(RegExp.escape(text))), findsNothing, reason: 'read out: $text');
    }
  }

  testWidgets('nothing is drawn, touched or read out until it is unlocked', (tester) async {
    final semantics = tester.ensureSemantics();
    final app = _App();
    await app.pump(tester, open: false);
    expectCovered(tester, ['my-server', 'Connections']);
    await tester.tapAt(const Offset(780, 30)); // where the settings button is
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen, skipOffstage: false), findsNothing);
    await app.answer(tester, UnlockResult.cancelled);
    expectCovered(tester, ['my-server']);
    await tester.tap(find.text('Unlock'));
    await app.answer(tester, UnlockResult.unlocked);
    expect(find.text('Docker Mobile is locked'), findsNothing);
    expect(find.text('my-server'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a dialog over a page is covered, survives, and back does not close it', (tester) async {
    final semantics = tester.ensureSemantics();
    final app = _App();
    await app.pump(tester);
    await tester.tap(find.byTooltip('Show menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await app.lock(tester);
    expectCovered(tester, ['Delete my-server?', 'my-server']);
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expectCovered(tester, ['Delete my-server?']);
    await app.answer(tester, UnlockResult.unlocked);
    expect(find.text('Delete my-server?').hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Delete my-server?'), findsNothing);
    semantics.dispose();
  });

  testWidgets('the keyboard goes, and what is typed stays', (tester) async {
    final app = _App();
    await app.pump(tester);
    await tester.tap(find.byTooltip('Add connection'));
    await tester.pumpAndSettle();
    final field = find.byType(EditableText).first;
    if (field.evaluate().isEmpty) {
      // The first page of adding has no field; the one for a typed code has.
      await tester.tap(find.textContaining('code').last);
      await tester.pumpAndSettle();
    }
    await tester.enterText(find.byType(EditableText).first, 'half');
    expect(tester.testTextInput.isVisible, isTrue);
    await app.lock(tester);
    expect(tester.testTextInput.isVisible, isFalse);
    tester.testTextInput.enterText('evil');
    await tester.pump();
    await app.answer(tester, UnlockResult.unlocked);
    expect(find.text('half'), findsOneWidget);
    expect(find.text('evil'), findsNothing);
  });

  testWidgets('a pairing link waits for the unlock, the last one counts', (tester) async {
    final app = _App();
    await app.pump(tester, open: false);
    const print = '6hbozG5ex7D6r7tOVwdaIKqF8jg-yeZhe4jiVGlP1rk';
    app.links
      ..add('dockermobile://pair?c=ZWGCZMSJMNJF&f=$print&h=10.0.0.1&n=first&p=8443&v=1')
      ..add('dockermobile://pair?c=ZWGCZMSJMNJF&f=$print&h=10.0.0.2&n=second&p=8443&v=1');
    await tester.pumpAndSettle();
    expect(find.byType(PairScreen, skipOffstage: false), findsNothing);
    await app.answer(tester, UnlockResult.unlocked);
    expect(find.byType(PairScreen), findsOneWidget);
    expect(find.text('second'), findsOneWidget);
  });

  testWidgets('it is hidden in the recent apps only while the lock is on', (tester) async {
    final app = _App();
    await app.pump(tester);
    expect(app.phone.hidden.last, isTrue);
    unawaited(app.container.read(appLockProvider.notifier).turnOff());
    await app.answer(tester, UnlockResult.unlocked);
    expect(app.phone.hidden.last, isFalse);
  });

  testWidgets('the setting: on, how long, off', (tester) async {
    final app = _App()..store.settings = const LockSettings();
    await app.pump(tester, open: false);
    expect(find.byType(ProfilesScreen), findsOneWidget);
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Lock the app'), 100, scrollable: find.byType(Scrollable).last);
    await tester.tap(find.text('Lock the app'));
    await app.answer(tester, UnlockResult.noScreenLock);
    expect(app.store.settings.on, isFalse);
    expect(find.textContaining('no screen lock'), findsOneWidget);
    await tester.tap(find.text('Lock the app'));
    await app.answer(tester, UnlockResult.unlocked);
    expect(app.store.settings.on, isTrue);
    await tester.scrollUntilVisible(find.textContaining('screenshots of it are not possible'), 100, scrollable: find.byType(Scrollable).last);
    await tester.tap(find.text('After 1 minute'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('After 15 minutes').last);
    await tester.pumpAndSettle();
    expect(app.store.settings.after, const Duration(minutes: 15));
    await tester.ensureVisible(find.text('Lock the app'));
    await tester.tap(find.text('Lock the app'));
    await app.answer(tester, UnlockResult.unlocked);
    expect(app.store.settings.on, isFalse);
  });

  testWidgets('fits with large text on a small phone', (tester) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    final app = _App();
    await app.pump(tester, open: false);
    await app.answer(tester, UnlockResult.noScreenLock);
    expect(tester.takeException(), isNull);
  });
}
