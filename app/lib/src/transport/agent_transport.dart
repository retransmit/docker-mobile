import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:web_socket_channel/io.dart';

import '../api/docker_error.dart';
import 'server_identity.dart';
import 'timeouts.dart';
import 'transport.dart';
import 'upload.dart';

/// Talks to the docker-mobile agent over HTTP(S) with a bearer token.
class AgentTransport implements Transport {
  final Uri baseUri;
  final String token;

  /// The agent's own certificate, checked on every connection; null when the
  /// usual certificate rules are to hold, or for plain HTTP.
  final String? pinnedFingerprint;
  final http.Client _client;
  final http.Client Function() _streamClientFactory;

  /// Per-stream clients that are still open, so [close] can tear them down.
  final Set<http.Client> _openStreamClients = {};

  /// Budget for the response headers of a GET stream; stream bodies never time out.
  final Duration streamHeaderTimeout;

  /// Budget for the response headers of a POST stream. dockerd sends the
  /// headers of `POST /images/create` only with the first progress line,
  /// after the registry handshake, so a pull gets the long budget.
  final Duration postStreamHeaderTimeout;

  /// Socket connect budget for the HTTP clients and the exec WebSocket.
  final Duration connectTimeout;

  AgentTransport({
    required this.baseUri,
    required this.token,
    this.pinnedFingerprint,
    http.Client? client,
    http.Client Function()? streamClientFactory,
    this.connectTimeout = kConnectTimeout,
    this.streamHeaderTimeout = kStreamHeaderTimeout,
    this.postStreamHeaderTimeout = kLongRequestTimeout,
  })  : _client = client ?? _ioClient(baseUri, pinnedFingerprint, connectTimeout),
        _streamClientFactory = streamClientFactory ?? (() => _ioClient(baseUri, pinnedFingerprint, connectTimeout));

  static http.Client _ioClient(Uri origin, String? pin, Duration connectTimeout) =>
      IOClient(agentHttpClient(origin, pin: pin, connectTimeout: connectTimeout));

  @override
  Future<http.Response> get(String path, {Map<String, String>? query}) {
    final uri = baseUri.replace(path: path, queryParameters: query);
    return _client.get(uri, headers: {'Authorization': 'Bearer $token'});
  }

  Stream<List<int>> _openStream(http.Request request, Duration headerBudget) {
    final client = _streamClientFactory();
    _openStreamClients.add(client);
    final controller = StreamController<List<int>>();
    StreamSubscription<List<int>>? sub;
    var clientClosed = false;
    void closeClient() {
      if (!clientClosed) {
        clientClosed = true;
        _openStreamClients.remove(client);
        client.close();
      }
    }

    controller.onListen = () async {
      try {
        request.headers['Authorization'] = 'Bearer $token';
        final response = await client.send(request).timeout(headerBudget);
        if (response.statusCode != 200) {
          final body = await response.stream.bytesToString();
          controller.addError(DockerError.fromResponse(response.statusCode, body));
          await controller.close();
          closeClient();
          return;
        }
        sub = response.stream.listen(
          controller.add,
          onError: (Object e, StackTrace st) => controller.addError(DockerError.wrap(e), st),
          onDone: () async {
            await controller.close();
            closeClient();
          },
          cancelOnError: true,
        );
      } catch (e) {
        controller.addError(DockerError.wrap(e));
        await controller.close();
        closeClient();
      }
    };
    controller.onCancel = () async {
      await sub?.cancel();
      closeClient();
    };
    return controller.stream;
  }

  @override
  Stream<List<int>> stream(String path, {Map<String, String>? query}) {
    final uri = baseUri.replace(path: path, queryParameters: query);
    return _openStream(http.Request('GET', uri), streamHeaderTimeout);
  }

  @override
  Stream<List<int>> postStream(String path, {Map<String, String>? query, Object? body}) {
    final uri = baseUri.replace(path: path, queryParameters: query);
    final request = http.Request('POST', uri);
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = body is String ? body : jsonEncode(body);
    }
    return _openStream(request, postStreamHeaderTimeout);
  }

  @override
  Future<http.Response> post(String path,
      {Map<String, String>? query, Object? body, Map<String, String>? headers}) {
    final uri = baseUri.replace(path: path, queryParameters: query);
    // Bearer last so a caller-supplied header can never override the token.
    final h = <String, String>{...?headers, 'Authorization': 'Bearer $token'};
    String? encoded;
    if (body != null) {
      encoded = body is String ? body : jsonEncode(body);
      h['Content-Type'] = 'application/json';
    }
    return _client.post(uri, headers: h, body: encoded);
  }

  @override
  Future<http.Response> put(String path,
      {Map<String, String>? query, required Stream<List<int>> body, required int length, Future<void>? cancel}) =>
      uploadHttp(_client, baseUri.replace(path: path, queryParameters: query),
          body: body, length: length, headers: {'Authorization': 'Bearer $token'}, cancel: cancel);

  @override
  Future<http.Response> delete(String path, {Map<String, String>? query}) {
    final uri = baseUri.replace(path: path, queryParameters: query);
    return _client.delete(uri, headers: {'Authorization': 'Bearer $token'});
  }

  /// The address of a terminal. The port is always spelled out: Dart knows no
  /// default port for ws and wss, and would connect to port 0.
  @visibleForTesting
  Uri terminalUri(String execId, {required int cols, required int rows}) => baseUri.replace(
        scheme: baseUri.scheme == 'https' ? 'wss' : 'ws',
        port: baseUri.port,
        path: '/exec/$execId/ws',
        queryParameters: {'w': '$cols', 'h': '$rows'},
      );

  @override
  Future<ExecChannel> execAttach(String execId, {required int cols, required int rows}) async {
    final uri = terminalUri(execId, cols: cols, rows: rows);
    // The socket leaves the client with the upgrade, which can then be closed.
    final client = agentHttpClient(baseUri, pin: pinnedFingerprint, connectTimeout: connectTimeout);
    try {
      final channel = IOWebSocketChannel.connect(
        uri,
        headers: {'Authorization': 'Bearer $token'},
        connectTimeout: connectTimeout,
        customClient: client,
      );
      await channel.ready;
      return _WebSocketExecChannel(channel);
    } finally {
      client.close();
    }
  }

  /// Closes the shared client and every stream still open on this transport.
  @override
  Future<void> close() async {
    _client.close();
    final open = _openStreamClients.toList();
    _openStreamClients.clear();
    for (final c in open) {
      c.close();
    }
  }
}

class _WebSocketExecChannel implements ExecChannel {
  final IOWebSocketChannel _channel;
  // Cached once: the underlying WS stream is single-subscription, so re-wrapping
  // per access would throw "already listened" on a second read.
  late final Stream<List<int>> _output =
      _channel.stream.map((e) => e is String ? utf8.encode(e) : e as List<int>);
  bool _closed = false;

  _WebSocketExecChannel(this._channel);

  @override
  Stream<List<int>> get output => _output;

  @override
  void send(List<int> data) {
    if (_closed) return;
    _channel.sink.add(data);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _channel.sink.close();
  }
}
