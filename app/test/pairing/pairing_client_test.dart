import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:docker_mobile/src/pairing/pairing_client.dart';
import 'package:docker_mobile/src/pairing/pairing_link.dart';
import 'package:docker_mobile/src/pairing/pairing_proof.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/transport/server_identity.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/agent_server.dart';
import '../support/test_certificates.dart';

const _code = 'K7QM2XPA9TRC';
String _b64(List<int> b) => base64Url.encode(b).replaceAll('=', '');
List<int> _unb64(Object? s) => base64Url.decode(base64Url.normalize(s! as String));

/// The agent's side of a pairing: checks the phone's proof against
/// [identity], its own certificate, and proves itself in turn.
class _Agent {
  _Agent({this.identity = '', this.code = _code});
  final String identity;
  final String code;

  /// Overrides fields of a good answer.
  Map<String, Object?> change = {};
  final requests = <HttpRequest>[];
  final bodies = <Map<String, dynamic>>[];

  Future<void> handle(HttpRequest r) async {
    requests.add(r);
    final body = jsonDecode(await utf8.decodeStream(r)) as Map<String, dynamic>;
    bodies.add(body);
    final phone = _unb64(body['nonce']);
    final f = identity.isEmpty ? <int>[] : fingerprintBytes(identity)!;
    final key = stretchCode(code, phone);
    if (!sameBytes(_unb64(body['proof']), phoneProof(key, f, phone))) {
      r.response.statusCode = 403;
      r.response.write('{"message":"The pairing code is wrong"}');
    } else {
      final nonce = List.generate(32, (i) => i);
      r.response.write(jsonEncode({
        'nonce': _b64(nonce),
        'proof': _b64(agentProof(key, f, phone, nonce)),
        'token': 'dm1.0a1b2c3d.secret',
        'device': {'id': '0a1b2c3d', 'name': 'x', 'role': 'readonly'},
        ...change,
      }));
    }
    await r.response.close();
  }
}

Matcher _fails(String words) => throwsA(isA<PairingException>().having((e) => e.message, 'message', contains(words)));

