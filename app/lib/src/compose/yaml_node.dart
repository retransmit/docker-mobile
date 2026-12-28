import 'package:yaml/yaml.dart';

import 'variables.dart';

/// One thing that keeps the file from being used, and where it is.
class Problem {
  /// Null when it is not about one line.
  final int? line;
  final String text;
  const Problem(this.line, this.text);

  @override
  String toString() => line == null ? text : 'Line $line: $text';
}

/// A value of the file: null, bool, int, double, String, a list or a map,
/// read the way Compose reads it and with anchors and `<<` worked in.
class Node {
  final int line;
  final Object? value;
  const Node(this.line, this.value);
}

/// A date that is not in quotes. Compose turns it into something nobody wants.
class BareDate {
  const BareDate();
}

const _maxNodes = 20000, _maxDepth = 60;

class YamlReader {
  /// Fills in the variables of a text.
  final String Function(String text) fillIn;
  final void Function(int line, String text) problem;
  YamlReader({required this.fillIn, required this.problem});

  int _nodes = 0;

  /// The file, or null when it cannot be read at all, which is then told
  /// through [problem].
  Node? read(String text) {
    if (_hasGroupAsKey(text)) {
      problem(1, 'A name in this file is a list or a group, which the app does not read');
      return null;
    }
    try {
      return _convert(loadYamlNode(text), 0);
    } on YamlException catch (e) {
      problem((e.span?.start.line ?? 0) + 1, _clean(e.message));
    } on ComposeError catch (e) {
      problem(e.line ?? 1, e.text);
    } on StackOverflowError {
      problem(1, 'The file is nested too deeply');
    }
    return null;
  }

  /// The YAML package works anchors out in full where one is used as a name,
  /// which a few nested ones turn into minutes.
  static bool _hasGroupAsKey(String text) =>
      RegExp(r'\*\w').allMatches(text).length >= 10 &&
      RegExp(r'(^|[{\[,])\s*(- +)*\?\s|[\]}]\s*:(\s|$)|\*[\w-]+\s+:', multiLine: true).hasMatch(text);

  /// Only the messages known not to repeat something from the file.
  static String _clean(String message) => switch (message) {
        'Duplicate mapping key.' => 'This setting is there twice',
        _ when message.contains('alias') => 'This name after * is not set anywhere above with &',
        _ => 'This is not valid YAML. Check the spaces at the start of the lines',
      };

  Node _convert(YamlNode node, int depth) {
    final line = node.span.start.line + 1;
    if (++_nodes > _maxNodes) throw ComposeError('The file is too big once its anchors are worked in', line: line);
    if (depth > _maxDepth) throw ComposeError('The file is nested too deeply', line: line);
    switch (node) {
      case YamlScalar():
        final value = plainOrQuoted(node);
        if (value is! String) return Node(line, value);
        try {
          return Node(line, fillIn(value));
        } on ComposeError catch (e) {
          problem(line, e.text);
          return Node(line, '');
        }
      case YamlList():
        return Node(line, [for (final n in node.nodes) _convert(n, depth + 1)]);
      case YamlMap():
        final map = <String, Node>{};
        final merged = <String, Node>{};
        for (final MapEntry(:key, :value) in node.nodes.entries) {
          final k = key as YamlNode;
          final keyLine = k.span.start.line + 1;
          if (k is! YamlScalar) throw ComposeError('A setting must have a plain name', line: keyLine);
          final name = '${textOf(plainOrQuoted(k)) ?? ''}';
          final converted = _convert(value, depth + 1);
          if (name != '<<') {
            // The line of the name is where the eye looks for it.
            map[name] = Node(keyLine, converted.value);
            continue;
          }
          final sources = converted.value is List<Node> ? converted.value as List<Node> : [converted];
          for (final source in sources) {
            if (source.value is! Map<String, Node>) throw ComposeError('What << points at is not a group of settings', line: keyLine);
            for (final e in (source.value as Map<String, Node>).entries) {
              merged.putIfAbsent(e.key, () => e.value); // the first one wins
            }
          }
        }
        return Node(line, {...merged, ...map});
      default:
        throw ComposeError('This cannot be read', line: line);
    }
  }

  static final _date = RegExp(r'^\d{4}-\d{1,2}-\d{1,2}([Tt ]|$)');
  static final _int = RegExp(r'^[-+]?(0[xX][0-9a-fA-F_]+|0[oO][0-7_]+|0[bB][01_]+|[0-9][0-9_]*)$');
  static final _float = RegExp(r'^[-+]?(\.[0-9]+|[0-9][0-9_]*(\.[0-9_]*)?)([eE][-+]?[0-9]+)?$');

  /// What a scalar means to Compose, which is not always what the YAML
  /// package makes of it: to Compose `0644` is octal and `1_000` a number.
  static Object? plainOrQuoted(YamlScalar node) {
    if (node.style != ScalarStyle.PLAIN && node.style != ScalarStyle.ANY) return node.value is String ? node.value : '${node.value}';
    // The span of a value begins with its anchor and its tag.
    final marks = RegExp(r'^(?:[&!]\S*\s+)+').stringMatch(node.span.text) ?? '';
    if (marks.contains('!') && node.value is String) return node.value;
    final text = node.value is String ? node.value as String : node.span.text.substring(marks.length).trim();
    if (node.value == null) return null;
    switch (text) {
      case '' || '~' || 'null' || 'Null' || 'NULL':
        return null;
      case 'true' || 'True' || 'TRUE':
        return true;
      case 'false' || 'False' || 'FALSE':
        return false;
    }
    if (_date.hasMatch(text)) return const BareDate();
    if (_int.hasMatch(text)) {
      final negative = text.startsWith('-');
      final digits = text.replaceAll('_', '').replaceFirst(RegExp('^[-+]'), '').toLowerCase();
      final value = switch (digits) {
        _ when digits.startsWith('0x') => int.tryParse(digits.substring(2), radix: 16),
        _ when digits.startsWith('0o') => int.tryParse(digits.substring(2), radix: 8),
        _ when digits.startsWith('0b') => int.tryParse(digits.substring(2), radix: 2),
        _ when digits.length > 1 && digits.startsWith('0') => int.tryParse(digits, radix: 8),
        _ => int.tryParse(digits),
      };
      if (value == 0 && negative) return -0.0;
      if (value != null) return negative ? -value : value;
      // Too long for a number here, and just right for Compose.
      final big = BigInt.tryParse(digits);
      if (big != null && !negative && big.bitLength <= 64) return '$big';
    }
    if (_float.hasMatch(text)) return double.tryParse(text.replaceAll('_', '')) ?? text;
    return text;
  }

  /// Go writes 1234567.5 as 1.2345675e+06, and Compose is written in Go.
  static String _goFloat(double d) {
    final [digits, power] = d.toStringAsExponential().split('e');
    final exponent = int.parse(power);
    if (exponent >= -4 && exponent < 6) {
      final plain = d.toString();
      return plain.endsWith('.0') ? plain.substring(0, plain.length - 2) : plain;
    }
    return '${digits}e${exponent < 0 ? '-' : '+'}${'${exponent.abs()}'.padLeft(2, '0')}';
  }

  /// How Compose writes a value where it wants a text, null for nothing.
  static Object? textOf(Object? value) => switch (value) {
        null => null,
        final double d => _goFloat(d),
        final Object v => '$v',
      };
}
