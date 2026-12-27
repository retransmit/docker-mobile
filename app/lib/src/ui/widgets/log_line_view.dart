import 'package:flutter/material.dart';

import '../../api/ansi.dart';
import '../../api/models/log_line.dart';
import '../../api/stdcopy.dart';

/// The 16 named colours, per brightness of the app.
const _onLight = [
  0x000000, 0xB3261E, 0x1B7F37, 0x8A6100, 0x1F5FBF, 0x8E3FA8, 0x0B7285, 0x5F6368, //
  0x5F6368, 0xD1242F, 0x1A8F3C, 0x9A6B00, 0x2C6FD6, 0xA34CC0, 0x0E8197, 0x3C4043,
];
const _onDark = [
  0x9AA0A6, 0xF28B82, 0x81C995, 0xFDD663, 0x8AB4F8, 0xD7AEFB, 0x78D9EC, 0xE8EAED, //
  0xBDC1C6, 0xFF9E94, 0xA8DAB5, 0xFDE293, 0xAECBFA, 0xE9D2FD, 0xA1E4F2, 0xFFFFFF,
];

Color _colorOf(AnsiColor c, Brightness brightness) {
  final index = c.index;
  if (index == null) return Color(0xFF000000 | c.rgb!);
  if (index < 16) return Color(0xFF000000 | (brightness == Brightness.dark ? _onDark : _onLight)[index]);
  if (index >= 232) {
    final grey = 8 + (index - 232) * 10;
    return Color.fromARGB(255, grey, grey, grey);
  }
  int level(int n) => n == 0 ? 0 : 55 + n * 40;
  final i = index - 16;
  return Color.fromARGB(255, level(i ~/ 36), level(i ~/ 6 % 6), level(i % 6));
}

double _contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return x > y ? (x + 0.05) / (y + 0.05) : (y + 0.05) / (x + 0.05);
}

final _readable = <(int, int), Color>{};

/// [wanted], moved towards black or white as far as it takes to be read on
/// [background] (a contrast of 4.5, as WCAG asks for).
Color readableOn(Color wanted, Color background) {
  final key = (wanted.toARGB32(), background.toARGB32());
  final known = _readable[key];
  if (known != null) return known;
  // A program can use any number of colours of its own.
  if (_readable.length >= 1000) _readable.clear();
  final end = _contrast(Colors.white, background) > _contrast(Colors.black, background) ? Colors.white : Colors.black;
  var color = wanted;
  for (var step = 1; step <= 20 && _contrast(color, background) < 4.5; step++) {
    color = Color.lerp(wanted, end, step / 20)!;
  }
  return _readable[key] = color;
}

/// One line of a log, in the colours the program chose and with what was
/// searched for marked.
class LogLineView extends StatelessWidget {
  final LogLine line;
  final String query;
  final bool showTimestamp;
  const LogLineView({super.key, required this.line, required this.query, required this.showTimestamp});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final base = TextStyle(
      fontFamily: 'monospace',
      fontSize: 12,
      color: line.source == LogStream.stderr ? scheme.error : scheme.onSurface,
    );
    final stamp = line.timestamp;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 1),
      child: Text.rich(TextSpan(style: base, children: [
        if (showTimestamp && stamp != null) TextSpan(text: '${stamp.toLocal().toIso8601String()} '),
        ..._spans(scheme, base),
      ])),
    );
  }

  /// Cuts the text wherever a colour or a match begins or ends.
  List<TextSpan> _spans(ColorScheme scheme, TextStyle base) {
    final text = line.text;
    final matches = matchesIn(text, query);
    if (line.runs.isEmpty && matches.isEmpty) return [TextSpan(text: text)];
    final marked = TextStyle(
      backgroundColor: scheme.tertiaryContainer,
      color: scheme.onTertiaryContainer,
      fontWeight: FontWeight.bold,
    );
    final cuts = <int>{
      0,
      text.length,
      for (final r in line.runs) ...[r.start, r.end],
      for (final start in matches) ...[start, start + query.length],
    }.toList()
      ..sort();
    final spans = <TextSpan>[];
    var run = 0, match = 0;
    for (var i = 0; i + 1 < cuts.length; i++) {
      final from = cuts[i];
      while (run < line.runs.length && line.runs[run].end <= from) {
        run++;
      }
      while (match < matches.length && matches[match] + query.length <= from) {
        match++;
      }
      final styled = run < line.runs.length && line.runs[run].start <= from;
      final hit = match < matches.length && matches[match] <= from;
      var style = styled ? _styleOf(line.runs[run].style, scheme, base) : null;
      if (hit) style = (style ?? const TextStyle()).merge(marked);
      spans.add(TextSpan(text: text.substring(from, cuts[i + 1]), style: style));
    }
    return spans;
  }

  static TextStyle _styleOf(AnsiStyle s, ColorScheme scheme, TextStyle base) {
    var fg = s.fg == null ? base.color! : _colorOf(s.fg!, scheme.brightness);
    var bg = s.bg == null ? scheme.surface : _colorOf(s.bg!, scheme.brightness);
    if (s.inverse) (fg, bg) = (bg, fg);
    if (s.dim) fg = Color.lerp(fg, bg, 0.4)!;
    return TextStyle(
      color: readableOn(fg, bg),
      backgroundColor: s.bg != null || s.inverse ? bg : null,
      fontWeight: s.bold ? FontWeight.bold : null,
      fontStyle: s.italic ? FontStyle.italic : null,
      decoration: s.underline ? TextDecoration.underline : null,
    );
  }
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
