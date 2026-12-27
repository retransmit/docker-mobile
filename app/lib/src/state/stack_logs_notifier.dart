import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/docker_api_client.dart';
import '../session/reconnect_policy.dart';
import 'container_view.dart';
import 'log_source.dart';
import 'log_view.dart';
import 'providers.dart';

/// Each container is a stream of its own on the daemon.
const int kStackLogLimit = 20;

/// Lines of each container to start with.
const int kStackTail = 200;

class _Member {
  final String id, name;
  LogSource? source;
  bool opening = false;
  LogsStatus status = LogsStatus.reconnecting;
  _Member(this.id, this.name);
}

/// The logs of several containers in one view, sorted by time.
class StackLogsNotifier extends LogView {
  final DockerApiClient? Function() _client;
  final ReconnectPolicy? _policy;
  final List<_Member> _members;
  bool _live;
  int _seq = 0;

  /// [members] are the id and the name of each container.
  StackLogsNotifier(this._client, List<(String, String)> members, {this._live = true, this._policy})
      : _members = [for (final (id, name) in members) _Member(id, name)],
        super(const LogsState(tail: kStackTail)) {
    _open();
  }

  /// Opens those that are not open yet. Whether a container has a terminal
  /// decides how its bytes are read, so that is asked first.
  void _open() {
    if (!_live) return _report();
    for (final m in _members) {
      if (m.source == null && !m.opening) _openOne(m);
    }
  }

  Future<void> _openOne(_Member m) async {
    m.opening = true;
    try {
      final client = _client();
      if (client == null) throw const DockerError(DockerErrorKind.unknown, 'Not connected');
      final tty = (await client.inspectContainer(m.id)).tty;
      if (!mounted) return;
      m.source = LogSource(
        _client, m.id, tty,
        from: m.name,
        tail: state.tail,
        policy: _policy,
        nextSeq: () => _seq++,
        onLines: addLines,
        onStatus: (status, error) => _onStatus(m, status, error),
      );
      // Both can have changed while the daemon was asked.
      if (!state.following) m.source!.setFollowing(false);
      if (!_live) m.source!.setLive(false);
    } catch (e) {
      if (mounted) _onStatus(m, LogsStatus.error, '$e');
    } finally {
      m.opening = false;
    }
  }

  void _onStatus(_Member m, LogsStatus status, String? error) {
    m.status = status;
    final failed = {...state.failed}..remove(m.name);
    if (error != null) failed[m.name] = error;
    state = state.copyWith(failed: failed);
    _report();
  }

  /// The view as a whole streams as long as one of them does.
  void _report() {
    final all = {for (final m in _members) m.status};
    final status = !_live
        ? LogsStatus.reconnecting
        : const [LogsStatus.streaming, LogsStatus.reconnecting, LogsStatus.paused, LogsStatus.idle]
            .firstWhere(all.contains, orElse: () => LogsStatus.error);
    state = state.copyWith(
      status: status,
      error: status == LogsStatus.error ? 'No log could be read' : null,
      clearError: status != LogsStatus.error,
    );
  }

  void _each(void Function(LogSource source) f) {
    for (final m in _members) {
      if (m.source != null) f(m.source!);
    }
  }

  /// The ids of the containers that run now. The log of one that
  /// ended goes on: the container was started again.
  void setRunning(Set<String> ids) {
    if (!mounted) return;
    for (final m in _members) {
      if (ids.contains(m.id) && m.status == LogsStatus.idle && state.following) {
        m.source?.retry();
      }
    }
  }

  @override
  void setLive(bool live) {
    if (!mounted || live == _live) return;
    _live = live;
    _each((s) => s.setLive(live));
    _open();
    _report();
  }

  @override
  void setFollowing(bool value) {
    state = state.copyWith(following: value);
    _each((s) => s.setFollowing(value));
  }

  @override
  void setTail(int? value) {
    state = state.copyWith(tail: value, clearTail: value == null);
    clearLines();
    _each((s) => s.setTail(value));
  }

  @override
  void retry() {
    _each((s) => s.retry());
    _open();
  }

  @override
  void dispose() {
    _each((s) => s.dispose());
    super.dispose();
  }
}

/// The containers of a view, by value.
@immutable
class StackLogsKey {
  final List<(String, String)> members;
  const StackLogsKey(this.members);
  @override
  bool operator ==(Object other) => other is StackLogsKey && listEquals(other.members, members);
  @override
  int get hashCode => Object.hashAll(members);
}

final stackLogsProvider =
    StateNotifierProvider.autoDispose.family<StackLogsNotifier, LogsState, StackLogsKey>((ref, key) {
  // A new connection resets the view; a reconnect within it does not.
  ref.watch(sessionProvider.select((s) => s.sessionId));
  final notifier = StackLogsNotifier(
    () => currentClient(ref),
    key.members,
    live: ref.read(sessionProvider).streamsUsable,
    policy: ref.read(reconnectPolicyProvider),
  );
  ref.listen<bool>(sessionProvider.select((s) => s.streamsUsable), (_, live) => notifier.setLive(live));
  ref.listen(containersProvider, (_, now) {
    final list = now.valueOrNull;
    if (list != null) notifier.setRunning({for (final c in list) if (isRunning(c)) c.id});
  });
  return notifier;
});
