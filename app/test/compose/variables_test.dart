import 'package:docker_mobile/src/compose/variables.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const values = {'A': 'x', 'EMPTY': ''};
  for (final (text, want) in const [
    (r'$A', 'x'), (r'${A}', 'x'), (r'a$A.b', 'ax.b'), (r'${N:-b}', 'b'), (r'${N-b}', 'b'), (r'${EMPTY:-b}', 'b'), (r'${EMPTY-b}', ''), //
    (r'${A:?no}', 'x'), (r'${EMPTY?no}', ''), (r'${A:+b}', 'b'), (r'${N:+b}', ''), (r'${EMPTY:+b}', ''), (r'${EMPTY+b}', 'b'),
    (r'${N:-${A}y}', 'xy'), (r'${N:-${M:-$A}}', 'x'), (r'$$A $${A}', r'$A ${A}'), ('plain', 'plain'), (r'${N:-}', ''),
  ]) {
    test('$text is "$want"', () => expect(fill(text, (n) => values[n]), want));
  }

  for (final text in [r'5$', r'a $ b', r'${A', r'${1}', r'${A!b}', r'${N:?told}', r'${EMPTY:?told}']) {
    test('$text is an error', () => expect(() => fill(text, (n) => values[n]), throwsA(isA<ComposeError>())));
  }

  test('only what is needed and has no value is missing', () {
    final missing = <String>[];
    fill(r'$A $B ${C:-1} ${D:-$E} ${F:+$G} ${H:?x} ${A:-$I}', (n) => values[n], missing: missing.add);
    expect(missing, ['B', 'E', 'H']);
  });

  test('one that must not be empty is still open without a value, and a mistake when left blank', () {
    final missing = <String>[];
    fill(r'${N:?told}', (_) => null, missing: missing.add);
    expect(missing, ['N']);
    expect(() => fill(r'${EMPTY:?told}', (n) => values[n], missing: missing.add), throwsA(isA<ComposeError>()));
  });

  group('env file', () {
    test('forms', () {
      expect(
          parseEnvFile('\uFEFFA=1\r\n  # note\r\nexport B = two words # note\r\nC=\r\nD\r\nE: 5\r\nF=a#b\r\nG="x # y" # z\r\nH=\'\$A "q"\'\r\nI=\$A-\${B}\r\nJ="1\r\n2"\r\nK=a=b'),
          {'A': '1', 'B': 'two words', 'C': '', 'D': null, 'E': '5', 'F': 'a#b', 'G': 'x # y', 'H': r'$A "q"', 'I': '1-two words', 'J': '1\n2', 'K': 'a=b'});
    });
    test('a value from outside goes first', () => expect(parseEnvFile('A=own\nB=\$A', look: (n) => n == 'A' ? 'out' : null)['B'], 'out'));
    for (final (text, line) in const [('A=1\n=2', 2), ('A="x', 1), ("A=1\n\nB='x'y", 3), ('A B=1', 1)]) {
      test('${text.replaceAll('\n', '|')} names line $line',
          () => expect(() => parseEnvFile(text), throwsA(isA<ComposeError>().having((e) => e.line, 'line', line))));
    }
  });
}
