// Updates of real containers on a real Docker daemon, through an agent. Not
// part of `flutter test`; see `update.sh` next to this file.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
import 'dart:io';

import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/session/transport_factory.dart';
import 'package:docker_mobile/src/state/update_check.dart';
import 'package:docker_mobile/src/state/update_notifier.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/transport/transport.dart';
import 'package:docker_mobile/src/update/unfinished.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

final _env = Platform.environment;
final _docker = (_env['E2E_DOCKER'] ?? 'docker').split(' ');
final _app = '${_env['E2E_REGISTRY'] ?? 'localhost:18475'}/dma-e2e-app';
const _name = 'dma-e2e-web';

Future<String> docker(List<String> args, {bool fails = false}) async {
  final r = await Process.run(_docker.first, [..._docker.skip(1), ...args]);
  if (r.exitCode != 0 && !fails) fail('docker ${args.join(' ')}: ${r.stdout}${r.stderr}');
  return '${r.stdout}'.replaceAll('\x00', '').trim();
}

Future<Transport> connect() async {
  final factory = TransportFactory(sshConnectionFactory: (_) => throw UnimplementedError());
  final t = (await factory.build(ConnectionProfile(
          id: '1', name: 'e2e', kind: ConnectionKind.agent,
          agent: AgentCredentials(baseUri: 'http://127.0.0.1:${_env['E2E_PORT'] ?? '18474'}', token: _env['E2E_TOKEN']!))))
      .transport;
  addTearDown(t.close);
  return t;
}

/// Passes requests on until the one at which the connection goes.
class _Cut implements Transport {
  final Transport real;
  final int at;
  final bool after;
  int _count = 0;
  _Cut(this.real, this.at, {required this.after});

  Future<T> _through<T>(Future<T> Function() ask) async {
    const gone = DockerError(DockerErrorKind.network, 'cut off');
    _count++;
    if (_count > at || _count == at && !after) throw gone;
    final answer = await ask();
    if (_count == at) throw gone;
    return answer;
  }

