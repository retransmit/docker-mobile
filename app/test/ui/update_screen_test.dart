import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/ui/containers_screen.dart';
import 'package:docker_mobile/src/ui/update_screen.dart';
import 'package:docker_mobile/src/ui/widgets/write_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/stateful_daemon.dart';
import '../support/stub_session.dart';

late List<bool> awake;

Future<StubSession> _pump(WidgetTester tester, StatefulDaemon d,
    {AgentRole role = AgentRole.full, double scale = 1, bool dark = false}) async {
  tester.view.physicalSize = const Size(420, 1500);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  awake = [];
  final session = StubSession(SessionState(status: SessionStatus.connected, transport: d, role: role, sessionId: 1));
  await tester.pumpWidget(ProviderScope(
    overrides: [
      sessionProvider.overrideWith((ref) => session),
      keepAwakeProvider.overrideWithValue((on) => awake.add(on)),
    ],
    child: MaterialApp(
      theme: ThemeData(brightness: dark ? Brightness.dark : Brightness.light),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: const ContainersScreen(),
    ),
  ));
  await tester.pumpAndSettle();
  return session;
}

Future<void> _open(WidgetTester tester) async {
  await tester.longPress(find.text('web').first);
  await tester.pumpAndSettle();
  await tester.tap(find.text('Update'));
  await tester.pumpAndSettle();
}

/// Lets time go by: the daemon answers at once, the watching takes seconds.
Future<void> _wait(WidgetTester tester, int seconds) async {
  for (var i = 0; i < seconds; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
}

void main() {
  testWidgets('looks first, explains, and updates', (tester) async {
    final d = StatefulDaemon();
    await _pump(tester, d);
    await _open(tester);
    expect(find.byType(UpdateScreen), findsOneWidget);
    expect(find.text('A newer image is there'), findsOneWidget);
    expect(find.text('localhost:5000/app'), findsOneWidget);
    expect(find.textContaining('web is down for a few seconds'), findsOneWidget);
    expect(find.textContaining('not its data'), findsOneWidget);
    expect(d.posts, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, 'Update'));
    await _wait(tester, 5);
    await tester.pumpAndSettle();
    expect(find.text('web runs the new image'), findsOneWidget);
    expect(d.named('web')!['Image'], d.v2);
    expect(awake, [true, false]);
    await tester.tap(find.text('Remove the old image'));
    await tester.pumpAndSettle();
    expect(d.images.keys, isNot(contains(d.v1)));
    expect(find.text('Remove the old image'), findsNothing);
  });

  testWidgets('up to date: nothing to press but Close', (tester) async {
    final d = StatefulDaemon();
    d.inRegistry = d.v1;
    await _pump(tester, d);
    await _open(tester);
    expect(find.text('Up to date'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Update'), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(UpdateScreen), findsNothing);
  });

  testWidgets('one that does not run: the reason and its last lines', (tester) async {
    final d = StatefulDaemon(next: Behaviour.crashes);
    await _pump(tester, d);
    await _open(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Update'));
    await _wait(tester, 5);
    await tester.pumpAndSettle();
    expect(find.text('The old container is back'), findsOneWidget);
    expect(find.textContaining('code 3'), findsOneWidget);
    expect(find.textContaining('no luck today'), findsOneWidget);
  });

  testWidgets('while it watches: time, Keep it, Go back, and Back asks', (tester) async {
    final d = StatefulDaemon(next: Behaviour.startsForEver);
    await _pump(tester, d);
    await _open(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Update'));
    await _wait(tester, 8);
    expect(find.textContaining('Keep the app open'), findsOneWidget);
    expect(find.text('Keep it'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await _wait(tester, 1);
    expect(find.text('Leave this page?'), findsOneWidget);
    await tester.tap(find.text('Stay'));
    await _wait(tester, 1);
    expect(find.byType(UpdateScreen), findsOneWidget);
    await tester.tap(find.text('Go back'));
    await _wait(tester, 5);
    await tester.pumpAndSettle();
    expect(find.text('The old container is back'), findsOneWidget);
  });

  testWidgets('it goes on without its page, and the row and the page show it', (tester) async {
    final d = StatefulDaemon(next: Behaviour.startsForEver);
    await _pump(tester, d);
    await _open(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Update'));
    await _wait(tester, 8);
    await tester.binding.handlePopRoute();
    await _wait(tester, 1);
    await tester.tap(find.text('Leave'));
    await _wait(tester, 2);
    expect(find.byType(UpdateScreen), findsNothing);
    expect(find.textContaining('Update of web'), findsOneWidget);
    await tester.tap(find.text('Show'));
    await _wait(tester, 2);
    await tester.tap(find.text('Keep it'));
    await _wait(tester, 4);
    await tester.pumpAndSettle();
    expect(find.text('web runs the new image'), findsOneWidget);
  });

  testWidgets('cannot be updated here: the reason', (tester) async {
    final d = StatefulDaemon();
    (d.named('web')!['HostConfig'] as Map)['AutoRemove'] = true;
    await _pump(tester, d);
    await _open(tester);
    expect(find.textContaining('removes itself'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Update'), findsNothing);
  });

  testWidgets('read-only: not offered to press', (tester) async {
    await _pump(tester, StatefulDaemon(), role: AgentRole.readonly);
    await tester.longPress(find.text('web').first);
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(find.widgetWithText(ListTile, 'Update')).enabled, isFalse);
    expect(find.text(WriteGate.message), findsOneWidget);
  });

  group('one that was cut off', () {
    Future<StatefulDaemon> cutOff(WidgetTester tester, {AgentRole role = AgentRole.full}) async {
      final d = StatefulDaemon();
      final session = await _pump(tester, d);
      await _open(tester);
      d
        ..requests = 0
        ..cutAt = 16;
      await tester.tap(find.widgetWithText(FilledButton, 'Update'));
      await _wait(tester, 2);
      expect(d.down, isTrue);
      d
        ..down = false
        ..cutAt = null;
      // A new connection, as after a restart of the app.
      session.setState(SessionState(status: SessionStatus.connected, transport: d, role: role, sessionId: 2));
      await _wait(tester, 2);
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(UpdateScreen))).pop();
      await tester.pumpAndSettle();
      return d;
    }

    for (final (button, image) in const [('Finish', 'v2'), ('Undo', 'v1')]) {
      testWidgets('is at the top of the list, and $button leads there', (tester) async {
        final d = await cutOff(tester);
        expect(find.text('Update of web not finished'), findsOneWidget);
        await tester.tap(find.text(button));
        await _wait(tester, 5);
        await tester.pumpAndSettle();
        expect(d.containers, hasLength(1));
        expect(d.named('web')!['Image'], image == 'v2' ? d.v2 : d.v1);
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        expect(find.textContaining('not finished'), findsNothing);
      });
    }

    testWidgets('a read-only phone sees it without the buttons', (tester) async {
      await cutOff(tester, role: AgentRole.readonly);
      expect(find.text('Update of web not finished'), findsOneWidget);
      expect(find.text('Finish'), findsNothing);
    });
  });

  for (final dark in [false, true]) {
    testWidgets('fits at 200 percent text${dark ? ' in the dark' : ''}', (tester) async {
      final d = StatefulDaemon(next: Behaviour.sick);
      await _pump(tester, d, scale: 2, dark: dark);
      await _open(tester);
      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(find.widgetWithText(FilledButton, 'Update'), 200, scrollable: find.byType(Scrollable).last);
      await tester.tap(find.widgetWithText(FilledButton, 'Update'));
      await _wait(tester, 5);
      await tester.pumpAndSettle();
      expect(find.text('The old container is back'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
