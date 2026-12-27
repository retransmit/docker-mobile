import 'dart:math';

import 'package:docker_mobile/src/api/models/log_line.dart';
import 'package:docker_mobile/src/api/stdcopy.dart';
import 'package:docker_mobile/src/state/log_buffer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  var seq = 0;
  setUp(() => seq = 0);
  LogLine l(int order, String text, {String? from}) =>
      LogLine(seq: seq++, order: order, source: LogStream.stdout, text: text, from: from);
  List<String> texts(LogBuffer b) => [for (final x in b.lines) x.text];
  String? current(LogBuffer b) => b.current == null ? null : b.lines[b.indexOf(b.matches[b.current!].position)].text;

  test('a late line goes where its time belongs, equal times stay as they came', () {
    final b = LogBuffer();
    b.addAll([l(1, 'a'), l(3, 'c'), l(2, 'b'), l(3, 'c2'), l(1, 'a2')]);
    expect(texts(b), ['a', 'a2', 'b', 'c', 'c2']);
    for (final x in b.lines) {
      expect(b.lines[b.indexOf(x.position)], same(x));
    }
    expect(b.indexOf((9, 9)), -1);
  });

  test('matches and the current one stay right when a line comes before them', () {
    final b = LogBuffer()..search('m');
    b.addAll([l(1, 'm1'), l(5, 'm5'), l(9, 'm9')]);
    expect(current(b), 'm9');
    b.step(-1);
    b.addAll([l(3, 'm3 m3b'), l(7, 'm7'), l(2, 'x')]);
    expect(current(b), 'm5');
    expect(b.matches, hasLength(6));
    expect([for (final m in b.matches) m.position.$1], [1, 3, 3, 5, 7, 9]);
    b.step(1);
    expect(current(b), 'm7');
  });

  test('what is older than all of a full buffer is left out', () {
    final b = LogBuffer(cap: 3)..search('m');
    b.addAll([l(5, 'm5'), l(6, 'm6'), l(7, 'm7')]);
    b.addAll([l(1, 'm1')]);
    expect(texts(b), ['m5', 'm6', 'm7']);
    b.addAll([l(6, 'm6b')]);
    expect(texts(b), ['m6', 'm6b', 'm7']);
    expect(b.matches, hasLength(3));
    expect(current(b), 'm7');
  });

  test('hidden sources have no visible lines and no matches, until they are shown again', () {
    final b = LogBuffer()..search('m');
    b.addAll([l(1, 'm1', from: 'a'), l(2, 'm2', from: 'b'), l(3, 'm3', from: 'a')]);
    b.hide({'a'});
    expect((b.lines.length, b.matches.length, current(b)), (3, 1, 'm2'));
    b.addAll([l(4, 'm4', from: 'a')]);
    expect(b.matches, hasLength(1));
    b.hide({});
    expect(b.matches, hasLength(4));
  });

  test('twenty sources in mixed order are quick', () {
    final random = Random(1);
    final lines = [for (var i = 0; i < 5000; i++) l(random.nextInt(100000), 'an error in line $i', from: 's${i % 20}')];
    final b = LogBuffer()..search('error');
    final watch = Stopwatch()..start();
    for (final x in lines) {
      b.addAll([x]);
    }
    expect(watch.elapsedMilliseconds, lessThan(1000));
    expect(b.matches, hasLength(5000));
    final orders = [for (final x in b.lines) x.order];
    expect(orders, [...orders]..sort());
  });
}
