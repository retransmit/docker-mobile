import 'package:docker_mobile/src/api/ansi.dart';
import 'package:docker_mobile/src/api/models/log_line.dart';
import 'package:docker_mobile/src/api/stdcopy.dart';
import 'package:docker_mobile/src/theme/app_theme.dart';
import 'package:docker_mobile/src/ui/widgets/log_line_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

double _contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return ((x > y ? x : y) + 0.05) / ((x > y ? y : x) + 0.05);
}

final _light = ColorScheme.fromSeed(seedColor: Colors.blue);
final _dark = ColorScheme.fromSeed(seedColor: Colors.blue, brightness: Brightness.dark);

Future<void> _pump(WidgetTester tester, LogLine line, {String query = ''}) => tester.pumpWidget(MaterialApp(
      theme: buildAppTheme(_light),
      darkTheme: buildAppTheme(_dark),
      home: Scaffold(body: Builder(builder: (_) => LogLineView(line: line, query: query, showTimestamp: false))),
    ));

/// The text of every span with the style it is drawn in.
List<(String, TextStyle)> _spans(WidgetTester tester) {
  final out = <(String, TextStyle)>[];
  void walk(InlineSpan span, TextStyle parent) {
    final style = parent.merge(span.style);
    if (span is TextSpan) {
      if (span.text case final t? when t.isNotEmpty) out.add((t, style));
      for (final c in span.children ?? const <InlineSpan>[]) {
        walk(c, style);
      }
    }
  }

  walk(tester.widget<RichText>(find.byType(RichText)).text, const TextStyle());
  return out;
}

LogLine _line(String raw, {LogStream source = LogStream.stdout}) {
  final l = AnsiParser().line(raw);
  return LogLine(source: source, text: l.text, runs: l.runs);
}

void main() {
  test('readableOn reaches 4.5, and leaves alone what already does', () {
    for (final (wanted, on) in [
      (Colors.black, _dark.surface),
      (Colors.yellow, _light.surface),
      (Colors.white, _light.surface),
      (const Color(0xFF808080), const Color(0xFF808080)),
      (const Color(0xFF0000AA), _dark.surface),
    ]) {
      expect(_contrast(readableOn(wanted, on), on), greaterThanOrEqualTo(4.5), reason: '$wanted on $on');
    }
    expect(readableOn(Colors.white, Colors.black), Colors.white);
  });

  testWidgets('a line without codes looks as before, errors in the error colour', (tester) async {
    await _pump(tester, _line('hello'));
    expect(_spans(tester).single.$2.color, _light.onSurface);
    await _pump(tester, _line('oops', source: LogStream.stderr));
    expect(_spans(tester).single.$2.color, _light.error);
  });

  testWidgets('every one of the 256 colours can be read in light and dark', (tester) async {
    final all = [for (var i = 0; i < 256; i++) '\x1b[38;5;${i}m${String.fromCharCode(0x100 + i)}'].join();
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    for (final (brightness, scheme) in [(Brightness.light, _light), (Brightness.dark, _dark)]) {
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      await _pump(tester, _line(all));
      await tester.pumpAndSettle();
      final spans = _spans(tester);
      expect(spans, hasLength(256));
      for (final (text, style) in spans) {
        expect(_contrast(style.color!, scheme.surface), greaterThanOrEqualTo(4.5), reason: '${text.codeUnits} $brightness');
      }
    }
  });

  testWidgets('green, bold and a background', (tester) async {
    await _pump(tester, _line('a\x1b[1;32mb\x1b[0;43mc'));
    final [a, b, c] = _spans(tester);
    expect((a.$1, b.$1, c.$1), ('a', 'b', 'c'));
    expect(b.$2.color!.g, greaterThan(b.$2.color!.r));
    expect(b.$2.fontWeight, FontWeight.bold);
    expect(c.$2.backgroundColor, isNotNull);
    expect(_contrast(c.$2.color!, c.$2.backgroundColor!), greaterThanOrEqualTo(4.5));
  });

  testWidgets('inverse without colours swaps text and background', (tester) async {
    await _pump(tester, _line('\x1b[7mx'));
    final style = _spans(tester).single.$2;
    expect(style.backgroundColor, _light.onSurface);
    expect(_contrast(style.color!, style.backgroundColor!), greaterThanOrEqualTo(4.5));
  });

  testWidgets('a match across a change of colour is marked in both parts', (tester) async {
    await _pump(tester, _line('xx\x1b[32mab\x1b[31mcd'), query: 'BC');
    final marked = [for (final (t, s) in _spans(tester)) if (s.backgroundColor == _light.tertiaryContainer) t];
    expect(marked, ['b', 'c']);
    expect(_spans(tester).map((s) => s.$1).join(), 'xxabcd');
  });

  testWidgets('an open line changes its colours from light to dark', (tester) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await _pump(tester, _line('\x1b[32mok'));
    final before = _spans(tester).single.$2.color!;
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();
    expect(_spans(tester).single.$2.color!.computeLuminance(), greaterThan(before.computeLuminance()));
  });
}
