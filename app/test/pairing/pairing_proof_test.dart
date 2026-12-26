import 'dart:convert';
import 'dart:io';

import 'package:docker_mobile/src/pairing/pairing_link.dart';
import 'package:docker_mobile/src/pairing/pairing_proof.dart';
import 'package:docker_mobile/src/transport/server_identity.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _hex(Object? s) => [
      for (var i = 0; i < (s! as String).length; i += 2) int.parse((s as String).substring(i, i + 2), radix: 16),
    ];

void main() {
  final vectors =
      jsonDecode(File('../agent/internal/pairing/testdata/vectors.json').readAsStringSync()) as Map<String, dynamic>;

  test('the proofs are the ones the agent computes', () {
    for (final v in (vectors['proofs'] as List).cast<Map<String, dynamic>>()) {
      final fingerprint = _hex(v['fingerprintHex']), phone = _hex(v['phoneNonceHex']), agent = _hex(v['agentNonceHex']);
      final code = normalizeCode(v['typed'] as String);
      expect(code, v['code']);
      final key = stretchCode(code!, phone);
      expect(key, _hex(v['keyHex']), reason: '${v['name']}');
      expect(phoneProof(key, fingerprint, phone), _hex(v['phoneProofHex']));
      expect(agentProof(key, fingerprint, phone, agent), _hex(v['agentProofHex']));
    }
  });

  test('typed codes are read as the agent reads them', () {
    for (final v in (vectors['normalization'] as List).cast<Map<String, dynamic>>()) {
      expect(normalizeCode(v['input'] as String), v['code'], reason: jsonEncode(v['input']));
    }
  });

  test('links are read as the agent writes them', () {
    for (final v in (vectors['links'] as List).cast<Map<String, dynamic>>()) {
      String? set(String k) => (v[k] as String).isEmpty ? null : v[k] as String;
      final link = PairingLink.parse(v['link'] as String);
      expect(link.host, set('host'));
      expect(link.port?.toString(), set('port'));
      expect(link.fingerprint, set('fingerprint'));
      expect(link.code, v['code']);
      expect(link.name, v['name']);
      expect(link.security,
          set('scheme') == null ? PairingSecurity.agentCertificate : PairingSecurity.values.firstWhere((s) => s != PairingSecurity.agentCertificate && s.scheme == v['scheme']));
    }
  });

  test('a host name beyond ASCII is passed on to be asked about', () {
    final host = PairingLink.parse('dockermobile://pair?v=1&c=K7QM2XPA9TRC&f=${'A' * 43}&h=b%C3%BCcher.de&p=8443').host!;
    expect(host, 'b\u00fccher.de');
    expect(hostProblem(host), contains('xn--'));
  });

  test('a link that is not exactly right is refused', () {
    final f = 'A' * 43;
    const c = 'c=K7QM2XPA9TRC';
    final good = 'dockermobile://pair?v=1&$c&f=$f&h=nas.lan&p=8443&n=nas';
    expect(PairingLink.parse(good).host, 'nas.lan');
    for (final (bad, why) in [
      ('https://pair?v=1&$c&f=$f', 'another scheme'),
      ('dockermobile://other?v=1&$c&f=$f', 'another action'),
      ('dockermobile://pair/x?v=1&$c&f=$f', 'a path'),
      ('dockermobile://a@pair?v=1&$c&f=$f', 'user info'),
      ('dockermobile://pair?$c&f=$f', 'no version'),
      ('dockermobile://pair?v=2&$c&f=$f', 'a newer version'),
      ('$good&v=1', 'the version twice'),
      ('$good&h=evil', 'two hosts'),
      ('dockermobile://pair?v=1&f=$f', 'no code'),
      ('dockermobile://pair?v=1&c=k7qm2xpa9trc&f=$f', 'a code that is not canonical'),
      ('dockermobile://pair?v=1&$c', 'neither certificate nor scheme'),
      ('dockermobile://pair?v=1&$c&f=$f&s=https', 'both'),
      ('dockermobile://pair?v=1&$c&s=ftp', 'an unknown scheme'),
      ('dockermobile://pair?v=1&$c&f=${f}A', 'a long fingerprint'),
      ('dockermobile://pair?v=1&$c&f=${'A' * 42}B', 'a fingerprint not canonical'),
      ('dockermobile://pair?v=1&$c&f=$f&h=a%2Fb', 'a host with a path'),
      ('dockermobile://pair?v=1&$c&f=$f&h=a%40b', 'a host with a user'),
      ('dockermobile://pair?v=1&$c&f=$f&h=a%3A80', 'a host with a port'),
      ('dockermobile://pair?v=1&$c&f=$f&h=', 'an empty host'),
      ('dockermobile://pair?v=1&$c&f=$f&h=a&p=0', 'port 0'),
      ('dockermobile://pair?v=1&$c&f=$f&h=a&p=65536', 'a port too high'),
      ('dockermobile://pair?v=1&$c&f=$f&h=a&p=%2B1', 'a signed port'),
      ('dockermobile://pair?v=1&$c&f=$f&n=%FF', 'broken UTF-8'),
      ('dockermobile://pair?v=1&$c&f=$f&n=${'x' * 3000}', 'far too long'),
      ('', 'nothing'),
    ]) {
      expect(() => PairingLink.parse(bad), throwsFormatException, reason: why);
    }
  });

  test('the name in a link cannot play tricks', () {
    final link = PairingLink.parse(
        'dockermobile://pair?v=1&c=K7QM2XPA9TRC&f=${'A' * 43}&n=${Uri.encodeQueryComponent('a\u202Eb\nc\u0000${'x' * 500}')}');
    expect(link.name, startsWith('abcx'));
    expect(link.name.length, lessThanOrEqualTo(64));
  });

  test('which hosts can be typed', () {
    for (final ok in ['nas', 'my-server.lan', '192.168.1.2', 'a.b.', 'fd12::1', '_x']) {
      expect(hostProblem(ok), isNull, reason: ok);
    }
    for (final bad in ['', 'http://nas', 'nas:80', 'a b', 'a/b', '-a', 'b\u00fccher.de', '[::1]', 'fe80::1::2']) {
      expect(hostProblem(bad), isNotNull, reason: bad);
    }
  });

  test('displayed fingerprints match what the agent prints', () => expect(displayFingerprint('abc'), 'SHA256:abc'));
}
