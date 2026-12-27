import 'dart:async';
import 'dart:convert';

import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/api/timestamps.dart';
import 'package:docker_mobile/src/session/reconnect_policy.dart';
import 'package:docker_mobile/src/state/log_view.dart';
import 'package:docker_mobile/src/state/stack_logs_notifier.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_transport.dart';

String ts(int n) => '2026-01-02T03:04:05.${n.toString().padLeft(9, '0')}Z';
final base = DateTime.utc(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch ~/ 1000 * 1000000000;

List<int> framed(String s) {
  final b = utf8.encode(s), n = b.length;
  return [1, 0, 0, 0, n >> 24 & 255, n >> 16 & 255, n >> 8 & 255, n & 255, ...b];
}

/// Containers a and t; t has a terminal, so its bytes come without frames.
class _Daemon extends FakeTransport {
  _Daemon() {
    for (final id in ['a', 't']) {
      onGet('/containers/$id/json',
          (_) => http.Response('{"Id":"$id","Name":"/$id","Config":{"Tty":${id == 't'}},"State":{"Status":"running"}}', 200));
      onStream('/containers/$id/logs', (_) => (open[id] = StreamController<List<int>>(onCancel: () => ended.add(id))).stream);
    }
  }
  final open = <String, StreamController<List<int>>>{};
  final ended = <String>[];
  List<RecordedCall> opens(String id) => calls.where((c) => c.method == 'STREAM' && c.path == '/containers/$id/logs').toList();
}

void main() {
  late _Daemon d;
  late StackLogsNotifier n;
  Future<void> start({List<(String, String)> members = const [('a', 'app'), ('t', 'term')], bool live = true}) async {
    d = _Daemon();
    n = StackLogsNotifier(() => DockerApiClient(d), members, live: live, policy: ReconnectPolicy(base: Duration.zero, jitter: 0));
    await pumpEventQueue();
  }

  tearDown(() => n.dispose());
  void a(String s) => d.open['a']!.add(framed(s));
  void t(String s) => d.open['t']!.add(utf8.encode(s));
  List<String> shown() => [for (final l in n.state.visibleLines) '${l.from}:${l.text}'];

  test('several streams come out in the order of time', () async {
    await start();
    a('${ts(1)} one\n${ts(4)} four\n');
    await pumpEventQueue();
    t('${ts(2)} two\r\n${ts(3)} three\r\n');
    await pumpEventQueue();
    expect(shown(), ['app:one', 'term:two', 'term:three', 'app:four']);
    expect(d.opens('a').single.query!['tail'], '200');
    expect(n.state.tail, 200);
    expect(n.snapshot().split('\n').first, 'app: one');
  });

  test('hiding a container hides its lines and matches', () async {
    await start();
    a('${ts(1)} one\n');
    t('${ts(2)} one\r\n');
    await pumpEventQueue();
    n.setSearch('one');
    n.setHidden({'term'});
    expect(shown(), ['app:one']);
    expect(n.state.matches, hasLength(1));
    n.setHidden({});
    expect(shown(), ['app:one', 'term:one']);
    expect(n.state.matches, hasLength(2));
  });

  test('one that is gone is named, the others go on', () async {
    await start(members: [('a', 'app'), ('x', 'gone')]);
    a('${ts(1)} one\n');
    await pumpEventQueue();
    expect(shown(), ['app:one']);
    expect(n.state.failed.keys, ['gone']);
    expect(n.state.status, LogsStatus.streaming);
  });

  test('all gone is an error', () async {
    await start(members: [('x', 'x'), ('y', 'y')]);
    expect(n.state.status, LogsStatus.error);
  });

  test('after the session was away each goes on after its own last line', () async {
    await start();
    a('${ts(5)} five\n');
    t('${ts(3)} three\r\n');
    await pumpEventQueue();
    n.setLive(false);
    expect(n.state.status, LogsStatus.reconnecting);
    n.setLive(true);
    await pumpEventQueue();
    expect(d.opens('a').last.query!['since'], formatUnixNanos(base + 5));
    expect(d.opens('t').last.query!['since'], formatUnixNanos(base + 3));
    a('${ts(5)} five\n${ts(6)} six\n');
    t('${ts(3)} three\r\n');
    await pumpEventQueue();
    expect(shown(), ['term:three', 'app:five', 'app:six']);
  });

  test('opened while the session is away, it starts when it is back', () async {
    await start(live: false);
    expect(d.calls, isEmpty);
    n.setLive(true);
    await pumpEventQueue();
    expect(d.opens('a'), hasLength(1));
  });

  test('a container that stops keeps its lines, and goes on when it runs again', () async {
    await start();
    a('${ts(1)} one\n');
    await pumpEventQueue();
    await d.open['a']!.close();
    await pumpEventQueue();
    expect(n.state.status, LogsStatus.streaming); // the other one
    n.setRunning({'t'});
    await pumpEventQueue();
    expect(d.opens('a'), hasLength(1));
    // Also when the list never showed it stopped, as after a quick restart.
    n.setRunning({'a', 't'});
    await pumpEventQueue();
    expect(d.opens('a'), hasLength(2));
    expect(d.opens('t'), hasLength(1));
    a('${ts(1)} one\n${ts(9)} again\n');
    await pumpEventQueue();
    expect(shown(), ['app:one', 'app:again']);
  });

  test('a new tail starts all of them over', () async {
    await start();
    a('${ts(1)} one\n');
    await pumpEventQueue();
    n.setTail(null);
    await pumpEventQueue();
    expect(shown(), isEmpty);
    expect(d.opens('a').last.query!['tail'], 'all');
    expect(d.opens('t'), hasLength(2));
  });

  test('pause stops all, and leaving closes every stream', () async {
    await start();
    n.setFollowing(false);
    await pumpEventQueue();
    expect(d.ended.toSet(), {'a', 't'});
    expect(n.state.status, LogsStatus.paused);
    n.setFollowing(true);
    await pumpEventQueue();
    d.ended.clear();
    final left = n;
    n = StackLogsNotifier(() => null, const [], live: false); // for the tear down
    left.dispose();
    await pumpEventQueue();
    expect(d.ended.toSet(), {'a', 't'});
    expect(() => left.setLive(false), returnsNormally);
  });
}
