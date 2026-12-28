import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/state/server_status.dart';
import 'package:docker_mobile/src/storage/last_seen_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_transport.dart';
import '../support/stub_session.dart';

const _profile = ConnectionProfile(
    id: 'a', name: 'Alpha', kind: ConnectionKind.agent, agent: AgentCredentials(baseUri: 'http://a:1', token: 't'));

Map<String, dynamic> _c(String id, String state, [String status = '']) =>
    {'Id': id, 'Names': ['/$id'], 'Image': 'x', 'State': state, 'Status': status};

void _answer(FakeTransport t, List<Map<String, dynamic>> containers) =>
    t.onGet(RegExp(r'/containers/json$'), (_) => http.Response(jsonEncode(containers), 200));

/// Its GETs wait for [gate].
class _GatedTransport extends FakeTransport {
  final gate = Completer<void>();
  @override
  Future<http.Response> get(String path, {Map<String, String>? query}) async {
    await gate.future;
    return super.get(path, query: query);
  }
}

class _BrokenStore extends InMemoryLastSeenStore {
  @override
  Future<void> put(String id, LastSeen seen) => Future.error(StateError('no storage'));
}

final _never = Completer<void>().future;

void main() {
  group('opensPort', () {
    test('an open port answers, and gets not a single byte', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final got = <int>[];
      final closed = Completer<void>();
      server.listen((s) => s.listen(got.addAll, onDone: () {
            s.destroy();
            closed.complete();
          }, onError: (_) => closed.complete()));
      expect(await opensPort('127.0.0.1', server.port, _never), isTrue);
      await closed.future.timeout(const Duration(seconds: 5));
      expect(got, isEmpty);
      await server.close();
    });

    test('a closed port does not answer', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      await server.close();
      expect(await opensPort('127.0.0.1', port, _never), isFalse);
    });
  });

  test('stopping gives up at once', () async {
    // An address nothing answers at, kept for documentation.
    expect(await opensPort('192.0.2.1', 9, Future.value()).timeout(const Duration(seconds: 2)), isFalse);
  });

  ProviderContainer reach(PortProbe probe) {
    final container = ProviderContainer(overrides: [portProbeProvider.overrideWithValue(probe)]);
    addTearDown(container.dispose);
    return container;
  }

  test('a server that never replies counts as no answer after three seconds', () {
    fakeAsync((time) {
      final container = reach((_, _, _) => Completer<bool>().future);
      container.listen(reachProvider(('h', 1)), (_, _) {});
      time.elapse(const Duration(milliseconds: 2900));
      expect(container.read(reachProvider(('h', 1))).isLoading, isTrue);
      time.elapse(const Duration(milliseconds: 200));
      expect(container.read(reachProvider(('h', 1))).value, isFalse);
    });
  });

  test('nothing is left waiting once the list is gone', () {
    fakeAsync((time) {
      final container = reach((_, _, _) => Completer<bool>().future);
      final sub = container.listen(reachProvider(('h', 1)), (_, _) {});
      sub.close();
      time.flushMicrotasks();
      time.elapse(Duration.zero);
      expect(time.pendingTimers, isEmpty);
    });
  });

  group('last seen', () {
    late FakeTransport transport;
    late StubSession session;
    ProviderContainer connected(LastSeenStore store, {FakeTransport? over}) {
      transport = over ?? FakeTransport();
      session = StubSession(SessionState(status: SessionStatus.connected, profile: _profile, transport: transport, sessionId: 1));
      final container = ProviderContainer(overrides: [
        sessionProvider.overrideWith((ref) => session),
        lastSeenStoreProvider.overrideWithValue(store),
      ]);
      addTearDown(container.dispose);
      return container;
    }

    test('loading the containers remembers how many there are and how many need attention', () async {
      final store = InMemoryLastSeenStore();
      final container = connected(store);
      _answer(transport, [_c('a', 'running'), _c('b', 'exited', 'Exited (1) 2 hours ago'), _c('c', 'exited', 'Exited (0) 2 hours ago')]);
      await container.read(containersProvider.future);
      await pumpEventQueue();
      final seen = container.read(lastSeenProvider)['a']!;
      expect((seen.containers, seen.problems), (3, 1));
      expect((await store.all())['a']!.containers, 3);
    });

    test('a list that arrives after switching servers is not kept for the new one', () async {
      final gated = _GatedTransport();
      final container = connected(InMemoryLastSeenStore(), over: gated);
      _answer(transport, [_c('a', 'running')]);
      final loading = container.read(containersProvider.future).then((_) {}, onError: (_) {});
      session.setState(session.state.copyWith(profile: const ConnectionProfile(id: 'b', name: 'Beta', kind: ConnectionKind.agent)));
      gated.gate.complete();
      await loading;
      await pumpEventQueue();
      expect(container.read(lastSeenProvider).containsKey('b'), isFalse);
    });

    test('storage that does not work never breaks the container list', () async {
      final container = connected(_BrokenStore());
      _answer(transport, [_c('a', 'running')]);
      expect(await container.read(containersProvider.future), hasLength(1));
      await pumpEventQueue();
      expect(container.read(lastSeenProvider)['a']!.containers, 1);
    });

    test('forget removes it from memory and from the store', () async {
      final store = InMemoryLastSeenStore();
      await store.put('a', LastSeen(at: DateTime(2026), containers: 1, problems: 0));
      final container = connected(store);
      container.read(lastSeenProvider);
      await pumpEventQueue();
      expect(container.read(lastSeenProvider)['a']!.containers, 1);
      await container.read(lastSeenProvider.notifier).forget('a');
      expect(container.read(lastSeenProvider), isEmpty);
      expect(await store.all(), isEmpty);
    });
  });

  test('ageText', () {
    expect(ageText(const Duration(minutes: 4)), isNull);
    expect(ageText(const Duration(seconds: -5)), isNull);
    expect(ageText(const Duration(minutes: 5)), '5 min ago');
    expect(ageText(const Duration(minutes: 119)), '1 h ago');
    expect(ageText(const Duration(hours: 23)), '23 h ago');
    expect(ageText(const Duration(hours: 24)), '1 day ago');
    expect(ageText(const Duration(days: 9)), '9 days ago');
  });
}
