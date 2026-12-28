/// Something in the text that cannot be read. [text] never holds a value.
class ComposeError implements Exception {
  final String text;

  /// Within the text it was found in, when that is known.
  final int? line;
  const ComposeError(this.text, {this.line});

  @override
  String toString() => text;
}

final _name = RegExp(r'[A-Za-z_][A-Za-z0-9_]*');

/// Puts values in for `$A` and `${A}` with its defaults, the way Compose does.
///
/// [look] gives the value of a name, or null when it has none; [missing] hears
/// of a name that is needed and has none, instead of an error. With [lenient] a `$` that starts
/// nothing stays as it is, as in an env file; otherwise it is an error.
String fill(String text, String? Function(String name) look,
    {void Function(String name)? missing, bool lenient = false}) {
  final out = StringBuffer();
  String inner(String t) => fill(t, look, missing: missing, lenient: lenient);
  var i = 0;
  while (i < text.length) {
    if (text[i] != r'$') {
      out.write(text[i++]);
      continue;
    }
    if (text.startsWith(r'$$', i)) {
      out.write(r'$');
      i += 2;
      continue;
    }
    final braced = text.startsWith(r'${', i);
    final name = _name.matchAsPrefix(text, i + (braced ? 2 : 1))?.group(0);
    if (name == null) {
      if (!lenient) throw const ComposeError(r'A $ that is meant as a $ is written $$');
      out.write(text[i++]);
      continue;
    }
    if (!braced) {
      final value = look(name);
      if (value == null) missing?.call(name);
      out.write(value ?? '');
      i += 1 + name.length;
      continue;
    }
    final end = _closing(text, i + 2 + name.length);
    if (end < 0) {
      if (!lenient) throw ComposeError('The } of \${$name is missing');
      out.write(text[i++]);
      continue;
    }
    var rest = text.substring(i + 2 + name.length, end);
    i = end + 1;
    final value = look(name);
    if (rest.isEmpty) {
      if (value == null) missing?.call(name);
      out.write(value ?? '');
      continue;
    }
    final emptyCounts = rest.startsWith(':');
    if (emptyCounts) rest = rest.substring(1);
    final set = value != null && !(emptyCounts && value.isEmpty);
    final other = rest.isEmpty ? '' : rest.substring(1);
    switch (rest.isEmpty ? '' : rest[0]) {
      case '-':
        out.write(set ? value : inner(other));
      case '+':
        out.write(set ? inner(other) : '');
      case '?':
        // One that is there but empty was left blank by the user.
        if (!set && (missing == null || value != null)) throw ComposeError('$name must not be empty');
        if (!set) missing!(name);
        out.write(value ?? '');
      default:
        throw ComposeError('\${$name...} is written in a way Compose does not know');
    }
  }
  return out.toString();
}

/// The place of the } that belongs to a `${` before [from], or -1.
int _closing(String text, int from) {
  var depth = 1;
  for (var i = from; i < text.length; i++) {
    if (text.startsWith(r'${', i)) {
      depth++;
      i++;
    } else if (text[i] == '}' && --depth == 0) {
      return i;
    }
  }
  return -1;
}

final _key = RegExp(r'[A-Za-z0-9_.\-\[\]]+');

/// Reads the text of a `.env` file. A name without `=` has the value null.
/// [look] goes before what the file itself has set above; [missing] hears of
/// a name that has no value anywhere.
Map<String, String?> parseEnvFile(String text, {String? Function(String name)? look, void Function(String name)? missing}) {
  final values = <String, String?>{};
  final s = text.replaceAll('\r\n', '\n').replaceFirst('\uFEFF', '');
  String? get(String name) => look?.call(name) ?? values[name];
  var i = 0;
  int lineAt(int at) => '\n'.allMatches(s.substring(0, at)).length + 1;
  void toLineEnd() {
    while (i < s.length && s[i] != '\n') {
      i++;
    }
  }

  while (i < s.length) {
    if (s[i].trim().isEmpty) {
      i++;
      continue;
    }
    if (s[i] == '#') {
      toLineEnd();
      continue;
    }
    final export = RegExp(r'export[ \t]+').matchAsPrefix(s, i);
    if (export != null) i = export.end;
    final key = _key.matchAsPrefix(s, i);
    if (key == null) throw ComposeError('This line has no name', line: lineAt(i));
    i = key.end;
    while (i < s.length && (s[i] == ' ' || s[i] == '\t')) {
      i++;
    }
    if (i >= s.length || s[i] == '\n' || s[i] == '#') {
      final value = values[key[0]!] = look?.call(key[0]!);
      if (value == null) missing?.call(key[0]!);
      toLineEnd();
      continue;
    }
    if (s[i] != '=' && s[i] != ':') throw ComposeError('This name has a space or a character in it that is not allowed', line: lineAt(i));
    i++;
    while (i < s.length && (s[i] == ' ' || s[i] == '\t')) {
      i++;
    }
    if (i < s.length && (s[i] == "'" || s[i] == '"')) {
      final quote = s[i], start = i++;
      final raw = StringBuffer();
      while (i < s.length && s[i] != quote) {
        if (s[i] != r'\' || i + 1 >= s.length) {
          raw.write(s[i++]);
          continue;
        }
        final next = s[i + 1];
        i += 2;
        raw.write(quote == "'"
            ? (next == "'" ? next : '\\$next')
            : switch (next) { 'n' => '\n', 'r' => '\r', 't' => '\t', '"' || r'\' || "'" => next, r'$' => r'$$', _ => '\\$next' });
      }
      if (i >= s.length) throw ComposeError('The closing quote is missing', line: lineAt(start));
      i++;
      values[key[0]!] = quote == "'" ? '$raw' : fill('$raw', get, missing: missing, lenient: true);
      while (i < s.length && (s[i] == ' ' || s[i] == '\t')) {
        i++;
      }
      if (i < s.length && s[i] != '\n' && s[i] != '#') throw ComposeError('There is something after the closing quote', line: lineAt(i));
      toLineEnd();
      continue;
    }
    final start = i;
    toLineEnd();
    final comment = RegExp(r'(^|\s)#').firstMatch(s.substring(start, i));
    final raw = s.substring(start, comment == null ? i : start + comment.start);
    values[key[0]!] = fill(raw.trimRight(), get, missing: missing, lenient: true);
  }
  return values;
}
