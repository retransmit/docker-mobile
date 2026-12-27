import 'dart:async';

import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/state/update_check.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_transport.dart';
import '../support/stub_session.dart';

String digest(String c) => 'sha256:${c * 64}';

/// Images by name: the digest here, the one in the registry. Containers use
/// the image with the id [digest] of the first letter of their image name.
class _Daemon extends FakeTransport {
  _Daemon(this.registry) {
    onGet(RegExp('^/distribution/'), (c) {
      final ref = c.path.substring('/distribution/'.length, c.path.length - '/json'.length);
      final d = registry[ref];
      if (d == null) return http.Response('{"message":"unauthorized: access denied"}', 401);
      return jsonResponse({'Descriptor': {'digest': d}});
    });
  }
  final Map<String, String> registry;
  Completer<void>? gate;
  int now = 0, most = 0;

  void image(String ref, String id, List<String> digests) =>
      onGet('/images/$ref/json', (_) => jsonResponse({'Id': id, 'RepoDigests': [for (final d in digests) 'x@$d']}));

  @override
  Future<http.Response> get(String path, {Map<String, String>? query}) async {
    if (!path.startsWith('/distribution/')) return super.get(path, query: query);
    now++;
    if (now > most) most = now;
    await (gate?.future ?? Future<void>.delayed(const Duration(milliseconds: 1)));
    now--;
    return super.get(path, query: query);
  }
}

Map<String, Object?> c(String id, String image, String imageId, {String state = 'running'}) =>
    {'Id': id, 'Names': ['/$id'], 'Image': image, 'ImageID': imageId, 'State': state, 'Status': 'Up'};

void main() {
  test('names', () {
    expect(withTag('nginx'), 'nginx:latest');
    expect(withTag('nginx:1'), 'nginx:1');
    expect(withTag('localhost:5000/a'), 'localhost:5000/a:latest');
    expect(shortDigest(digest('a')), 'aaaaaaaaaaaa');
  });

  group('one image', () {
    final a = digest('a'), b = digest('b');
    Future<UpdateState> check(_Daemon d, {String ref = 'web'}) =>
        checkImage(DockerApiClient(d), ref: ref, imageId: a);

    test('the same as in the registry', () async {
      final d = _Daemon({'web:latest': digest('1')})..image(a, a, [digest('1')]);
      expect(await check(d), isA<UpToDate>());
    });
    test('a newer one in the registry', () async {
      final d = _Daemon({'web:latest': digest('2')})
        ..image(a, a, [digest('1')])
        ..image('web:latest', a, [digest('1')]);
      final s = await check(d) as UpdateAvailable;
      expect((s.have, s.newest, s.downloaded), (digest('1'), digest('2'), false));
    });
    test('a newer one that is on the server already', () async {
      final d = _Daemon({'web:latest': digest('2')})
        ..image(a, a, [digest('1')])
        ..image('web:latest', b, [digest('2')]);
      expect((await check(d) as UpdateAvailable).downloaded, isTrue);
    });
    test('the registry says no', () async {
      final d = _Daemon({})
        ..image(a, a, [digest('1')])
        ..image('web:latest', a, [digest('1')]);
      final s = await check(d) as CannotCheck;
      expect(s.reason, contains('access denied'));
      expect(s.canPull, isFalse);
    });
    test('the registry says no, but another image has the name on the server', () async {
      final d = _Daemon({})
        ..image(a, a, const [])
        ..image('web:latest', b, const []);
      expect((await check(d) as UpdateAvailable).downloaded, isTrue);
    });
    test('the registry cannot be reached: a download can still work', () async {
      final d = _Daemon({})
        ..onGet(RegExp('^/distribution/'), (_) => http.Response('{"message":"timeout"}', 500))
        ..image(a, a, [digest('1')])
        ..image('web:latest', a, [digest('1')]);
      expect((await check(d) as CannotCheck).canPull, isTrue);
    });
    test('the image of the container is gone from the server', () async {
      expect((await check(_Daemon({'web:latest': digest('2')})) as CannotCheck).canPull, isFalse);
    });
    test('fixed by digest', () async {
      final d = _Daemon({});
      expect(await check(d, ref: 'web@${digest('1')}'), isA<CannotCheck>());
      expect(d.calls, isEmpty);
    });
  });

  group('all', () {
    late _Daemon d;
    late StubSession session;
    late ProviderContainer container;
    void use(List<Map<String, Object?>> list) {
      d = _Daemon({'web:latest': digest('2'), 'db:1': digest('d')})
        ..image(digest('a'), digest('a'), [digest('1')])
        ..image('web:latest', digest('a'), [digest('1')])
        ..image(digest('d'), digest('d'), [digest('d')])
        ..image(digest('p'), digest('p'), [digest('p')])
        ..image('private:latest', digest('p'), [digest('p')])
        ..onGet('/containers/json', (_) => jsonResponse(list));
      session = StubSession(SessionState(status: SessionStatus.connected, transport: d, sessionId: 1));
      container = ProviderContainer(overrides: [sessionProvider.overrideWith((ref) => session)]);
      addTearDown(container.dispose);
      container.listen(updateMarksProvider, (_, _) {});
    }

    UpdateMarks marks() => container.read(updateMarksProvider);
    UpdateMarksNotifier notifier() => container.read(updateMarksProvider.notifier);

    test('asks for each image once, marks every container, and sums up', () async {
      use([
        c('w1', 'web', digest('a')),
        c('w2', 'web:latest', digest('a')),
        c('db', 'db:1', digest('d')),
        c('p', 'private', digest('p')),
        c('fixed', 'x@${digest('9')}', digest('9')),
      ]);
      final done = await notifier().checkAll();
      expect(done, '2 updates, 1 up to date, 1 could not be checked');
      expect(marks().updates, {'w1', 'w2'});
      expect(d.calls.where((c) => c.path.startsWith('/distribution/')), hasLength(3));
      expect(marks().running, isFalse);
      notifier().forget('w1');
      expect(marks().updates, {'w2'});
    });

    test('a container whose image lost its name is asked for it', () async {
      use([c('w1', digest('a'), digest('a'))]);
      d.onGet('/containers/w1/json', (_) => jsonResponse({'Id': 'w1', 'Image': digest('a'), 'Config': {'Image': 'web'}}));
      expect(await notifier().checkAll(), '1 update');
    });

    test('three at a time, with the count, and it can be stopped', () async {
      use([for (var i = 0; i < 9; i++) c('c$i', 'img$i', digest('a'))]);
      d.gate = Completer();
      final running = notifier().checkAll();
      await pumpEventQueue();
      expect((d.most, marks().done, marks().total, marks().running), (3, 0, 9, true));
      expect(await notifier().checkAll(), isNull); // one is enough
      notifier().cancel();
      d.gate!.complete();
      expect(await running, isNull);
      expect(marks().running, isFalse);
      expect(d.calls.where((c) => c.path.startsWith('/distribution/')), hasLength(3));
    });

    test('a new connection starts without marks, and an old check does not reach it', () async {
      use([c('w1', 'web', digest('a'))]);
      d.gate = Completer();
      final running = notifier().checkAll();
      await pumpEventQueue();
      session.setState(SessionState(status: SessionStatus.connected, transport: FakeTransport(), sessionId: 2));
      await container.pump();
      d.gate!.complete();
      expect(await running, isNull);
      expect(marks().updates, isEmpty);
    });

    test('without the container list it says why', () async {
      use(const []);
      d.onGet('/containers/json', (_) => http.Response('{"message":"no"}', 500));
      expect(await notifier().checkAll(), 'Could not check: no');
    });
  });
}
