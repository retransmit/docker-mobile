import 'dart:async';

import '../api/docker_api_client.dart';
import '../api/models/pull_event.dart';

/// The name and the tag of an image for Docker's pull, which takes a digest
/// in the place of a tag.
(String, String) nameAndTag(String ref) {
  final at = ref.indexOf('@');
  final name = at < 0 ? ref : ref.substring(0, at);
  final colon = name.lastIndexOf(':');
  final hasTag = colon > name.lastIndexOf('/');
  final bare = hasTag ? name.substring(0, colon) : name;
  return (bare, at >= 0 ? ref.substring(at + 1) : hasTag ? name.substring(colon + 1) : 'latest');
}

/// Has Docker download [ref]. Returns what went wrong, or null, and whether
/// that was the connection. It returns at once when [cancel] completes.
Future<(String? error, bool lost)> downloadImage(DockerApiClient client, String ref,
    {required Future<void> cancel, required void Function(double part) progress}) async {
  final (name, tag) = nameAndTag(ref);
  final layers = <String, (int, int)>{};
  String? error;
  var stopped = false, lost = false;
  final done = Completer<void>();
  void end() {
    if (!done.isCompleted) done.complete();
  }

  unawaited(cancel.then((_) {
    stopped = true;
    end();
  }));
  final sub = client.pullImage(name, tag: tag).listen(
    (PullEvent e) {
      error = e.error ?? error;
      if (e.id != null && e.total != null && e.total! > 0) layers[e.id!] = (e.current ?? 0, e.total!);
      if (layers.isEmpty || stopped) return;
      final (now, all) = layers.values.reduce((a, b) => (a.$1 + b.$1, a.$2 + b.$2));
      progress((now / all).clamp(0, 1).toDouble());
    },
    onError: (Object e) {
      error = '$e';
      lost = e is DockerError && e.statusCode == null;
      end();
    },
    onDone: end,
  );
  await done.future;
  unawaited(sub.cancel());
  return (error, lost);
}
