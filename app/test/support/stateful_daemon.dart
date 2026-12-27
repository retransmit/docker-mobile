import 'dart:async';
import 'dart:convert';

import 'package:docker_mobile/src/api/docker_error.dart';
import 'package:http/http.dart' as http;

import '../update/fixtures.dart';
import 'fake_transport.dart';

/// How a container of an image behaves once it is started.
enum Behaviour { runs, crashes, restarts, healthy, sick, startsForEver }

/// A Docker that keeps state: containers, names, images, addresses. It can
/// lose the connection at any single request, before or after doing it.
class StatefulDaemon extends FakeTransport {
  StatefulDaemon({Behaviour next = Behaviour.healthy, bool running = true}) {
    behaviour = {'v1': Behaviour.healthy, 'v2': next};
    final web = containerFixture('web');
    containers[web['Id'] as String] = web;
    if (!running) _set(web, 'exited');
    images[v1] = imageFixture('v1');
    images[v2] = imageFixture('v2');
    tags['localhost:5000/app:latest'] = v1;
  }

  final String v1 = imageFixture('v1')['Id'] as String;
  final String v2 = imageFixture('v2')['Id'] as String;
  late final Map<String, Behaviour> behaviour;
  final containers = <String, Map<String, dynamic>>{};
  final images = <String, Map<String, dynamic>>{};
  final tags = <String, String>{};

  /// What the registry has; a pull moves the tag to it.
  late String inRegistry = v2;
  String? pullError;
  String networkDriver = 'bridge';

  /// Answers by the start of "METHOD /path", to refuse something.
  final refuse = <String, (int, String)>{};

  /// "METHOD /path" that a gateway gives up on, how often: Docker does it all the same.
  final givesUp = <String, int>{};

  /// How many looks a removal takes; until then the container is "removing".
  int removalTakes = 0;
  final _removing = <String, int>{};

  final _stoppedByHand = <String>{};

  /// What Docker does when the machine starts again. "on-failure" does not
  /// care who stopped the container. One that was never started is taken for
  /// one that is to run, which is the worst it could do.
  void reboot() {
    for (final MapEntry(key: id, value: c) in containers.entries) {
      final state = c['State'] as Map;
      final starts = switch (policyOf(c)) {
        'always' => true,
        'on-failure' => state['Running'] == true || state['ExitCode'] != 0 || state['Status'] == 'created',
        'unless-stopped' => !_stoppedByHand.contains(id),
        _ => false,
      };
      _set(c, starts ? 'running' : runs(c) ? 'exited' : '${state['Status']}', exit: starts ? 0 : runs(c) ? 255 : state['ExitCode'] as int);
      if (starts) (c['State'] as Map)['Health'] = {'Status': 'healthy'};
    }
  }

  void setPolicy(String id, String policy) => ((containers[id]!['HostConfig'] as Map)['RestartPolicy'] as Map)['Name'] = policy;
  String policyOf(Map<String, dynamic> c) => ((c['HostConfig'] as Map)['RestartPolicy'] as Map)['Name'] as String;

  /// The number of the request at which the connection goes, from 1.
  int? cutAt;
  bool cutAfter = false;
  int requests = 0;
  bool down = false;
  final deletes = <RecordedCall>[];
  int _made = 0;

  /// Sees every removal of a container before it is done.
  void Function(String id)? onRemove;

  /// Changes a container right after it was created.
  void Function(Map<String, dynamic> c)? onCreated;

  Map<String, dynamic>? named(String name) => containers.values.where((c) => c['Name'] == '/$name').firstOrNull;
  static bool runs(Map<String, dynamic>? c) => c != null && (c['State'] as Map)['Running'] == true;
  String get oldId => containerFixture('web')['Id'] as String;

  static void _set(Map<String, dynamic> c, String status, {int exit = 0, String? health}) {
    c['State'] = {
      'Status': status,
      'Running': status == 'running' || status == 'restarting',
      'Paused': false,
      'Restarting': status == 'restarting',
      'ExitCode': exit,
      if (health != null) 'Health': {'Status': health},
    };
  }

  Future<T> _through<T>(FutureOr<T> Function() act) async {
    await Future<void>.value();
    const gone = DockerError(DockerErrorKind.network, 'connection lost');
    if (down) throw gone;
    requests++;
    final cut = requests == cutAt;
    if (cut) down = true;
    if (cut && !cutAfter) throw gone;
    final answer = await act();
    if (cut) throw gone;
    return answer;
  }

  static http.Response _error(int status, String message) => http.Response(jsonEncode({'message': message}), status);
  static http.Response _json(Object body, [int status = 200]) =>
      http.Response.bytes(utf8.encode(jsonEncode(body)), status, headers: {'content-type': 'application/json; charset=utf-8'});

