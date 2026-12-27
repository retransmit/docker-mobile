/// A place in the log that holds what is searched for: the line's position
/// and the part of its text from [start] up to [end].
class LogMatch {
  final (int, int) position;
  final int start, end;
  const LogMatch(this.position, this.start, this.end);

  int get seq => position.$2;
}

/// Where [query] begins in [text], ignoring case, without overlaps.
List<int> matchesIn(String text, String query) {
  if (query.isEmpty) return const [];
  final haystack = text.toLowerCase(), needle = query.toLowerCase();
  // A few letters change their length in lower case; the places would be off.
  if (haystack.length != text.length || needle.length != query.length) return _matchesSlow(text, query);
  final found = <int>[];
  for (var i = haystack.indexOf(needle); i >= 0; i = haystack.indexOf(needle, i + needle.length)) {
    found.add(i);
  }
  return found;
}

List<int> _matchesSlow(String text, String query) =>
    [for (final m in RegExp(RegExp.escape(query), caseSensitive: false).allMatches(text)) m.start];
