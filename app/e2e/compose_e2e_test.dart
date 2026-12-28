// Stacks from Compose text on a real Docker daemon, through an agent, next to
// the same made by Compose. Not part of `flutter test`; see `compose.sh`.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
import 'dart:convert';
import 'dart:io';

import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/compose/compose_file.dart';
import 'package:docker_mobile/src/compose/stack_plan.dart';
import 'package:docker_mobile/src/session/transport_factory.dart';
import 'package:docker_mobile/src/state/compose_notifier.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

final _env = Platform.environment;
final _docker = (_env['E2E_DOCKER'] ?? 'docker').split(' ');
final _app = '${_env['E2E_REGISTRY'] ?? 'localhost:18475'}/dma-e2e-app';
const _folder = '/tmp/dma-e2e';

Future<String> docker(List<String> args, {String? input}) async {
  final p = await Process.start(_docker.first, [..._docker.skip(1), ...args]);
  final out = p.stdout.transform(const Utf8Decoder(allowMalformed: true)).join();
  final err = p.stderr.transform(const Utf8Decoder(allowMalformed: true)).join();
  if (input != null) p.stdin.write(input);
  await p.stdin.close();
  if (await p.exitCode != 0) fail('docker ${args.join(' ')}: ${await out}${await err}');
  return (await out).replaceAll('\x00', '').trim();
}

Future<void> compose(String name, String text, List<String> args) =>
    docker(['compose', '-p', name, '--project-directory', _folder, '-f', '-', ...args], input: text);

Future<Map<String, dynamic>> inspect(String name) async =>
    (jsonDecode(await docker(['inspect', name])) as List).single as Map<String, dynamic>;

/// Loses the connection at one request and has it again at the next look.
class _Cut implements Transport {
  final Transport real;
  final int at;
  final bool after;
  int count = 0;
  _Cut(this.real, this.at, {required this.after});

  Future<T> _through<T>(Future<T> Function() ask) async {
    const gone = DockerError(DockerErrorKind.network, 'cut off');
    if (++count != at) return ask();
    if (after) await ask();
    throw gone;
  }

  @override
  Future<http.Response> get(String path, {Map<String, String>? query}) => _through(() => real.get(path, query: query));
  @override
  Future<http.Response> post(String path, {Map<String, String>? query, Object? body, Map<String, String>? headers}) =>
      _through(() => real.post(path, query: query, body: body, headers: headers));
  @override
  Future<http.Response> delete(String path, {Map<String, String>? query}) => _through(() => real.delete(path, query: query));
  @override
  Future<http.Response> put(String path,
          {Map<String, String>? query, required Stream<List<int>> body, required int length, Future<void>? cancel}) =>
      _through(() => real.put(path, query: query, body: body, length: length, cancel: cancel));
  @override
  Stream<List<int>> stream(String path, {Map<String, String>? query}) => real.stream(path, query: query);
  @override
  Stream<List<int>> postStream(String path, {Map<String, String>? query, Object? body}) =>
      real.postStream(path, query: query, body: body);
  @override
  Future<ExecChannel> execAttach(String execId, {required int cols, required int rows}) =>
      real.execAttach(execId, cols: cols, rows: rows);
  @override
  Future<void> close() async {}
}

late Transport agent;

Future<StackPlan> plan(String name, String text) async {
  final file = readCompose(text, name: name, folder: _folder);
  expect(file.problems, isEmpty);
  expect(file.needs.variables, anyOf(isEmpty, ['E'])); // a name without a value is left out, as by Compose
  expect((file.needs.name, file.needs.folder, file.needs.envFiles.length), (false, false, 0));
  final client = DockerApiClient(agent);
  final made = planStack(
      file,
      ServerLook(
        containers: await client.listContainers(),
        images: await client.listImages(),
        networks: await client.listNetworks(),
        volumes: await client.listVolumes(),
      ));
  expect(made.problems, isEmpty);
  return made;
}

ComposeNotifier maker([Transport? t]) {
  final client = DockerApiClient(t ?? agent);
  final n = ComposeNotifier(connected: () async => client, pause: (t) => Future.delayed(t ~/ 4));
  addTearDown(n.dispose);
  return n;
}

Future<List<String>> idsOf(String stack) async =>
    (await docker(['ps', '-aq', '--no-trunc', '--filter', 'label=com.docker.compose.project=$stack'])).split('\n').where((l) => l.isNotEmpty).toList()..sort();

