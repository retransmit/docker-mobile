import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models/log_line.dart';
import 'log_buffer.dart';
import 'log_search.dart';

enum LogsStatus { streaming, paused, idle, reconnecting, error }

class LogsState {
  final List<LogLine> lines;
  final bool following;
  final bool timestamps;
  final int? tail;
  final String search;

  /// Every place in [lines] that holds [search], the oldest first.
  final List<LogMatch> matches;

  /// The match that was stepped to, as an index into [matches].
  final int? current;

  /// Leaves out the lines without a match.
  final bool onlyMatches;

  /// The containers whose lines are left out, by name.
  final Set<String> hidden;

  /// The containers whose log cannot be read, by name, and why.
  final Map<String, String> failed;

  /// The longest line, in characters.
  final int widest;
  final LogsStatus status;
  final String? error;

  const LogsState({
    this.lines = const [],
    this.following = true,
    this.timestamps = false,
    this.tail,
    this.search = '',
    this.matches = const [],
    this.current,
    this.onlyMatches = false,
    this.hidden = const {},
    this.failed = const {},
    this.widest = 0,
    this.status = LogsStatus.streaming,
    this.error,
  });

  List<LogLine> get visibleLines {
    final shown = hidden.isEmpty ? lines : lines.where((l) => !hidden.contains(l.from)).toList();
    if (search.isEmpty || !onlyMatches) return shown;
    final hits = {for (final m in matches) m.seq};
    return shown.where((l) => hits.contains(l.seq)).toList();
  }

  LogsState copyWith({
    List<LogLine>? lines,
    bool? following,
    bool? timestamps,
    int? tail,
    bool clearTail = false,
    String? search,
    List<LogMatch>? matches,
    int? Function()? current,
    bool? onlyMatches,
    Set<String>? hidden,
    Map<String, String>? failed,
    int? widest,
    LogsStatus? status,
    String? error,
    bool clearError = false,
  }) {
    return LogsState(
      lines: lines ?? this.lines,
      following: following ?? this.following,
      timestamps: timestamps ?? this.timestamps,
      tail: clearTail ? null : (tail ?? this.tail),
      search: search ?? this.search,
      matches: matches ?? this.matches,
      current: current == null ? this.current : current(),
      onlyMatches: onlyMatches ?? this.onlyMatches,
      hidden: hidden ?? this.hidden,
      failed: failed ?? this.failed,
      widest: widest ?? this.widest,
      status: status ?? this.status,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// A log on screen: its lines, the search in them and the ways to look at
/// them. Where the lines come from is up to the class that extends it.
abstract class LogView extends StateNotifier<LogsState> {
  LogView(super.state);

  final _buffer = LogBuffer();

  void addLines(List<LogLine> lines) {
    if (lines.isEmpty) return;
    _buffer.addAll(lines);
    _show();
  }

  void clearLines() {
    _buffer.clear();
    _show();
  }

  void _show() => state = state.copyWith(
      lines: _buffer.lines, matches: _buffer.matches, current: () => _buffer.current, widest: _buffer.widest);

  /// Whether to keep old lines for longer (up to twice as many), because
  /// someone reads further up.
  void setHolding(bool value) {
    if (value == _buffer.holding) return;
    _buffer.holding = value;
    if (value) return;
    _buffer.trim();
    _show();
  }

  /// Finds [value] in every line and goes to the newest match.
  void setSearch(String value) {
    _buffer.search(value);
    state = state.copyWith(search: value);
    _show();
  }

  void setHidden(Set<String> names) {
    _buffer.hide(names);
    state = state.copyWith(hidden: names);
    _show();
  }

  void setOnlyMatches(bool value) => state = state.copyWith(onlyMatches: value);

  /// The next newer match, and after the last one the first.
  void nextMatch() => _step(1);

  /// The next older match, and after the first one the last.
  void previousMatch() => _step(-1);

  void _step(int by) {
    _buffer.step(by);
    state = state.copyWith(current: () => _buffer.current);
  }

  /// Display-only: the daemon always sends timestamps.
  void setTimestamps(bool value) => state = state.copyWith(timestamps: value);

  /// Pause = freeze the view and stop reading; resume continues from the
  /// last line received (no gap, no duplicates).
  void setFollowing(bool value);

  /// Starts over with a new tail size (a one-off fetch while paused).
  void setTail(int? value);

  /// Reopens now, continuing from the last line received. Ignored while the
  /// session is away: the stream restarts by itself when it returns, if the
  /// user follows.
  void retry();

  /// The session is (not) usable: pause while reconnecting or backgrounded.
  void setLive(bool live);

  String snapshot() =>
      state.lines.map((l) => l.from == null ? l.text : '${l.from}: ${l.text}').join('\n');
}
