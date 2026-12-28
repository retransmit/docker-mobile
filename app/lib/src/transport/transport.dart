import 'package:http/http.dart' as http;

/// A live bidirectional exec session (WebSocket over the agent in 1B).
abstract class ExecChannel {
  Stream<List<int>> get output;
  void send(List<int> data);
  Future<void> close();
}

/// Moves Docker Engine API requests to a daemon. 1B implements only
/// [AgentTransport]; TCP+TLS and SSH transports arrive in sub-project D.
abstract class Transport {
  Future<http.Response> get(String path, {Map<String, String>? query});

  /// Streaming GET (logs/stats/events). Canceling closes the connection.
  Stream<List<int>> stream(String path, {Map<String, String>? query});

  /// POST with an optional JSON body and/or query params.
  Future<http.Response> post(String path,
      {Map<String, String>? query, Object? body, Map<String, String>? headers});

  /// Open an interactive exec session by WebSocket bridge.
  Future<ExecChannel> execAttach(String execId, {required int cols, required int rows});

  /// DELETE with optional query params (e.g. container remove).
  Future<http.Response> delete(String path, {Map<String, String>? query});

  /// Streamed POST (e.g. image pull/build/load progress). Cancel closes it.
  Stream<List<int>> postStream(String path, {Map<String, String>? query, Object? body});

  /// PUT of [length] bytes that are sent as they come. An error of [body] is
  /// passed on; [cancel] ends the upload and leaves everything else alone.
  Future<http.Response> put(String path,
      {Map<String, String>? query, required Stream<List<int>> body, required int length, Future<void>? cancel});

  /// Closes the underlying client/connection. Best-effort; safe to call once.
  Future<void> close();
}
