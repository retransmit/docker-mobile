import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/compose/compose_file.dart';
import 'package:docker_mobile/src/compose/stack_plan.dart';
import 'package:docker_mobile/src/state/compose_notifier.dart';
import 'package:docker_mobile/src/state/image_download.dart';
import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/state/server_status.dart';
import 'package:docker_mobile/src/storage/last_seen_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/compose_daemon.dart';
import '../support/stub_session.dart';

const _shop = '''
services:
  web:
    image: web:1
    networks: [back, front]
    depends_on: {db: {condition: service_healthy}, setup: {condition: service_completed_successfully}}
  db: {image: db:1, volumes: ["data:/d"], networks: [back]}
  setup: {image: setup:1, networks: [back], network_mode: }
  side: {image: web:1, network_mode: "service:web"}
networks: {back: , front: }
volumes: {data: }
''';

Future<StackPlan> _plan(ComposeDaemon d, String text) async {
  final client = DockerApiClient(d);
  final file = readCompose(text, name: 'shop');
  expect(file.problems, isEmpty);
  final plan = planStack(
      file,
      ServerLook(
        containers: await client.listContainers(),
        images: await client.listImages(),
        networks: await client.listNetworks(),
        volumes: await client.listVolumes(),
      ));
  expect(plan.problems, isEmpty);
  d.requests = 0;
  d.calls.clear();
  return plan;
}

ComposeDaemon _daemon() => ComposeDaemon()
  ..images.add('db:1')
  ..lives['db:1'] = ['starting', 'starting', 'healthy']
  ..lives['setup:1'] = ['running', 'exited:0'];

ComposeNotifier _notifier(ComposeDaemon d, {bool comesBack = true, void Function(Duration)? paused}) {
  final n = ComposeNotifier(
    connected: () async {
      if (d.down && !comesBack) return null;
      d.down = false;
      return DockerApiClient(d);
    },
    pause: (t) async => paused?.call(t),
  );
  addTearDown(n.dispose);
  return n;
}

void _expectWhole(ComposeDaemon d, String reason) {
  expect(d.containers.values.map((c) => c['Name']), unorderedEquals(['shop-web-1', 'shop-db-1', 'shop-setup-1', 'shop-side-1']), reason: reason);
  expect(d.containers.values.every((c) => c['State'] == 'alive'), isTrue, reason: reason);
  expect(d.networks.values.map((n) => n['Name']), unorderedEquals(['shop_back', 'shop_front']), reason: reason);
  expect(d.volumes.keys, ['shop_data'], reason: reason);
  final web = d.named('shop-web-1')!;
  expect(web['Networks'], unorderedEquals(['shop_back', 'shop_front']), reason: reason);
  expect(((d.named('shop-side-1')!['body'] as Map)['HostConfig'] as Map)['NetworkMode'], 'container:${web['Id']}', reason: reason);
}

