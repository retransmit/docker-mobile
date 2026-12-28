import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:docker_mobile/src/api/docker_error.dart';
import 'package:http/http.dart' show ClientException;
import 'package:web_socket_channel/web_socket_channel.dart' show WebSocketChannelException;

void main() {
  group('fromResponse', () {
    test('maps status families to kinds', () {
      expect(DockerError.fromResponse(401, '').kind, DockerErrorKind.unauthorized);
      expect(DockerError.fromResponse(403, '').kind, DockerErrorKind.unauthorized);
      expect(DockerError.fromResponse(404, '').kind, DockerErrorKind.notFound);
      expect(DockerError.fromResponse(409, '').kind, DockerErrorKind.conflict);
      expect(DockerError.fromResponse(400, '').kind, DockerErrorKind.badRequest);
      expect(DockerError.fromResponse(500, '').kind, DockerErrorKind.server);
      expect(DockerError.fromResponse(503, '').kind, DockerErrorKind.server);
      expect(DockerError.fromResponse(599, '').kind, DockerErrorKind.server);
      expect(DockerError.fromResponse(600, '').kind, DockerErrorKind.unknown);
      expect(DockerError.fromResponse(418, '').kind, DockerErrorKind.unknown);
      expect(DockerError.fromResponse(404, '').statusCode, 404);
    });

    test('parses the daemon JSON message', () {
      final e = DockerError.fromResponse(404, '{"message":"No such container: web"}');
      expect(e.message, 'No such container: web');
      expect(e.toString(), 'No such container: web');
    });

    test('the end of a long daemon message stays: it says what is wrong', () {
      final id = '0123456789ab${'c' * 52}';
      final e = DockerError.fromResponse(500,
          '{"message":"driver failed programming external connectivity on endpoint web ($id): Bind for 127.0.0.1:80 failed: port is already allocated"}');
      expect(e.message, 'driver failed programming external connectivity on endpoint web (0123456789ab): Bind for 127.0.0.1:80 failed: port is already allocated');
      final long = DockerError.fromResponse(500, '{"message":"start ${'x' * 900} the end"}').message;
      expect(long, allOf(startsWith('start '), contains(' ... '), endsWith(' the end')));
      expect(long.length, lessThan(420));
    });

    test('plain text body becomes the message, clipped to 200 chars', () {
      expect(DockerError.fromResponse(500, '  boom  ').message, 'boom');
      final long = 'x' * 500;
      expect(DockerError.fromResponse(500, long).message.length, 203); // 200 + '...'
    });

    test('empty body falls back to the label', () {
      expect(DockerError.fromResponse(500, '').message, 'Daemon error (HTTP 500)');
      expect(DockerError.fromResponse(401, '').message, 'Unauthorized - check the token or certificate');
      expect(DockerError.fromResponse(404, '   ').message, 'Not found');
    });

    test('html body falls back to the label', () {
      const html = '<html><head><title>502 Bad Gateway</title></head><body>nginx</body></html>';
      expect(DockerError.fromResponse(502, html).message, 'Daemon error (HTTP 502)');
    });

    test('JSON without a message field falls back to the raw text', () {
      expect(DockerError.fromResponse(500, '{"error":"x"}').message, '{"error":"x"}');
    });
  });

  group('fromException', () {
    test('timeout', () {
      final e = DockerError.fromException(TimeoutException('t'));
      expect(e.kind, DockerErrorKind.timeout);
      expect(e.retryable, isTrue);
    });

    test('socket errors are network and keep the OS detail', () {
      final e = DockerError.fromException(
          const SocketException('Connection refused', osError: OSError('Connection refused', 111)));
      expect(e.kind, DockerErrorKind.network);
      expect(e.message, contains('Connection refused'));
      expect(e.retryable, isTrue);
    });

    test('tls handshake and websocket errors are network', () {
      expect(DockerError.fromException(const HandshakeException('bad cert')).kind, DockerErrorKind.network);
      expect(DockerError.fromException(const WebSocketException('closed')).kind, DockerErrorKind.network);
    });

    test('anything else is unknown with its text', () {
      final e = DockerError.fromException(StateError('Not connected'));
      expect(e.kind, DockerErrorKind.unknown);
      expect(e.message, 'Bad state: Not connected');
      expect(e.retryable, isFalse);
    });

    test('a reply that is not JSON reads as an unexpected response, never as markup', () {
      final e = DockerError.fromException(const FormatException('<html>...'));
      expect(e.kind, DockerErrorKind.unknown);
      expect(e.message, 'Unexpected response from the daemon');
    });

    test('a DockerError passes through unchanged; wrap is idempotent', () {
      const original = DockerError(DockerErrorKind.conflict, 'busy', statusCode: 409);
      expect(identical(DockerError.fromException(original), original), isTrue);
      expect(identical(DockerError.wrap(original), original), isTrue);
      expect(DockerError.wrap(TimeoutException('t')).kind, DockerErrorKind.timeout);
    });

    test('http ClientException and WebSocketChannelException are network and retryable', () {
      final c = DockerError.fromException(ClientException('Connection closed while receiving data'));
      expect(c.kind, DockerErrorKind.network);
      expect(c.retryable, isTrue);
      expect(c.message, contains('Connection closed'));
      final w = DockerError.fromException(WebSocketChannelException('connect failed'));
      expect(w.kind, DockerErrorKind.network);
      expect(w.retryable, isTrue);
    });

    test('a wrapped websocket upgrade rejection maps through the status table', () {
      final unauthorized =
          DockerError.fromException(WebSocketChannelException.from(const WebSocketException('not upgraded', 401)));
      expect(unauthorized.kind, DockerErrorKind.unauthorized);
      expect(unauthorized.statusCode, 401);
      expect(unauthorized.retryable, isFalse);
      expect(unauthorized.message, contains('Unauthorized'));
      final notFound =
          DockerError.fromException(WebSocketChannelException.from(const WebSocketException('not upgraded', 404)));
      expect(notFound.kind, DockerErrorKind.notFound);
      expect(notFound.statusCode, 404);
      final server =
          DockerError.fromException(WebSocketChannelException.from(const WebSocketException('not upgraded', 503)));
      expect(server.kind, DockerErrorKind.server);
      expect(server.retryable, isTrue);
    });

    test('a wrapped socket failure stays network', () {
      final e = DockerError.fromException(WebSocketChannelException.from(const SocketException('refused')));
      expect(e.kind, DockerErrorKind.network);
      expect(e.retryable, isTrue);
      expect(e.message, contains('Cannot reach the daemon'));
    });

    test('an inner-less channel exception is network with its message', () {
      final e = DockerError.fromException(WebSocketChannelException('connect failed'));
      expect(e.kind, DockerErrorKind.network);
      expect(e.message, 'connect failed');
      expect(DockerError.fromException(WebSocketChannelException()).message, 'WebSocket connection failed');
    });

    test('tls handshake message includes the OS detail when present', () {
      final withDetail = DockerError.fromException(const HandshakeException(
          'Handshake error in client', OSError('CERTIFICATE_VERIFY_FAILED: self signed certificate', 1)));
      expect(withDetail.message, contains('CERTIFICATE_VERIFY_FAILED'));
      final withoutDetail = DockerError.fromException(const HandshakeException('Handshake error in client'));
      expect(withoutDetail.message, contains('Handshake error in client'));
    });

    test('every mapped message is clipped', () {
      final long = 'x' * 500;
      for (final e in <Object>[
        SocketException(long),
        HandshakeException('h', OSError(long)),
        HandshakeException(long),
        TlsException(long),
        WebSocketException(long),
        HttpException(long),
        ClientException(long),
        WebSocketChannelException(long),
      ]) {
        final message = DockerError.fromException(e).message;
        expect(message, hasLength(203), reason: '${e.runtimeType}');
        expect(message, endsWith('...'), reason: '${e.runtimeType}');
      }
    });
  });

  test('retryable table', () {
    for (final k in DockerErrorKind.values) {
      final expected = k == DockerErrorKind.network || k == DockerErrorKind.timeout || k == DockerErrorKind.server;
      expect(DockerError(k, 'm').retryable, expected, reason: '$k');
    }
  });
}
