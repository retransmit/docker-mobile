import 'package:docker_mobile/src/api/docker_error.dart';
import 'package:docker_mobile/src/session/docker_session.dart';
import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/session/transport_factory.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/transport/agent_transport.dart';
import 'package:docker_mobile/src/transport/server_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_session.dart';

const _paired = ConnectionProfile(id: 'a', name: 'A', kind: ConnectionKind.agent,
    agent: AgentCredentials(baseUri: 'https://a:8443', token: 'dm1.0a1b2c3d.x', pinnedFingerprint: 'OLD', deviceId: '0a1b2c3d'));

Future<(DockerSession, InMemoryProfileStore, FakeTransportFactory)> _session(List<Object> builds,
    {ConnectionProfile profile = _paired}) async {
  final store = InMemoryProfileStore();
  await store.add(profile);
  final factory = FakeTransportFactory(builds);
  final session = DockerSession(
    transportFactory: factory,
    policy: immediatePolicy(),
    lifecycle: ManualLifecycleSource(),
    invalidator: RecordingInvalidator(),
    profileStore: store,
  );
  addTearDown(session.dispose);
  return (session, store, factory);
}

FakeDaemon _agent(int status, String body) =>
    FakeDaemon()..transport.onGet('/agent/v1/whoami', (_) => http.Response(body, status));

FakeDaemon _stranger({String? expected = 'OLD'}) =>
    FakeDaemon()..transport.throwOn('GET', '/_ping', ServerIdentityException('NEW', expected: expected));

class _ReadOnlyStore extends InMemoryProfileStore {
  int attempts = 0;
  @override
  Future<void> update(ConnectionProfile profile) async {
    attempts++;
    throw StateError('keystore');
  }
}