  http.Response? _refused(String call) {
    for (final e in refuse.entries) {
      if (call.startsWith(e.key)) return _error(e.value.$1, e.value.$2);
    }
    return null;
  }

  @override
  Future<http.Response> get(String path, {Map<String, String>? query}) => _through(() {
        calls.add(RecordedCall('GET', path, query: query));
        final refused = _refused('GET $path');
        if (refused != null) return refused;
        if (path == '/networks') {
          return _json([for (final n in ['shop_back', 'shop_front']) {'Id': n, 'Name': n, 'Driver': networkDriver, 'Scope': 'local'}]);
        }
        if (path == '/containers/json') {
          for (final id in [..._removing.keys]) {
            if ((_removing[id] = _removing[id]! - 1) <= 0) {
              _removing.remove(id);
              containers.remove(id);
            }
          }
          return _json([for (final c in containers.values) _listed(c)]);
        }
        if (RegExp(r'^/containers/(\w+)/json$').firstMatch(path) case final m?) {
          final c = containers[m[1]];
          return c == null ? _error(404, 'No such container: ${m[1]}') : _json(c);
        }
        if (RegExp(r'^/images/(.+)/json$').firstMatch(path) case final m?) {
          final i = images[tags[m[1]] ?? m[1]];
          return i == null ? _error(404, 'No such image: ${m[1]}') : _json(i);
        }
        if (path.startsWith('/distribution/')) {
          return _json({'Descriptor': {'digest': (images[inRegistry]!['RepoDigests'] as List).first.toString().split('@').last}});
        }
        return _error(404, 'fake: no $path');
      });

  Map<String, dynamic> _listed(Map<String, dynamic> c) => {
        'Id': c['Id'],
        'Names': [c['Name']],
        'Image': (c['Config'] as Map)['Image'],
        'ImageID': c['Image'],
        'State': (c['State'] as Map)['Status'],
        'Status': runs(c) ? 'Up 1 second' : 'Exited (0) 1 second ago',
        'Labels': (c['Config'] as Map)['Labels'],
        'HostConfig': {'NetworkMode': (c['HostConfig'] as Map)['NetworkMode']},
      };

  @override
  Future<http.Response> post(String path, {Map<String, String>? query, Object? body, Map<String, String>? headers}) =>
      _through(() {
        calls.add(RecordedCall('POST', path, query: query, body: body));
        final refused = _refused('POST $path');
        if (refused != null) return refused;
        if (path == '/containers/create') return _create(query!['name']!, copyOf(body! as Map<String, dynamic>));
        final net = RegExp(r'^/networks/(.+)/connect$').firstMatch(path);
        if (net != null) {
          final b = body! as Map;
          ((containers[b['Container']]!['NetworkSettings'] as Map)['Networks'] as Map)[net[1]] = b['EndpointConfig'];
          return http.Response('', 200);
        }
        final m = RegExp(r'^/containers/(\w+)/(\w+)$').firstMatch(path)!;
        final c = containers[m[1]];
        if (c == null) return _error(404, 'No such container');
        switch (m[2]) {
          case 'update':
            if (refuseUpdate) return _error(500, 'cannot update');
            setPolicy(m[1]!, ((body! as Map)['RestartPolicy'] as Map)['Name'] as String);
            return _json({'Warnings': null});
          case 'stop':
            if (!runs(c)) return http.Response('', 304);
            _set(c, 'exited', exit: 137);
            _stoppedByHand.add(m[1]!);
          case 'rename':
            if (ignoreRenames) return http.Response('', 204);
            final name = query!['name']!;
            if (named(name) != null) return _error(409, 'Conflict. The container name "/$name" is already in use');
            c['Name'] = '/$name';
          case 'start':
            if (runs(c)) return http.Response('', 304);
            _stoppedByHand.remove(m[1]);
            for (final other in containers.values) {
              if (other != c && runs(other)) return _error(500, 'Bind for 127.0.0.1:18081 failed: port is already allocated');
            }
            final how = behaviour[c['Image'] == v1 ? 'v1' : 'v2']!;
            c['RestartCount'] = how == Behaviour.restarts ? 1 : 0;
            switch (how) {
              case Behaviour.runs:
                _set(c, 'running');
              case Behaviour.healthy:
                _set(c, 'running', health: 'healthy');
              case Behaviour.sick:
                _set(c, 'running', health: 'unhealthy');
              case Behaviour.startsForEver:
                _set(c, 'running', health: 'starting');
              case Behaviour.crashes:
                _set(c, 'exited', exit: 3);
              case Behaviour.restarts:
                _set(c, 'restarting', exit: 3);
            }
        }
        final call = 'POST $path';
        if ((givesUp[call] ?? 0) > 0) {
          givesUp[call] = givesUp[call]! - 1;
          if (givesUpUndone) _set(c, 'created');
          return _error(504, 'Gateway Timeout');
        }
        return http.Response('', 204);
      });

