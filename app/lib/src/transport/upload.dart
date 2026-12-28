import 'dart:async';

import 'package:http/http.dart' as http;

import '../api/docker_error.dart';
import 'timeouts.dart';

/// Watches over the body of an upload: its own error is kept, because what
/// the connection says about it means little, and one that no longer moves
/// ends the upload.
class UploadBody {
  final Stream<List<int>> _source;
  final Duration stall, answer;
  final _stuck = Completer<void>();
  Timer? _timer;
  Object? error;
  UploadBody(this._source, {this.stall = kUploadStall, this.answer = kLongRequestTimeout});

  /// Completes when nothing has moved for too long.
  Future<void> get stuck => _stuck.future;

  void _wait(Duration time) {
    _timer?.cancel();
    _timer = Timer(time, () {
      if (!_stuck.isCompleted) _stuck.complete();
    });
  }

  Stream<List<int>> read() async* {
    _wait(stall);
    try {
      await for (final chunk in _source) {
        _wait(stall);
        yield chunk;
      }
    } catch (e) {
      error = e;
      rethrow;
    }
    // All is sent; now Docker unpacks it.
    _wait(answer);
  }

  void done() => _timer?.cancel();
}

/// Sends [body] as it comes, without ever holding all of it. [cancel] ends
/// it, and closes only its own connection.
Future<http.Response> uploadHttp(http.Client client, Uri uri,
    {required Stream<List<int>> body, required int length, Map<String, String> headers = const {}, Future<void>? cancel}) async {
  final watched = UploadBody(body);
  final abort = Completer<void>();
  void stop() {
    if (!abort.isCompleted) abort.complete();
  }

  unawaited(cancel?.then((_) => stop()));
  unawaited(watched.stuck.then((_) => stop()));
  final request = http.AbortableStreamedRequest('PUT', uri, abortTrigger: abort.future)
    ..contentLength = length
    ..headers.addAll({...headers, 'Content-Type': 'application/x-tar'});
  unawaited(request.sink.addStream(watched.read()).then((_) => request.sink.close(), onError: (Object _) => stop()));
  try {
    return await http.Response.fromStream(await client.send(request));
  } catch (e, st) {
    Error.throwWithStackTrace(uploadError(e, watched, cancelled: abort.isCompleted), st);
  } finally {
    watched.done();
  }
}

/// What to tell instead of [e], which is often only that the connection ended.
Object uploadError(Object e, UploadBody body, {required bool cancelled}) {
  if (body.error case final own?) return own;
  if (body._stuck.isCompleted) return const DockerError(DockerErrorKind.timeout, 'The upload does not get on');
  if (cancelled) return const DockerError(DockerErrorKind.unknown, 'The upload was stopped');
  return e;
}
