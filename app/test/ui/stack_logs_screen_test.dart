import 'dart:convert';

import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/state/theme_provider.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/settings_store.dart';
import 'package:docker_mobile/src/ui/containers_screen.dart';
import 'package:docker_mobile/src/ui/stack_logs_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_transport.dart';
import '../support/stub_session.dart';

FakeTransport _daemon(int count) => FakeTransport()
  ..onGet(RegExp(r'/containers/json$'), (_) => http.Response(jsonEncode([
        for (var i = 0; i < count; i++)
          {
            'Id': 'id$i', 'Names': ['/name${'$i'.padLeft(2, '0')}'], 'Image': 'x', 'State': 'running', 'Status': 'Up',
            'Labels': {'com.docker.compose.project': 'media'},
          },
      ]), 200))
  ..onGet(RegExp(r'/containers/id\d+/json$'), (c) => c.path.contains('id1/')
      ? http.Response('{"message":"No such container"}', 404)
      : http.Response('{"Id":"x","Name":"/x","Config":{"Tty":true},"State":{"Status":"running"}}', 200))
  ..onStream(RegExp(r'/logs$'), (c) {
    final i = RegExp(r'id(\d+)').firstMatch(c.path)![1]!;
    return Stream.value(utf8.encode('2026-01-02T03:04:05.${i.padLeft(9, '0')}Z hello from $i;\n'));
  });

Future<void> _open(WidgetTester tester, int count, {AgentRole role = AgentRole.full, double scale = 1}) async {
  tester.view.physicalSize = const Size(400, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      settingsStoreProvider.overrideWithValue(InMemorySettingsStore()),
      sessionProvider.overrideWith((ref) => StubSession(
          SessionState(status: SessionStatus.connected, transport: _daemon(count), role: role, sessionId: 1))),
    ],
    child: MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: const ContainersScreen(),
    ),
  ));
  await tester.pumpAndSettle();
  await tester.longPress(find.text('media'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Logs'));
  await tester.pumpAndSettle();
}

Finder _line(String text) => find.textContaining(text, findRichText: true);

void main() {
  testWidgets('shows the lines of all with their names, and names the one that fails', (tester) async {
    await _open(tester, 3);
    expect(find.byType(StackLogsScreen), findsOneWidget);
    expect(_line('name00 hello from 0;'), findsOneWidget);
    expect(tester.getTopLeft(_line('name02 hello')).dy, greaterThan(tester.getTopLeft(_line('name00 hello')).dy));
    expect(find.text('name01: No such container'), findsOneWidget);
  });

  testWidgets('a chip hides one container and brings it back', (tester) async {
    await _open(tester, 3);
    await tester.tap(find.widgetWithText(FilterChip, 'name00'));
    await tester.pumpAndSettle();
    expect(_line('hello from 0;'), findsNothing);
    expect(_line('hello from 2;'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilterChip, 'name00'));
    await tester.pumpAndSettle();
    expect(_line('hello from 0;'), findsOneWidget);
  });

  testWidgets('of more than twenty the first twenty, and it says so', (tester) async {
    await _open(tester, 22);
    expect(find.text('Only the first 20 of 22 containers'), findsOneWidget);
    expect(_line('hello from 19;'), findsOneWidget);
    expect(_line('hello from 20;'), findsNothing);
  });

  testWidgets('a copied line with time has the name', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await _open(tester, 1 + 1);
    await tester.longPress(_line('hello from 0;'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy with time'));
    await tester.pumpAndSettle();
    expect(copied, endsWith(' name00 hello from 0;'));
  });

  testWidgets('works on a read-only phone, and at 200 percent text', (tester) async {
    await _open(tester, 3, role: AgentRole.readonly, scale: 2);
    expect(_line('hello from 0;'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
