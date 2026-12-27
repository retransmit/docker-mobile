/// Terminal escape codes in log lines: colours and styles become
/// [StyledRun]s, everything else that is no text is dropped.
library;

/// A colour as a program names it: one of the terminal's 256, or its own.
class AnsiColor {
  /// 0-15 the named colours, 16-231 a colour cube, 232-255 greys.
  final int? index;

  /// 0xRRGGBB.
  final int? rgb;
  const AnsiColor.indexed(int this.index) : rgb = null;
  const AnsiColor.rgb(int this.rgb) : index = null;

  @override
  bool operator ==(Object other) => other is AnsiColor && other.index == index && other.rgb == rgb;
  @override
  int get hashCode => Object.hash(index, rgb);
  @override
  String toString() => index != null ? 'AnsiColor($index)' : 'AnsiColor(#${rgb!.toRadixString(16)})';
}

class AnsiStyle {
  final AnsiColor? fg, bg;
  final bool bold, dim, italic, underline, inverse;
  const AnsiStyle({
    this.fg,
    this.bg,
    this.bold = false,
    this.dim = false,
    this.italic = false,
    this.underline = false,
    this.inverse = false,
  });

  static const plain = AnsiStyle();

  AnsiStyle _with({
    AnsiColor? Function()? fg,
    AnsiColor? Function()? bg,
    bool? bold,
    bool? dim,
    bool? italic,
    bool? underline,
    bool? inverse,
  }) =>
      AnsiStyle(
        fg: fg == null ? this.fg : fg(),
        bg: bg == null ? this.bg : bg(),
        bold: bold ?? this.bold,
        dim: dim ?? this.dim,
        italic: italic ?? this.italic,
        underline: underline ?? this.underline,
        inverse: inverse ?? this.inverse,
      );

  @override
  bool operator ==(Object other) =>
      other is AnsiStyle &&
      other.fg == fg &&
      other.bg == bg &&
      other.bold == bold &&
      other.dim == dim &&
      other.italic == italic &&
      other.underline == underline &&
      other.inverse == inverse;
  @override
  int get hashCode => Object.hash(fg, bg, bold, dim, italic, underline, inverse);
  @override
  String toString() => 'AnsiStyle(fg: $fg, bg: $bg, bold: $bold, dim: $dim, italic: $italic, '
      'underline: $underline, inverse: $inverse)';
}

/// The part of a line from [start] up to [end] that is drawn in [style].
class StyledRun {
  final int start, end;
  final AnsiStyle style;
  const StyledRun(this.start, this.end, this.style);

  @override
  bool operator ==(Object other) =>
      other is StyledRun && other.start == start && other.end == end && other.style == style;
  @override
  int get hashCode => Object.hash(start, end, style);
  @override
  String toString() => 'StyledRun($start-$end, $style)';
}

/// Reads one stream line by line. A style goes on until it is reset, over
/// the ends of lines, as in a terminal.
class AnsiParser {
  AnsiStyle _style = AnsiStyle.plain;

  // The line that is being read.
  final _text = StringBuffer();
  var _runs = <StyledRun>[];

  /// The cursor is back at the start of the line. What is there stays until
  /// something is written over it, so a line's end changes nothing.
  bool _returned = false;

  void _clear() {
    _text.clear();
    _runs = [];
    _returned = false;
  }

  static final _control = RegExp('[\x00-\x08\x0a-\x1f\x7f-\x9f]');

  static const _esc = 0x1b, _bel = 0x07;

  /// [raw] without its line end. The runs are only those that differ from
  /// plain text; their offsets are into the text returned.
  ({String text, List<StyledRun> runs}) line(String raw) {
    if (!raw.contains(_control)) {
      return (
        text: raw,
        runs: raw.isEmpty || _style == AnsiStyle.plain ? const [] : [StyledRun(0, raw.length, _style)],
      );
    }
    _clear();
    var i = 0;
    while (i < raw.length) {
      final next = raw.indexOf(_control, i);
      final stop = next < 0 ? raw.length : next;
      if (stop > i) _write(raw.substring(i, stop));
      if (next < 0) break;
      final c = raw.codeUnitAt(next);
      if (c == _esc) {
        i = _escape(raw, next + 1);
      } else if (c == 0x9b) {
        i = _csi(raw, next + 1);
      } else {
        if (c == 0x0d) _returned = true;
        i = next + 1;
      }
    }
    return (text: _text.toString(), runs: _runs);
  }

  void _write(String part) {
    if (_returned) _clear();
    final start = _text.length;
    _text.write(part);
    if (_style == AnsiStyle.plain) return;
    if (_runs.isNotEmpty && _runs.last.end == start && _runs.last.style == _style) {
      _runs.last = StyledRun(_runs.last.start, _text.length, _style);
    } else {
      _runs.add(StyledRun(start, _text.length, _style));
    }
  }

