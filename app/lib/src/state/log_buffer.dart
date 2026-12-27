import '../api/models/log_line.dart';
import 'log_search.dart';

const int kLogBufferCap = 5000;

/// How many characters wide [text] is; the letters of some languages, and
/// emoji, take two.
int cellsOf(String text) {
  var cells = 0;
  for (final c in text.codeUnits) {
    cells += c < 0x1100 || c >= 0xd800 && c < 0xe000 ? 1 : 2;
  }
  return cells;
}

/// Where [position] is in [items], which are sorted by [positionOf]: its
/// index, or the one it would get, as -index - 1.
int findPosition<T>(List<T> items, (int, int) position, (int, int) Function(T) positionOf) {
  var low = 0, high = items.length - 1;
  while (low <= high) {
    final middle = (low + high) >> 1;
    final (order, seq) = positionOf(items[middle]);
    if (order == position.$1 && seq == position.$2) return middle;
    order < position.$1 || order == position.$1 && seq < position.$2 ? low = middle + 1 : high = middle - 1;
  }
  return -low - 1;
}

/// The newest lines of a log, sorted, with the places that hold what is
/// searched for. Both are updated for what comes and goes, never built anew
/// for a single line.
class LogBuffer {
  final int cap;
  LogBuffer({this.cap = kLogBufferCap});

  final List<LogLine> lines = [];
  final List<LogMatch> matches = [];

  /// The match that was stepped to, as an index into [matches].
  int? current;

  /// The longest line so far, in characters.
  int widest = 0;

  /// Keep up to twice as many lines: each one that goes moves the text under
  /// the eyes of someone who reads further up.
  bool holding = false;
  String _search = '';
  Set<String> _hidden = const {};

  void addAll(List<LogLine> added) {
    for (final line in added) {
      _add(line);
    }
    trim();
  }

  void _add(LogLine line) {
    var at = lines.length;
    if (at > 0 && _before(line.position, lines.last.position)) {
      at = -findPosition(lines, line.position, (l) => l.position) - 1;
      // Older than all there is, and those before it are gone already.
      if (at == 0 && lines.length >= _limit) return;
    }
    lines.insert(at, line);
    final cells = cellsOf(line.text) + (line.from == null ? 0 : cellsOf(line.from!) + 1);
    if (cells > widest) widest = cells;
    final found = _matchesOf(line);
    if (found.isEmpty) return;
    var place = matches.length;
    if (place > 0 && _before(line.position, matches.last.position)) {
      place = -findPosition(matches, line.position, (m) => m.position) - 1;
      if (current != null && place <= current!) current = current! + found.length;
    }
    matches.insertAll(place, found);
  }

  static bool _before((int, int) a, (int, int) b) => a.$1 < b.$1 || a.$1 == b.$1 && a.$2 < b.$2;

  int get _limit => holding ? 2 * cap : cap;

  List<LogMatch> _matchesOf(LogLine line) => _search.isEmpty || _hidden.contains(line.from)
      ? const []
      : [for (final start in matchesIn(line.text, _search)) LogMatch(line.position, start, start + _search.length)];

  /// Drops the oldest lines beyond the limit, and their matches. The current
  /// match stays the same one; when it goes, the next one takes its place.
  void trim() {
    if (lines.length > _limit) {
      lines.removeRange(0, lines.length - _limit);
      final first = lines.first.position;
      var gone = 0;
      while (gone < matches.length && _before(matches[gone].position, first)) {
        gone++;
      }
      matches.removeRange(0, gone);
      if (current != null) current = current! > gone ? current! - gone : 0;
    }
    if (matches.isEmpty) {
      current = null;
    } else {
      current ??= matches.length - 1;
    }
  }

  /// Finds [value] in every line and goes to the newest match.
  void search(String value) {
    _search = value;
    _findAll();
  }

  /// Lines of the containers with these [names] have no matches.
  void hide(Set<String> names) {
    _hidden = names;
    _findAll();
  }

  void _findAll() {
    matches.clear();
    for (final line in lines) {
      matches.addAll(_matchesOf(line));
    }
    current = matches.isEmpty ? null : matches.length - 1;
  }

  void step(int by) {
    if (current != null) current = (current! + by) % matches.length;
  }

  /// The line at [position], or -1 when it is gone.
  int indexOf((int, int) position) {
    final i = findPosition(lines, position, (l) => l.position);
    return i < 0 ? -1 : i;
  }

  void clear() {
    lines.clear();
    matches.clear();
    current = null;
    widest = 0;
  }
}
