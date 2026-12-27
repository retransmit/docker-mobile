import 'dart:async';
import 'dart:convert';

import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/ui/container_detail_screen.dart';
import 'package:docker_mobile/src/ui/containers_screen.dart';
import 'package:docker_mobile/src/ui/logs_screen.dart';
import 'package:docker_mobile/src/ui/widgets/write_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_transport.dart';
import '../support/stub_session.dart';

/// A daemon whose list the test changes, with POSTs that wait for [gate].
class _Daemon extends FakeTransport {
  _Daemon(this.list) {
    onGet(RegExp(r'/containers/json$'), (_) => http.Response(jsonEncode(list), 200));
    onGet(RegExp(r'/containers/\w+/json$'), (c) {
      final id = c.path.split('/').reversed.elementAt(1);
      final e = list.firstWhere((e) => e['Id'] == id, orElse: () => {'State': 'running', 'Image': 'x'});
      return http.Response(
          jsonEncode({
            'Id': id,
            'Name': '/$id',
            'Config': {'Image': e['Image'], 'Labels': e['Labels']},
            'State': {'Status': e['State'], 'Running': e['State'] != 'exited', 'Paused': e['State'] == 'paused'},
          }),
          200);
    });
    onPost(RegExp('.*'), (_) => http.Response('', 204));
    onDelete(RegExp('.*'), (_) => http.Response('', 204));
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

Map<String, Object?> _c(String id, {String state = 'running', String image = 'nginx', Map<String, String> labels = const {}}) => {
      'Id': id,
      'Names': ['/$id'],
      'Image': image,
      'State': state,
      'Status': state == 'exited' ? 'Exited (0) 1 day ago' : 'Up 1 day',
      'Labels': labels,
    };

Future<ProviderContainer> _pump(WidgetTester tester, _Daemon d, {AgentRole role = AgentRole.full, Widget? home}) async {
  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      sessionProvider.overrideWith((ref) => StubSession(
          SessionState(status: SessionStatus.connected, transport: d, role: role, sessionId: 1))),
    ],
    child: MaterialApp(home: home ?? const ContainersScreen()),
  ));
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(tester.element(find.byType(Scaffold).first));
}

const _all = ['Start', 'Stop', 'Restart', 'Unpause', 'Logs', 'Terminal', 'Details'];

List<String> _offered(WidgetTester tester) => [
      for (final a in _all)
        if (find.widgetWithText(ListTile, a).evaluate().isNotEmpty) a,
    ];

