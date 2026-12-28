import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';

ConnectionProfile _agent(String id, String name) => ConnectionProfile(
    id: id, name: name, kind: ConnectionKind.agent,
    agent: const AgentCredentials(baseUri: 'http://h:8080', token: 't'));

void main() {
  test('the address has the port, also one the URL leaves out', () {
    ConnectionProfile agent(String uri) => ConnectionProfile(
        id: 'x', name: 'x', kind: ConnectionKind.agent, agent: AgentCredentials(baseUri: uri, token: 't'));
    expect(agent('https://10.0.0.2:8443').address, '10.0.0.2:8443');
    expect(agent('https://dm.example.org').address, 'dm.example.org:443');
    expect(agent('http://dm.example.org/path').address, 'dm.example.org:80');
    expect(agent('https://[fe80::1]:8443').address, '[fe80::1]:8443');
    expect((agent('https://[fe80::1]:8443').host, agent('https://[fe80::1]:8443').port), ('fe80::1', 8443));
    expect((agent('').address, agent('').port), ('', null));
    const ssh = ConnectionProfile(id: 'x', name: 'x', kind: ConnectionKind.ssh,
        ssh: SshCredentials(host: 'srv', port: 22, username: 'u', authMethod: SshAuthMethod.password));
    expect(ssh.address, 'srv:22');
    const tls = ConnectionProfile(id: 'x', name: 'x', kind: ConnectionKind.tls,
        tls: TlsCredentials(host: 'srv', port: 2376, clientCertPem: '', clientKeyPem: ''));
    expect(tls.address, 'srv:2376');
  });

  test('agent/tls/ssh profiles round-trip via JSON', () {
    final agent = _agent('1', 'A');
    expect(ConnectionProfile.fromJson(agent.toJson()).agent!.baseUri, 'http://h:8080');

    final tls = ConnectionProfile(id: '2', name: 'T', kind: ConnectionKind.tls,
        tls: const TlsCredentials(host: 'th', port: 2376, clientCertPem: 'c', clientKeyPem: 'k'));
    final tls2 = ConnectionProfile.fromJson(tls.toJson());
    expect(tls2.kind, ConnectionKind.tls);
    expect(tls2.tls!.host, 'th');
    expect(tls2.agent, isNull);

    final ssh = ConnectionProfile(id: '3', name: 'S', kind: ConnectionKind.ssh,
        ssh: const SshCredentials(host: 'sh', port: 22, username: 'u', authMethod: SshAuthMethod.password, password: 'p', pinnedHostKey: 'FP'));
    final ssh2 = ConnectionProfile.fromJson(ssh.toJson());
    expect(ssh2.ssh!.pinnedHostKey, 'FP');
    expect(ssh2.host, 'sh');
  });

  test('host getter resolves per kind', () {
    expect(_agent('1', 'A').host, 'h');
  });

  test('store add/list/update/delete', () async {
    final store = InMemoryProfileStore();
    await store.add(_agent('1', 'A'));
    await store.add(_agent('2', 'B'));
    expect((await store.list()).length, 2);

    await store.update(_agent('1', 'A2'));
    expect((await store.list()).firstWhere((p) => p.id == '1').name, 'A2');

    await store.delete('2');
    final ids = (await store.list()).map((p) => p.id).toList();
    expect(ids, ['1']);
  });

  test('changes made at the same time do not lose each other', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    FlutterSecureStorage.setMockInitialValues({});
    final store = SecureProfileStore();
    await store.add(_agent('1', 'A'));
    await Future.wait([
      store.add(_agent('2', 'B')),
      store.update(_agent('1', 'A2')),
      store.add(_agent('3', 'C')),
      store.delete('2'),
    ]);
    expect((await store.list()).map((p) => p.name), ['A2', 'C']);
  });
}
