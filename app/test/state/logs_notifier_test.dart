import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:docker_mobile/src/api/stdcopy.dart';
import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/api/timestamps.dart';
import 'package:docker_mobile/src/session/reconnect_policy.dart';
import 'package:docker_mobile/src/state/logs_notifier.dart';
import 'package:docker_mobile/src/state/providers.dart';

import '../support/fake_transport.dart';

/// Streams [chunks] afresh on every subscription (Stream.fromIterable is
/// multi-listen), so re-subscribing (follow/tail/timestamps changes) works.
FakeTransport chunksFake(List<List<int>> chunks) =>
    FakeTransport.streaming(Stream.fromIterable(chunks));

List<int> frame(int type, List<int> payload) {
  final n = payload.length;
  return [type, 0, 0, 0, (n >> 24) & 0xff, (n >> 16) & 0xff, (n >> 8) & 0xff, n & 0xff, ...payload];
}

void main() {
  test('assembles lines across chunk boundaries', () async {
    final client = DockerApiClient(chunksFake([
      frame(1, utf8.encode('hel')),
      frame(1, utf8.encode('lo\nwor')),
      frame(1, utf8.encode('ld\n')),
    ]));
    final n = LogsNotifier(() => client, 'a', false);
    await pumpEventQueue();
    expect(n.state.lines.map((l) => l.text).toList(), ['hello', 'world']);
    n.dispose();
  });

  test('tags stderr lines', () async {
    final client = DockerApiClient(chunksFake([frame(2, utf8.encode('boom\n'))]));
    final n = LogsNotifier(() => client, 'a', false);
    await pumpEventQueue();
    expect(n.state.lines.single.source, LogStream.stderr);
    n.dispose();
  });

  test('caps the buffer at kLogBufferCap lines', () async {
    final many = '${List.generate(kLogBufferCap + 10, (i) => 'line$i').join('\n')}\n';
    final client = DockerApiClient(chunksFake([frame(1, utf8.encode(many))]));
    final n = LogsNotifier(() => client, 'a', false);
    await pumpEventQueue();
    expect(n.state.lines.length, kLogBufferCap);
    expect(n.state.lines.last.text, 'line${kLogBufferCap + 9}'); // newest kept
    n.dispose();
  });

  test('reaches idle status when a non-following stream completes', () async {
    final client = DockerApiClient(chunksFake([frame(1, utf8.encode('x\n'))]));
    final n = LogsNotifier(() => client, 'a', false);
    await pumpEventQueue();
    expect(n.state.status, LogsStatus.idle);
    n.dispose();
  });

  test('pause stops the live stream and preserves buffered lines', () async {
    final controller = StreamController<List<int>>();
    final client = DockerApiClient(FakeTransport.streaming(controller.stream));
    final n = LogsNotifier(() => client, 'a', false);

    controller.add(frame(1, utf8.encode('one\n')));
    await pumpEventQueue();
    expect(n.state.lines.map((l) => l.text).toList(), ['one']);

    n.setFollowing(false);
    await pumpEventQueue();
    expect(n.state.status, LogsStatus.paused);
    expect(n.state.lines.map((l) => l.text).toList(), ['one']); // NOT cleared

    // Bytes after pause must not appear (subscription was canceled).
    controller.add(frame(1, utf8.encode('two\n')));
    await pumpEventQueue();
    expect(n.state.lines.map((l) => l.text).toList(), ['one']);

    n.dispose();
    await controller.close();
  });

  test('enters error status and preserves lines on stream error', () async {
    final controller = StreamController<List<int>>();
    final client = DockerApiClient(FakeTransport.streaming(controller.stream));
    final n = LogsNotifier(() => client, 'a', false);

    controller.add(frame(1, utf8.encode('before\n')));
    await pumpEventQueue();
    controller.addError(Exception('boom'));
    await pumpEventQueue();

    expect(n.state.status, LogsStatus.error);
    expect(n.state.error, contains('boom'));
    expect(n.state.lines.map((l) => l.text).toList(), ['before']); // preserved

    n.dispose();
    await controller.close();
  });

  test('logsProvider is autoDispose: notifier is disposed when the last listener leaves', () async {
    final controller = StreamController<List<int>>();
    final container = ProviderContainer(overrides: [
      dockerClientProvider.overrideWith((ref) => DockerApiClient(FakeTransport.streaming(controller.stream))),
    ]);
    addTearDown(container.dispose);

    const key = (id: 'a', tty: false);
    final sub = container.listen(logsProvider(key), (_, _) {});
    final notifier = container.read(logsProvider(key).notifier);

    controller.add(frame(1, utf8.encode('one\n')));
    await pumpEventQueue();
    expect(notifier.state.lines.single.text, 'one');
    expect(notifier.mounted, isTrue); // live while listened to

    // Removing the only listener must auto-dispose the notifier. Its dispose()
    // cancels the live log-stream subscription, so no leaked follow stream
    // survives the LogsScreen being popped.
    sub.close();
    await pumpEventQueue();
    expect(notifier.mounted, isFalse);

    await controller.close();
  });

  test('parses the leading RFC3339 timestamp when timestamps enabled', () async {
    final line = '2026-01-02T03:04:05.000000000Z hello\n';
    final client = DockerApiClient(chunksFake([frame(1, utf8.encode(line))]));
    final n = LogsNotifier(() => client, 'a', false);
    n.setTimestamps(true); // display-only: the daemon always sends them
    await pumpEventQueue();

    final l = n.state.lines.single;
    expect(l.text, 'hello');
    expect(l.timestamp, isNotNull);
    expect(l.timestamp!.toUtc(), DateTime.utc(2026, 1, 2, 3, 4, 5));
    n.dispose();
  });

  String ts(int nanos) => '2026-01-02T03:04:05.${nanos.toString().padLeft(9, '0')}Z';
  final base = DateTime.utc(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch ~/ 1000 * 1000000000;

  test('always asks the daemon for timestamps; the toggle is display-only', () async {
    final t = chunksFake([frame(1, utf8.encode('${ts(1)} one\n'))]);
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    expect(t.lastQuery!['timestamps'], 'true');
    final opens = t.calls.where((c) => c.method == 'STREAM').length;
    n.setTimestamps(true);
    n.setTimestamps(false);
    await pumpEventQueue();
    expect(t.calls.where((c) => c.method == 'STREAM').length, opens);
    expect(n.state.lines.single.text, 'one');
    expect(n.state.lines.single.rawTimestamp, ts(1));
    n.dispose();
  });

  test('a retryable error reopens from the cursor and drops the repeated boundary line', () {
    fakeAsync((async) {
      final controllers = <StreamController<List<int>>>[];
      final t = FakeTransport()
        ..onStream('/containers/a/logs', (_) {
          final c = StreamController<List<int>>();
          controllers.add(c);
          return c.stream;
        });
      final n = LogsNotifier(() => DockerApiClient(t), 'a', false, policy: ReconnectPolicy(jitter: 0));
      async.flushMicrotasks();
      controllers.last.add(frame(1, utf8.encode('${ts(1)} one\n')));
      async.flushMicrotasks();
      controllers.last.addError(const DockerError(DockerErrorKind.network, 'reset'));
      async.flushMicrotasks();
      expect(n.state.status, LogsStatus.reconnecting);
      async.elapse(const Duration(seconds: 1));
      final q = t.calls.where((c) => c.method == 'STREAM').last.query!;
      expect(q['since'], formatUnixNanos(base + 1));
      expect(q['tail'], 'all');
      controllers.last.add(frame(1, utf8.encode('${ts(1)} one\n${ts(2)} two\n')));
      async.flushMicrotasks();
      expect(n.state.lines.map((l) => l.text), ['one', 'two']);
      expect(n.state.status, LogsStatus.streaming);
      n.dispose();
    });
  });

  test('setLive(false) pauses as reconnecting; setLive(true) resumes from the cursor', () {
    fakeAsync((async) {
      final controllers = <StreamController<List<int>>>[];
      var cancelled = 0;
      final t = FakeTransport()
        ..onStream('/containers/a/logs', (_) {
          final c = StreamController<List<int>>(onCancel: () => cancelled++);
          controllers.add(c);
          return c.stream;
        });
      final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
      async.flushMicrotasks();
      controllers.last.add(frame(1, utf8.encode('${ts(5)} five\n')));
      async.flushMicrotasks();
      n.setLive(false);
      async.flushMicrotasks();
      expect(cancelled, 1);
      expect(n.state.status, LogsStatus.reconnecting);
      n.setLive(true);
      expect(controllers, hasLength(2));
      expect(t.calls.where((c) => c.method == 'STREAM').last.query!['since'], formatUnixNanos(base + 5));
      n.dispose();
    });
  });

  test('a user pause survives the session going away and coming back', () {
    fakeAsync((async) {
      final t = FakeTransport()..onStream('/containers/a/logs', (_) => StreamController<List<int>>().stream);
      final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
      async.flushMicrotasks();
      n.setFollowing(false);
      n.setLive(false);
      n.setLive(true);
      async.flushMicrotasks();
      expect(n.state.status, LogsStatus.paused);
      expect(t.calls.where((c) => c.method == 'STREAM'), hasLength(1));
      n.dispose();
    });
  });

  test('a user pause while the session is away stays paused when it comes back', () {
    fakeAsync((async) {
      final t = FakeTransport()..onStream('/containers/a/logs', (_) => StreamController<List<int>>().stream);
      final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
      async.flushMicrotasks();
      n.setLive(false);
      n.setFollowing(false);
      n.setLive(true);
      async.flushMicrotasks();
      expect(n.state.status, LogsStatus.paused);
      expect(t.calls.where((c) => c.method == 'STREAM'), hasLength(1));
      n.dispose();
    });
  });

  test('a stream that ends cleanly settles on idle without reopening', () {
    fakeAsync((async) {
      final t = chunksFake([frame(1, utf8.encode('${ts(1)} only\n'))]);
      final n = LogsNotifier(() => DockerApiClient(t), 'a', false, policy: ReconnectPolicy(jitter: 0));
      async.flushMicrotasks();
      async.elapse(const Duration(minutes: 1));
      expect(n.state.status, LogsStatus.idle);
      expect(t.calls.where((c) => c.method == 'STREAM'), hasLength(1));
      n.dispose();
    });
  });

  test('setTail starts over without a cursor', () async {
    final t = chunksFake([frame(1, utf8.encode('${ts(1)} one\n'))]);
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    n.setTail(100);
    await pumpEventQueue();
    final q = t.calls.where((c) => c.method == 'STREAM').last.query!;
    expect(q['tail'], '100');
    expect(q.containsKey('since'), isFalse);
    expect(n.state.lines.single.text, 'one');
    n.dispose();
  });

  /// A log stream that ends after one line on every open: open n sends the
  /// line stamped ts(n).
  FakeTransport endingFake() {
    var count = 0;
    return FakeTransport()
      ..onStream('/containers/a/logs', (_) {
        count++;
        return Stream.value(frame(1, utf8.encode('${ts(count)} line$count\n')));
      });
  }

  test('play after the stream ended reopens it from the cursor', () async {
    final t = endingFake();
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    expect(n.state.status, LogsStatus.idle);
    expect(n.state.lines.map((l) => l.text), ['line1']);

    n.setFollowing(false);
    n.setFollowing(true);
    await pumpEventQueue();

    final opens = t.calls.where((c) => c.method == 'STREAM').toList();
    expect(opens, hasLength(2));
    expect(opens.last.query!['since'], formatUnixNanos(base + 1));
    expect(n.state.lines.map((l) => l.text), ['line1', 'line2']);
    n.dispose();
  });

  test('the session coming back reopens a stream that had ended', () async {
    final t = endingFake();
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    expect(n.state.status, LogsStatus.idle);

    n.setLive(false);
    n.setLive(true);
    await pumpEventQueue();

    final opens = t.calls.where((c) => c.method == 'STREAM').toList();
    expect(opens, hasLength(2));
    expect(opens.last.query!['since'], formatUnixNanos(base + 1));
    expect(n.state.lines.map((l) => l.text), ['line1', 'line2']);
    n.dispose();
  });

  test('setTail while paused refetches the tail once without follow', () async {
    final lines = frame(1, utf8.encode('${ts(1)} one\n${ts(2)} two\n'));
    final t = FakeTransport()
      ..onStream('/containers/a/logs', (call) {
        // Like the daemon: a follow stays open, a one-off fetch ends.
        if (call.query!['follow'] == 'true') return (StreamController<List<int>>()..add(lines)).stream;
        return Stream.value(lines);
      });
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    expect(n.state.lines.map((l) => l.text), ['one', 'two']);

    n.setFollowing(false);
    expect(n.state.status, LogsStatus.paused);
    n.setTail(100);
    await pumpEventQueue();

    final opens = t.calls.where((c) => c.method == 'STREAM').toList();
    expect(opens, hasLength(2)); // the follow, then one refetch
    final q = opens.last.query!;
    expect(q['tail'], '100');
    expect(q.containsKey('since'), isFalse);
    expect(q['follow'], 'false');
    expect(n.state.lines.map((l) => l.text), ['one', 'two']);
    expect(n.state.following, isFalse);
    expect(n.state.status, LogsStatus.idle);
    n.dispose();
  });

  /// A log stream whose first open fails with a 404 (not retryable); every
  /// later open sends one line and ends.
  FakeTransport failingOnceFake() {
    var count = 0;
    return FakeTransport()
      ..onStream('/containers/a/logs', (_) {
        count++;
        if (count == 1) return Stream.error(DockerError.fromResponse(404, '{"message":"gone"}'));
        return Stream.value(frame(1, utf8.encode('${ts(1)} back\n')));
      });
  }

  test('play after the stream failed reopens it', () async {
    final t = failingOnceFake();
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    expect(n.state.status, LogsStatus.error);

    n.setFollowing(false);
    n.setFollowing(true);
    await pumpEventQueue();

    expect(t.calls.where((c) => c.method == 'STREAM'), hasLength(2));
    expect(n.state.lines.map((l) => l.text), ['back']);
    expect(n.state.status, LogsStatus.idle);
    n.dispose();
  });

  test('the session coming back reopens a stream that had failed', () async {
    final t = failingOnceFake();
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    expect(n.state.status, LogsStatus.error);

    n.setLive(false);
    n.setLive(true);
    await pumpEventQueue();

    expect(t.calls.where((c) => c.method == 'STREAM'), hasLength(2));
    expect(n.state.lines.map((l) => l.text), ['back']);
    expect(n.state.status, LogsStatus.idle);
    n.dispose();
  });

  test('play during a one-off fetch starts following', () async {
    final t = FakeTransport()..onStream('/containers/a/logs', (_) => StreamController<List<int>>().stream);
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();

    n.setFollowing(false);
    n.setTail(100); // a one-off fetch, still open
    n.setFollowing(true);
    await pumpEventQueue();

    final opens = t.calls.where((c) => c.method == 'STREAM').toList();
    expect(opens.last.query!['follow'], 'true');
    expect(opens.last.query!['tail'], '100');
    expect(opens, hasLength(3)); // the first follow, the one-off fetch, the follow that replaces it
    expect(n.state.status, LogsStatus.streaming);
    n.dispose();
  });

  test('a tail change while paused and away is fetched when the session returns', () async {
    final t = FakeTransport()..onStream('/containers/a/logs', (_) => StreamController<List<int>>().stream);
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    List<RecordedCall> opens() => t.calls.where((c) => c.method == 'STREAM').toList();

    n.setFollowing(false);
    n.setLive(false);
    n.setTail(100);
    await pumpEventQueue();
    expect(opens(), hasLength(1)); // nothing is fetched while the session is away

    n.setLive(true);
    await pumpEventQueue();
    expect(opens(), hasLength(2));
    final q = opens().last.query!;
    expect(q['tail'], '100');
    expect(q['follow'], 'false');
    expect(q.containsKey('since'), isFalse);
    expect(n.state.following, isFalse);
    n.dispose();
  });

  test('a tail change while following and away comes with the stream that reopens, and a later pause fetches nothing',
      () async {
    final t = FakeTransport()..onStream('/containers/a/logs', (_) => StreamController<List<int>>().stream);
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    List<RecordedCall> opens() => t.calls.where((c) => c.method == 'STREAM').toList();

    n.setLive(false);
    n.setTail(100);
    n.setLive(true); // the follow reopens with the new tail: no one-off fetch is owed any more
    await pumpEventQueue();
    expect(opens(), hasLength(2));
    expect(opens().last.query!['tail'], '100');
    expect(opens().last.query!['follow'], 'true');

    n.setFollowing(false);
    await pumpEventQueue();
    expect(opens(), hasLength(2));
    expect(n.state.status, LogsStatus.paused);
    n.dispose();
  });

  test('a tail change made up when the session returned is not fetched again on the next return', () async {
    final t = FakeTransport()
      ..onStream('/containers/a/logs', (call) {
        // Like the daemon: a follow stays open, a one-off fetch ends.
        if (call.query!['follow'] == 'true') return StreamController<List<int>>().stream;
        return Stream.value(frame(1, utf8.encode('${ts(1)} one\n')));
      });
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    List<RecordedCall> opens() => t.calls.where((c) => c.method == 'STREAM').toList();

    n.setFollowing(false);
    n.setLive(false);
    n.setTail(100);
    n.setLive(true); // the one-off fetch that was owed
    await pumpEventQueue();
    expect(opens(), hasLength(2));
    expect(opens().last.query!['follow'], 'false');
    expect(n.state.status, LogsStatus.idle); // it ran to its end
    expect(n.state.lines.single.text, 'one');

    n.setLive(false);
    n.setLive(true); // nothing is owed any more
    await pumpEventQueue();
    expect(opens(), hasLength(2));
    expect(n.state.lines.single.text, 'one');
    n.dispose();
  });

  test('a one-off fetch cut short by the session is made up from the cursor', () async {
    final controllers = <StreamController<List<int>>>[];
    final t = FakeTransport()
      ..onStream('/containers/a/logs', (_) {
        final c = StreamController<List<int>>();
        controllers.add(c);
        return c.stream;
      });
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    List<RecordedCall> opens() => t.calls.where((c) => c.method == 'STREAM').toList();

    n.setFollowing(false);
    n.setTail(100); // the one-off fetch
    controllers.last.add(frame(1, utf8.encode('${ts(7)} seven\n')));
    await pumpEventQueue();
    expect(n.state.lines.single.text, 'seven');

    n.setLive(false); // the session drops before the fetch is done
    n.setLive(true);
    await pumpEventQueue();

    expect(opens(), hasLength(3));
    final q = opens().last.query!;
    expect(q['follow'], 'false');
    expect(q['since'], formatUnixNanos(base + 7));
    expect(n.state.following, isFalse);
    n.dispose();
  });

  test('retry is ignored while the session is away', () async {
    final t = FakeTransport()..onStream('/containers/a/logs', (_) => StreamController<List<int>>().stream);
    final n = LogsNotifier(() => DockerApiClient(t), 'a', false);
    await pumpEventQueue();
    List<RecordedCall> opens() => t.calls.where((c) => c.method == 'STREAM').toList();

    n.setLive(false);
    n.retry();
    await pumpEventQueue();
    expect(opens(), hasLength(1));
    expect(n.state.status, LogsStatus.reconnecting);

    n.setLive(true); // the stream restarts by itself
    n.retry(); // and Retry works again
    await pumpEventQueue();
    expect(opens(), hasLength(3));
    n.dispose();
  });

  test('a resume keeps a new line that shares the cursor timestamp', () {
    fakeAsync((async) {
      final controllers = <StreamController<List<int>>>[];
      final t = FakeTransport()
        ..onStream('/containers/a/logs', (_) {
          final c = StreamController<List<int>>();
          controllers.add(c);
          return c.stream;
        });
      final n = LogsNotifier(() => DockerApiClient(t), 'a', false, policy: ReconnectPolicy(jitter: 0));
      async.flushMicrotasks();
      void send(String lines) {
        controllers.last.add(frame(1, utf8.encode(lines)));
        async.flushMicrotasks();
      }

      // Breaks the stream with a retryable error; the supervisor reopens it.
      void cut() {
        controllers.last.addError(const DockerError(DockerErrorKind.network, 'reset'));
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 1));
      }

      Iterable<String> shown() => n.state.lines.map((l) => l.text);

      send('${ts(1)} a\n');
      cut();
      send('${ts(1)} a\n${ts(1)} b\n${ts(2)} c\n'); // b is new and carries the stamp of a
      expect(shown(), ['a', 'b', 'c']);

      cut();
      send('${ts(1)} a\n${ts(1)} b\n${ts(2)} c\n${ts(3)} d\n');
      expect(shown(), ['a', 'b', 'c', 'd']); // b is not shown twice

      // Two lines already shown at the cursor: both are repeats, a third one is new.
      send('${ts(3)} e\n');
      cut();
      send('${ts(3)} d\n${ts(3)} e\n${ts(3)} f\n${ts(4)} g\n');
      expect(shown(), ['a', 'b', 'c', 'd', 'e', 'f', 'g']);
      expect(t.calls.where((c) => c.method == 'STREAM'), hasLength(4));
      n.dispose();
    });
  });

  test('the line timestamp is the daemon stamp in UTC, to the microsecond', () async {
    final client = DockerApiClient(chunksFake([frame(1, utf8.encode('2026-01-02T03:04:05.123456789Z hello\n'))]));
    final n = LogsNotifier(() => client, 'a', false);
    await pumpEventQueue();
    expect(n.state.lines.single.timestamp, DateTime.utc(2026, 1, 2, 3, 4, 5, 123, 456));
    n.dispose();
  });

  group('what the program wrote', () {
    Future<LogsNotifier> shown(List<List<int>> chunks) async {
      final n = LogsNotifier(() => DockerApiClient(chunksFake(chunks)), 'a', false);
      await pumpEventQueue();
      addTearDown(n.dispose);
      return n;
    }

    test('characters and codes that are split between chunks arrive whole', () async {
      final bytes = utf8.encode('${ts(1)} \u00e9 \u{1F433} \x1b[32mgreen\x1b[0m\n');
      for (var cut = 1; cut < bytes.length; cut++) {
        final n = await shown([frame(1, bytes.sublist(0, cut)), frame(1, bytes.sublist(cut))]);
        expect(n.state.lines.single.text, '\u00e9 \u{1F433} green', reason: 'cut at $cut');
        expect(n.state.lines.single.runs, hasLength(1), reason: 'cut at $cut');
      }
    });

    test('a style goes on to the next line of its own stream only', () async {
      final n = await shown([
        frame(1, utf8.encode('${ts(1)} \x1b[32mone\n')),
        frame(2, utf8.encode('${ts(2)} err\n')),
        frame(1, utf8.encode('${ts(3)} two\x1b[0m\n${ts(4)} three\n')),
      ]);
      expect(n.state.lines.map((l) => l.runs.length), [1, 0, 1, 0]);
    });

    test('a new tail starts plain, and never uses a number twice', () async {
      final n = await shown([frame(1, utf8.encode('${ts(1)} plain\n${ts(2)} \x1b[32mgreen\n'))]);
      final first = n.state.lines.map((l) => l.seq).toSet();
      expect(first, hasLength(2));
      n.setTail(100);
      await pumpEventQueue();
      expect(n.state.lines.map((l) => l.text), ['plain', 'green']);
      expect(n.state.lines.first.runs, isEmpty);
      expect(first.intersection(n.state.lines.map((l) => l.seq).toSet()), isEmpty);
    });

    test('a terminal\'s line ends and progress bars', () async {
      final n = await shown([frame(1, utf8.encode('${ts(1)} line\r\n${ts(2)} 10%\r50%\r100%\n'))]);
      expect(n.state.lines.map((l) => l.text), ['line', '100%']);
      expect(n.snapshot(), 'line\n100%');
    });
  });

  group('matches', () {
    late StreamController<List<int>> logs;
    late LogsNotifier n;
    setUp(() async {
      logs = StreamController<List<int>>();
      n = LogsNotifier(() => DockerApiClient(FakeTransport.streaming(logs.stream)), 'a', false);
      await pumpEventQueue();
    });
    tearDown(() => n.dispose());
    Future<void> send(Iterable<String> lines) async {
      logs.add(frame(1, utf8.encode('${lines.join('\n')}\n')));
      await pumpEventQueue();
    }

    String? currentText() {
      final c = n.state.current;
      if (c == null) return null;
      final m = n.state.matches[c];
      return n.state.lines.firstWhere((l) => l.seq == m.seq).text;
    }

    test('a search keeps every line and starts at the newest match', () async {
      await send(['Error one', 'fine', 'an error and an ERROR']);
      n.setSearch('error');
      expect(n.state.visibleLines, hasLength(3));
      expect(n.state.matches.map((m) => (m.seq, m.start, m.end)), [(0, 0, 5), (2, 3, 8), (2, 16, 21)]);
      expect(n.state.current, 2);
    });

    test('previous and next go round at the ends', () async {
      await send(['a1', 'a2', 'a3']);
      n.setSearch('a');
      n.nextMatch();
      expect(n.state.current, 0);
      n.previousMatch();
      expect(n.state.current, 2);
      n.previousMatch();
      expect(n.state.current, 1);
    });

    test('nothing found, and then something', () async {
      await send(['a']);
      n.setSearch('b');
      expect((n.state.matches.length, n.state.current), (0, null));
      n.nextMatch();
      n.previousMatch();
      expect(n.state.current, isNull);
      await send(['b']);
      expect((n.state.matches.length, n.state.current), (1, 0));
      n.setSearch('');
      expect((n.state.matches.length, n.state.current), (0, null));
    });

    test('only the matching lines, when asked for', () async {
      await send(['apple', 'banana', 'cherry']);
      n.setSearch('an');
      n.setOnlyMatches(true);
      expect(n.state.visibleLines.map((l) => l.text), ['banana']); // once, though it matches twice
      n.setSearch('');
      expect(n.state.visibleLines, hasLength(3));
    });

    test('lines that arrive raise the count and keep the current match', () async {
      await send(['m1', 'm2', 'm3']);
      n.setSearch('m');
      n.previousMatch();
      await send(['m4', 'x', 'm5']);
      expect(n.state.matches, hasLength(5));
      expect(currentText(), 'm2');
    });

    test('old lines that drop out: the same match, then the nearest later one, then none', () async {
      await send(['m1', 'm2', for (var i = 0; i < kLogBufferCap - 3; i++) 'x', 'm3']);
      n.setSearch('m');
      n.previousMatch(); // m2
      await send(['x']);
      expect((n.state.matches.length, currentText()), (2, 'm2'));
      await send(['x']);
      expect((n.state.matches.length, currentText()), (1, 'm3'));
      await send([for (var i = 0; i < kLogBufferCap; i++) 'x']);
      expect((n.state.matches.length, n.state.current), (0, null));
    });

    test('while someone reads further up, old lines stay for longer', () async {
      n.setHolding(true);
      await send([for (var i = 0; i < kLogBufferCap + 10; i++) 'line$i']);
      expect(n.state.lines.first.text, 'line0');
      await send([for (var i = 0; i < 2 * kLogBufferCap; i++) 'more$i']);
      expect(n.state.lines, hasLength(2 * kLogBufferCap)); // but not for ever
      n.setSearch('more');
      n.setHolding(false);
      expect(n.state.lines, hasLength(kLogBufferCap));
      expect(n.state.matches, hasLength(kLogBufferCap));
    });

    test('a full buffer with a search is quick to add to', () async {
      await send([for (var i = 0; i < kLogBufferCap; i++) 'an error in line $i that is about as long as most lines are']);
      n.setSearch('error');
      final watch = Stopwatch()..start();
      for (var i = 0; i < 1000; i++) {
        logs.add(frame(1, utf8.encode('another error $i\n')));
        await Future<void>.delayed(Duration.zero);
      }
      expect(watch.elapsedMilliseconds, lessThan(1000));
      expect(n.state.lines.last.text, 'another error 999');
      expect(n.state.matches, hasLength(kLogBufferCap));
    });

    test('a new tail forgets the matches of the old lines', () async {
      var opens = 0;
      final again = FakeTransport()
        ..onStream('/containers/a/logs', (_) => Stream.value(frame(1, utf8.encode(++opens == 1 ? 'm1\nm2\n' : 'x\nm3\n'))));
      final other = LogsNotifier(() => DockerApiClient(again), 'a', false);
      addTearDown(other.dispose);
      await pumpEventQueue();
      other.setSearch('m');
      other.setTail(100);
      expect((other.state.matches.length, other.state.current), (0, null));
      await pumpEventQueue();
      expect((other.state.matches.length, other.state.current), (1, 0));
    });
  });
}