void main() {
  for (final (state, offers) in const [
    ('running', ['Stop', 'Restart', 'Logs', 'Terminal', 'Details']),
    ('restarting', ['Stop', 'Restart', 'Logs', 'Details']),
    ('exited', ['Start', 'Logs', 'Details']),
    ('created', ['Start', 'Logs', 'Details']),
    ('paused', ['Unpause', 'Logs', 'Details']),
  ]) {
    testWidgets('holding a $state container offers what fits', (tester) async {
      await _pump(tester, _Daemon([_c('web', state: state)]));
      await tester.longPress(find.text('web'));
      await tester.pumpAndSettle();
      expect(_offered(tester), offers);
    });
  }

  testWidgets('the request goes to the container that was held, wherever the list moved', (tester) async {
    final d = _Daemon([_c('b'), _c('c')]);
    final container = await _pump(tester, d);
    await tester.longPress(find.text('b'));
    await tester.pumpAndSettle();
    d.list = [_c('a'), _c('c'), _c('b')];
    container.invalidate(containersProvider);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stop'));
    await tester.pumpAndSettle();
    expect(d.posts.map((c) => c.path), ['/containers/b/stop']);
    expect(find.text('b: stopped'), findsOneWidget);
  });

  testWidgets('a container that is gone: its error is shown and nothing else is asked for', (tester) async {
    final d = _Daemon([_c('web')])
      ..onPost(RegExp('.*'), (_) => http.Response('{"message":"No such container: web"}', 404));
    await _pump(tester, d);
    await tester.longPress(find.text('web'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Restart'));
    await tester.pumpAndSettle();
    expect(find.text('web: failed - No such container: web'), findsOneWidget);
    expect(d.posts.map((c) => c.path), ['/containers/web/restart']);
  });

  testWidgets('while a stop runs, the row and the detail screen say so and the sheet offers no second action',
      (tester) async {
    final d = _Daemon([_c('web')])..gate = Completer();
    await _pump(tester, d);
    await tester.longPress(find.text('web'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stop'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Stopping...'), findsOneWidget);
    await tester.longPress(find.text('web'));
    await tester.pump(const Duration(seconds: 1));
    expect(_offered(tester), ['Logs', 'Terminal', 'Details']);
    await tester.tap(find.text('Details'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.descendant(of: find.byType(ContainerDetailScreen), matching: find.text('Stopping...')), findsOneWidget);
    d.gate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Stopping...'), findsNothing);
  });

  testWidgets('Logs and Details open their screens', (tester) async {
    await _pump(tester, _Daemon([_c('web')]));
    await tester.longPress(find.text('web'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Logs'));
    await tester.pumpAndSettle();
    expect(find.byType(LogsScreen), findsOneWidget);
  });

  testWidgets('read-only: what changes something is disabled and says why, the rest works', (tester) async {
    final d = _Daemon([_c('web')]);
    await _pump(tester, d, role: AgentRole.readonly);
    await tester.longPress(find.text('web'));
    await tester.pumpAndSettle();
    expect(find.text(WriteGate.message), findsOneWidget);
    for (final a in ['Stop', 'Restart', 'Terminal']) {
      expect(tester.widget<ListTile>(find.widgetWithText(ListTile, a)).enabled, isFalse, reason: a);
      await tester.tap(find.text(a), warnIfMissed: false);
      await tester.pumpAndSettle();
    }
    expect(d.posts, isEmpty);
    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(find.byType(ContainerDetailScreen), findsOneWidget);
  });

  testWidgets('screen readers get the sheet as an action of the row', (tester) async {
    final handle = tester.ensureSemantics();
    await _pump(tester, _Daemon([_c('web')]));
    final node = tester.getSemantics(find.text('web'));
    final id = CustomSemanticsAction.getIdentifier(const CustomSemanticsAction(label: 'Actions'));
    expect(node.getSemanticsData().customSemanticsActionIds, contains(id));
    tester.binding.performSemanticsAction(SemanticsActionEvent(
        type: SemanticsAction.customAction, nodeId: node.id, viewId: tester.view.viewId, arguments: id));
    await tester.pumpAndSettle();
    expect(find.text('Restart'), findsOneWidget);
    handle.dispose();
  });

  group('the agent', () {
    const agent = 'ghcr.io/retransmit/docker-mobile-agent:latest';

    for (final (verb, lasting) in const [('Stop', true), ('Restart', false)]) {
      testWidgets('$verb from the list asks first', (tester) async {
        final d = _Daemon([_c('agent', image: agent)]);
        await _pump(tester, d);
        for (final (answer, posts) in [('Cancel', 0), (verb, 1)]) {
          await tester.longPress(find.text('agent'));
          await tester.pumpAndSettle();
          await tester.tap(find.text(verb));
          await tester.pumpAndSettle();
          expect(find.text('$verb the agent?'), findsOneWidget);
          expect(find.textContaining('only be started again on the server'), lasting ? findsOneWidget : findsNothing);
          expect(d.posts, isEmpty);
          await tester.tap(find.widgetWithText(TextButton, answer));
          await tester.pumpAndSettle();
          expect(d.posts, hasLength(posts));
        }
      });
    }

    testWidgets('is known by its label when its image has lost its name', (tester) async {
      final d = _Daemon([
        _c('agent', image: 'sha256:abcdef', labels: {'org.opencontainers.image.title': 'docker-mobile-agent'}),
      ]);
      await _pump(tester, d);
      await tester.longPress(find.text('agent'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Stop'));
      await tester.pumpAndSettle();
      expect(find.text('Stop the agent?'), findsOneWidget);
    });

    testWidgets('its own screen asks before everything that cuts the connection', (tester) async {
      final d = _Daemon([_c('agent', image: agent)]);
      await _pump(tester, d, home: const ContainerDetailScreen(containerId: 'agent', containerName: 'agent'));
      for (final verb in ['Stop', 'Restart', 'Pause', 'Kill', 'Remove']) {
        await tester.tap(find.text(verb));
        await tester.pumpAndSettle();
        expect(find.text('$verb the agent?'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing, reason: verb);
      }
      expect(d.calls.where((c) => c.method != 'GET'), isEmpty);
      await tester.tap(find.text('Kill'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Kill'));
      await tester.pumpAndSettle();
      expect(d.posts.map((c) => c.path), ['/containers/agent/kill']);
    });

    testWidgets('any other container is stopped at once', (tester) async {
      final d = _Daemon([_c('web')]);
      await _pump(tester, d, home: const ContainerDetailScreen(containerId: 'web', containerName: 'web'));
      await tester.tap(find.text('Stop'));
      await tester.pumpAndSettle();
      expect(d.posts, hasLength(1));
    });
  });

  testWidgets('the row goes from "Stopping..." to the new state, with nothing in between', (tester) async {
    final d = _Daemon([_c('web')])..gate = Completer();
    await _pump(tester, d);
    await tester.longPress(find.text('web'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stop'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    d.list = [_c('web', state: 'exited')];
    d.gate!.complete();
    for (var i = 0; i < 20 && find.text('exited').evaluate().isEmpty; i++) {
      expect(find.text('running'), findsNothing);
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(find.text('exited'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('Stopping...'), findsNothing);
  });

  testWidgets('the detail screen knows the agent by its label too', (tester) async {
    final d = _Daemon([
      _c('mine', image: 'my-agent:local', labels: {'org.opencontainers.image.title': 'docker-mobile-agent'}),
    ]);
    await _pump(tester, d, home: const ContainerDetailScreen(containerId: 'mine', containerName: 'mine'));
    for (final verb in ['Stop', 'Kill']) {
      await tester.tap(find.text(verb));
      await tester.pumpAndSettle();
      expect(find.text('$verb the agent?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    }
    expect(d.posts, isEmpty);
  });
}
