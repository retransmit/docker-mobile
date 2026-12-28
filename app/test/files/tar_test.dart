import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:docker_mobile/src/files/tar.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Uint8List> _all(Stream<List<int>> s) async {
  final b = BytesBuilder();
  await s.forEach(b.add);
  return b.takeBytes();
}

Stream<List<int>> _cut(List<int> bytes, int size) async* {
  for (var i = 0; i < bytes.length; i += size) {
    yield bytes.sublist(i, i + size > bytes.length ? bytes.length : i + size);
  }
}

Future<Uint8List> _tar(String name, List<int> content, {int uid = 0}) =>
    _all(tarOf(name: name, size: content.length, content: _cut(content, 7), uid: uid, changed: DateTime.utc(2026)));

/// A header made here, to have wrong things in it.
Uint8List _raw({String type = '0', int size = 0, String link = '', String? sizeField, List<int>? sizeBytes}) {
  final h = Uint8List(512)..setAll(0, ascii.encode('../../evil'));
  h.setAll(124, sizeBytes ?? ascii.encode(sizeField ?? size.toRadixString(8).padLeft(11, '0')));
  h[156] = type.codeUnitAt(0);
  h.setAll(157, utf8.encode(link));
  h.fillRange(148, 156, 32);
  final sum = h.fold<int>(0, (a, b) => a + b);
  h.setAll(148, ascii.encode('${sum.toRadixString(8).padLeft(6, '0')}\u0000 '));
  return h;
}

Uint8List _join(List<List<int>> parts) => (BytesBuilder()..add([for (final p in parts) ...p])).takeBytes();

void main() {
  final content = List.generate(1300, (i) => i * 7 % 256);

  test('gives back what went in, however it is cut', () async {
    final tar = await _tar('a b.txt', content);
    for (final size in [1, 2, 3, 100, 511, 512, 513, 1000, 100000]) {
      final entry = await readSingle(_cut(tar, size));
      expect((entry.kind, entry.size), (TarKind.file, 1300));
      expect(await _all(entry.content), content, reason: 'cut at $size');
    }
  });

  test('an empty file, and one that fills its block', () async {
    for (final n in [0, 512, 1024]) {
      final entry = await readSingle(_cut(await _tar('x', content.sublist(0, n)), 200));
      expect(await _all(entry.content), content.sublist(0, n));
    }
  });

  test('the length is known before', () async {
    for (final name in ['x', 'ä.txt', 'n' * 100, 'n' * 101, 'ü' * 90]) {
      for (final n in [0, 1, 512, 1300]) {
        expect((await _tar(name, content.sublist(0, n))).length, tarLength(name, n), reason: '$name $n');
      }
    }
    expect(tarLength('x', 9 << 30), greaterThan(9 << 30));
  });

  test('every cut short archive is an error, not a short file', () async {
    final tar = await _tar('x', content);
    for (final end in [0, 100, 512, 1000, 512 + 1300, 512 + 1536, 512 + 1536 + 100]) {
      await expectLater(() async => _all((await readSingle(_cut(tar.sublist(0, end), 300))).content), throwsA(isA<TarException>()), reason: '$end');
    }
    await expectLater(_all(wholeArchive(_cut(tar.sublist(0, tar.length - 600), 300))), throwsA(isA<TarException>()));
    expect(await _all(wholeArchive(_cut(tar, 300))), tar);
  });

  test('a second entry is an error', () async {
    final one = await _tar('x', content);
    final two = _join([one.sublist(0, one.length - 1024), one]);
    await expectLater(() async => _all((await readSingle(_cut(two, 300))).content), throwsA(isA<TarException>()));
  });

  test('links and folders are told apart, with the target', () async {
    final link = await readSingle(_cut(_join([_raw(type: '2', link: '/etc/x'), Uint8List(1024)]), 99));
    expect((link.kind, link.target), (TarKind.link, '/etc/x'));
    expect((await readSingle(_cut(_raw(type: '5'), 99))).kind, TarKind.folder);
    expect((await readSingle(_cut(_raw(type: '3'), 99))).kind, TarKind.other);
    final pax = utf8.encode('22 linkpath=/ä/target\n');
    expect(pax.length, 23); // two bytes for the umlaut
    final record = utf8.encode('23 linkpath=/ä/target\n');
    final long = await readSingle(_cut(_join([_raw(type: 'x', size: record.length), record, Uint8List(512 - record.length), _raw(type: '2')]), 99));
    expect(long.target, '/ä/target');
  });

  test('a size too big for octal digits is read in both ways', () async {
    const big = 9 << 30;
    final bytes = Uint8List(12)..[0] = 0x80;
    ByteData.sublistView(bytes).setUint64(4, big);
    expect((await readSingle(_cut(_raw(sizeBytes: bytes), 512))).size, big);
    final record = ascii.encode('19 size=$big\n');
    expect(record.length, 19);
    expect((await readSingle(_cut(_join([_raw(type: 'x', size: 19), record, Uint8List(493), _raw()]), 512))).size, big);
  });

  for (final (what, bytes) in [
    ('text', ascii.encode('hello ' * 200)),
    ('zeros', Uint8List(1024)),
    ('a wrong sum', _raw()..[0] = 1),
    ('a size that is no number', _raw(sizeField: 'zzzzzzzzzzz')),
    ('a negative size', _raw(sizeField: '-0000000001')),
    ('a header of a gigabyte', _raw(type: 'x', size: 1 << 30)),
    ('a broken extra header', _join([_raw(type: 'x', size: 5), ascii.encode('99 a='), Uint8List(507), _raw()])),
    ('a sparse file', _join([_raw(type: 'x', size: 22), ascii.encode('22 GNU.sparse.major=1\n'), Uint8List(490), _raw()])),
    ('an endless size', _raw(sizeBytes: List.filled(12, 0xff))),
  ]) {
    test('$what is refused', () => expect(readSingle(_cut(bytes, 200)), throwsA(isA<TarException>())));
  }

  test('a file that changes while it is read is an error', () async {
    for (final given in [content.sublist(1), [...content, 1]]) {
      await expectLater(_all(tarOf(name: 'x', size: 1300, content: _cut(given, 100), changed: DateTime.utc(2026))), throwsA(isA<TarException>()));
    }
  });

  test('tar itself reads it, with odd names and owners', () async {
    final dir = Directory.systemTemp.createTempSync('dm-tar');
    addTearDown(() => dir.deleteSync(recursive: true));
    for (final name in ['plain.txt', 'with space', 'ünï.txt', 'n' * 120]) {
      File('${dir.path}/t.tar').writeAsBytesSync(await _tar(name, content, uid: 1000));
      final list = await Process.run('tar', ['-tvf', 't.tar'], workingDirectory: dir.path, stdoutEncoding: null);
      expect(list.exitCode, 0, reason: '${list.stderr}');
      final line = utf8.decode(list.stdout as List<int>, allowMalformed: true);
      expect(line, contains('1300'));
      if (name.codeUnits.every((c) => c < 128)) expect(line, contains(name));
    }
  });

  test('stops reading when nobody listens any more', () async {
    var cancelled = false;
    Stream<List<int>> source() async* {
      try {
        yield await _tar('x', content).then((t) => t.sublist(0, 700));
        yield* Stream.periodic(const Duration(milliseconds: 1), (_) => [0]);
      } finally {
        cancelled = true;
      }
    }

    final entry = await readSingle(source());
    final sub = entry.content.listen(null);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await sub.cancel();
    expect(cancelled, isTrue);
  });
}