  bool refuseUpdate = false;
  bool ignoreRenames = false;

  /// What a gateway gave up on was not done either.
  bool givesUpUndone = false;

  http.Response _create(String name, Map<String, dynamic> body) {
    if (named(name) != null) return _error(409, 'Conflict. The container name "/$name" is already in use');
    final image = images[tags['localhost:5000/app:latest']]!;
    final ic = image['Config'] as Map;
    final host = body.remove('HostConfig') as Map<String, dynamic>;
    final networks = ((body.remove('NetworkingConfig') as Map?)?['EndpointsConfig'] as Map?) ?? {};
    final id = 'f${++_made}'.padRight(64, '0');
    final mounts = <Map<String, dynamic>>[
      for (final b in (host['Binds'] as List? ?? const []).cast<String>())
        if (b.split(':') case [final from, final to, ...final options])
          {
            'Type': from.startsWith('/') ? 'bind' : 'volume',
            if (!from.startsWith('/')) 'Name': from,
            'Source': from.startsWith('/') ? from : '/var/lib/docker/volumes/$from/_data',
            'Destination': to,
            'RW': !options.contains('ro'),
          },
      for (final m in (host['Mounts'] as List? ?? const []).cast<Map>())
        {'Type': m['Type'], 'Name': m['Source'] ?? 'fresh$_made', 'Destination': m['Target'], 'RW': true},
    ];
    for (final target in (ic['Volumes'] as Map? ?? const {}).keys) {
      if (!mounts.any((m) => m['Destination'] == target)) {
        mounts.add({'Type': 'volume', 'Name': 'fresh$_made', 'Destination': target, 'RW': true});
      }
    }
    containers[id] = {
      'Id': id,
      'Name': '/$name',
      'Image': image['Id'],
      'RestartCount': 0,
      'Config': {
        ...body,
        'Hostname': body['Hostname'] ?? id.substring(0, 12),
        'Env': [...body['Env'] as List, ...ic['Env'] as List],
        'Labels': {...ic['Labels'] as Map, ...body['Labels'] as Map},
      },
      'HostConfig': host,
      'Mounts': mounts,
      'NetworkSettings': {'Networks': networks},
    };
    _set(containers[id]!, 'created');
    onCreated?.call(containers[id]!);
    return _json({'Id': id}, 201);
  }

  @override
  Future<http.Response> delete(String path, {Map<String, String>? query}) => _through(() {
        final call = RecordedCall('DELETE', path, query: query);
        calls.add(call);
        deletes.add(call);
        final refused = _refused('DELETE $path');
        if (refused != null) return refused;
        final id = path.split('/').last;
        if (path.startsWith('/images/')) return images.remove(id) == null ? _error(404, 'No such image') : _json([]);
        if (runs(containers[id])) return _error(409, 'cannot remove a running container');
        onRemove?.call(id);
        if (_removing.containsKey(id)) return _error(409, 'removal of container $id is already in progress');
        if (removalTakes > 0) {
          _removing[id] = removalTakes;
          _set(containers[id]!, 'removing');
          return _error(504, 'Gateway Timeout');
        }
        return containers.remove(id) == null ? _error(404, 'No such container') : http.Response('', 204);
      });

  @override
  Stream<List<int>> postStream(String path, {Map<String, String>? query, Object? body}) async* {
    yield await _through(() {
      calls.add(RecordedCall('POSTSTREAM', path, query: query));
      if (pullError != null) return utf8.encode('{"status":"Pulling"}\n{"error":"$pullError"}\n');
      tags['${query!['fromImage']}:${query['tag']}'] = inRegistry;
      return utf8.encode('{"status":"Downloading","id":"l1","progressDetail":{"current":50,"total":100}}\n{"status":"Done"}\n');
    });
  }

  @override
  Stream<List<int>> stream(String path, {Map<String, String>? query}) async* {
    if (path.endsWith('/logs')) {
      yield await _through(() {
        calls.add(RecordedCall('STREAM', path, query: query));
        final b = utf8.encode('version 2\n\x1b[31mno luck today\x1b[0m\n');
        return [2, 0, 0, 0, 0, 0, 0, b.length, ...b];
      });
    }
  }
}
