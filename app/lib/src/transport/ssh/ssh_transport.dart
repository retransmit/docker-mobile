// The public `openDuplex`/`onClose` params map to private fields, so an
// initializing formal would be a private named param - which Dart forbids.
// ignore_for_file: prefer_initializing_formals
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../api/docker_error.dart';
import '../duplex_exec_channel.dart';
import '../timeouts.dart';
import '../transport.dart';
import '../upload.dart';
import 'ssh_connection.dart';
import 'stream_http.dart';

String _pathWithQuery(String path, Map<String, String>? query) =>
    (query == null || query.isEmpty) ? path : Uri(path: path, queryParameters: query).toString();

/// Direct Docker transport over SSH: each call opens a fresh `dial-stdio`
/// channel ([Duplex]) over a shared SSH connection. No bearer token.
class SshTransport implements Transport {
  final Future<Duplex> Function() _openDuplex;
  final Future<void> Function()? _onClose;

  /// Budget for opening the channel and reading the response headers of a GET
  /// stream or an exec upgrade; stream bodies never time out. Buffered calls
  /// are bounded by the API client.
  final Duration headerTimeout;

  /// Budget for opening the channel and reading the response headers of a
  /// POST stream. dockerd sends the headers of `POST /images/create` only with
  /// the first progress line, after the registry handshake, so a pull gets the
  /// long budget.
  final Duration postStreamHeaderTimeout;

  SshTransport({
    required Future<Duplex> Function() openDuplex,
    Future<void> Function()? onClose,
    this.headerTimeout = kStreamHeaderTimeout,
    this.postStreamHeaderTimeout = kLongRequestTimeout,
  })  : _openDuplex = openDuplex,
        _onClose = onClose;

  Future<http.Response> _send(String method, String path,
      {Map<String, String>? query, Object? body, Map<String, String>? headers}) async {
    final Duplex conn;
    try {
      conn = await _openDuplex();
    } catch (e, st) {
      Error.throwWithStackTrace(mapSshError(e), st);
    }
    try {
      final h = <String, String>{...?headers};
      List<int>? bodyBytes;
      if (body != null) {
        bodyBytes = utf8.encode(body is String ? body : jsonEncode(body));
        h['Content-Type'] = 'application/json';
      }
      writeHttpRequest(conn.add,
          method: method, path: _pathWithQuery(path, query), headers: h.isEmpty ? null : h, body: bodyBytes);
      final r = await readBufferedResponse(conn.input);
      return http.Response.bytes(r.body, r.statusCode, headers: r.headers);
    } catch (e, st) {
      Error.throwWithStackTrace(mapSshError(e), st);
    } finally {
      await conn.close();
    }
  }

  @override
  Future<http.Response> get(String path, {Map<String, String>? query}) =>
      _send('GET', path, query: query);

  @override
  Future<http.Response> delete(String path, {Map<String, String>? query}) =>
      _send('DELETE', path, query: query);

  @override
  Future<http.Response> post(String path,
          {Map<String, String>? query, Object? body, Map<String, String>? headers}) =>
      _send('POST', path, query: query, body: body, headers: headers);

  @override
  Future<http.Response> put(String path,
      {Map<String, String>? query, required Stream<List<int>> body, required int length, Future<void>? cancel}) async {
    final watched = UploadBody(body);
    var cancelled = false;
    final ended = Completer<Never>()..future.ignore();
    void stop() {
      cancelled = true;
      if (!ended.isCompleted) ended.completeError(StateError('stopped'));
    }

    unawaited(cancel?.then((_) => stop()));
    unawaited(watched.stuck.then((_) => stop()));
    Duplex? conn;
    try {
      // On a half open connection this stands still, and nothing else ends it.
      final opening = _openDuplex();
      final Duplex open;
      try {
        open = conn = await Future.any<Duplex>([opening.timeout(headerTimeout), ended.future]);
      } catch (_) {
        opening.then((late) => late.close()).ignore();
        rethrow;
      }
      writeHttpRequest(open.add, method: 'PUT', path: _pathWithQuery(path, query), headers: {
        'Content-Type': 'application/x-tar',
        'Content-Length': '$length',
      });
      final sent = open.addStream(watched.read());
      // Docker can also answer before all is sent, when it does not want it.
      final answer = readBufferedResponse(open.input);
      sent.ignore();
      final r = await Future.any([answer, sent.then((_) => answer), ended.future]);
      return http.Response.bytes(r.body, r.statusCode, headers: r.headers);
    } catch (e, st) {
      final told = uploadError(e, watched, cancelled: cancelled);
      Error.throwWithStackTrace(identical(told, e) ? mapSshError(e) : told, st);
    } finally {
      watched.done();
      await conn?.close();
    }
  }

