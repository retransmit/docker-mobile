import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

/// The archive is not what was asked for, or ended too early.
class TarException implements Exception {
  final String message;
  const TarException(this.message);
  @override
  String toString() => message;
}

enum TarKind { file, folder, link, other }

const _block = 512;

/// The first entry of an archive. Its name is never used for anything on the
/// phone: a container can put any name there.
class TarEntry {
  final TarKind kind;

  /// Of a file, in bytes.
  final int size;

  /// Where a link leads.
  final String target;

  /// What is in the file. It ends with an error if the archive ends early or
  /// has a second entry. Has to be listened to, or cancelled.
  final Stream<List<int>> content;
  /// Closes it without reading it.
  void drop() => content.listen(null, onError: (Object _) {}).cancel().ignore();

  const TarEntry({required this.kind, required this.size, required this.target, required this.content});
}

/// Reads the one entry of [tar]. Docker answers with an archive also when it
/// is asked for a single file.
Future<TarEntry> readSingle(Stream<List<int>> tar) async {
  final reader = _Reader(tar);
  try {
    var size = -1;
    var target = '';
    while (true) {
      final header = await reader.exactly(_block);
      if (header.every((b) => b == 0)) throw const TarException('The archive is empty.');
      _checkSum(header);
      final type = String.fromCharCode(header[156]);
      final own = _number(header, 124, 12);
      if (const {'x', 'g', 'L', 'K'}.contains(type)) {
        // What follows belongs to the next entry.
        if (own > 1 << 20) throw const TarException('The archive has a header that is too big.');
        final data = await reader.exactly(_padded(own));
        final text = Uint8List.sublistView(data, 0, own);
        if (type == 'K') target = _text(text);
        if (type == 'x') {
          final pax = _pax(text);
          size = int.tryParse(pax['size'] ?? '') ?? size;
          target = pax['linkpath'] ?? target;
          if (pax.keys.any((k) => k.startsWith('GNU.sparse'))) throw const TarException('A sparse file cannot be read.');
        }
        continue;
      }
      final kind = switch (type) {
        '0' || '\u0000' || '7' => TarKind.file,
        '5' => TarKind.folder,
        '1' || '2' => TarKind.link,
        _ => TarKind.other,
      };
      if (size < 0) size = own;
      if (size < 0) throw const TarException('The archive has a wrong size in it.');
      if (kind != TarKind.file) {
        reader.cancel().ignore(); // there can be a lot more of it
        return TarEntry(
            kind: kind, size: 0, target: target.isEmpty ? _text(header.sublist(157, 257)) : target, content: const Stream.empty());
      }
      return TarEntry(kind: kind, size: size, target: '', content: _content(reader, size));
    }
  } catch (_) {
    await reader.cancel();
    rethrow;
  }
}

Stream<List<int>> _content(_Reader reader, int size) async* {
  try {
    var left = size;
    while (left > 0) {
      final chunk = await reader.some(left);
      left -= chunk.length;
      yield chunk;
    }
    await reader.exactly(_padded(size) - size);
    final end = await reader.exactly(_block);
    if (end.any((b) => b != 0)) throw const TarException('There is more than one file in the archive.');
  } finally {
    await reader.cancel();
  }
}

/// Passes an archive on and ends with an error when its end is missing.
Stream<List<int>> wholeArchive(Stream<List<int>> tar) async* {
  var zeros = 0;
  await for (final chunk in tar) {
    var i = chunk.length;
    while (i > 0 && chunk[i - 1] == 0) {
      i--;
    }
    zeros = i == 0 ? zeros + chunk.length : chunk.length - i;
    yield chunk;
  }
  if (zeros < 2 * _block) throw const TarException('The archive ended too early.');
}

int _padded(int size) => (size + _block - 1) ~/ _block * _block;

String _text(List<int> bytes) {
  final end = bytes.indexOf(0);
  return utf8.decode(end < 0 ? bytes : bytes.sublist(0, end), allowMalformed: true);
}

int _number(Uint8List header, int at, int length) {
  final field = Uint8List.sublistView(header, at, at + length);
  if (field[0] & 0x80 != 0) {
    // Too big for octal digits: the bytes are the number.
    var value = field[0] & 0x7f;
    for (final b in field.skip(1)) {
      if (value > 1 << 54) throw const TarException('The archive has a wrong size in it.');
      value = value << 8 | b;
    }
    return value;
  }
  final digits = _text(field).trim();
  final value = digits.isEmpty ? 0 : int.tryParse(digits, radix: 8);
  if (value == null || value < 0) throw const TarException('The archive has a wrong number in it.');
  return value;
}

void _checkSum(Uint8List header) {
  var sum = 0;
  for (var i = 0; i < _block; i++) {
    sum += i >= 148 && i < 156 ? 32 : header[i];
  }
  if (sum != _number(header, 148, 8)) throw const TarException('This is not an archive.');
}