/// Everything about a container that comes from the file.
Object? settings(Map<String, dynamic> c, String stack) {
  Object? plain(Object? v) => switch (v) {
        final Map m => {
            for (final k in m.keys.cast<String>().toList()..sort())
              // Docker keeps nothing and an empty group apart; they mean the same.
              if (m[k] != null && !(m[k] is Map && (m[k] as Map).isEmpty) && !(m[k] is List && (m[k] as List).isEmpty && k != 'Cmd' && k != 'Entrypoint')) k.replaceAll(stack, 'STACK'): plain(m[k]),
          },
        final List l => [for (final x in l) plain(x)],
        final String s when RegExp(r'^container:').hasMatch(s) => 'container',
        final String s => s.replaceAll(stack, 'STACK'),
        _ => v,
      };
  final config = {...c['Config'] as Map}
    ..remove('Hostname')
    // Compose attaches to what it creates; it makes no difference afterwards.
    ..remove('AttachStdout')
    ..remove('AttachStderr');
  config['Labels'] = {...config['Labels'] as Map}
    ..removeWhere((k, _) => const {
          'com.docker.compose.config-hash', 'com.docker.compose.image', 'com.docker.compose.version', //
          'com.docker.compose.project.config_files', 'com.docker.compose.project.environment_file',
        }.contains(k) || k == kRunLabel);
  config['Env'] = [...?config['Env'] as List?]..sort();
  // Compose writes these in any order.
  (config['Labels'] as Map).update('com.docker.compose.depends_on', (v) => ('$v'.split(',')..sort()).join(','));
  final host = {...c['HostConfig'] as Map};
  // Compose lists them in any order.
  if (host['Mounts'] != null) host['Mounts'] = [...host['Mounts'] as List]..sort((a, b) => jsonEncode(a).compareTo(jsonEncode(b)));
  if (host['OomKillDisable'] == false) host.remove('OomKillDisable'); // written out by Compose
  for (final list in ['Binds', 'ExtraHosts']) {
    if (host[list] != null) host[list] = [...host[list] as List]..sort();
  }
  final mounts = [
    for (final m in (c['Mounts'] as List).cast<Map>()) '${m['Type']} ${m['Type'] == 'volume' && '${m['Name']}'.length == 64 ? '' : m['Source']} ${m['Destination']} ${m['RW']}',
  ]..sort();
  final networks = {
    for (final e in ((c['NetworkSettings'] as Map)['Networks'] as Map).entries)
      e.key: {'Aliases': [...?(e.value as Map)['Aliases'] as List?]..sort(), 'IPAMConfig': (e.value as Map)['IPAMConfig']},
  };
  return plain({'Config': config, 'HostConfig': host, 'Mounts': mounts, 'Networks': networks});
}

final _everything = '''
services:
  web:
    image: $_app:one
    ports: ["127.0.0.1:18476:80", "81"]
    environment: {A: 1.10, B: 0644, C: "x y", D: true, E: }
    volumes: ["data:/data", "./conf:/conf:ro", "/anon", {type: tmpfs, target: /t, tmpfs: {size: 1m}}]
    networks: {front: {aliases: [www]}, back: }
    depends_on: {db: {condition: service_healthy}, job: {condition: service_completed_successfully}}
    restart: unless-stopped
    labels: {x: 1}
    healthcheck: {test: "test -e /", interval: 1s, timeout: 3s, retries: 2, start_period: 1s}
    logging: {driver: json-file, options: {max-size: 1m}}
    cap_drop: [ALL]
    cap_add: [NET_ADMIN]
    security_opt: ["no-new-privileges:true"]
    extra_hosts: ["h:1.2.3.4", "g:host-gateway"]
    dns: 1.1.1.1
    mem_limit: 64m
    cpus: 0.5
    pids_limit: 50
    ulimits: {nofile: {soft: 1024, hard: 2048}}
    sysctls: {net.core.somaxconn: 1024}
    init: true
    tty: true
    stdin_open: true
    stop_grace_period: 3s
    stop_signal: SIGTERM
    user: "0:0"
    working_dir: /tmp
    hostname: hh
    group_add: [10]
    shm_size: 32m
    tmpfs: /run
    read_only: true
  db:
    image: $_app:one
    networks: [back]
    ipc: shareable
    volumes: ["db:/data"]
  job:
    image: busybox:1.37
    command: sh -c "echo \$\$HOME 'a b'; exit 0"
    networks: [back]
  side:
    image: $_app:one
    network_mode: service:web
    pid: service:web
    ipc: service:db
networks:
  front: {labels: {n: 1}}
  back: {internal: true}
volumes: {data: , db: {labels: {v: 1}}}
''';

