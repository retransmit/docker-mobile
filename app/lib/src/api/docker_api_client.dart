import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../transport/timeouts.dart';
import '../transport/transport.dart';
import 'api_version.dart';
import 'models/docker_container.dart';
import 'models/container_detail.dart';
import 'models/container_inspect.dart';
import 'models/container_create_config.dart';
import 'models/container_stats.dart';
import 'models/docker_event.dart';
import 'models/exec_inspect.dart';
import 'models/docker_image.dart';
import 'models/docker_network.dart';
import 'models/docker_volume.dart';
import 'models/image_detail.dart';
import 'models/pull_event.dart';
import 'models/system_info.dart';
import 'stdcopy.dart';
import 'docker_error.dart';

export 'docker_error.dart';

/// The single Docker Engine API client used across all transports.
class DockerApiClient {
  final Transport transport;

  /// Negotiated Engine API version such as "1.45"; null means unversioned paths.
  final String? apiVersion;

  /// Applied to every buffered call unless the call passes its own budget; null disables the default.
  final Duration? requestTimeout;

  const DockerApiClient(this.transport, {this.apiVersion, this.requestTimeout = kRequestTimeout});

  String _p(String path) {
    final v = apiVersion;
    if (v == null) return path;
    final n = normalizeApiVersion(v);
    return n.isEmpty ? path : '/v$n$path';
  }

  /// Buffered calls time out after [timeout] when the call passes one (the
  /// long-running calls pass [kLongRequestTimeout]), else after [requestTimeout].
  Future<http.Response> _guard(Future<http.Response> Function() call, {Duration? timeout}) async {
    try {
      final f = call();
      final t = timeout ?? requestTimeout;
      return await (t != null ? f.timeout(t) : f);
    } catch (e, st) {
      Error.throwWithStackTrace(DockerError.wrap(e), st);
    }
  }

  Future<http.Response> _get(String path, {Map<String, String>? query, Duration? timeout}) =>
      _guard(() => transport.get(_p(path), query: query), timeout: timeout);

  Future<http.Response> _post(String path,
          {Map<String, String>? query, Object? body, Map<String, String>? headers, Duration? timeout}) =>
      _guard(() => transport.post(_p(path), query: query, body: body, headers: headers),
          timeout: timeout);

  Future<http.Response> _delete(String path, {Map<String, String>? query, Duration? timeout}) =>
      _guard(() => transport.delete(_p(path), query: query), timeout: timeout);

  Stream<List<int>> _stream(String path, {Map<String, String>? query}) =>
      _wrapErrors(() => transport.stream(_p(path), query: query));

  Stream<List<int>> _postStream(String path, {Map<String, String>? query, Object? body}) =>
      _wrapErrors(() => transport.postStream(_p(path), query: query, body: body));

  /// Re-raises anything the transport emits as a [DockerError]. Built from
  /// stream operators, not an async* generator, so cancelling the returned
  /// stream cancels the transport stream immediately. A synchronous throw
  /// from the transport becomes an error event.
  Stream<List<int>> _wrapErrors(Stream<List<int>> Function() open) {
    final Stream<List<int>> source;
    try {
      source = open();
    } catch (e, st) {
      return Stream<List<int>>.error(DockerError.wrap(e), st);
    }
    return source.handleError(
      (Object e, StackTrace st) => Error.throwWithStackTrace(DockerError.wrap(e), st),
    );
  }

  /// Splits an NDJSON byte stream into parsed values, skipping blank and
  /// malformed lines. A trailing line without a newline is still parsed when
  /// the stream ends. Cancelling the result cancels [raw] immediately.
  static Stream<T> _ndjson<T>(Stream<List<int>> raw, T? Function(String line) parse) => raw
      .transform(const Utf8Decoder(allowMalformed: true))
      .transform(const LineSplitter())
      .expand((line) {
        final value = parse(line);
        return value == null ? <T>[] : <T>[value];
      });

  static T? _parseJson<T>(String line, T Function(Map<String, dynamic>) fromJson) {
    final t = line.trim();
    if (t.isEmpty) return null;
    try {
      return fromJson(jsonDecode(t) as Map<String, dynamic>);
    } catch (_) {
      return null; // skip a malformed line
    }
  }

  /// `GET /_ping` - never version-prefixed. Throws [DockerError] unless 200.
  Future<void> ping() async {
    final resp = await _guard(() => transport.get('/_ping'));
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
  }

