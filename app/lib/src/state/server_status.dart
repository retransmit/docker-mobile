import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models/docker_container.dart';
import '../storage/last_seen_store.dart';
import 'container_view.dart';

/// Completes with whether something answers; gives up when [stop] completes.
typedef PortProbe = Future<bool> Function(String host, int port, Future<void> stop);

const kReachTimeout = Duration(seconds: 3);

/// Opens [port] and closes it again. Nothing is sent: no token, key or password.
Future<bool> opensPort(String host, int port, Future<void> stop) async {
  try {
    var stopped = false;
    ConnectionTask<Socket>? task;
    unawaited(stop.then((_) {
      stopped = true;
      task?.cancel();
    }));
    task = await Socket.startConnect(host, port);
    if (stopped) task.cancel();
    (await task.socket).destroy();
    return true;
  } catch (_) {
    return false;
  }
}

/// Overridden with a fake in tests.
final portProbeProvider = Provider<PortProbe>((ref) => opensPort);

/// Whether something answers at an address. It says nothing about Docker
/// there or about being let in.
final reachProvider = FutureProvider.autoDispose.family<bool, (String, int)>((ref, address) {
  final answer = Completer<bool>();
  final stop = Completer<void>();
  late final Timer timer;
  void settle(bool answers) {
    timer.cancel();
    if (!stop.isCompleted) stop.complete();
    if (!answer.isCompleted) answer.complete(answers);
  }

  // Also covers a name that takes long to look up.
  timer = Timer(kReachTimeout, () => settle(false));
  ref.onDispose(() => settle(false));
  ref.watch(portProbeProvider)(address.$1, address.$2, stop.future).then(settle, onError: (_) => settle(false));
  return answer.future;
});

final lastSeenStoreProvider = Provider<LastSeenStore>((ref) => SecureLastSeenStore());

/// By the id of the connection.
final lastSeenProvider = StateNotifierProvider<LastSeenNotifier, Map<String, LastSeen>>(
    (ref) => LastSeenNotifier(ref.watch(lastSeenStoreProvider)));

class LastSeenNotifier extends StateNotifier<Map<String, LastSeen>> {
  final LastSeenStore _store;
  final _forgotten = <String>{};
  final _saved = <String, LastSeen>{};

  LastSeenNotifier(this._store) : super(const {}) {
    _load();
  }

  Future<void> _load() async {
    try {
      final stored = await _store.all();
      if (!mounted) return;
      state = {
        for (final MapEntry(:key, :value) in stored.entries)
          if (!_forgotten.contains(key)) key: value,
        ...state,
      };
    } catch (_) {
      // Only a convenience: the list does without.
    }
  }

  void record(String id, List<DockerContainer> containers) {
    if (!mounted) return;
    final seen = LastSeen(at: DateTime.now(), containers: containers.length, problems: containers.where(isProblem).length);
    state = {...state, id: seen};
    // The list reloads with every event; storage need not follow each time.
    final saved = _saved[id];
    if (saved != null &&
        saved.containers == seen.containers &&
        saved.problems == seen.problems &&
        seen.at.difference(saved.at) < const Duration(minutes: 1)) {
      return;
    }
    _saved[id] = seen;
    _store.put(id, seen).catchError((_) {});
  }

  Future<void> forget(String id) async {
    _forgotten.add(id);
    _saved.remove(id);
    state = {...state}..remove(id);
    try {
      await _store.remove(id);
    } catch (_) {}
  }
}

/// "3 h ago", or null while it is too recent to mention.
String? ageText(Duration age) {
  if (age.inMinutes < 5) return null;
  if (age.inHours < 1) return '${age.inMinutes} min ago';
  if (age.inDays < 1) return '${age.inHours} h ago';
  return age.inDays == 1 ? '1 day ago' : '${age.inDays} days ago';
}