void main() {
  test('makes everything, in the order of what waits for what', () async {
    final d = _daemon();
    final n = _notifier(d);
    await n.start(await _plan(d, _shop));
    expect((n.state!.phase, n.state!.reason), (ComposePhase.done, null));
    expect(n.state!.started, {'web', 'db', 'setup', 'side'});
    _expectWhole(d, '');
    expect(d.calls.where((c) => c.path == '/images/create').map((c) => '${c.query}'),
        unorderedEquals(['{fromImage: web, tag: 1}', '{fromImage: setup, tag: 1}']));
    final made = [for (final c in d.calls) if (c.path == '/containers/create') c.query!['name']];
    expect(made.indexOf('shop-web-1'), greaterThan(made.indexOf('shop-db-1')));
    expect(made.indexOf('shop-side-1'), greaterThan(made.indexOf('shop-web-1')));
  });

  group('cut off at every request', () {
    for (final after in [false, true]) {
      test('${after ? 'after' : 'before'} it is done, it goes on and makes nothing twice', () async {
        final whole = _daemon();
        await _notifier(whole).start(await _plan(whole, _shop));
        final count = whole.requests;
        expect(count, greaterThan(40));
        for (var at = 1; at <= count; at++) {
          final d = _daemon();
          final n = _notifier(d);
          final plan = await _plan(d, _shop);
          d
            ..cutAt = at
            ..cutAfter = after;
          await n.start(plan);
          expect(n.state!.phase, ComposePhase.done, reason: '$at of $count: ${n.state!.reason}');
          _expectWhole(d, '$at of $count');
        }
      });

      test('${after ? 'after' : 'before'} it is done while removing, only what was made is removed', () async {
        for (var at = 1; at <= 24; at++) {
          final d = _daemon();
          final mine = d.addContainer('mine');
          final n = _notifier(d);
          final plan = await _plan(d, _shop);
          d.refuse['POST /containers/create'] = (500, 'no');
          await n.start(plan);
          expect(n.state!.phase, ComposePhase.failed);
          d.refuse.clear();
          d.lives['db:1'] = ['unhealthy'];
          await n.tryAgain();
          expect(n.state!.phase, ComposePhase.failed);
          expect(d.containers.length, greaterThan(1));
          d
            ..requests = 0
            ..cutAt = at
            ..cutAfter = after;
          await n.removeMade();
          expect(n.state!.phase, ComposePhase.removed, reason: '$at: ${n.state!.reason}');
          expect(d.containers.keys, [mine], reason: '$at');
          expect(d.networks, isEmpty, reason: '$at');
          expect(d.volumes.keys, ['shop_data'], reason: '$at');
          expect(n.state!.volumesLeft, ['shop_data']);
          for (final c in d.calls.where((c) => c.method == 'DELETE')) {
            expect(c.path, isNot(contains('volumes')));
            if (c.path.startsWith('/containers')) expect(c.query!['v'], 'false');
          }
        }
      });
    }
  });

  test('another server is never touched: a connection that ends, ends the work', () async {
    final d = _daemon();
    final n = _notifier(d, comesBack: false);
    final plan = await _plan(d, _shop);
    d.cutAt = 12;
    await n.start(plan);
    expect(n.state!.phase, ComposePhase.interrupted);
    expect(d.requests, 12);
  });

  test('an image that cannot be downloaded stops before anything is made', () async {
    final d = _daemon()..pullError = 'denied';
    final n = _notifier(d);
    await n.start(await _plan(d, _shop));
    expect(n.state!.phase, ComposePhase.failed);
    expect(n.state!.reason, allOf(contains('could not be downloaded'), contains('denied')));
    expect([...d.containers.keys, ...d.networks.keys, ...d.volumes.keys], isEmpty);
  });

  test('a container that does not start says which and why, and can be tried again', () async {
    final d = _daemon();
    final n = _notifier(d);
    final plan = await _plan(d, 'services: {a: {image: "db:1"}}');
    d.before = (call) {
      if (call.endsWith('/start')) d.refuse['POST /containers/c'] = (500, 'port is already allocated');
    };
    await n.start(plan);
    expect(n.state!.phase, ComposePhase.failed);
    expect(n.state!.reason, allOf(contains('Starting shop-a-1'), contains('already allocated')));
    d
      ..before = null
      ..refuse.clear();
    await n.tryAgain();
    expect(n.state!.phase, ComposePhase.done);
    expect(d.containers, hasLength(1));
  });

  test('an image that is gone again is downloaded again', () async {
    final d = _daemon();
    final n = _notifier(d);
    final plan = await _plan(d, 'services: {a: {image: "web:1"}}');
    d.before = (call) {
      if (call == 'POST /containers/create') d.images.remove('web:1');
    };
    await n.start(plan);
    expect(n.state!.phase, ComposePhase.failed);
    d.before = null;
    await n.tryAgain();
    expect((n.state!.phase, n.state!.reason), (ComposePhase.done, null));
  });

  test('a page of a proxy instead of an answer counts as lost, and the run goes on or ends', () async {
    final d = _daemon();
    final n = _notifier(d);
    final plan = await _plan(d, 'services: {a: {image: "db:1"}}');
    var pages = 1;
    d.page = () => pages-- > 0;
    await n.start(plan);
    expect(n.state!.phase, ComposePhase.done);
    d.page = () => true;
    await n.start(plan);
    expect(n.state!.phase, ComposePhase.failed);
    expect(n.state!.reason, contains('does not answer'));
  });

  test('a removal that stopped goes on removing, and waits for one that Docker is still at', () async {
    final d = _daemon()..lives['db:1'] = ['unhealthy'];
    final n = _notifier(d);
    await n.start(await _plan(d, _shop));
    expect(n.state!.removal, isFalse);
    d.refuse['DELETE /networks'] = (403, 'in use');
    await n.removeMade();
    expect((n.state!.phase, n.state!.removal), (ComposePhase.failed, true));
    expect(d.containers, isEmpty);
    d.refuse.clear();
    var busy = 2;
    d.before = (call) => busy-- > 0
        ? d.refuse['DELETE /networks'] = (409, 'removal of container x is already in progress')
        : d.refuse.clear();
    await n.tryAgain();
    expect(n.state!.phase, ComposePhase.removed);
    expect(d.networks, isEmpty);
    expect(d.containers, isEmpty);
  });

  test('the real provider ends with its connection: nothing goes to the next server', () async {
    final first = _daemon(), second = _daemon();
    const home = ConnectionProfile(id: 'a', name: 'a', kind: ConnectionKind.agent);
    final session = StubSession(SessionState(status: SessionStatus.connected, sessionId: 1, transport: first, profile: home));
    final container = ProviderContainer(overrides: [
      sessionProvider.overrideWith((ref) => session),
      lastSeenStoreProvider.overrideWithValue(InMemoryLastSeenStore()),
    ]);
    addTearDown(container.dispose);
    container.listen(composeProvider, (_, _) {});
    final plan = await _plan(first, 'services: {a: {image: "db:1"}, b: {image: "db:1"}}');
    first.before = (call) {
      if (call == 'POST /containers/create') {
        session.setState(SessionState(status: SessionStatus.connected, sessionId: 2, transport: second, profile: home));
      }
    };
    await container.read(composeProvider.notifier).start(plan);
    await pumpEventQueue();
    expect(first.containers, hasLength(1));
    expect(second.calls.where((c) => c.method != 'GET'), isEmpty);
    expect(container.read(composeProvider), isNull);
  });

  Future<ComposeRun> run(ComposeDaemon d, String text) async {
    final n = _notifier(d);
    await n.start(await _plan(d, text));
    return n.state!;
  }

  const waits = 'services: {a: {image: "db:1"}, b: {image: "db:1", depends_on: {a: {condition: service_healthy}}}}';
  for (final (life, why) in const [
    (['starting'], 'not healthy after two minutes'),
    (['unhealthy'], 'is unhealthy'),
    (['running'], 'has no health check'),
    (['exited:1'], 'has stopped'),
  ]) {
    test('waiting for one that shows $life ends', () async {
      final d = _daemon()..lives['db:1'] = life;
      final state = await run(d, waits);
      expect(state.phase, ComposePhase.failed);
      expect(state.reason, allOf(contains('shop-a-1'), contains(why)));
      expect(d.containers, hasLength(1));
    });
  }

  test('one that is not required does not stop the others', () async {
    final d = _daemon()..lives['db:1'] = ['unhealthy'];
    await run(d, waits.replaceFirst('service_healthy}', 'service_healthy, required: false}'));
    expect(d.containers, hasLength(2));
  });

  test('a one-time job that fails stops what waits for it', () async {
    final d = _daemon()..lives['db:1'] = ['running', 'exited:2'];
    final state = await run(d, waits.replaceFirst('service_healthy', 'service_completed_successfully'));
    expect(state.reason, contains('ended with an error'));
  });

  test('one that crashes right away is told at the end', () async {
    final d = _daemon()..lives['db:1'] = ['exited:1'];
    final state = await run(d, 'services: {a: {image: "db:1"}}');
    expect(state.phase, ComposePhase.done);
    expect(state.reason, allOf(contains('shop-a-1 does not run'), contains('Exited (1)')));
  });

  for (final (what, call, add) in [
    ('container', 'POST /containers/create', (ComposeDaemon d) => d.addContainer('shop-a-1')),
    ('network', 'POST /networks/create', (ComposeDaemon d) => d.networks['n'] = {'Id': 'n', 'Name': 'shop_default', 'Labels': <String, String>{}}),
    ('volume', 'POST /volumes/create', (ComposeDaemon d) => d.volumes['shop_v'] = {'Name': 'shop_v', 'Labels': <String, String>{}}),
  ]) {
    test('a $what of that name made by someone else meanwhile is left alone', () async {
      final d = _daemon();
      final n = _notifier(d);
      final plan = await _plan(d, 'services: {a: {image: "db:1", volumes: ["vv:/v"]}}\nvolumes: {vv: {name: shop_v}}');
      add(d);
      await n.start(plan);
      expect(n.state!.phase, ComposePhase.failed);
      expect(n.state!.reason, contains('made by someone else'));
      final before = (d.containers.length, d.networks.length, d.volumes.length);
      await n.removeMade();
      expect(d.calls.where((c) => c.path == call.split(' ').last), isEmpty);
      if (what == 'container') expect(d.containers, hasLength(1));
      if (what == 'network') expect(d.networks.keys, ['n']);
      expect(d.volumes.length, before.$3);
    });
  }

  test('Stop ends it while it waits', () async {
    final d = _daemon()..lives['db:1'] = ['starting'];
    late final ComposeNotifier n;
    n = _notifier(d, paused: (_) => n.stop());
    await n.start(await _plan(d, waits));
    expect((n.state!.phase, n.state!.reason), (ComposePhase.failed, 'You stopped it.'));
  });

  test('a step without effect does not go on for ever', () async {
    final d = _daemon();
    final n = _notifier(d);
    final plan = await _plan(d, 'services: {a: {image: "db:1"}}');
    d.before = (_) {
      for (final c in d.containers.values) {
        c['State'] = 'created';
      }
    };
    await n.start(plan);
    expect(n.state!.phase, ComposePhase.failed);
    expect(n.state!.reason, contains('no effect'));
  });

  test('names, tags and digests', () {
    expect(nameAndTag('nginx'), ('nginx', 'latest'));
    expect(nameAndTag('localhost:5000/a'), ('localhost:5000/a', 'latest'));
    expect(nameAndTag('localhost:5000/a:1'), ('localhost:5000/a', '1'));
    expect(nameAndTag('a:1@sha256:ff'), ('a', 'sha256:ff'));
  });
}
