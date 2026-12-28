import 'dart:async';
import 'dart:io';

import 'package:docker_mobile/src/api/docker_error.dart';
import 'package:docker_mobile/src/transport/agent_transport.dart';
import 'package:docker_mobile/src/transport/ssh/ssh_connection.dart';
import 'package:docker_mobile/src/transport/ssh/ssh_transport.dart';
import 'package:docker_mobile/src/transport/tls_transport.dart';
import 'package:docker_mobile/src/transport/transport.dart';
import 'package:docker_mobile/src/transport/upload.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';

const _chunk = 64 * 1024;

/// A server for all three: over SSH the same bytes go through a plain socket.
class _Server {
  late final HttpServer http;
  final gate = Completer<void>();
  bool slow = false;
  int status = 200;
  int got = 0;
  String? request;
  HttpHeaders? headers;

  Future<void> start() async {
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((r) async {
      request = '${r.method} ${r.uri}';
      headers = r.headers;
      try {
        if (slow) {
          final it = StreamIterator(r);
          if (await it.moveNext()) got += it.current.length;
          await gate.future;
          while (await it.moveNext()) {
            got += it.current.length;
          }
        } else {
          await for (final c in r) {
            got += c.length;
          }
        }
        r.response
          ..statusCode = status
          ..write(status == 200 ? '' : '{"message":"told by Docker"}');
        await r.response.close();
      } catch (_) {}
    }, onError: (_) {});
  }

  Uri get uri => Uri.parse('http://127.0.0.1:${http.port}');

  Transport transport(String kind) => switch (kind) {
        'agent' => AgentTransport(baseUri: uri, token: 'tok'),
        'tls' => TlsTransport(baseUri: uri, client: IOClient(HttpClient())),
        _ => SshTransport(openDuplex: () async {
            final s = await Socket.connect('127.0.0.1', http.port);
            return Duplex(input: s, add: s.add, addStream: (b) => s.addStream(b).then((_) => s.flush()), close: () async => s.destroy());
          }),
      };
}

void main() {
  for (final kind in ['agent', 'tls', 'ssh']) {
    group(kind, () {
      late _Server server;
      late Transport t;
      setUp(() async {
        server = _Server();
        await server.start();
        t = server.transport(kind);
        addTearDown(() async {
          if (!server.gate.isCompleted) server.gate.complete();
          await t.close();
          await server.http.close(force: true);
        });
      });

      test('sends all of it, with its length', () async {
        final r = await t.put('/containers/a/archive',
            query: {'path': '/a b'}, body: Stream.fromIterable([for (var i = 0; i < 20; i++) List.filled(_chunk, i)]), length: 20 * _chunk);
        expect(r.statusCode, 200);
        expect(server.got, 20 * _chunk);
        expect(server.request, startsWith('PUT /containers/a/archive?path=%2Fa'));
        expect(server.headers!.contentLength, 20 * _chunk);
        expect(server.headers!.value('authorization'), kind == 'agent' ? 'Bearer tok' : null);
      });

      test('what Docker says no to comes back', () async {
        server.status = 403;
        final r = await t.put('/x', body: Stream.value([1]), length: 1);
        expect((r.statusCode, r.body), (403, '{"message":"told by Docker"}'));
      });

      test('does not read ahead of a slow server, and can be stopped', () async {
        server.slow = true;
        var read = 0;
        var closed = false;
        Stream<List<int>> body() async* {
          try {
            for (var i = 0; i < 2000; i++) {
              read++;
              yield List.filled(_chunk, 1);
            }
          } finally {
            closed = true;
          }
        }

        final cancel = Completer<void>();
        final put = t.put('/x', body: body(), length: 2000 * _chunk, cancel: cancel.future);
        final failed = expectLater(put, throwsA(isA<DockerError>().having((e) => e.message, 'message', contains('stopped'))));
        await Future<void>.delayed(const Duration(milliseconds: 700));
        expect(read, lessThan(400), reason: 'of 2000 pieces');
        cancel.complete();
        await failed;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(closed, isTrue);
        // The rest of the connection is left alone.
        server
          ..slow = false
          ..got = 0;
        expect((await t.put('/y', body: Stream.value([1]), length: 1)).statusCode, 200);
      });

      test('an error of the file is told as it is', () async {
        Stream<List<int>> body() async* {
          yield [1, 2, 3];
          throw const FormatException('the file is gone');
        }

        await expectLater(t.put('/x', body: body(), length: 100), throwsA(isA<FormatException>()));
      });

      test('a server that goes away ends it', () async {
        server.slow = true;
        Stream<List<int>> body() async* {
          for (var i = 0; i < 2000; i++) {
            yield List.filled(_chunk, 1);
          }
        }

        final put = expectLater(t.put('/x', body: body(), length: 2000 * _chunk), throwsA(anything));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await server.http.close(force: true);
        server.gate.complete();
        await put.timeout(const Duration(seconds: 10));
      });
    });
  }

  test('one that stands still is given up, after all is sent it has longer', () {
    fakeAsync((time) {
      final source = StreamController<List<int>>();
      final body = UploadBody(source.stream, stall: const Duration(seconds: 60), answer: const Duration(minutes: 10));
      var stuck = false;
      body.stuck.then((_) => stuck = true);
      body.read().listen(null);
      for (var i = 0; i < 5; i++) {
        time.elapse(const Duration(seconds: 50));
        source.add([1]);
      }
      expect(stuck, isFalse);
      source.close();
      time.elapse(const Duration(minutes: 9));
      expect(stuck, isFalse);
      time.elapse(const Duration(minutes: 2));
      expect(stuck, isTrue);
    });
  });

}