Map<String, String> _pax(Uint8List data) {
  final values = <String, String>{};
  var at = 0;
  while (at < data.length) {
    final space = data.indexOf(32, at);
    final length = space < 0 ? null : int.tryParse(ascii.decode(data.sublist(at, space), allowInvalid: true));
    if (length == null || length <= space - at + 1 || at + length > data.length) {
      throw const TarException('The archive has a header that cannot be read.');
    }
    final record = utf8.decode(data.sublist(space + 1, at + length - 1), allowMalformed: true);
    final equals = record.indexOf('=');
    if (equals > 0) values[record.substring(0, equals)] = record.substring(equals + 1);
    at += length;
  }
  return values;
}

class _Reader {
  final StreamIterator<List<int>> _chunks;
  Uint8List _rest = Uint8List(0);
  _Reader(Stream<List<int>> source) : _chunks = StreamIterator(source);

  Future<void> cancel() async => _chunks.cancel();

  Future<void> _more() async {
    if (!await _chunks.moveNext()) throw const TarException('The archive ended too early.');
    final chunk = _chunks.current;
    _rest = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
  }

  /// At least one byte and at most [most].
  Future<Uint8List> some(int most) async {
    while (_rest.isEmpty) {
      await _more();
    }
    final n = _rest.length < most ? _rest.length : most;
    final out = Uint8List.sublistView(_rest, 0, n);
    _rest = Uint8List.sublistView(_rest, n);
    return out;
  }

  Future<Uint8List> exactly(int n) async {
    final out = BytesBuilder(copy: false);
    while (out.length < n) {
      out.add(await some(n - out.length));
    }
    return out.takeBytes();
  }
}

/// How many bytes [tarOf] gives.
int tarLength(String name, int size) => _head(name: name, size: size, mode: 0, uid: 0, gid: 0, time: 0).length + _padded(size) + 2 * _block;

/// An archive with one file in it. [content] has to have [size] bytes.
Stream<List<int>> tarOf({
  required String name,
  required int size,
  required Stream<List<int>> content,
  int mode = 0x1a4, // rw-r--r--
  int uid = 0,
  int gid = 0,
  required DateTime changed,
}) async* {
  yield _head(name: name, size: size, mode: mode, uid: uid, gid: gid, time: changed.millisecondsSinceEpoch ~/ 1000);
  var given = 0;
  await for (final chunk in content) {
    given += chunk.length;
    if (given > size) break;
    yield chunk;
  }
  if (given != size) throw const TarException('The file was changed while it was read.');
  yield Uint8List(_padded(size) - size + 2 * _block);
}

Uint8List _head({required String name, required int size, required int mode, required int uid, required int gid, required int time}) {
  final bytes = utf8.encode(name);
  final plain = bytes.length <= 100 && bytes.every((b) => b < 128) && size < 1 << 33 && uid < 1 << 21 && gid < 1 << 21;
  final out = BytesBuilder();
  if (!plain) {
    final pax = BytesBuilder();
    for (final MapEntry(:key, :value) in {'path': name, 'size': '$size', 'uid': '$uid', 'gid': '$gid'}.entries) {
      final record = utf8.encode(' $key=$value\n');
      // The length counts its own digits.
      var length = record.length + 1;
      while ('$length'.length + record.length != length) {
        length = '$length'.length + record.length;
      }
      pax
        ..add(ascii.encode('$length'))
        ..add(record);
    }
    final data = pax.takeBytes();
    out
      ..add(_header(ascii.encode('pax'), data.length, 0x1a4, 0, 0, time, 'x'))
      ..add(data)
      ..add(Uint8List(_padded(data.length) - data.length));
  }
  out.add(_header(plain ? bytes : ascii.encode('file'), plain || size < 1 << 33 ? size : 0, mode, plain ? uid : 0, plain ? gid : 0, time, '0'));
  return out.takeBytes();
}

Uint8List _header(List<int> name, int size, int mode, int uid, int gid, int time, String type) {
  final h = Uint8List(_block);
  void octal(int at, int length, int value) => h.setAll(at, ascii.encode(value.toRadixString(8).padLeft(length - 1, '0')));
  h.setAll(0, name);
  octal(100, 8, mode & 0xfff);
  octal(108, 8, uid);
  octal(116, 8, gid);
  octal(124, 12, size);
  octal(136, 12, time < 0 ? 0 : time);
  h.fillRange(148, 156, 32);
  h[156] = type.codeUnitAt(0);
  h.setAll(257, ascii.encode('ustar\u000000'));
  final sum = h.fold<int>(0, (a, b) => a + b);
  h.setAll(148, ascii.encode('${sum.toRadixString(8).padLeft(6, '0')}\u0000 '));
  return h;
}
