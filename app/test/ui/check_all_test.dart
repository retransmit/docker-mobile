import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/ui/containers_screen.dart';
import 'package:docker_mobile/src/ui/widgets/write_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_transport.dart';
import '../support/stub_session.dart';

FakeTransport _daemon() => FakeTransport()
  ..onGet('/containers/json', (_) => jsonResponse([
        {'Id': 'old', 'Names': ['/old'], 'Image': 'web', 'ImageID': 'sha256:a', 'State': 'running', 'Status': 'Up'},
        {'Id': 'new', 'Names': ['/new'], 'Image': 'db', 'ImageID': 'sha256:b', 'State': 'running', 'Status': 'Up'},
      ]))
  ..onGet('/images/sha256:a/json', (_) => jsonResponse({'Id': 'sha256:a', 'RepoDigests': ['web@sha256:1']}))
  ..onGet('/images/sha256:b/json', (_) => jsonResponse({'Id': 'sha256:b', 'RepoDigests': ['db@sha256:9']}))
  ..onGet(RegExp('^/distribution/web'), (_) => jsonResponse({'Descriptor': {'digest': 'sha256:2'}}))
  ..onGet(RegExp('^/distribution/db'), (_) => jsonResponse({'Descriptor': {'digest': 'sha256:9'}}));

Future<void> _pump(WidgetTester tester, FakeTransport t, {AgentRole role = AgentRole.full}) async {
  tester.view.physicalSize = const Size(800, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      sessionProvider.overrideWith((ref) =>
          StubSession(SessionState(status: SessionStatus.connected, transport: t, role: role, sessionId: 1))),
    ],
    child: const MaterialApp(home: ContainersScreen()),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('marks the containers, adds a chip and sums up', (tester) async {
    await _pump(tester, _daemon());
    expect(find.textContaining('Updates'), findsNothing);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Check all for updates'));
    await tester.pumpAndSettle();
    expect(find.text('1 update, 1 up to date'), findsOneWidget);
    expect(find.text('update'), findsOneWidget);
    await tester.tap(find.text('Updates 1'));
    await tester.pumpAndSettle();
    expect(find.text('old'), findsOneWidget);
    expect(find.text('new'), findsNothing);
  });

  testWidgets('shows how far it is and can be stopped', (tester) async {
    final t = _daemon()..hangOn('GET', RegExp('^/distribution/'));
    await _pump(tester, t);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Check all for updates'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Checking for updates: 0 of 2'), findsOneWidget);
    await tester.tap(find.text('Stop'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Checking'), findsNothing);
    await tester.pump(const Duration(minutes: 3));
  });

  testWidgets('not for a read-only phone', (tester) async {
    final t = _daemon();
    await _pump(tester, t, role: AgentRole.readonly);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    expect(find.text(WriteGate.message), findsOneWidget);
    await tester.tap(find.text('Check all for updates'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(t.calls.where((c) => c.path.startsWith('/distribution/')), isEmpty);
  });
}
