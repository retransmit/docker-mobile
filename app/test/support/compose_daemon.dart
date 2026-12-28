import 'dart:async';
import 'dart:convert';

import 'package:docker_mobile/src/api/docker_error.dart';
import 'package:http/http.dart' as http;

import 'fake_transport.dart';

/// A Docker that makes and starts containers, networks and volumes. It can
/// lose the connection at any single request, before or after doing it.
class ComposeDaemon extends FakeTransport {
  final containers = <String, Map<String, dynamic>>{}; // by id
  final networks = <String, Map<String, dynamic>>{};
  final volumes = <String, Map<String, dynamic>>{}; // by name
  final images = <String>{};

  /// Image to the states its containers show at each look after the start,
  /// the last one for good: `running`, `healthy`, `starting`, `unhealthy`, `exited:0`.
  final lives = <String, List<String>>{};
  final _age = <String, int>{};

  int? cutAt;
  bool cutAfter = false, down = false;
  int requests = 0;
  String? pullError;

  /// Answers by the start of "METHOD /path".
  final refuse = <String, (int, String)>{};

  /// Whether a proxy answers this request with a page of its own.
  bool Function()? page;

  /// Runs before each request.
  void Function(String call)? before;
  int _made = 0;

  Map<String, dynamic>? named(String name) => containers.values.where((c) => c['Name'] == name).firstOrNull;

  String addContainer(String name, {String state = 'running', Map<String, String> labels = const {}}) {
    final id = 'other${++_made}';
    containers[id] = {'Id': id, 'Name': name, 'State': state, 'Labels': labels, 'Image': 'x', 'Networks': <String>[], 'body': const {}};
    return id;
  }

  static http.Response _error(int status, String message) => http.Response(jsonEncode({'message': message}), status);
  static http.Response _json(Object body, [int status = 200]) => http.Response(jsonEncode(body), status);

  Future<T> _through<T>(String call, FutureOr<T> Function() act) async {
    await Future<void>.value();
    const gone = DockerError(DockerErrorKind.network, 'connection lost');
    if (down) throw gone;
    before?.call(call);
    requests++;
    final cut = requests == cutAt;
    if (cut) down = true;
    if (cut && !cutAfter) throw gone;
    final answer = await act();
    if (cut) throw gone;
    return answer;
  }

  Future<http.Response> _answer(String method, String path, {Map<String, String>? query, Object? body}) => _through('$method $path', () {
        calls.add(RecordedCall(method, path, query: query, body: body));
        if (page?.call() ?? false) return http.Response('<html>log in</html>', 200);
        for (final e in refuse.entries) {
          if ('$method $path'.startsWith(e.key)) return _error(e.value.$1, e.value.$2);
        }
        return _do(method, path, query ?? const {}, body is Map<String, dynamic> ? jsonDecode(jsonEncode(body)) as Map<String, dynamic> : const {});
      });

  @override
  Future<http.Response> get(String path, {Map<String, String>? query}) => _answer('GET', path, query: query);
  @override
  Future<http.Response> post(String path, {Map<String, String>? query, Object? body, Map<String, String>? headers}) =>
      _answer('POST', path, query: query, body: body);
  @override
  Future<http.Response> delete(String path, {Map<String, String>? query}) => _answer('DELETE', path, query: query);

  Map<String, dynamic> _listed(Map<String, dynamic> c) {
    var state = c['State'] as String, status = state == 'created' ? 'Created' : 'Up 1 second';
    if (state == 'alive') {
      final life = lives[c['Image']] ?? const ['running'];
      final now = life[(_age[c['Id']] = (_age[c['Id']] ?? -1) + 1).clamp(0, life.length - 1)];
      state = now.startsWith('exited') ? 'exited' : 'running';
      status = switch (now) {
        'healthy' || 'unhealthy' => 'Up 1 second ($now)',
        'starting' => 'Up 1 second (health: starting)',
        _ when state == 'exited' => 'Exited (${now.split(':')[1]}) 1 second ago',
        _ => 'Up 1 second',
      };
    }
    return {
      'Id': c['Id'], 'Names': ['/${c['Name']}'], 'Image': c['Image'], 'State': state, 'Status': status, 'Labels': c['Labels'], //
      'NetworkSettings': {'Networks': {for (final n in c['Networks'] as List) n: {'NetworkID': n}}},
    };
  }

  http.Response _do(String method, String path, Map<String, String> query, Map<String, dynamic> body) {
    switch ('$method $path') {
      case 'GET /containers/json':
        return _json([for (final c in containers.values) _listed(c)]);
      case 'GET /networks':
        return _json([...networks.values]);
      case 'GET /volumes':
        return _json({'Volumes': [...volumes.values]});
      case 'GET /images/json':
        return _json([for (final i in images) {'Id': i, 'RepoTags': [i]}]);
      case 'POST /networks/create':
        final id = 'net${++_made}';
        networks[id] = {'Id': id, 'Name': body['Name'], 'Driver': 'bridge', 'Scope': 'local', 'Labels': body['Labels']};
        return _json({'Id': id}, 201);
      case 'POST /volumes/create':
        return _json(volumes.putIfAbsent(body['Name'] as String, () => {'Name': body['Name'], 'Driver': 'local', 'Labels': body['Labels']}), 201);
      case 'POST /containers/create':
        final name = query['name']!;
        if (named(name) != null) return _error(409, 'The container name "/$name" is already in use');
        if (!images.contains(body['Image'])) return _error(404, 'No such image: ${body['Image']}');
        final endpoints = ((body['NetworkingConfig'] as Map?)?['EndpointsConfig'] as Map?)?.keys.toList() ?? [];
        if (endpoints.length > 1) return _error(400, 'only one network');
        final id = 'c${++_made}';
        containers[id] = {'Id': id, 'Name': name, 'State': 'created', 'Labels': body['Labels'], 'Image': body['Image'], 'Networks': endpoints, 'body': body};
        return _json({'Id': id}, 201);
    }
    if (RegExp(r'^/networks/(.+)/connect$').firstMatch(path) case final m?) {
      (containers[body['Container']]!['Networks'] as List).add(m[1]);
      return _json({});
    }
    if (RegExp(r'^/containers/(\w+)/start$').firstMatch(path) case final m?) {
      containers[m[1]]!['State'] = 'alive';
      return http.Response('', 204);
    }
    if (method == 'DELETE') {
      final id = path.split('/').last;
      final from = path.startsWith('/containers/') ? containers : networks;
      return from.remove(id) == null ? _error(404, 'gone') : http.Response('', 204);
    }
    return _error(404, 'fake: no $method $path');
  }

  @override
  Stream<List<int>> postStream(String path, {Map<String, String>? query, Object? body}) async* {
    yield await _through('POST $path', () {
      calls.add(RecordedCall('POSTSTREAM', path, query: query));
      if (pullError != null) return utf8.encode('{"error":"$pullError"}\n');
      images.add('${query!['fromImage']}:${query['tag']}');
      return utf8.encode('{"status":"Downloading","id":"l","progressDetail":{"current":1,"total":2}}\n{"status":"Done"}\n');
    });
  }
}
