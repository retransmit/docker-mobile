import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../api/ansi.dart';
import '../api/docker_api_client.dart';
import '../api/models/log_line.dart';
import '../api/stdcopy.dart';
import '../api/timestamps.dart';
import '../session/reconnect_policy.dart';
import 'log_view.dart';
import 'stream_supervisor.dart';

/// The log stream of one container as lines: it resumes after the last line
/// received, pauses while the session is away, and follows styles and
/// characters over the ends of chunks.
class LogSource {
  final DockerApiClient? Function() _client;
  final String _id;
  final bool _tty;
  late final StreamSupervisor<LogChunk> _supervisor;

  /// The bytes after the last line end of each stream. Bytes, not text: a
  /// chunk can end in the middle of a character.
  final Map<LogStream, BytesBuilder> _partial = {};

  /// The colours each stream has switched on.
  final Map<LogStream, AnsiParser> _styles = {};

  /// Numbers the lines; shared by the sources of one view.
  final int Function() _nextSeq;

  /// The container's name in a view of several, whose lines are sorted by time.
  final String? _from;
  final void Function(List<LogLine> lines) _onLines;
  final void Function(LogsStatus status, String? error) _onStatusChange;
  bool _following = true;
  int? _tail;

  /// Epoch nanoseconds of the newest line received; the resume point.
  int? _cursor;

  /// How many lines carried exactly [_cursor].
  int _atCursor = 0;

  /// `since` is inclusive: a resume resends the lines stamped at the cursor.
  /// Lines before [_floor], and the first [_repeats] lines at it, are repeats.
  int? _floor;
  int _repeats = 0;
  bool _live = true;

  /// Whether the stream last opened follows; a one-off fetch does not.
  bool _openFollows = true;

  /// A one-off fetch is owed: the tail changed while the session was away,
  /// or the session dropped in the middle of one.
  bool _reloadOwed = false;

  LogSource(
    this._client,
    this._id,
    this._tty, {
    required this._nextSeq,
    required this._onLines,
    required void Function(LogsStatus status, String? error) onStatus,
    this._from,
    this._tail,
    ReconnectPolicy? policy,
  }) : _onStatusChange = onStatus {
    _supervisor = StreamSupervisor<LogChunk>(
      open: _open,
      onData: _onChunk,
      onStatus: _onStatus,
      policy: policy,
    );
    _supervisor.start();
  }

  Stream<LogChunk> _open() {
    final client = _client();
    if (client == null) throw const DockerError(DockerErrorKind.unknown, 'Not connected');
    _partial.clear();
    final cursor = _cursor;
    _floor = cursor;
    _repeats = _atCursor;
    _openFollows = _following;
    return client.streamContainerLogs(
      _id,
      tty: _tty,
      follow: _following,
      tail: cursor == null ? _tail : null,
      timestamps: true,
      since: cursor == null ? null : formatUnixNanos(cursor),
    );
  }

  void _onChunk(LogChunk chunk) {
    final partial = _partial[chunk.source] ??= BytesBuilder();
    final end = chunk.bytes.lastIndexOf(0x0a);
    if (end < 0) {
      partial.add(chunk.bytes);
      return;
    }
    partial.add(chunk.bytes.sublist(0, end));
    final parts = utf8.decode(partial.takeBytes(), allowMalformed: true).split('\n');
    partial.add(chunk.bytes.sublist(end + 1));
    _onLines([for (final p in parts) ?_toLine(chunk.source, p)]);
  }

  /// Splits the daemon's leading RFC3339Nano timestamp off [raw]. Returns
  /// null for a repeat of a line already shown before a resume.
  LogLine? _toLine(LogStream source, String raw) {
    final space = raw.indexOf(' ');
    if (space > 0) {
      final rawTs = raw.substring(0, space);
      final nanos = rfc3339ToEpochNanos(rawTs);
      if (nanos != null) {
        final floor = _floor;
        if (floor != null) {
          if (nanos < floor) return null;
          if (nanos == floor && _repeats > 0) {
            _repeats--;
            return null;
          }
        }
        final cursor = _cursor;
        if (cursor == null || nanos > cursor) {
          _cursor = nanos;
          _atCursor = 1;
        } else if (nanos == cursor) {
          _atCursor++;
        }
        return _line(source, raw.substring(space + 1), nanos,
            timestamp: DateTime.fromMicrosecondsSinceEpoch(nanos ~/ 1000, isUtc: true), rawTimestamp: rawTs);
      }
    }
    return _line(source, raw, _cursor ?? 0);
  }

  LogLine _line(LogStream source, String raw, int nanos, {DateTime? timestamp, String? rawTimestamp}) {
    final (:text, :runs) = (_styles[source] ??= AnsiParser()).line(raw);
    return LogLine(
        seq: _nextSeq(), order: _from == null ? 0 : nanos, from: _from, source: source, text: text, runs: runs, timestamp: timestamp, rawTimestamp: rawTimestamp);
  }

  void _onStatus(SupervisorStatus s, DockerError? error) {
    switch (s) {
      case SupervisorStatus.streaming:
        _onStatusChange(LogsStatus.streaming, null);
      case SupervisorStatus.retrying:
        _onStatusChange(LogsStatus.reconnecting, null);
      case SupervisorStatus.paused:
        _onStatusChange(_live ? LogsStatus.paused : LogsStatus.reconnecting, null);
      case SupervisorStatus.failed:
        _onStatusChange(LogsStatus.error, error?.message ?? 'Log stream failed');
      case SupervisorStatus.done:
        _onStatusChange(LogsStatus.idle, null);
      case SupervisorStatus.idle:
        break;
    }
  }

  /// Runs the stream only while the session is live and the user follows.
  void _sync() {
    final s = _supervisor.status;
    if (_live && _following) {
      _reloadOwed = false; // following starts from the tail or the cursor anyway
      if (s == SupervisorStatus.paused) {
        _supervisor.resume();
      } else if (s == SupervisorStatus.done || s == SupervisorStatus.failed || !_openFollows) {
        // Ended, gave up, or only a one-off fetch is running: follow from
        // the cursor.
        _supervisor.retry();
      }
      return;
    }
    final fetching = s == SupervisorStatus.streaming || s == SupervisorStatus.retrying;
    if (!_live && fetching && !_openFollows) _reloadOwed = true; // cut short by the session
    _supervisor.pause();
    if (_supervisor.status == SupervisorStatus.paused) {
      _onStatusChange(_live ? LogsStatus.paused : LogsStatus.reconnecting, null);
    }
    if (_live && _reloadOwed) {
      // Make up the one-off fetch now that the session is back.
      _reloadOwed = false;
      _supervisor.retry();
    }
  }

  void setLive(bool live) {
    if (live == _live) return;
    _live = live;
    _sync();
  }

  void setFollowing(bool value) {
    if (value == _following) return;
    _following = value;
    _sync();
  }

  /// Starts over: the lines sent so far come again.
  void setTail(int? value) {
    _tail = value;
    _cursor = null;
    _atCursor = 0;
    _floor = null;
    _repeats = 0;
    _styles.clear();
    if (_live) {
      _supervisor.retry();
    } else {
      _reloadOwed = true;
    }
  }

  void retry() {
    if (_live) _supervisor.retry();
  }

  void dispose() => _supervisor.dispose();
}
