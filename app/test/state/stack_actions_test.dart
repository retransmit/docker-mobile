import 'package:docker_mobile/src/api/models/docker_container.dart';
import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/container_actions.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/state/stack_actions.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_transport.dart';
import '../support/stub_session.dart';

DockerContainer c(String service, {String needs = '', String state = 'running', String? name, String image = 'x'}) => DockerContainer(
      id: name ?? service,
      names: ['/${name ?? service}'],
      image: image,
      state: state,
      status: state == 'exited' ? 'Exited (0) 1 day ago' : 'Up',
      labels: {'com.docker.compose.project': 's', 'com.docker.compose.service': service, 'com.docker.compose.depends_on': needs},
    );

class _Gated extends FakeTransport {
  int now = 0, most = 0;
  @override
  Future<http.Response> post(String path, {Map<String, String>? query, Object? body, Map<String, String>? headers}) async {
    now++;
    if (now > most) most = now;
    await Future<void>.delayed(const Duration(milliseconds: 2));
    now--;
    return super.post(path, query: query, body: body, headers: headers);
  }
}

void main() {
  List<List<String>> names(List<List<DockerContainer>> steps) => [for (final s in steps) [for (final c in s) c.name]];

  group('the order', () {
    final app = [
      c('web', needs: 'db:service_started:false,cache:service_healthy:true'),
      c('db'),
      c('cache', needs: 'db:service_started:false'),
    ];
    test('starts what is needed first, and stops it last', () {
      expect(names(stackSteps(app, StackAction.start)), [['db'], ['cache'], ['web']]);
      expect(names(stackSteps(app, StackAction.stop)), [['web'], ['cache'], ['db']]);
    });
    test('restarts like it starts: a VPN before those in its network', () {
      expect(names(stackSteps(app, StackAction.restart)), [['db'], ['cache'], ['web']]);
    });
    test('one in the network of another comes after it, also without depends_on', () {
      final guest = DockerContainer(id: 'g', names: const ['/g'], image: 'x', state: 'running', status: 'Up',
          labels: const {'com.docker.compose.service': 'g'}, networkNames: const {'container:vpn'});
      expect(names(stackSteps([guest, c('vpn')], StackAction.restart)), [['vpn'], ['g']]);
      expect(names(stackSteps([guest, c('tunnel', name: 'vpn')], StackAction.restart)), [['vpn'], ['g']]); // by name
    });
    test('ignores what is not there, and nonsense', () {
      expect(names(stackSteps([c('a', needs: 'gone:x:y,,:'), c('b')], StackAction.start)), [['a', 'b']]);
    });
    test('a circle is one step', () {
      expect(stackSteps([c('a', needs: 'b:x:y'), c('b', needs: 'a:x:y'), c('z')], StackAction.start), hasLength(1));
    });
    test('copies of a service stay together', () {
      expect(names(stackSteps([c('w', name: 'w1', needs: 'db:x:y'), c('w', name: 'w2', needs: 'db:x:y'), c('db')], StackAction.start)),
          [['db'], ['w1', 'w2']]);
    });
    test('of nothing is nothing', () => expect(stackSteps(const [], StackAction.stop), isEmpty));
  });

  test('who an action is for', () {
    final all = [
      c('up'),
      c('down', state: 'exited'),
      c('held', state: 'paused'),
      c('agent', image: 'ghcr.io/retransmit/docker-mobile-agent:latest'),
      c('loop', state: 'restarting'),
    ];
    List<String> of(StackAction a) => [for (final c in stackTargets(all, a)) c.name];
    expect(of(StackAction.start), ['down']);
    expect(of(StackAction.stop), ['up', 'held', 'loop']);
    expect(of(StackAction.restart), ['up', 'loop']);
  });

  group('running it', () {
    late _Gated t;
    late ProviderContainer container;
    setUp(() {
      t = _Gated()
        ..onGet('/containers/json', (_) => http.Response('[]', 200))
        ..onPost(RegExp('.*'), (_) => http.Response('', 204));
      container = ProviderContainer(overrides: [
        sessionProvider.overrideWith((ref) => StubSession(
            SessionState(status: SessionStatus.connected, transport: t, sessionId: 1))),
      ]);
      addTearDown(container.dispose);
    });

    test('at most five at once, and every one is shown as under way', () async {
      final seen = <String>{};
      container.listen(containerActionsProvider, (_, now) => seen.addAll(now.keys));
      final r = await runStackAction(container, [for (var i = 0; i < 12; i++) c('c$i')], StackAction.stop);
      expect(r.done, 12);
      expect(t.most, 5);
      expect(seen, hasLength(12));
      expect(container.read(containerActionsProvider), isEmpty);
    });

    test('a failure does not stop the rest, and is named', () async {
      t.onPost('/containers/web/stop', (_) => http.Response('{"message":"no way"}', 500));
      final r = await runStackAction(container, [c('web', needs: 'db:x:y'), c('db')], StackAction.stop);
      expect(t.posts.map((p) => p.path), ['/containers/web/stop', '/containers/db/stop']);
      expect(r.message('s', StackAction.stop), 's: 1 stopped, web failed: no way');
    });

    test('paused ones are named by Start', () async {
      final r = await runStackAction(container, [c('a', state: 'exited'), c('b', state: 'paused')], StackAction.start);
      expect(t.posts.single.path, '/containers/a/start');
      expect(r.message('s', StackAction.start), 's: 1 started, b is paused');
    });

    test('messages', () {
      expect(const StackResult(done: 5).message('lennox', StackAction.restart), 'lennox: 5 restarted');
      expect(const StackResult(done: 0, failed: {'a': 'x', 'b': 'y'}).message('s', StackAction.stop), 's: a failed: x, b failed: y');
    });

    test('what is left is not sent to another daemon', () async {
      final other = _Gated()..onPost(RegExp('.*'), (_) => http.Response('', 204));
      final session = container.read(sessionProvider.notifier) as StubSession;
      final running = runStackAction(container, [for (var i = 0; i < 8; i++) c('c$i')], StackAction.stop);
      session.setState(SessionState(status: SessionStatus.connected, transport: other, sessionId: 2));
      final r = await running;
      expect(other.posts, isEmpty);
      expect(r.failed, hasLength(greaterThanOrEqualTo(3)));
    });
  });
}