  /// JSON bodies at/above this size are decoded on a background isolate so a
  /// large `/images/json` or `/system/df` payload (hundreds of KB on a busy
  /// host) doesn't jank the UI thread. Smaller bodies decode inline - the
  /// isolate spawn overhead isn't worth it for them.
  static const int _isolateDecodeThreshold = 64 * 1024;

  static Future<dynamic> _decodeJson(String body) =>
      body.length >= _isolateDecodeThreshold
          ? Isolate.run(() => jsonDecode(body))
          : Future<dynamic>.sync(() => jsonDecode(body));

  Future<List<DockerContainer>> listContainers({bool all = true}) async {
    final resp = await _get('/containers/json', query: {'all': all.toString()});
    if (resp.statusCode != 200) {
      throw DockerError.fromResponse(resp.statusCode, resp.body);
    }
    final decoded = jsonDecode(resp.body) as List<dynamic>;
    return decoded
        .map((e) => DockerContainer.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<ContainerInspect> inspectContainer(String id) async {
    final resp = await _get('/containers/$id/json');
    if (resp.statusCode != 200) {
      throw DockerError.fromResponse(resp.statusCode, resp.body);
    }
    return ContainerInspect.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  /// Streams a container's logs. For non-TTY containers the bytes are stdcopy
  /// multiplexed and demuxed here; for TTY containers they pass through raw.
  Stream<LogChunk> streamContainerLogs(
    String id, {
    required bool tty,
    bool follow = true,
    int? tail,
    bool timestamps = false,
    bool stdout = true,
    bool stderr = true,
    String? since,
  }) {
    final query = {
      'follow': follow.toString(),
      'stdout': stdout.toString(),
      'stderr': stderr.toString(),
      'tail': tail?.toString() ?? 'all',
      'timestamps': timestamps.toString(),
      'since': ?since,
    };
    final raw = _stream('/containers/$id/logs', query: query);
    return tty ? decodeRawLog(raw) : decodeStdcopy(raw);
  }

  Future<String> createExec(String containerId, {required List<String> cmd, bool tty = true}) async {
    final resp = await _post('/containers/$containerId/exec', body: {
      'AttachStdin': true,
      'AttachStdout': true,
      'AttachStderr': true,
      'Tty': tty,
      'Cmd': cmd,
    });
    if (resp.statusCode != 201) {
      throw DockerError.fromResponse(resp.statusCode, resp.body);
    }
    return (jsonDecode(resp.body) as Map<String, dynamic>)['Id'] as String;
  }

  Future<ExecChannel> attachExec(String execId, {required int cols, required int rows}) =>
      transport.execAttach(execId, cols: cols, rows: rows);

  Future<void> resizeExec(String execId, {required int cols, required int rows}) async {
    final resp = await _post('/exec/$execId/resize', query: {'h': '$rows', 'w': '$cols'});
    if (resp.statusCode != 200 && resp.statusCode != 201) {
      throw DockerError.fromResponse(resp.statusCode, resp.body);
    }
  }

  Future<ExecInspect> inspectExec(String execId) async {
    final resp = await _get('/exec/$execId/json');
    if (resp.statusCode != 200) {
      throw DockerError.fromResponse(resp.statusCode, resp.body);
    }
    return ExecInspect.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  /// Runs [cmd] and gives what it writes and how it ended. Without a terminal,
  /// so that no byte of the output is changed.
  Future<({List<int> out, String err, int code})> runCommand(String containerId, List<String> cmd,
      {String? user, Duration timeout = const Duration(seconds: 30), int most = 4 << 20}) async {
    final resp = await _post('/containers/$containerId/exec',
        body: {'AttachStdout': true, 'AttachStderr': true, 'Tty': false, 'User': ?user, 'Cmd': cmd});
    if (resp.statusCode != 201) throw DockerError.fromResponse(resp.statusCode, resp.body);
    final id = (jsonDecode(resp.body) as Map<String, dynamic>)['Id'] as String;
    final out = BytesBuilder(), err = BytesBuilder();
    final done = Completer<void>();
    final sub = decodeStdcopy(_postStream('/exec/$id/start', body: {'Detach': false, 'Tty': false})).listen(
      (chunk) {
        final into = chunk.source == LogStream.stderr ? err : out;
        if (into.length < most) into.add(chunk.bytes);
      },
      onError: (Object e) {
        if (!done.isCompleted) done.completeError(DockerError.wrap(e));
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );
    try {
      await done.future.timeout(timeout);
    } on TimeoutException catch (e) {
      throw DockerError.fromException(e);
    } finally {
      unawaited(sub.cancel());
    }
    final code = (await inspectExec(id)).exitCode;
    return (out: out.takeBytes(), err: utf8.decode(err.takeBytes(), allowMalformed: true).trim(), code: code ?? -1);
  }

  /// The archive Docker makes of a file or a folder, as it comes.
  Stream<List<int>> readArchive(String containerId, String path) =>
      _stream('/containers/$containerId/archive', query: {'path': path});

  /// Unpacks [tar] into the folder [path]. A folder never takes the place of
  /// a file by it, nor the other way round.
  Future<void> writeArchive(String containerId, String path,
      {required Stream<List<int>> tar, required int length, Future<void>? cancel}) async {
    final http.Response resp;
    try {
      resp = await transport.put(_p('/containers/$containerId/archive'),
          query: {'path': path, 'noOverwriteDirNonDir': 'true'}, body: tar, length: length, cancel: cancel);
    } catch (e, st) {
      Error.throwWithStackTrace(DockerError.wrap(e), st);
    }
    _ensure(resp, ok: const {200});
  }

  void _ensure(http.Response resp, {Set<int> ok = const {204}}) {
    if (!ok.contains(resp.statusCode)) {
      throw DockerError.fromResponse(resp.statusCode, resp.body);
    }
  }

  Future<ContainerDetail> inspectContainerDetail(String id) async {
    final resp = await _get('/containers/$id/json');
    if (resp.statusCode != 200) {
      throw DockerError.fromResponse(resp.statusCode, resp.body);
    }
    return ContainerDetail.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<String> createContainer(ContainerCreateConfig config, {String? name}) async {
    final resp = await _post(
      '/containers/create',
      query: (name == null || name.isEmpty) ? null : {'name': name},
      body: config.toJson(),
    );
    if (resp.statusCode != 201) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return (jsonDecode(resp.body) as Map<String, dynamic>)['Id'] as String;
  }

  Future<Map<String, dynamic>> _getJson(String path, {Duration? timeout}) async {
    final resp = await _get(path, timeout: timeout);
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return jsonDecode(resp.body) as Map<String, dynamic>;
  }

  /// Everything Docker says about a container, also what this app does not know.
  Future<Map<String, dynamic>> inspectContainerRaw(String id) => _getJson('/containers/$id/json');

  Future<Map<String, dynamic>> inspectImageRaw(String ref) => _getJson('/images/$ref/json');

  /// The digest [ref] has in its registry now. The daemon asks the registry,
  /// which can take a while.
  Future<String> distributionDigest(String ref) async {
    final json = await _getJson('/distribution/$ref/json', timeout: const Duration(minutes: 2));
    final digest = (json['Descriptor'] as Map?)?['digest'];
    if (digest is! String) throw const DockerError(DockerErrorKind.unknown, 'The registry did not name an image');
    return digest;
  }

  /// Creates a container from a request made elsewhere and returns its id.
  Future<String> createContainerRaw(Map<String, dynamic> body, {required String name}) async {
    final resp = await _post('/containers/create', query: {'name': name}, body: body, timeout: kLongRequestTimeout);
    if (resp.statusCode != 201) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return (jsonDecode(resp.body) as Map<String, dynamic>)['Id'] as String;
  }

  /// Creates a network from a request made elsewhere and returns its id.
  Future<String> createNetworkRaw(Map<String, dynamic> body) async {
    final resp = await _post('/networks/create', body: body);
    if (resp.statusCode != 201) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return (jsonDecode(resp.body) as Map<String, dynamic>)['Id'] as String;
  }

  /// Creates a volume from a request made elsewhere.
  Future<void> createVolumeRaw(Map<String, dynamic> body) async =>
      _ensure(await _post('/volumes/create', body: body), ok: const {201});

  Future<void> connectNetwork(String network, String containerId, Map<String, dynamic> endpoint) async => _ensure(
      await _post('/networks/${Uri.encodeComponent(network)}/connect', body: {'Container': containerId, 'EndpointConfig': endpoint}),
      ok: const {200});

  Future<void> disconnectNetwork(String network, String containerId) async => _ensure(
      await _post('/networks/${Uri.encodeComponent(network)}/disconnect', body: {'Container': containerId}),
      ok: const {200});

  /// Changes limits and restart policy of a container as it is. What [body]
  /// does not name stays. Returns what Docker could not do of it.
  Future<List<String>> updateContainer(String id, Map<String, dynamic> body) async {
    final resp = await _post('/containers/$id/update', body: body);
    _ensure(resp, ok: const {200});
    final answer = resp.body.isEmpty ? null : jsonDecode(resp.body);
    return answer is Map ? (answer['Warnings'] as List?)?.cast<String>() ?? const [] : const [];
  }

  /// [policy] as in HostConfig: whether Docker starts the container by itself.
  Future<void> setRestartPolicy(String id, Map<String, dynamic> policy) async =>
      _ensure(await _post('/containers/$id/update', body: {'RestartPolicy': policy}), ok: const {200});

  /// Long budget: a mount or a device can keep the daemon waiting.
  Future<void> startContainer(String id) async =>
      _ensure(await _post('/containers/$id/start', timeout: kLongRequestTimeout), ok: const {204, 304});

  /// Long budget: the daemon holds this open until the container exits.
  Future<void> stopContainer(String id) async =>
      _ensure(await _post('/containers/$id/stop', timeout: kLongRequestTimeout), ok: const {204, 304});

  /// Long budget: the daemon holds this open until the container exits and restarts.
  Future<void> restartContainer(String id) async =>
      _ensure(await _post('/containers/$id/restart', timeout: kLongRequestTimeout));

  Future<void> pauseContainer(String id) async =>
      _ensure(await _post('/containers/$id/pause'));

  Future<void> unpauseContainer(String id) async =>
      _ensure(await _post('/containers/$id/unpause'));

  Future<void> killContainer(String id) async =>
      _ensure(await _post('/containers/$id/kill'));

  Future<void> renameContainer(String id, String newName) async =>
      _ensure(await _post('/containers/$id/rename', query: {'name': newName}));

  /// Long budget: removing data can take a while on large hosts.
  Future<void> removeContainer(String id, {bool force = false, bool removeVolumes = false}) async => _ensure(
      await _delete('/containers/$id',
          query: {'force': '$force', 'v': '$removeVolumes'}, timeout: kLongRequestTimeout));

  Future<List<DockerImage>> listImages() async {
    final resp = await _get('/images/json');
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    final decoded = await _decodeJson(resp.body) as List;
    return decoded.map((e) => DockerImage.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<ImageDetail> inspectImage(String id) async {
    final resp = await _get('/images/$id/json');
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return ImageDetail.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<List<ImageHistoryLayer>> imageHistory(String id) async {
    final resp = await _get('/images/$id/history');
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return (jsonDecode(resp.body) as List).map((e) => ImageHistoryLayer.fromJson(e as Map<String, dynamic>)).toList();
  }

  Stream<PullEvent> pullImage(String image, {String tag = 'latest'}) =>
      _ndjson(_postStream('/images/create', query: {'fromImage': image, 'tag': tag}), (line) => _parseJson(line, PullEvent.fromJson));

  Future<void> tagImage(String id, {required String repo, String tag = 'latest'}) async =>
      _ensure(await _post('/images/$id/tag', query: {'repo': repo, 'tag': tag}), ok: const {201});

  /// Long budget: removing an image and its layers can run for minutes on large hosts.
  Future<void> removeImage(String id, {bool force = false, bool noprune = false}) async => _ensure(
        await _delete('/images/$id',
            query: {'force': '$force', 'noprune': '$noprune'}, timeout: kLongRequestTimeout),
        ok: const {200},
      );

  /// Long budget: prune calls can run for minutes on large hosts.
  Future<void> pruneImages({bool danglingOnly = true}) async => _ensure(
        await _post('/images/prune',
            query: {'filters': jsonEncode({'dangling': [danglingOnly ? 'true' : 'false']})},
            timeout: kLongRequestTimeout),
        ok: const {200},
      );

  Future<List<DockerNetwork>> listNetworks() async {
    final resp = await _get('/networks');
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return (jsonDecode(resp.body) as List).map((e) => DockerNetwork.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<NetworkDetail> inspectNetwork(String id) async {
    final resp = await _get('/networks/$id');
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return NetworkDetail.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<String> createNetwork({
    required String name,
    String driver = 'bridge',
    bool internal = false,
    bool attachable = false,
    bool enableIPv6 = false,
    List<IpamConfig> ipam = const [],
    Map<String, String> labels = const {},
    Map<String, String> options = const {},
  }) async {
    final body = <String, dynamic>{
      'Name': name,
      'Driver': driver,
      'Internal': internal,
      'Attachable': attachable,
      'EnableIPv6': enableIPv6,
    };
    if (ipam.isNotEmpty) {
      body['IPAM'] = {
        'Driver': 'default',
        'Config': ipam.map((c) {
          final m = <String, dynamic>{};
          if (c.subnet != null && c.subnet!.isNotEmpty) m['Subnet'] = c.subnet;
          if (c.gateway != null && c.gateway!.isNotEmpty) m['Gateway'] = c.gateway;
          if (c.ipRange != null && c.ipRange!.isNotEmpty) m['IPRange'] = c.ipRange;
          return m;
        }).toList(),
      };
    }
    if (labels.isNotEmpty) body['Labels'] = labels;
    if (options.isNotEmpty) body['Options'] = options;

    final resp = await _post('/networks/create', body: body);
    if (resp.statusCode != 201) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return (jsonDecode(resp.body) as Map<String, dynamic>)['Id'] as String;
  }

  Future<void> removeNetwork(String id) async =>
      _ensure(await _delete('/networks/$id'), ok: const {204});

  /// Long budget: prune calls can run for minutes on large hosts.
  Future<void> pruneNetworks() async =>
      _ensure(await _post('/networks/prune', timeout: kLongRequestTimeout), ok: const {200});

  Future<List<DockerVolume>> listVolumes() async {
    final resp = await _get('/volumes');
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    final list = (jsonDecode(resp.body) as Map<String, dynamic>)['Volumes'] as List? ?? const [];
    return list.map((e) => DockerVolume.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<DockerVolume> inspectVolume(String name) async {
    final resp = await _get('/volumes/$name');
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return DockerVolume.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<DockerVolume> createVolume({
    required String name,
    String driver = 'local',
    Map<String, String> labels = const {},
    Map<String, String> driverOpts = const {},
  }) async {
    final body = <String, dynamic>{'Name': name, 'Driver': driver};
    if (labels.isNotEmpty) body['Labels'] = labels;
    if (driverOpts.isNotEmpty) body['DriverOpts'] = driverOpts;
    final resp = await _post('/volumes/create', body: body);
    if (resp.statusCode != 201) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return DockerVolume.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  /// Long budget: removing data can take a while on large hosts.
  Future<void> removeVolume(String name, {bool force = false}) async => _ensure(
      await _delete('/volumes/$name', query: {'force': '$force'}, timeout: kLongRequestTimeout),
      ok: const {204});

  /// Long budget: prune calls can run for minutes on large hosts.
  Future<void> pruneVolumes() async =>
      _ensure(await _post('/volumes/prune', timeout: kLongRequestTimeout), ok: const {200});

  Future<SystemInfo> getInfo() async {
    final resp = await _get('/info');
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return SystemInfo.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<VersionInfo> getVersion() async {
    final resp = await _guard(() => transport.get('/version'));
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    return VersionInfo.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  /// Long budget: disk-usage calls can run for minutes on large hosts.
  Future<DiskUsage> getDiskUsage() async {
    final resp = await _get('/system/df', timeout: kLongRequestTimeout);
    if (resp.statusCode != 200) throw DockerError.fromResponse(resp.statusCode, resp.body);
    final decoded = await _decodeJson(resp.body) as Map<String, dynamic>;
    return DiskUsage.fromJson(decoded);
  }

  /// Long budget: prune calls can run for minutes on large hosts.
  Future<void> pruneContainers() async =>
      _ensure(await _post('/containers/prune', timeout: kLongRequestTimeout), ok: const {200});

  /// Long budget: prune calls can run for minutes on large hosts.
  Future<void> pruneBuildCache() async =>
      _ensure(await _post('/build/prune', timeout: kLongRequestTimeout), ok: const {200});

  Future<void> systemPrune({bool allImages = false, bool includeVolumes = false}) async {
    await pruneContainers();
    await pruneNetworks();
    await pruneImages(danglingOnly: !allImages);
    await pruneBuildCache();
    if (includeVolumes) await pruneVolumes();
  }

  Stream<ContainerStats> streamContainerStats(String id) => _ndjson(
        _stream('/containers/$id/stats', query: {'stream': 'true'}),
        (line) => _parseJson(line, ContainerStats.fromJson),
      );

  Stream<DockerEvent> streamEvents({String? since}) => _ndjson(
        _stream('/events', query: since == null ? null : {'since': since}),
        (line) => _parseJson(line, DockerEvent.fromJson),
      );
}