  /// Opens a dial-stdio channel, writes one request and reads the response
  /// head, all under a single [budget]: on a half-open SSH connection the
  /// channel open itself stalls, so the deadline must start before it.
  /// [onOpen] hands the channel over as soon as it exists so the caller can
  /// close it on failure or cancel. A channel that only opens after the
  /// deadline, or after [isCancelled] reports that the caller gave up, is
  /// closed here and the request is never sent.
  Future<StreamHttpResponse> _openAndSend(
    Duration budget,
    void Function(Duplex conn) onOpen, {
    required String method,
    required String path,
    Map<String, String>? headers,
    List<int>? body,
    bool Function()? isCancelled,
  }) {
    var timedOut = false;
    Future<StreamHttpResponse> attempt() async {
      final conn = await _openDuplex();
      if (timedOut || (isCancelled?.call() ?? false)) {
        await conn.close();
        // The caller has already given up (timeout or cancel) and ignores this.
        throw StateError('SSH channel opened after the caller gave up');
      }
      onOpen(conn);
      writeHttpRequest(conn.add, method: method, path: path, headers: headers, body: body);
      return readHttpResponse(conn.input);
    }

    return attempt().timeout(budget, onTimeout: () {
      timedOut = true;
      // Already the daemon timeout every transport reports: left as a bare
      // TimeoutException, mapSshError would call it a timed-out SSH connection.
      throw DockerError.fromException(TimeoutException('No response from the daemon within $budget', budget));
    });
  }

  Stream<List<int>> _openStream(String method, String path, Duration headerBudget,
      {Map<String, String>? query, Object? body}) {
    final controller = StreamController<List<int>>();
    Duplex? conn;
    var cancelled = false;
    controller.onListen = () async {
      try {
        final h = <String, String>{};
        List<int>? bodyBytes;
        if (body != null) {
          bodyBytes = utf8.encode(body is String ? body : jsonEncode(body));
          h['Content-Type'] = 'application/json';
        }
        final resp = await _openAndSend(headerBudget, (c) => conn = c,
            method: method,
            path: _pathWithQuery(path, query),
            headers: h.isEmpty ? null : h,
            body: bodyBytes,
            isCancelled: () => cancelled);
        if (resp.statusCode != 200) {
          final b = await resp.body.expand((c) => c).toList();
          controller.addError(DockerError.fromResponse(resp.statusCode, utf8.decode(b, allowMalformed: true)));
          await controller.close();
          await conn!.close();
          return;
        }
        // The subscription is intentionally not retained: closing the duplex
        // (onCancel / error / done) ends the source stream and completes it,
        // so there is nothing to cancel by hand.
        resp.body.listen(
          controller.add,
          // After a cancel we close the duplex; the framing reader then sees a
          // premature EOF and throws - swallow that teardown noise (onCancel
          // already closed the channel). A genuine mid-stream error must close
          // the controller AND the channel, mirroring onDone.
          onError: (Object e, StackTrace st) async {
            if (cancelled) return;
            controller.addError(mapSshError(e), st);
            await controller.close();
            await conn!.close();
          },
          onDone: () async {
            if (cancelled) return;
            await controller.close();
            await conn!.close();
          },
          cancelOnError: true,
        );
      } catch (e, st) {
        // After a cancel this is teardown noise - the head read failing once
        // onCancel closed the channel, or a late channel _openAndSend closed
        // unused - so swallow it like the body's post-cancel errors.
        if (cancelled) return;
        controller.addError(mapSshError(e), st);
        await controller.close();
        await conn?.close();
      }
    };
    controller.onCancel = () async {
      // Closing the duplex ends the underlying input stream, which completes
      // the framing reader the inner subscription is parked on (no separate
      // inner cancel needed - and awaiting one here would deadlock against a
      // reader still suspended on `moveNext`). The `cancelled` guard silences
      // the premature-EOF error that teardown then raises. A channel that is
      // still opening is closed by _openAndSend as soon as it arrives.
      cancelled = true;
      await conn?.close();
    };
    return controller.stream;
  }

  @override
  Stream<List<int>> stream(String path, {Map<String, String>? query}) =>
      _openStream('GET', path, headerTimeout, query: query);

  @override
  Stream<List<int>> postStream(String path, {Map<String, String>? query, Object? body}) =>
      _openStream('POST', path, postStreamHeaderTimeout, query: query, body: body);

  @override
  Future<ExecChannel> execAttach(String execId, {required int cols, required int rows}) async {
    Duplex? conn;
    try {
      final resp = await _openAndSend(
        headerTimeout,
        (c) => conn = c,
        method: 'POST',
        path: '/exec/$execId/start',
        headers: {'Connection': 'Upgrade', 'Upgrade': 'tcp', 'Content-Type': 'application/json'},
        body: utf8.encode(jsonEncode({'Detach': false, 'Tty': true})),
      );
      // A successful hijack is 101 (Upgrade) or a 2xx; anything >=400 is an
      // error body, not a duplex - surface it instead of returning a dead channel.
      if (resp.statusCode >= 400) {
        final body = await resp.body.expand((c) => c).toList();
        throw DockerError.fromResponse(resp.statusCode, utf8.decode(body, allowMalformed: true));
      }
      final open = conn!;
      return SocketExecChannel(input: resp.body, onSend: open.add, onClose: open.close);
    } catch (e, st) {
      await conn?.close(); // never leak the dial-stdio channel on a failed upgrade
      Error.throwWithStackTrace(mapSshError(e), st);
    }
  }

  @override
  Future<void> close() async => await _onClose?.call();
}