void main() {
  test('the agent says what the phone may do, and the connection remembers it', () async {
    final (session, store, _) = await _session([_agent(200, '{"device":{"id":"x","role":"readonly"}}').transport]);
    expect(await session.connect(_paired), isTrue);
    expect(session.state.readOnly, isTrue);
    final saved = (await store.list()).single.agent!;
    expect(saved.role, AgentRole.readonly);
    expect((saved.pinnedFingerprint, saved.token, saved.deviceId), ('OLD', 'dm1.0a1b2c3d.x', '0a1b2c3d'));
  });

  test('an older agent has no levels; an answer that says nothing changes nothing', () async {
    final known = _paired.copyWith(agent: _paired.agent!.copyWith(role: AgentRole.readonly));
    for (final (status, body, readOnly) in [
      (404, '{"message":"page not found"}', false),
      (200, '{"device":{"role":"full"}}', false),
      (200, '<html>', true),
      (200, '[]', true),
      (500, '', true),
    ]) {
      final (session, _, _) = await _session([_agent(status, body).transport], profile: known);
      expect(await session.connect(known), isTrue, reason: '$status $body');
      expect(session.state.readOnly, readOnly, reason: '$status $body');
    }
  });

  test('a removed phone is told so, and nothing is tried again', () async {
    final (session, _, factory) = await _session([FakeDaemon(pingStatus: 401).transport]);
    expect(await session.connect(_paired), isFalse);
    expect(session.state.error!.message, contains('was removed from the agent'));
    expect(session.state.removedFromAgent, isTrue);
    expect(factory.builds, 1);
  });

  test('a removed phone is told so also once the agent blocks its address', () async {
    final (session, _, _) = await _session(
        [FakeDaemon(pingStatus: 429, pingMessage: 'Too many failed attempts from this address').transport]);
    await session.connect(_paired);
    expect(session.state.removedFromAgent, isTrue);
  });

  test('a proxy that limits requests has not removed the phone', () async {
    final (session, _, _) = await _session([FakeDaemon(pingStatus: 429, pingMessage: 'slow down').transport]);
    await session.connect(_paired);
    expect(session.state.removedFromAgent, isFalse);
    expect(session.state.error!.message, 'slow down');
  });

  test('a level that cannot be saved does not end a reconnect', () async {
    final first = FakeDaemon();
    final store = _ReadOnlyStore();
    final session = DockerSession(
      transportFactory:
          FakeTransportFactory([first.transport, _agent(200, '{"device":{"role":"readonly"}}').transport]),
      policy: immediatePolicy(),
      lifecycle: ManualLifecycleSource(),
      invalidator: RecordingInvalidator(),
      profileStore: store,
    );
    addTearDown(session.dispose);
    await session.connect(_paired);
    await pumpEventQueue();
    await first.events.close();
    await pumpEventQueue();
    expect(store.attempts, 1);
    expect(session.state.status, SessionStatus.connected);
    expect(session.state.readOnly, isTrue);
  });

  test('a phone paired through a proxy is never asked to trust another certificate', () async {
    const proxied = ConnectionProfile(id: 'a', name: 'A', kind: ConnectionKind.agent,
        agent: AgentCredentials(baseUri: 'https://a', token: 'dm1.0a1b2c3d.x'));
    final (session, _, _) = await _session([_stranger(expected: null).transport], profile: proxied);
    expect(await session.connect(proxied), isFalse);
    expect(session.state.error!.message, contains('no longer one this phone trusts'));
  });

  test('a phone removed while connected ends as failed', () async {
    final first = FakeDaemon();
    final (session, _, factory) = await _session([first.transport, FakeDaemon(pingStatus: 401).transport]);
    await session.connect(_paired);
    await pumpEventQueue();
    await first.events.close();
    await pumpEventQueue();
    expect(session.state.status, SessionStatus.failed);
    expect(session.state.removedFromAgent, isTrue);
    expect(factory.builds, 2);
  });

  test('a wrong shared token is not a removed phone', () async {
    const shared = ConnectionProfile(id: 'a', name: 'A', kind: ConnectionKind.agent,
        agent: AgentCredentials(baseUri: 'http://a:1', token: 'shared'));
    final (session, _, _) = await _session([FakeDaemon(pingStatus: 401).transport], profile: shared);
    await session.connect(shared);
    expect(session.state.removedFromAgent, isFalse);
    expect(session.state.error!.message, isNot(contains('removed')));
  });

  test('another identity is a question for the user; the answer is kept', () async {
    final (session, store, factory) = await _session([_stranger().transport, FakeDaemon().transport]);
    await expectLater(session.connect(_paired),
        throwsA(isA<ServerIdentityException>().having((e) => e.presented, 'presented', 'NEW')));
    expect(session.state.status, SessionStatus.disconnected);
    expect(session.state.error, isNull);
    expect((await store.list()).single.agent!.pinnedFingerprint, 'OLD');

    expect(await session.connect(_paired, pinOverride: 'NEW'), isTrue);
    expect(factory.pinOverrides, [null, 'NEW']);
    expect((await store.list()).single.agent!.pinnedFingerprint, 'NEW');
    expect(session.state.profile!.agent!.pinnedFingerprint, 'NEW');
  });

  test('a level that changed is noticed and kept on a reconnect', () async {
    final first = FakeDaemon();
    final (session, store, _) =
        await _session([first.transport, _agent(200, '{"device":{"role":"readonly"}}').transport]);
    await session.connect(_paired);
    await pumpEventQueue();
    await first.events.close();
    await pumpEventQueue();
    expect(session.state.status, SessionStatus.connected);
    expect(session.state.readOnly, isTrue);
    expect((await store.list()).single.agent!.role, AgentRole.readonly);
  });

  test('during a reconnect another identity fails the session and is never trusted', () async {
    final first = FakeDaemon();
    final (session, store, factory) = await _session([first.transport, _stranger().transport]);
    await session.connect(_paired);
    await pumpEventQueue();
    await first.events.close();
    await pumpEventQueue();
    expect(session.state.status, SessionStatus.failed);
    expect(session.state.error!.message, contains('identity changed'));
    expect(session.state.error!.kind, DockerErrorKind.unauthorized);
    expect(factory.builds, 2);
    expect((await store.list()).single.agent!.pinnedFingerprint, 'OLD');
  });

  test('the pin reaches the transport, and only over TLS', () async {
    final factory = TransportFactory(sshConnectionFactory: (_) => throw UnimplementedError());
    Future<String?> pin(String uri, {String? override}) async =>
        ((await factory.build(_paired.copyWith(agent: AgentCredentials(baseUri: uri, token: 't', pinnedFingerprint: 'OLD')),
                pinOverride: override))
            .transport as AgentTransport)
        .pinnedFingerprint;
    expect(await pin('https://a:1'), 'OLD');
    expect(await pin('https://a:1', override: 'NEW'), 'NEW');
    expect(await pin('http://a:1'), isNull);
  });

  test('connections saved by earlier versions load as they were', () {
    final p = ConnectionProfile.fromJson({
      'id': '1', 'name': 'n', 'kind': 'agent', 'agent': {'baseUri': 'http://a:8080', 'token': 't'}, 'tls': null, 'ssh': null,
    });
    expect(p.agent!.pinnedFingerprint, isNull);
    expect(p.agent!.role, AgentRole.full);
    final again = ConnectionProfile.fromJson(_paired.toJson()).agent!;
    expect((again.pinnedFingerprint, again.deviceId, again.token), ('OLD', '0a1b2c3d', 'dm1.0a1b2c3d.x'));
  });
}
