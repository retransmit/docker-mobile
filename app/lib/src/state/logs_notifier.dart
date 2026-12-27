import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/docker_api_client.dart';
import '../session/reconnect_policy.dart';
import 'log_source.dart';
import 'log_view.dart';
import 'providers.dart';

export 'log_buffer.dart' show kLogBufferCap;
export 'log_view.dart';

/// The log of one container.
class LogsNotifier extends LogView {
  late final LogSource _source;
  int _seq = 0;

  LogsNotifier(DockerApiClient? Function() client, String id, bool tty, {ReconnectPolicy? policy})
      : super(const LogsState()) {
    _source = LogSource(client, id, tty,
        policy: policy,
        nextSeq: () => _seq++,
        onLines: addLines,
        onStatus: (status, error) =>
            state = state.copyWith(status: status, error: error, clearError: status == LogsStatus.streaming));
  }

  @override
  void setLive(bool live) {
    // A new connection disposes this notifier, and the session update that
    // does so still reaches the replaced provider's listener.
    if (mounted) _source.setLive(live);
  }

  @override
  void setFollowing(bool value) {
    state = state.copyWith(following: value);
    _source.setFollowing(value);
  }

  @override
  void setTail(int? value) {
    state = state.copyWith(tail: value, clearTail: value == null);
    clearLines();
    _source.setTail(value);
  }

  @override
  void retry() => _source.retry();

  @override
  void dispose() {
    _source.dispose();
    super.dispose();
  }
}

final logsProvider =
    StateNotifierProvider.autoDispose.family<LogsNotifier, LogsState, ({String id, bool tty})>(
  (ref, key) {
    // A new connection resets the buffer; a reconnect within it does not.
    ref.watch(sessionProvider.select((s) => s.sessionId));
    final notifier = LogsNotifier(
      () => currentClient(ref),
      key.id,
      key.tty,
      policy: ref.read(reconnectPolicyProvider),
    );
    notifier.setLive(ref.read(sessionProvider).streamsUsable);
    ref.listen<bool>(sessionProvider.select((s) => s.streamsUsable), (_, live) => notifier.setLive(live));
    return notifier;
  },
);
