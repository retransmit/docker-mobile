import 'package:docker_mobile/src/api/ansi.dart';
import 'package:flutter_test/flutter_test.dart';

const _green = AnsiStyle(fg: AnsiColor.indexed(2));

void main() {
  ({String text, List<StyledRun> runs}) one(String raw) => AnsiParser().line(raw);
  AnsiStyle styleOf(String codes) => one('\x1b[${codes}mx').runs.single.style;

  test('a colour and its reset', () {
    final l = one('\x1b[0;32mok\x1b[0m done');
    expect(l.text, 'ok done');
    expect(l.runs, [const StyledRun(0, 2, _green)]);
  });

  test('plain text has no runs', () {
    expect(one('hello\tworld').text, 'hello\tworld');
    expect(one('hello').runs, isEmpty);
  });

  test('every code of the 16 colours', () {
    for (var i = 0; i < 8; i++) {
      expect(styleOf('${30 + i}'), AnsiStyle(fg: AnsiColor.indexed(i)));
      expect(styleOf('${40 + i}'), AnsiStyle(bg: AnsiColor.indexed(i)));
      expect(styleOf('${90 + i}'), AnsiStyle(fg: AnsiColor.indexed(8 + i)));
      expect(styleOf('${100 + i}'), AnsiStyle(bg: AnsiColor.indexed(8 + i)));
    }
  });

  test('256 and 24-bit colours, also written with colons, and what follows them', () {
    expect(styleOf('38;5;208;1'), const AnsiStyle(fg: AnsiColor.indexed(208), bold: true));
    expect(styleOf('48;2;1;2;3;4'), const AnsiStyle(bg: AnsiColor.rgb(0x010203), underline: true));
    expect(styleOf('38:5:208'), const AnsiStyle(fg: AnsiColor.indexed(208)));
    expect(styleOf('38:2::1:2:3'), const AnsiStyle(fg: AnsiColor.rgb(0x010203)));
    expect(styleOf('38:2:1:2:3'), const AnsiStyle(fg: AnsiColor.rgb(0x010203)));
    expect(styleOf('1;58;5;4;3'), const AnsiStyle(bold: true, italic: true)); // the underline's colour is ignored
  });

  test('colours that make no sense are ignored', () {
    for (final codes in ['38;5;999', '38;2;1;2;300', '38;5', '38', '38;7;1', '99999999999999999999']) {
      expect(one('\x1b[${codes}mx'), isA<({String text, List<StyledRun> runs})>());
      expect(one('\x1b[${codes}mx').text, 'x', reason: codes);
    }
    expect(one('\x1b[38;5;999mx').runs, isEmpty);
  });

  test('the other styles and their resets', () {
    expect(styleOf('1;2;3;4;7'), const AnsiStyle(bold: true, dim: true, italic: true, underline: true, inverse: true));
    for (final (on, off) in [('1', '22'), ('2', '22'), ('3', '23'), ('4', '24'), ('7', '27'), ('31', '39'), ('41', '49')]) {
      expect(one('\x1b[${on}ma\x1b[${off}mb').runs, hasLength(1), reason: on);
      expect(one('\x1b[${on}ma\x1b[${off}mb').runs.single.end, 1, reason: on);
    }
    expect(one('\x1b[1;31ma\x1b[mb').runs.single.end, 1);
    expect(one('\x1b[31;1ma\x1b[;32mb').runs.last.style, _green); // an empty one is a reset
  });

  test('neighbours that look the same are one run', () {
    expect(one('\x1b[32ma\x1b[32mb').runs, [const StyledRun(0, 2, _green)]);
  });

  test('a style without a reset goes on to the next line', () {
    final p = AnsiParser();
    p.line('\x1b[32mone');
    expect(p.line('two').runs, [const StyledRun(0, 3, _green)]);
    expect(p.line('').runs, isEmpty);
    p.line('\x1b[0m');
    expect(p.line('three').runs, isEmpty);
  });

  test('everything else that is no text leaves nothing', () {
    for (final junk in [
      '\x1b[1A', '\x1b[?25l', '\x1b[10;20H', '\x1b[>4;2m', '\x1b[ q', // cursor and modes
      '\x1b]0;title\x07', '\x1b]0;title\x1b\\', '\x1bPq#0\x1b\\', '\x1b_x\x1b\\', // titles and the like
      '\x1b(B', '\x1b=', '\x1b7', '\x1bM', '\x9b31;0m', '\x07', '\x08', '\x00', '\x7f',
    ]) {
      expect(one('a${junk}b').text, 'ab', reason: junk.codeUnits.toString());
      expect(one('a${junk}b').runs, isEmpty, reason: junk.codeUnits.toString());
    }
    expect(one('\x1b]8;;https://x.y\x1b\\link\x1b]8;;\x1b\\').text, 'link');
  });

  test('a sequence that never ends leaves nothing', () {
    for (final junk in ['\x1b', '\x1b[', '\x1b[31', '\x1b[31;', '\x1b]0;ti', '\x1b(']) {
      expect(one('a$junk').text, 'a', reason: junk.codeUnits.toString());
    }
  });

  test('text after a broken sequence survives', () {
    expect(one('\x1b[31\u00e9').text, '\u00e9');
    expect(one('\x1b[3\x1b[32mx').runs, [const StyledRun(0, 1, _green)]);
  });

  test('a carriage return shows the last state of the line', () {
    expect(one('10%\r50%\r100%').text, '100%');
    expect(one('line\r').text, 'line');
    expect(one('line\r\r').text, 'line');
    expect(one('\x1b[32mok\x1b[0m\r').runs, [const StyledRun(0, 2, _green)]);
    final l = one('\x1b[32m10%\r100%');
    expect((l.text, l.runs.single.end), ('100%', 4)); // the colour is still on
  });

  test('a line made of nothing but codes is quick', () {
    final watch = Stopwatch()..start();
    one('\x1b[31mx\x1b[0m' * 20000);
    one('\x1b[' * 50000);
    one('\x1b]' * 50000);
    expect(watch.elapsedMilliseconds, lessThan(1500));
  });

  test('spinners that go back with a cursor code show their last state', () {
    expect(one('a loading\x1b[2K\x1b[1Gb loading\x1b[2K\x1b[Gdone').text, 'done');
    expect(one('50%\x1b[0G100%').text, '100%');
    expect(one('progress 50%\r\x1b[K').text, '');
    expect(one('progress 50%\r\x1b[Kdone').text, 'done');
    expect(one('match\x1b[K here').text, 'match here'); // grep: clears only what follows
    expect(one('a\x1b[5Gb').text, 'ab');
  });
}
