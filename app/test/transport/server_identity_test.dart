import 'dart:convert';
import 'dart:io';

import 'package:docker_mobile/src/api/docker_error.dart';
import 'package:docker_mobile/src/transport/agent_transport.dart';
import 'package:docker_mobile/src/transport/server_identity.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/agent_server.dart';
import '../support/test_certificates.dart';

void main() {
  test('the fingerprint is the one the agent computes', () {
    final v = jsonDecode(File('../agent/internal/tlsid/testdata/fingerprint.json').readAsStringSync()) as Map;
    expect(fingerprintOfCertificate(base64.decode(v['certificateDerBase64'] as String)), v['fingerprint']);
  });

  test('what is no certificate is refused, wherever it is cut off', () {
    final v = jsonDecode(File('../agent/internal/tlsid/testdata/fingerprint.json').readAsStringSync()) as Map;
    final der = base64.decode(v['certificateDerBase64'] as String);
    for (var n = 0; n < der.length; n++) {
      expect(() => fingerprintOfCertificate(der.sublist(0, n)), throwsFormatException, reason: 'cut at $n');
    }
  });

  test('a fingerprint has exactly one spelling', () {
    final good = fingerprintOfPem(agentCert);
    expect(fingerprintBytes(good), hasLength(32));
    for (final bad in ['', '$good=', good.substring(1), '$good$good', ' $good', '${good.substring(0, 42)}/']) {
      expect(fingerprintBytes(bad), isNull, reason: bad);
    }
    // The last character carries two unused bits.
    final zeros = 'A' * 43;
    expect(fingerprintBytes(zeros), hasLength(32));
    expect(fingerprintBytes('${'A' * 42}B'), isNull);
  });

  group('a pinned agent', () {
    late List<String> seen;
    late HttpServer server;
    Uri? away;
    Future<AgentTransport> against(String chain, String key) async {
      seen = [];
      server = await serveTls(chain, key, (r) async {
        seen.add('${r.method} ${r.uri.path} ${r.headers.value('authorization')}');
        if (WebSocketTransformer.isUpgradeRequest(r)) {
          (await WebSocketTransformer.upgrade(r)).listen((_) {});
          return;
        }
        if (r.uri.path == '/away') {
          await r.response.redirect(away!);
          return;
        }
        r.response.write('hello');
        await r.response.close();
      });
      addTearDown(() => server.close(force: true));
      final t = AgentTransport(
        baseUri: Uri.parse('https://127.0.0.1:${server.port}'),
        token: 'secret',
        pinnedFingerprint: fingerprintOfPem(agentCert),
      );
      addTearDown(t.close);
      return t;
    }

    Matcher identity() => throwsA(predicate(
        (e) => DockerError.wrap(e!).cause is ServerIdentityException && !DockerError.wrap(e).retryable, 'an identity error'));

    test('is reached by requests, streams and terminals', () async {
      final t = await against(agentCert, agentKey);
      expect((await t.get('/x')).body, 'hello');
      expect(utf8.decode((await t.stream('/y').toList()).expand((e) => e).toList()), 'hello');
      expect(utf8.decode((await t.postStream('/z').toList()).expand((e) => e).toList()), 'hello');
      final terminal = await t.execAttach('e1', cols: 80, rows: 24);
      await terminal.close();
      expect(seen, ['GET /x Bearer secret', 'GET /y Bearer secret', 'POST /z Bearer secret', 'GET /exec/e1/ws Bearer secret']);
    });

    for (final (what, chain, key) in [
      ('another key under the same name', otherCert, otherKey),
      ("a certificate with the agent's own behind it", mitmChain, mitmKey),
    ]) {
      test('is not mistaken for a server with $what, which is sent nothing', () async {
        final t = await against(chain, key);
        await expectLater(t.get('/x'), identity());
        await expectLater(t.post('/x'), identity());
        await expectLater(t.delete('/x'), identity());
        await expectLater(t.stream('/x').toList(), identity());
        await expectLater(t.postStream('/x').toList(), identity());
        await expectLater(t.execAttach('e1', cols: 1, rows: 1), identity());
        expect(seen, isEmpty);
      });
    }

    test('cannot send the phone anywhere else', () async {
      final reached = <String>[];
      final plain = await HttpServer.bind('127.0.0.1', 0);
      final same = await serveTls(agentCert, agentKey, (r) {
        reached.add('tls');
        r.response.close();
      });
      addTearDown(() => plain.close(force: true));
      addTearDown(() => same.close(force: true));
      plain.listen((r) {
        reached.add('plain');
        r.response.close();
      });
      final t = await against(agentCert, agentKey);
      for (final to in ['http://127.0.0.1:${plain.port}/', 'https://127.0.0.1:${same.port}/']) {
        away = Uri.parse(to);
        await expectLater(t.get('/away'), throwsA(predicate((e) => '$e'.contains('another address'))));
      }
      expect(reached, isEmpty);
    });
  });

  test('without a pin a self-signed certificate is an identity to ask about', () async {
    var requests = 0;
    final server = await serveTls(agentCert, agentKey, (_) => requests++);
    addTearDown(() => server.close(force: true));
    final t = AgentTransport(baseUri: Uri.parse('https://127.0.0.1:${server.port}'), token: 'secret');
    addTearDown(t.close);
    await expectLater(
      t.get('/x'),
      throwsA(isA<ServerIdentityException>()
          .having((e) => e.presented, 'presented', fingerprintOfPem(agentCert))
          .having((e) => e.expected, 'expected', isNull)),
    );
    expect(requests, 0);
  });

  test('a certificate that somebody else signed is not offered for trust', () async {
    final server = await serveTls(mitmChain, mitmKey, (_) {});
    addTearDown(() => server.close(force: true));
    final t = AgentTransport(baseUri: Uri.parse('https://127.0.0.1:${server.port}'), token: 'secret');
    addTearDown(t.close);
    await expectLater(t.get('/x'), throwsA(isA<HandshakeException>()));
  });

  test('plain HTTP still works', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      r.response.write('plain');
      await r.response.close();
    });
    final t = AgentTransport(baseUri: Uri.parse('http://127.0.0.1:${server.port}'), token: 'secret');
    addTearDown(t.close);
    expect((await t.get('/x')).body, 'plain');
  });
}
