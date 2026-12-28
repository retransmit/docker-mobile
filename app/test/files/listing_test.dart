import 'dart:convert';

import 'package:docker_mobile/src/api/models/container_detail.dart';
import 'package:docker_mobile/src/files/container_files.dart';
import 'package:docker_mobile/src/files/listing.dart';
import 'package:docker_mobile/src/state/transfer_notifier.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  List<int> out(String s) => utf8.encode(s);

  test('the path is an argument, never part of the script', () {
    final cmd = listCommand(r'/a"; rm -rf /; "');
    expect(cmd[2], isNot(contains('rm -rf')));
    expect(cmd[4], r'/a"; rm -rf /; "');
  });

  test('folders first, then by name; links are what they lead to', () {
    final folder = parseListing(out('DM1 4 0\nb.txt\u0000Z\u0000a\nb\u0000ln\u0000'
        '81a4 5 1600000000 1 2\n41ed 9 1600000000 0 0\n8180 0 1600000000 0 0\na1ff 3 1600000000 0 0\nLINKS\nln\u0000../x y\n\u00004000\n'))!;
    expect(folder.entries.map((e) => e.name), ['ln', 'Z', 'a\nb', 'b.txt']);
    final b = folder.entries.last;
    expect((b.kind, b.size, b.mode, b.uid, b.gid), (FileKind.file, 5, 0x1a4, 1, 2));
    expect((folder.entries.first.kind, folder.entries.first.target, folder.entries.first.size), (FileKind.folder, '../x y', null));
    expect(folder.more, isFalse);
  });

  test('an empty folder, one with more, and names that are not text', () {
    expect(parseListing(out('DM1 0 0\n'))!.entries, isEmpty);
    final f = parseListing([...out('DM1 1 1\nx'), 0xff, 0, ...out('8000 1 1 0 0\nLINKS\n')])!;
    expect((f.more, f.entries.single.unreadableName), (true, true));
  });

  test('asks again without stat when that did not say something about each', () {
    expect(parseListing(out('DM1 2 0\na\u0000b\u000081a4 5 1 0 0\nLINKS\n')), isNull);
    expect(parseListing(out('DM1 1 0\na\u0000LINKS\n')), isNull);
    final plain = parseListing(out('DM1 1 0\na\u00004000\nLINKS\n'))!.entries.single;
    expect((plain.kind, plain.size, plain.changed), (FileKind.folder, null, null));
    expect((plain.mode, plain.uid, plain.gid), (null, null, null));
  });

  for (final bad in ['', 'hello\n', 'DM1 x 0\n', 'DM1 9999 0\n', 'DM1 2 0\na\u0000', 'DM1 1 0\na\u000081a4 1 1 1 1\n']) {
    test('"${bad.replaceAll('\n', '|')}" is an error, not a crash', () => expect(() => parseListing(out(bad)), throwsFormatException));
  }

  test('paths', () {
    expect(tidyPath('/a/./b//../c/'), '/a/c');
    expect(tidyPath('../../x', from: '/a'), '/x');
    expect(tidyPath('x', from: '/a'), '/a/x');
    expect((joinPath('/', 'a'), joinPath('/b', 'a'), parentOf('/b/a'), parentOf('/'), nameOf('/b/a')), ('/a', '/b/a', '/b', '/', 'a'));
  });

  test('the nearest mount counts', () {
    MountInfo m(String at) => MountInfo(source: at, destination: at, mode: '', rw: true);
    final mounts = [m('/data'), m('/data/deep/'), m('/dat')];
    expect(mountOf('/data/deep/x', mounts)!.destination, '/data/deep/');
    expect(mountOf('/data/x', mounts)!.destination, '/data');
    expect(mountOf('/database', mounts), isNull);
    expect(mountOf('/', mounts), isNull);
    expect(mountOf('/anything', [m('/')])!.destination, '/');
  });

  test('what is only in memory cannot be copied', () {
    const mounts = [
      MountInfo(type: 'tmpfs', source: '', destination: '/run', mode: '', rw: true),
      MountInfo(type: 'bind', source: '/x', destination: '/dev/x', mode: '', rw: true),
      MountInfo(type: 'volume', source: '/x', destination: '/run/v', mode: '', rw: true),
    ];
    for (final live in ['/run', '/run/a', '/proc/1', '/sys', '/dev/shm']) {
      expect(whyNotArchive(live, mounts), isNotNull, reason: live);
    }
    for (final fine in ['/', '/running', '/run/v/a', '/dev/x', '/device', '/data']) {
      expect(whyNotArchive(fine, mounts), isNull, reason: fine);
    }
    final c = ContainerDetail.fromJson({'HostConfig': {'Tmpfs': {'/tmp': 'size=1m'}}});
    expect(whyNotArchive('/tmp/x', c.mounts), isNotNull);
  });

  test('names for the phone cannot lead anywhere or trick the eye', () {
    expect(safeName('../../etc/x'), '.._.._etc_x');
    expect(safeName('a\nb'), 'a_b');
    expect(safeName('photo\u202egpj.exe'), 'photo_gpj.exe');
    expect(safeName('..'), 'file');
    expect(safeName(''), 'file');
    expect(safeName('${'x' * 300}.txt'), hasLength(120));
    expect(safeName('${'x' * 300}.txt'), endsWith('.txt'));
  });

  test('names for the container', () {
    for (final bad in ['', '.', '..', 'a/b', 'a\nb', 'x' * 201]) {
      expect(whyNotName(bad), isNotNull, reason: bad);
    }
    expect(whyNotName('-n "ü".txt'), isNull);
    expect(partName('a.txt'), '.a.txt.upload-part');
    expect(partName('x' * 200).length, lessThan(60));
  });
}