  /// Skips the sequence that starts after the ESC before [i] and returns
  /// where the text goes on.
  int _escape(String raw, int i) {
    if (i >= raw.length) return i;
    final c = raw.codeUnitAt(i);
    if (c == 0x5b) return _csi(raw, i + 1); // [
    // ] P X ^ _ start a string that ends with BEL or ESC \.
    if (c == 0x5d || c == 0x50 || c == 0x58 || c == 0x5e || c == 0x5f) {
      for (i++; i < raw.length; i++) {
        final d = raw.codeUnitAt(i);
        if (d == _bel) return i + 1;
        if (d == _esc) return i + 1 < raw.length && raw.codeUnitAt(i + 1) == 0x5c ? i + 2 : i;
      }
      return i;
    }
    while (i < raw.length && _within(raw, i, 0x20, 0x2f)) {
      i++;
    }
    return i < raw.length && _within(raw, i, 0x30, 0x7e) ? i + 1 : i;
  }

  /// `ESC [`, parameters, one letter. `m` is a style; `G` and `K` are how
  /// spinners go back to the start of a line and clear it.
  int _csi(String raw, int start) {
    var i = start;
    while (i < raw.length && _within(raw, i, 0x30, 0x3f)) {
      i++;
    }
    final parameters = raw.substring(start, i);
    final intermediates = i;
    while (i < raw.length && _within(raw, i, 0x20, 0x2f)) {
      i++;
    }
    // Cut short, or broken by something else: that is text again.
    if (i >= raw.length || !_within(raw, i, 0x40, 0x7e)) return i;
    if (i == intermediates && !parameters.contains(RegExp('[<=>?]'))) {
      switch (raw[i]) {
        case 'm':
          _apply(parameters);
        case 'G' when const {'', '0', '1'}.contains(parameters):
          _returned = true;
        case 'K' when parameters == '2' || _returned && const {'', '0'}.contains(parameters):
          _clear();
      }
    }
    return i + 1;
  }

  static bool _within(String s, int i, int from, int to) {
    final c = s.codeUnitAt(i);
    return c >= from && c <= to;
  }

  void _apply(String parameters) {
    final parts = parameters.split(';');
    for (var i = 0; i < parts.length; i++) {
      final sub = parts[i].split(':');
      final code = sub.first.isEmpty ? 0 : int.tryParse(sub.first);
      if (code == 38 || code == 48 || code == 58) {
        AnsiColor? color;
        if (sub.length > 1) {
          // 38:5:n, 38:2:r:g:b, or with a colour space in between, 38:2::r:g:b.
          color = _color(sub[1], sub.length > 5 ? sub.sublist(3) : sub.sublist(2));
        } else if (i + 1 < parts.length) {
          final values = switch (parts[i + 1]) { '5' => 1, '2' => 3, _ => 0 };
          final end = i + 2 + values;
          if (end <= parts.length) color = _color(parts[i + 1], parts.sublist(i + 2, end));
          i = end - 1; // past the end when there are too few
        }
        if (color != null && code != 58) {
          _style = code == 38 ? _style._with(fg: () => color) : _style._with(bg: () => color);
        }
        continue;
      }
      _style = switch (code) {
        0 => AnsiStyle.plain,
        1 => _style._with(bold: true),
        2 => _style._with(dim: true),
        3 => _style._with(italic: true),
        4 => _style._with(underline: sub.length < 2 || sub[1] != '0'),
        7 => _style._with(inverse: true),
        22 => _style._with(bold: false, dim: false),
        23 => _style._with(italic: false),
        24 => _style._with(underline: false),
        27 => _style._with(inverse: false),
        39 => _style._with(fg: () => null),
        49 => _style._with(bg: () => null),
        final c? when c >= 30 && c <= 37 => _style._with(fg: () => AnsiColor.indexed(c - 30)),
        final c? when c >= 40 && c <= 47 => _style._with(bg: () => AnsiColor.indexed(c - 40)),
        final c? when c >= 90 && c <= 97 => _style._with(fg: () => AnsiColor.indexed(c - 90 + 8)),
        final c? when c >= 100 && c <= 107 => _style._with(bg: () => AnsiColor.indexed(c - 100 + 8)),
        _ => _style,
      };
    }
  }

  static AnsiColor? _color(String kind, List<String> values) {
    final v = [
      for (final s in values) s.isEmpty ? 0 : int.tryParse(s) ?? 256,
    ];
    if (v.any((n) => n > 255)) return null;
    if (kind == '5' && v.isNotEmpty) return AnsiColor.indexed(v[0]);
    if (kind == '2' && v.length >= 3) return AnsiColor.rgb(v[0] << 16 | v[1] << 8 | v[2]);
    return null;
  }
}