void main() {
  final agentIdentity = fingerprintOfPem(agentCert);

  Future<int> tls(String chain, String key, void Function(HttpRequest) h) async {
    final s = await serveTls(chain, key, h);
    addTearDown(() => s.close(force: true));
    return s.port;
  }

  Future<int> plain(void Function(HttpRequest) h) async {
    final s = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => s.close(force: true));
    s.listen(h);
    return s.port;
  }

  Future<AgentCredentials> pair(int port,
          {String? fingerprint, PairingSecurity security = PairingSecurity.agentCertificate, Duration? timeout}) =>
      pairWithAgent(
        PairingRequest(
          security: security,
          host: '127.0.0.1',
          port: port,
          code: _code,
          deviceName: 'Test phone',
          fingerprint: fingerprint,
        ),
        answerTimeout: timeout ?? const Duration(seconds: 20),
      );

  test('with a scanned code: the phone gets its token and keeps the identity', () async {
    final agent = _Agent(identity: agentIdentity);
    final port = await tls(agentCert, agentKey, agent.handle);
    final got = await pair(port, fingerprint: agentIdentity);
    expect(got.baseUri, 'https://127.0.0.1:$port');
    expect(got.token, 'dm1.0a1b2c3d.secret');
    expect(got.pinnedFingerprint, agentIdentity);
    expect(got.role, AgentRole.readonly);
    expect(got.deviceId, '0a1b2c3d');
    expect(agent.bodies.single['name'], 'Test phone');
    expect(agent.bodies.single['v'], 1);
    expect(agent.requests.single.headers.value('authorization'), isNull);
    expect(jsonEncode(agent.bodies.single), isNot(contains(_code)));
  });

  test('with a typed code the identity is learned, and it is the right one', () async {
    final agent = _Agent(identity: agentIdentity);
    expect((await pair(await tls(agentCert, agentKey, agent.handle))).pinnedFingerprint, agentIdentity);
  });

  test('every attempt has a nonce of its own', () async {
    final agent = _Agent(identity: agentIdentity);
    final port = await tls(agentCert, agentKey, agent.handle);
    await pair(port);
    await pair(port);
    expect(agent.bodies[0]['nonce'], isNot(agent.bodies[1]['nonce']));
  });

  test('a scanned code sends nothing to a server with another certificate', () async {
    for (final (chain, key) in [(otherCert, otherKey), (mitmChain, mitmKey)]) {
      final agent = _Agent(identity: agentIdentity);
      final port = await tls(chain, key, agent.handle);
      await expectLater(pair(port, fingerprint: agentIdentity), _fails('Another server answers'));
      expect(agent.requests, isEmpty);
    }
  });

  test('a typed code passed on by someone in between is good for nothing', () async {
    // The one in between shows a certificate of its own and passes the
    // request to the real agent, which knows its own certificate.
    final agent = _Agent(identity: agentIdentity);
    final port = await tls(mitmChain, mitmKey, agent.handle);
    await expectLater(pair(port), _fails('code is wrong'));
    expect(agent.requests, hasLength(1));
  });

  test('a server that does not know the code cannot pass for the agent', () async {
    final port = await tls(otherCert, otherKey, (r) async {
      await r.drain<void>();
      r.response.write(jsonEncode({'nonce': _b64(List.filled(32, 1)), 'proof': _b64(List.filled(32, 2)), 'token': 'dm1.x.y'}));
      await r.response.close();
    });
    await expectLater(pair(port), _fails('could not prove'));
  });

  test("the phone's own proof sent back is no proof", () async {
    final port = await tls(otherCert, otherKey, (r) async {
      final b = jsonDecode(await utf8.decodeStream(r)) as Map;
      r.response.write(jsonEncode({'nonce': b['nonce'], 'proof': b['proof'], 'token': 'dm1.x.y'}));
      await r.response.close();
    });
    await expectLater(pair(port), _fails('could not prove'));
  });

  test('behind a proxy or over plain HTTP the proof carries no certificate, and nothing is pinned', () async {
    final agent = _Agent();
    final got = await pair(await plain(agent.handle), security: PairingSecurity.none);
    expect(got.pinnedFingerprint, isNull);
    expect(got.baseUri, startsWith('http://'));
    // A proxy needs a certificate the phone trusts by itself.
    final other = _Agent();
    await expectLater(pair(await tls(agentCert, agentKey, other.handle), security: PairingSecurity.proxy), _fails('TLS handshake'));
    expect(other.requests, isEmpty);
  });

  test('answers that are not right are refused', () async {
    for (final (change, words) in <(Map<String, Object?>, String)>[
      ({'token': ''}, 'not the answer'),
      ({'token': 5}, 'not the answer'),
      ({'nonce': 'AAAA'}, 'could not prove'),
      ({'proof': 'AAAA'}, 'could not prove'),
      ({'proof': '***'}, 'not the answer'),
      ({'junk': 'x' * 70000}, 'not the answer'),
    ]) {
      final agent = _Agent(identity: agentIdentity)..change = change;
      await expectLater(pair(await tls(agentCert, agentKey, agent.handle)), _fails(words));
    }
  });

  test('what the agent refuses is said in words that help', () async {
    for (final (status, headers, body, words) in [
      (403, <String, String>{}, '{}', 'code is wrong'),
      (404, <String, String>{}, '{}', 'No pairing is in progress'),
      (401, <String, String>{}, '{}', 'too old to pair'),
      (429, {'retry-after': '61'}, '{}', 'in 2 minutes'),
      (429, {'retry-after': 'soon'}, '{}', 'later'),
      (503, <String, String>{}, '{}', 'stopping'),
      (500, <String, String>{}, '{"message":"The agent could not store the new device"}', 'could not store'),
      (302, {'location': 'https://127.0.0.1:1/'}, '', 'another address'),
    ]) {
      var count = 0;
      final port = await plain((r) async {
        count++;
        await r.drain<void>();
        r.response.statusCode = status;
        headers.forEach(r.response.headers.set);
        r.response.write(body);
        await r.response.close();
      });
      await expectLater(pair(port, security: PairingSecurity.none), _fails(words));
      expect(count, 1, reason: 'status $status must not be tried again');
    }
  });

  test('a connection that is lost is not tried again', () async {
    var count = 0;
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(server.close);
    server.listen((s) {
      count++;
      s.listen((_) => s.destroy(), onError: (_) {});
    });
    await expectLater(pair(server.port, security: PairingSecurity.none), throwsA(isA<PairingException>()));
    expect(count, 1);
  });

  test('an answer that does not come ends the attempt', () async {
    final port = await plain((r) => r.drain<void>());
    await expectLater(pair(port, security: PairingSecurity.none, timeout: const Duration(milliseconds: 200)),
        _fails('did not answer in time'));
    // Nor one that trickles in.
    final slow = await plain((r) async {
      await r.drain<void>();
      final t = Timer.periodic(const Duration(milliseconds: 50), (_) => r.response.write(' '));
      r.response.bufferOutput = false;
      unawaited(r.response.done.then((_) => t.cancel(), onError: (_) => t.cancel()));
      addTearDown(t.cancel);
    });
    await expectLater(pair(slow, security: PairingSecurity.none, timeout: const Duration(milliseconds: 300)),
        _fails('did not answer in time'));
  });

  test('nobody there', () async {
    final s = await ServerSocket.bind('127.0.0.1', 0);
    final port = s.port;
    await s.close();
    await expectLater(pair(port), _fails('Cannot reach the agent'));
  });

  test('stretching a code takes a moment, not forever', () {
    final w = Stopwatch()..start();
    stretchCode(_code, List.filled(32, 7));
    // ignore: avoid_print
    print('stretch: ${w.elapsedMilliseconds} ms');
    expect(w.elapsed, lessThan(const Duration(seconds: 10)));
  });
}
