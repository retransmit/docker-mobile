import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:dartssh2/dartssh2.dart' show SSHStateError;
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:docker_mobile/src/api/docker_error.dart';
import 'package:docker_mobile/src/transport/ssh/ssh_connection.dart';
import 'package:docker_mobile/src/transport/ssh/ssh_transport.dart';
import 'package:docker_mobile/src/transport/timeouts.dart';

Duplex _duplex(List<int> response, List<int> written, {void Function()? onClose}) => Duplex(
      input: Stream.value(response),
      add: written.addAll,
      close: () async => onClose?.call(),
    );

void main() {
  test('get builds the request line + parses the response; no Authorization', () async {
    final written = <int>[];
    final t = SshTransport(openDuplex: () async =>
        _duplex(ascii.encode('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n[]'), written));
    final resp = await t.get('/containers/json', query: {'all': 'true'});
    expect(resp.statusCode, 200);
    expect(resp.body, '[]');
    final reqText = ascii.decode(written);
    expect(reqText.contains('GET /containers/json?all=true HTTP/1.1'), isTrue);
    expect(reqText.toLowerCase().contains('authorization'), isFalse);
  });

  test('post sends a JSON body + Content-Length', () async {
    final written = <int>[];
    final t = SshTransport(openDuplex: () async =>
        _duplex(ascii.encode('HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n'), written));
    await t.post('/x', body: {'k': 'v'});
    final reqText = ascii.decode(written);
    expect(reqText.contains('POST /x HTTP/1.1'), isTrue);
    expect(reqText.contains('Content-Type: application/json'), isTrue);
    expect(reqText.endsWith('{"k":"v"}'), isTrue);
  });

  test('an upload on a channel that never opens can be stopped, and ends by itself', () async {
    final opening = Completer<Duplex>();
    var closed = false;
    final t = SshTransport(openDuplex: () => opening.future);
    final cancel = Completer<void>();
    final put = expectLater(t.put('/x', body: const Stream.empty(), length: 0, cancel: cancel.future), throwsA(isA<DockerError>()));
    cancel.complete();
    await put;
    opening.complete(_duplex(const [], [], onClose: () => closed = true));
    await pumpEventQueue();
    expect(closed, isTrue);
    fakeAsync((time) {
      Object? error;
      SshTransport(openDuplex: () => Completer<Duplex>().future)
          .put('/x', body: const Stream.empty(), length: 0)
          .then((_) {}, onError: (Object e) {
        error = e;
      });
      time.elapse(const Duration(minutes: 2));
      expect(error, isA<DockerError>());
    });
  });

  test('delete passes query', () async {
    final written = <int>[];
    final t = SshTransport(openDuplex: () async =>
        _duplex(ascii.encode('HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n'), written));
    await t.delete('/containers/x', query: {'force': 'true'});
    expect(ascii.decode(written).contains('DELETE /containers/x?force=true HTTP/1.1'), isTrue);
  });

  test('stream yields body bytes and closes the channel on cancel', () async {
    final input = StreamController<List<int>>();
    var closed = false;
    final conn = Duplex(input: input.stream, add: (_) {}, close: () async => closed = true);
    final t = SshTransport(openDuplex: () async => conn);
    final got = <int>[];
    final sub = t.stream('/c/logs').listen(got.addAll);
    input.add(ascii.encode('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n'));
    await pumpEventQueue();
    input.add(ascii.encode('5\r\nhello\r\n'));
    await pumpEventQueue();
    expect(utf8.decode(got), 'hello');
    await sub.cancel();
    expect(closed, isTrue);
    await input.close();
  });

  test('stream surfaces a non-200 as DockerError', () async {
    final t = SshTransport(openDuplex: () async =>
        _duplex(ascii.encode('HTTP/1.1 404 Not Found\r\nContent-Length: 3\r\n\r\nno!'), <int>[]));
    expect(t.stream('/c/logs').first,
        throwsA(isA<DockerError>().having((e) => e.statusCode, 'statusCode', 404)));
  });

  test('execAttach hijacks: sends Upgrade + body, output is the raw remainder', () async {
    final written = <int>[];
    final t = SshTransport(openDuplex: () async => _duplex(
        ascii.encode('HTTP/1.1 101 UPGRADED\r\nUpgrade: tcp\r\n\r\nshell-output'), written));
    final ch = await t.execAttach('exec1', cols: 80, rows: 24);
    final reqText = ascii.decode(written);
    expect(reqText.contains('POST /exec/exec1/start HTTP/1.1'), isTrue);
    expect(reqText.contains('Connection: Upgrade'), isTrue);
    expect(reqText.contains('Upgrade: tcp'), isTrue);
    expect(reqText.contains('{"Detach":false,"Tty":true}'), isTrue);
    expect(utf8.decode(await ch.output.first), 'shell-output');
  });

  test('buffered calls are not bounded by the transport', () {
    fakeAsync((async) {
      var closed = false;
      final conn = Duplex(input: StreamController<List<int>>().stream, add: (_) {}, close: () async => closed = true);
      final t = SshTransport(openDuplex: () async => conn, headerTimeout: const Duration(seconds: 5));
      Object? err;
      t.get('/x').then((_) {}, onError: (Object e) { err = e; });
      async.elapse(const Duration(minutes: 5));
      expect(err, isNull, reason: 'the API client, not the transport, bounds buffered calls');
      expect(async.pendingTimers, isEmpty);
      expect(closed, isFalse, reason: 'the call is still pending, so its channel stays open');
    });
  });

  test('stream times out when headers never arrive and closes the channel', () {
    fakeAsync((async) {
      var closed = false;
      final conn = Duplex(input: StreamController<List<int>>().stream, add: (_) {}, close: () async => closed = true);
      final t = SshTransport(openDuplex: () async => conn, headerTimeout: const Duration(seconds: 5));
      Object? err;
      t.stream('/x').listen((_) {}, onError: (Object e) => err = e);
      async.elapse(const Duration(seconds: 6));
      expect(err, isA<DockerError>().having((e) => e.kind, 'kind', DockerErrorKind.timeout));
      expect(closed, isTrue);
    });
  });

  test('a stream that gets no headers reports a daemon timeout, in the words of the other transports', () {
    fakeAsync((async) {
      final conn = Duplex(input: StreamController<List<int>>().stream, add: (_) {}, close: () async {});
      final t = SshTransport(openDuplex: () async => conn, headerTimeout: const Duration(seconds: 5));
      Object? err;
      t.stream('/x').listen((_) {}, onError: (Object e) => err = e);
      async.elapse(const Duration(seconds: 6));
      // The SSH connection is up and the request went out: it is the daemon that did not answer.
      expect(
        err,
        isA<DockerError>()
            .having((e) => e.kind, 'kind', DockerErrorKind.timeout)
            .having((e) => e.message, 'message', 'Timed out waiting for the daemon'),
      );
    });
  });

  test('stream times out when the channel never opens', () {
    fakeAsync((async) {
      final t = SshTransport(openDuplex: () => Completer<Duplex>().future, headerTimeout: const Duration(seconds: 5));
      Object? err;
      t.stream('/x').listen((_) {}, onError: (Object e) => err = e);
      async.elapse(const Duration(seconds: 6));
      expect(err, isA<DockerError>().having((e) => e.kind, 'kind', DockerErrorKind.timeout));
    });
  });

  test('a channel that opens after the deadline is closed without sending the request', () {
    fakeAsync((async) {
      final opening = Completer<Duplex>();
      final t = SshTransport(openDuplex: () => opening.future, headerTimeout: const Duration(seconds: 5));
      Object? err;
      t.stream('/x').listen((_) {}, onError: (Object e) => err = e);
      async.elapse(const Duration(seconds: 6));
      expect(err, isA<DockerError>().having((e) => e.kind, 'kind', DockerErrorKind.timeout));
      var closed = false;
      final written = <int>[];
      opening.complete(Duplex(
          input: StreamController<List<int>>().stream, add: written.addAll, close: () async => closed = true));
      async.flushMicrotasks();
      expect(closed, isTrue, reason: 'nobody will read the late channel, so it must not leak');
      expect(written, isEmpty);
    });
  });

  test('a stream cancelled while its channel opens closes the channel without sending the request', () {
    fakeAsync((async) {
      final opening = Completer<Duplex>();
      final t = SshTransport(openDuplex: () => opening.future);
      final sub = t.stream('/x').listen((_) {});
      async.flushMicrotasks();
      sub.cancel();
      var requestSent = false;
      var closed = false;
      opening.complete(Duplex(
          input: StreamController<List<int>>().stream,
          add: (_) => requestSent = true,
          close: () async => closed = true));
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 3));
      expect(closed, isTrue, reason: 'nobody will read the late channel, so it must not leak');
      expect(requestSent, isFalse);
    });
  });

  test('a stream cancelled while waiting for headers closes the channel quietly', () {
    fakeAsync((async) {
      var closed = false;
      final input = StreamController<List<int>>();
      final t = SshTransport(
        openDuplex: () async => Duplex(
          input: input.stream,
          add: (_) {},
          close: () async {
            closed = true;
            // Like a real channel, closing it ends its output, so the pending
            // head read fails; that failure must not surface as an uncaught error.
            unawaited(input.close());
          },
        ),
        headerTimeout: const Duration(seconds: 5),
      );
      final sub = t.stream('/x').listen((_) {});
      async.flushMicrotasks();
      sub.cancel();
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 6)); // past the header budget as well
      expect(closed, isTrue);
    });
  });

  test('execAttach times out when the channel never opens', () {
    fakeAsync((async) {
      final t = SshTransport(openDuplex: () => Completer<Duplex>().future, headerTimeout: const Duration(seconds: 5));
      Object? err;
      t.execAttach('e1', cols: 80, rows: 24).then((_) {}, onError: (Object e) { err = e; });
      async.elapse(const Duration(seconds: 6));
      expect(err, isA<DockerError>().having((e) => e.kind, 'kind', DockerErrorKind.timeout));
    });
  });

  test('a failed dial surfaces as DockerError.network', () async {
    final t = SshTransport(openDuplex: () async => throw const SocketException('gone'));
    expect(t.get('/x'), throwsA(isA<DockerError>().having((e) => e.kind, 'kind', DockerErrorKind.network)));
  });

  test('a failed exec dial surfaces as DockerError.network', () async {
    final t = SshTransport(openDuplex: () async => throw const SocketException('gone'));
    expect(t.execAttach('e1', cols: 80, rows: 24),
        throwsA(isA<DockerError>().having((e) => e.kind, 'kind', DockerErrorKind.network)));
  });

  test('pull headers that arrive after the stream header budget still deliver the body', () {
    fakeAsync((async) {
      final input = StreamController<List<int>>();
      final t = SshTransport(openDuplex: () async => Duplex(input: input.stream, add: (_) {}, close: () async {}));
      final got = <int>[];
      Object? err;
      t.postStream('/images/create').listen(got.addAll, onError: (Object e) => err = e);
      async.elapse(const Duration(seconds: 31));
      input.add(ascii.encode('HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello'));
      async.flushMicrotasks();
      expect(utf8.decode(got), 'hello');
      expect(err, isNull);
    });
  });

  test('pull headers that never arrive time out after the long budget', () {
    fakeAsync((async) {
      var closed = false;
      final conn = Duplex(input: StreamController<List<int>>().stream, add: (_) {}, close: () async => closed = true);
      final t = SshTransport(openDuplex: () async => conn);
      Object? err;
      t.postStream('/images/create').listen((_) {}, onError: (Object e) => err = e);
      async.elapse(kLongRequestTimeout - const Duration(seconds: 1));
      expect(err, isNull);
      async.elapse(const Duration(seconds: 2));
      expect(err, isA<DockerError>().having((e) => e.kind, 'kind', DockerErrorKind.timeout));
      expect(closed, isTrue);
    });
  });

  test('a dropped SSH connection surfaces as DockerError.network on buffered calls', () async {
    final t = SshTransport(openDuplex: () async => throw SSHStateError('Connection closed while waiting for channel open'));
    await expectLater(
      t.get('/x'),
      throwsA(isA<DockerError>().having((e) => e.kind, 'kind', DockerErrorKind.network)),
    );
  });

  test('a dropped SSH connection surfaces as DockerError.network on streams', () async {
    final t = SshTransport(openDuplex: () async => throw SSHStateError('Connection closed while waiting for channel open'));
    await expectLater(
      t.stream('/events'),
      emitsError(isA<DockerError>().having((e) => e.kind, 'kind', DockerErrorKind.network)),
    );
  });
}