void main() {
  setUp(() async {
    final factory = TransportFactory(sshConnectionFactory: (_) => throw UnimplementedError());
    agent = (await factory.build(ConnectionProfile(
            id: '1', name: 'e2e', kind: ConnectionKind.agent,
            agent: AgentCredentials(baseUri: 'http://127.0.0.1:${_env['E2E_PORT'] ?? '18474'}', token: _env['E2E_TOKEN']!))))
        .transport;
    addTearDown(agent.close);
  });

  test('makes the containers that Compose makes, and Compose takes them over with their data', () async {
    const name = 'dma-e2e-own', other = 'dma-e2e-ref';
    final n = maker();
    await n.start(await plan(name, _everything));
    expect((n.state!.phase, n.state!.reason), (ComposePhase.done, null));
    await compose(other, _everything, ['create']);
    for (final s in ['web', 'db', 'job', 'side']) {
      expect(settings(await inspect('$name-$s-1'), name), settings(await inspect('$other-$s-1'), other), reason: s);
    }
    await docker(['exec', '$name-web-1', 'sh', '-c', 'echo kept > /data/f']);
    final volumes = await docker(['volume', 'inspect', '-f', '{{.CreatedAt}}', '${name}_data', '${name}_db']);
    final networks = await docker(['network', 'inspect', '-f', '{{.Id}}', '${name}_front', '${name}_back']);

    await compose(name, _everything, ['up', '-d']);
    expect(await docker(['exec', '$name-web-1', 'cat', '/data/f']), 'kept');
    expect(await docker(['volume', 'inspect', '-f', '{{.CreatedAt}}', '${name}_data', '${name}_db']), volumes);
    expect(await docker(['network', 'inspect', '-f', '{{.Id}}', '${name}_front', '${name}_back']), networks);
    final ids = await idsOf(name);
    expect(ids, hasLength(4));
    await compose(name, _everything, ['up', '-d']);
    expect((await idsOf(name)).toSet().intersection(ids.toSet()).length, greaterThanOrEqualTo(3)); // the job may run again
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a port that is taken: told, tried again, and removed without the volume', () async {
    const name = 'dma-e2e-c';
    final text = 'services: {a: {image: "$_app:one", ports: ["127.0.0.1:18477:80"], volumes: ["vv:/data"]}}\nvolumes: {vv: }';
    final n = maker();
    final p = await plan(name, text);
    await docker(['run', '-d', '--name', 'dma-e2e-blocker', '-p', '127.0.0.1:18477:80', '$_app:one']);
    await n.start(p);
    expect(n.state!.phase, ComposePhase.failed);
    expect(n.state!.reason, allOf(contains('Starting $name-a-1'), contains('allocated')));
    await n.removeMade();
    expect(n.state!.phase, ComposePhase.removed);
    expect(n.state!.volumesLeft, ['${name}_vv']);
    expect(await idsOf(name), isEmpty);
    expect(await docker(['network', 'ls', '-q', '--filter', 'name=$name']), isEmpty);
    expect(await docker(['volume', 'ls', '-q', '--filter', 'name=$name']), '${name}_vv');
    expect(await docker(['ps', '-q', '--filter', 'name=dma-e2e-blocker']), isNotEmpty);
  });

  test('an image that is not there stops before anything is made', () async {
    const name = 'dma-e2e-d';
    final n = maker();
    await n.start(await plan(name, 'services: {a: {image: "$_app:nope"}}'));
    expect(n.state!.phase, ComposePhase.failed);
    expect(n.state!.reason, contains('could not be downloaded'));
    expect(await docker(['network', 'ls', '-q', '--filter', 'name=$name']), isEmpty);
  });

  for (final after in [false, true]) {
    test('cut off ${after ? 'after' : 'before'} a request is done, it goes on and makes nothing twice', () async {
      final text = 'services:\n  a: {image: "$_app:one", networks: [one, two], volumes: ["vv:/data"]}\n'
          '  b: {image: "$_app:one", network_mode: "service:a", depends_on: {a: {condition: service_healthy}}}\n'
          'networks: {one: , two: }\nvolumes: {vv: }';
      for (final (i, at) in const [4, 7, 11, 15, 19, 23, 27].indexed) {
        final name = 'dma-e2e-e${after ? 1 : 0}$i';
        final cut = _Cut(agent, at, after: after);
        final n = maker(cut);
        await n.start(await plan(name, text));
        expect(n.state!.phase, ComposePhase.done, reason: '$at: ${n.state!.reason}');
        expect(cut.count, greaterThan(at));
        expect(await idsOf(name), hasLength(2), reason: '$at');
        expect((await docker(['network', 'ls', '-q', '--filter', 'name=$name'])).split('\n'), hasLength(2), reason: '$at');
        expect((((await inspect('$name-a-1'))['NetworkSettings'] as Map)['Networks'] as Map), hasLength(2), reason: '$at');
        expect(((await inspect('$name-b-1'))['State'] as Map)['Running'], isTrue, reason: '$at');
        await compose(name, text, ['down', '-v', '-t', '1']); // Docker has only so many networks
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
