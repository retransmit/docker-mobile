import '../ansi.dart';
import '../stdcopy.dart';

/// One rendered log line with its source stream and optional timestamp.
class LogLine {
  /// Counts up over the life of a log view and is never used twice.
  final int seq;

  /// Its time in a view of several containers, which is what such a view is
  /// sorted by; the same for all lines of a single log.
  final int order;

  /// The container it is from, in a view of several.
  final String? from;
  final LogStream source;

  /// Without escape codes; what they said is in [runs].
  final String text;
  final List<StyledRun> runs;
  final DateTime? timestamp;

  /// The daemon's RFC3339Nano timestamp string, kept verbatim so lines can be
  /// compared exactly; convert it with [rfc3339ToUnixNanos] before passing it
  /// back as a since cursor (the Engine only accepts `<seconds>.<nanos>`).
  final String? rawTimestamp;

  const LogLine({required this.source, required this.text, this.seq = 0, this.order = 0, this.from, this.runs = const [], this.timestamp, this.rawTimestamp});

  /// Lines are sorted by this, and found by it.
  (int, int) get position => (order, seq);
}