  bool get gone => _count >= at;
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

UpdateNotifier updater(Transport t, {bool manyEndpoints = true}) {
  final client = DockerApiClient(t, apiVersion: manyEndpoints ? '1.45' : '1.43');
  final n = UpdateNotifier(
    client: () => client,
    connected: () async => t is _Cut && t.gone ? null : client,
    manyEndpoints: () => manyEndpoints,
  );
  addTearDown(n.dispose);
  return n;
}

Future<void> tag(String version) async {
  await docker(['tag', '$_app:$version', '$_app:latest']);
  await docker(['push', '-q', '$_app:latest']);
}

/// A container with one of everything an update could lose.
Future<String> container({List<String> extra = const []}) async {
  await docker(['rm', '-f', '-v', ...(await docker(['ps', '-aq', '--filter', 'name=$_name'])).split(RegExp(r'\s+')), 'none'], fails: true);
  await docker(['network', 'create', '--subnet', '10.231.77.0/24', 'dma-e2e-front'], fails: true);
  await docker(['network', 'create', 'dma-e2e-back'], fails: true);
  await tag('one');
  final id = await docker([
    'create', '--name', _name, '--restart', 'always', '--mac-address', '02:42:0a:e7:4d:63', '-p', '127.0.0.1:18476:80', '-e', 'MINE=1', '--memory', '64m',
    '--network', 'dma-e2e-front', '--ip', '10.231.77.9', '--network-alias', 'shop',
    '-v', '/anon', '--mount', 'type=volume,dst=/anon2', '-v', 'dma-e2e-named:/named', '--tmpfs', '/scratch', '--stop-timeout', '3',
    ...extra, _app, //
  ]);
  await docker(['network', 'connect', '--alias', 'back', 'dma-e2e-back', _name]);
  await docker(['start', _name]);
  for (final at in ['/data', '/anon', '/anon2', '/named']) {
    await docker(['exec', _name, 'touch', '$at/precious']);
  }
  return id;
}

Future<String> get(String format) => docker(['inspect', '-f', format, _name]);

Future<void> expectWhole(String version) async {
  expect(await get('{{.State.Running}} {{index .Config.Labels "dma.version"}}'), 'true $version');
  for (final at in ['/data', '/anon', '/anon2', '/named']) {
    expect(await docker(['exec', _name, 'ls', at]), 'precious', reason: at);
  }
  final networks = await get('{{range \$n, \$e := .NetworkSettings.Networks}}{{\$n}} {{\$e.Aliases}} {{end}}');
  expect(networks, allOf(contains('dma-e2e-back'), contains('dma-e2e-front'), contains('shop'), contains('back')));
  expect(await get('{{(index .NetworkSettings.Networks "dma-e2e-front").IPAddress}}'), '10.231.77.9');
  expect(await get('{{.HostConfig.PortBindings}} {{.HostConfig.Memory}} {{.HostConfig.RestartPolicy.Name}} {{.Config.StopTimeout}}'),
      'map[80/tcp:[{127.0.0.1 18476}]] 67108864 always 3');
  expect(await get('{{(index .NetworkSettings.Networks "dma-e2e-front").MacAddress}}'), '02:42:0a:e7:4d:63');
  final env = await get('{{.Config.Env}}');
  expect(env, allOf(contains('MINE=1'), contains('VERSION=$version'), contains('ONLY_$version=yes')));
  expect(await docker(['ps', '-a', '--filter', 'name=$_name', '--format', '{{.Names}}']), _name, reason: 'one container is left');
}

void main() {
  for (final many in [true, false]) {
    test('a good update keeps everything${many ? '' : ', also with an old API'}', () async {
      final id = await container();
      await tag('two');
      final n = updater(await connect(), manyEndpoints: many);
      await n.look(id, _name);
      expect(n.state!.check, isA<UpdateAvailable>(), reason: n.state!.reason);
      await n.start();
      expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
      await expectWhole('2');
      await n.look((await get('{{.Id}}')), _name);
      expect(n.state!.check, isA<UpToDate>());
    });
  }

  for (final (version, reason) in const [('crash', 'again and again'), ('sick', 'unhealthy')]) {
    test('a new image that is no good ($version): the old one is back', () async {
      final id = await container();
      await tag(version);
      final n = updater(await connect());
      await n.look(id, _name);
      await n.start();
      expect(n.state!.phase, UpdatePhase.undone, reason: n.state!.reason);
      expect(n.state!.reason, anyOf(contains(reason), contains('code 3')));
      if (version == 'crash') expect(n.state!.log, contains('no luck today'));
      await expectWhole('1');
    });
  }

  test('one whose network another uses is refused', () async {
    final id = await container();
    await docker(['run', '-d', '--name', 'dma-e2e-guest', '--network', 'container:$_name', _app]);
    final n = updater(await connect());
    await n.look(id, _name);
    expect(n.state!.phase, UpdatePhase.refused);
    expect(n.state!.reason, contains('dma-e2e-guest'));
    await docker(['rm', '-f', '-v', 'dma-e2e-guest']);
  });

  test('cut off in the middle, it can be finished or undone by another phone', () async {
    var unfinished = 0;
    for (final (at, after, undo) in const [(9, true, false), (15, true, true), (18, true, false), (21, true, true), (24, false, false), (27, true, true)]) {
      final id = await container();
      await tag('two');
      final real = await connect();
      final n = updater(real);
      await n.look(id, _name);
      final cut = updater(_Cut(real, at + 6, after: after)); // it looks first, with 6 requests
      await cut.look(id, _name);
      await cut.start();
      final left = unfinishedUpdates(await DockerApiClient(real).listContainers());
      if (left.isEmpty) {
        await expectWhole(cut.state!.phase == UpdatePhase.done ? '2' : await get('{{index .Config.Labels "dma.version"}}'));
        continue;
      }
      unfinished++;
      await n.resume(oldId: left.single.oldId, name: left.single.name, undo: undo);
      expect(n.state!.phase, undo ? UpdatePhase.undone : UpdatePhase.done, reason: 'request $at: ${n.state!.reason}');
      await expectWhole(undo ? '1' : '2');
    }
    expect(unfinished, greaterThan(2));
  }, timeout: const Timeout(Duration(minutes: 4)));
}
