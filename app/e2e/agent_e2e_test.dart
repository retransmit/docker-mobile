// The app's own code against a real agent in front of a real Docker daemon.
// Not part of `flutter test`: it needs an agent in a container that is
// running with its own certificate. See `run.sh` next to this file.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/api/docker_error.dart';
import 'package:docker_mobile/src/pairing/pairing_client.dart';
import 'package:docker_mobile/src/pairing/pairing_link.dart';
import 'package:docker_mobile/src/pairing/pairing_proof.dart';
import 'package:docker_mobile/src/session/transport_factory.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/transport/server_identity.dart';
import 'package:docker_mobile/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

final _host = Platform.environment['E2E_HOST'] ?? '127.0.0.1';
final _port = int.parse(Platform.environment['E2E_PORT'] ?? '8443');

/// The container the agent runs in, and how to run Docker there.
final _container = Platform.environment['E2E_CONTAINER'] ?? 'dma-e2e';
final _docker = (Platform.environment['E2E_DOCKER'] ?? 'docker').split(' ');

List<String> _agent(List<String> args) =>
    [..._docker.skip(1), 'exec', _container, 'docker-mobile-agent', ...args];

Future<String> _run(List<String> args) async {
  final r = await Process.run(_docker.first, _agent(args));
  if (r.exitCode != 0) fail('docker-mobile-agent ${args.join(' ')}: ${r.stdout}${r.stderr}');
  return '${r.stdout}'.replaceAll('\x00', '').trim();
}

/// Runs `pair` and gives [use] what it shows. Returns once the agent says
/// that a phone was paired.
Future<T> _pairing<T>(List<String> args, Future<T> Function(PairingLink link, String typed) use) async {
  final p = await Process.start(_docker.first, _agent(['pair', '--no-qr', ...args]));
  unawaited(p.stderr.drain<void>());
  final ready = Completer<(PairingLink, String)>();
  String? typed;
  p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
    final t = line.trim();
    if (t.startsWith('Code:')) typed = t.substring(5).trim();
    if (PairingLink.looksLikeOne(t) && !ready.isCompleted) ready.complete((PairingLink.parse(t), typed!));
  });
  final (link, code) = await ready.future.timeout(const Duration(seconds: 20));
  final result = await use(link, code);
  expect(await p.exitCode.timeout(const Duration(seconds: 20)), 0);
  return result;
}

PairingRequest _request(String code, {String? fingerprint}) => PairingRequest(
    security: PairingSecurity.agentCertificate, host: _host, port: _port, code: code, fingerprint: fingerprint, deviceName: 'e2e');

final _factory = TransportFactory(sshConnectionFactory: (_) => throw UnimplementedError());

Future<Transport> _connect(AgentCredentials agent) async {
  final t = (await _factory.build(ConnectionProfile(id: '1', name: 'e2e', kind: ConnectionKind.agent, agent: agent))).transport;
  addTearDown(t.close);
  return t;
}

/// Runs a command in the agent's own container through a terminal.
Future<String> _terminal(Transport t) async {
  final client = DockerApiClient(t);
  final id = await client.createExec(_container, cmd: ['/usr/local/bin/docker-mobile-agent', 'version'], tty: true);
  final channel = await t.execAttach(id, cols: 80, rows: 24);
  final out = await channel.output.expand((e) => e).toList().timeout(const Duration(seconds: 20));
  return utf8.decode(out);
}

Matcher _dockerError(int status, String words) => throwsA(predicate((e) {
      final d = DockerError.wrap(e!);
      return d.statusCode == status && d.message.contains(words);
    }, 'status $status with "$words"'));

void main() {
  test('a scanned code: list, logs, a terminal, and the phone is removed', () async {
    final identity = await _run(['fingerprint']);
    final agent = await _pairing([], (link, _) {
      expect(displayFingerprint(link.fingerprint!), identity);
      return pairWithAgent(_request(link.code, fingerprint: link.fingerprint));
    });
    expect(displayFingerprint(agent.pinnedFingerprint!), identity);
    expect(agent.role, AgentRole.full);

    final t = await _connect(agent);
    final client = DockerApiClient(t);
    expect((await client.listContainers()).any((c) => c.names.any((n) => n.contains(_container))), isTrue);
    expect(await _terminal(t), contains('docker-mobile-agent'));
    final logs = await t.stream('/containers/$_container/logs', query: {'stderr': '1', 'stdout': '1'}).toList();
    expect(utf8.decode(logs.expand((e) => e).toList(), allowMalformed: true), contains('docker-mobile-agent started'));

    // Removing the phone ends what it has open, and refuses what comes next.
    final events = t.stream('/events');
    final ended = events.drain<void>().then<Object?>((_) => null, onError: (Object e) => e);
    await Future<void>.delayed(const Duration(seconds: 1));
    await _run(['revoke', agent.deviceId!]);
    await ended.timeout(const Duration(seconds: 10));
    await expectLater(client.ping(), _dockerError(401, ''));
  });

  test('a typed code for a read-only phone', () async {
    final agent = await _pairing(['--read-only'], (_, typed) async {
      final code = normalizeCode(typed.toLowerCase())!;
      final wrong = code.replaceRange(0, 1, code[0] == '0' ? '1' : '0');
      await expectLater(pairWithAgent(_request(wrong)),
          throwsA(isA<PairingException>().having((e) => e.message, 'message', contains('code is wrong'))));
      return pairWithAgent(_request(code));
    });
    expect(displayFingerprint(agent.pinnedFingerprint!), await _run(['fingerprint']));
    expect(agent.role, AgentRole.readonly);
    final t = await _connect(agent);
    expect(await DockerApiClient(t).listContainers(), isNotEmpty);
    await expectLater(_terminal(t), _dockerError(403, 'read-only access'));
    await expectLater(DockerApiClient(t).stopContainer(_container), _dockerError(403, 'read-only access'));
    await _run(['revoke', agent.deviceId!]);
  });

  test('without a pairing in progress there is nothing to pair with', () async {
    await expectLater(pairWithAgent(_request('K7QM2XPA9TRC')),
        throwsA(isA<PairingException>().having((e) => e.message, 'message', contains('No pairing is in progress'))));
  });

  test('another identity than the pinned one is refused; an unknown one is a question', () async {
    for (final pin in ['A' * 43, null]) {
      final t = await _connect(AgentCredentials(baseUri: 'https://$_host:$_port', token: 'dm1.x', pinnedFingerprint: pin));
      await expectLater(
          t.get('/_ping'), throwsA(isA<ServerIdentityException>().having((e) => e.expected, 'expected', pin)));
    }
  });
}
