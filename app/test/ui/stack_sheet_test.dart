import 'dart:async';
import 'dart:convert';

import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/ui/containers_screen.dart';
import 'package:docker_mobile/src/ui/widgets/write_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_transport.dart';
import '../support/stub_session.dart';

class _Daemon extends FakeTransport {
  _Daemon(this.list) {
    onGet(RegExp(r'/containers/json$'), (_) => http.Response(jsonEncode(list), 200));
    onPost(RegExp('.*'), (_) => http.Response('', 204));
  }
  List<Map<String, Object?>> list;
  Completer<void>? gate;
  @override
  Future<http.Response> post(String path, {Map<String, String>? query, Object? body, Map<String, String>? headers}) async {
    final answer = super.post(path, query: query, body: body, headers: headers);
    await gate?.future;
    return answer;
  }
}

Map<String, Object?> _c(String id, {String state = 'running', String status = 'Up 1 day', String image = 'x', String stack = 'media'}) => {
      'Id': id, 'Names': ['/$id'], 'Image': image, 'State': state, 'Status': status,
      'Labels': {'com.docker.compose.project': stack, 'com.docker.compose.service': id},
    };

Future<void> _pump(WidgetTester tester, _Daemon d, {AgentRole role = AgentRole.full}) async {
  tester.view.physicalSize = const Size(500, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      sessionProvider.overrideWith((ref) =>
          StubSession(SessionState(status: SessionStatus.connected, transport: d, role: role, sessionId: 1))),
    ],
    child: const MaterialApp(home: ContainersScreen()),
  ));
  await tester.pumpAndSettle();
}

void main() {
  Future<void> open(WidgetTester tester) async {
    await tester.longPress(find.text('media'));
    await tester.pumpAndSettle();
  }

  testWidgets('holding the header, or its button, offers what has an effect', (tester) async {
    await _pump(tester, _Daemon([_c('a'), _c('b')]));
    await open(tester);
    expect(find.text('Start all'), findsNothing);
    expect(find.text('Stop all'), findsOneWidget);
    expect(find.text('2 containers'), findsNWidgets(2)); // stop and restart
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Actions for media'));
    await tester.pumpAndSettle();
    expect(find.text('Restart all'), findsOneWidget);
    expect(find.text('a'), findsOneWidget); // not folded by it
  });

  testWidgets('Stop all asks, counts those that need attention, and shows each row', (tester) async {
    final d = _Daemon([_c('a'), _c('b'), _c('sick', status: 'Up 1 day (unhealthy)'), _c('other', stack: 'x')]);
    await _pump(tester, d);
    await open(tester);
    await tester.tap(find.text('Stop all'));
    await tester.pumpAndSettle();
    expect(find.text('Stop all 3 containers of media?'), findsOneWidget);
    expect(d.posts, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(d.posts, isEmpty);
    d.gate = Completer();
    await open(tester);
    await tester.tap(find.text('Stop all'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Stop all'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Stopping...'), findsNWidgets(3));
    d.gate!.complete();
    await tester.pumpAndSettle();
    expect(d.posts.map((p) => p.path).toSet(), {'/containers/a/stop', '/containers/b/stop', '/containers/sick/stop'});
    expect(find.text('media: 3 stopped'), findsOneWidget);
  });

  testWidgets('Start all does not ask', (tester) async {
    final d = _Daemon([_c('a', state: 'exited', status: 'Exited (0) 1 day ago'), _c('b')]);
    await _pump(tester, d);
    await open(tester);
    expect(find.text('1 container'), findsNWidgets(3));
    await tester.tap(find.text('Start all'));
    await tester.pumpAndSettle();
    expect(d.posts.map((p) => p.path), ['/containers/a/start']);
  });

  testWidgets('the agent is left out, and the question says so', (tester) async {
    final d = _Daemon([_c('a'), _c('b'), _c('agent', image: 'ghcr.io/retransmit/docker-mobile-agent')]);
    await _pump(tester, d);
    await open(tester);
    await tester.tap(find.text('Restart all'));
    await tester.pumpAndSettle();
    expect(find.text('Restart all 2 containers of media?'), findsOneWidget);
    expect(find.textContaining('agent is left out'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Restart all'));
    await tester.pumpAndSettle();
    expect(d.posts.map((p) => p.path).toSet(), {'/containers/a/restart', '/containers/b/restart'});
  });

  testWidgets('read-only: nothing can be changed', (tester) async {
    final d = _Daemon([_c('a'), _c('b')]);
    await _pump(tester, d, role: AgentRole.readonly);
    await open(tester);
    expect(find.text(WriteGate.message), findsOneWidget);
    for (final t in ['Stop all', 'Restart all']) {
      expect(tester.widget<ListTile>(find.widgetWithText(ListTile, t)).enabled, isFalse);
    }
  });
}
