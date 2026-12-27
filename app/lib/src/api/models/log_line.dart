import '../ansi.dart';
import '../stdcopy.dart';

/// One rendered log line with its source stream and optional timestamp.
class LogLine {
  /// Counts up over the life of a log view and is never used twice.
  final int seq;
  final LogStream source;

  /// Without escape codes; what they said is in [runs].
  final String text;
  final List<StyledRun> runs;
  final DateTime? timestamp;

  /// The daemon's RFC3339Nano timestamp string, kept verbatim so lines can be
  /// compared exactly; convert it with [rfc3339ToUnixNanos] before passing it
  /// back as a since cursor (the Engine only accepts `<seconds>.<nanos>`).
  final String? rawTimestamp;

  const LogLine({required this.source, required this.text, this.seq = 0, this.runs = const [], this.timestamp, this.rawTimestamp});
}
