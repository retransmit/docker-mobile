import 'dart:async';

import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/files/listing.dart';
import 'package:docker_mobile/src/phone/phone.dart';
import 'package:docker_mobile/src/state/transfer_notifier.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/files_daemon.dart';

void main() {
  late FilesDaemon d;
  late FakePhone phone;
  late TransferNotifier n;
  late List<String> notes;
  bool connected = true;
  final big = List.generate(5000, (i) => i % 256);

  setUp(() {
    d = FilesDaemon()..files.addAll({'/srv/big.bin': big, '/srv/old.txt': [1, 2, 3]});
    phone = FakePhone();
    notes = [];
    connected = true;
    n = TransferNotifier(
      client: () => connected ? DockerApiClient(d) : null,
      phone: phone,
      opensDialog: (opens) => notes.add(opens ? 'dialog' : 'no dialog'),
      keepAwake: (on) => notes.add('awake $on'),
    );
    addTearDown(() {
      if (n.mounted) n.dispose();
    });
  });

  TransferPhase? phase() => n.state?.phase;

  test('a download arrives whole, the phone stays awake meanwhile', () async {
    await n.download('c', '/srv/big.bin');
    expect(phone.saved['content://big.bin'], big);
    expect((phase(), n.state!.title), (TransferPhase.done, 'Downloaded big.bin'));
    expect(notes, ['dialog', 'awake true', 'awake false']);
  });

  test('a folder comes as an archive', () async {
    d.wholeFolders = true;
    await n.download('c', '/srv', folder: true);
    expect(phone.asked, 'srv.tar');
    expect(phone.saved['content://srv.tar']!.length % 512, 0);
    expect(phase(), TransferPhase.done);
    await n.download('c', '/', folder: true);
    expect(phone.asked, 'container.tar');
  });

  test('no place chosen, nothing asked of Docker', () async {
    phone.cancelDialog = true;
    await n.download('c', '/srv/big.bin');
    expect(n.state, isNull);
    expect(d.calls, isEmpty);
  });

  for (final folder in [false, true]) {
    test('a cut ${folder ? 'archive' : 'download'} leaves nothing half on the phone', () async {
      for (final at in [0, 1000, 3000, 6000]) {
        d
          ..cutAfter = at
          ..wholeFolders = true;
        await n.download('c', folder ? '/srv' : '/srv/big.bin', folder: folder);
        if (folder && at > 1000) continue; // that archive is shorter
        expect(phase(), TransferPhase.failed, reason: '$at');
        expect(phone.saved, isEmpty, reason: '$at');
      }
    });
  }

  test('a full phone, a file that is gone and a folder instead of a file leave nothing either', () async {
    phone.full = 2000;
    await n.download('c', '/srv/big.bin');
    expect(n.state!.message, contains('no room left'));
    phone.full = null;
    await n.download('c', '/srv/none');
    expect(n.state!.message, contains('Could not find'));
    expect(phone.saved, isEmpty);
  });

  test('a link to a folder gives the folder, not the link', () async {
    d.links['/lib'] = 'usr/lib';
    d.files.addAll({'/usr': null, '/usr/lib': null});
    await n.download('c', '/lib', folder: true);
    expect(d.calls.last.query, {'path': '/usr/lib'});
    expect(phone.asked, 'lib.tar');
    expect(phase(), TransferPhase.done);
  });

  test('a relative link counts from the folder it is really in', () async {
    d.links.addAll({'/lib': 'usr/lib', '/lib/x': '../share/x', '/usr/lib/x': '../share/x'});
    d.files.addAll({'/usr': null, '/usr/lib': null, '/usr/share': null, '/usr/share/x': [4, 2], '/share/x': [0]});
    await n.download('c', '/lib/x');
    expect(phone.saved['content://x'], [4, 2]);
  });

  test('an older file on the phone stays when the download does not begin, and leaves nothing of itself when it does', () async {
    phone.saved['content://none'] = [1, 1, 1];
    await n.download('c', '/srv/none');
    expect(phone.saved['content://none'], [1, 1, 1]);
    phone.saved['content://old.txt'] = List.filled(500, 9);
    await n.download('c', '/srv/old.txt');
    expect(phone.saved['content://old.txt'], [1, 2, 3]);
  });

  test('a dialog that does not open is no reason to leave the app open', () async {
    phone.noDialog = true;
    await n.download('c', '/srv/big.bin');
    expect(notes, ['dialog', 'no dialog']);
    expect(phase(), TransferPhase.failed);
  });

  test('Stop ends a download and removes what came', () async {
    final hold = Completer<void>();
    d.hold = hold.future;
    final job = n.download('c', '/srv/big.bin');
    await pumpEventQueue();
    expect(phase(), TransferPhase.running);
    await n.download('c', '/srv/old.txt'); // one at a time
    n.stop();
    await job;
    expect(phase(), TransferPhase.stopped);
    expect(phone.saved, isEmpty);
    hold.complete();
  });

  test('leaving the server in the middle leaves nothing', () async {
    final hold = Completer<void>();
    d.hold = hold.future;
    final job = n.download('c', '/srv/big.bin');
    await pumpEventQueue();
    n.dispose();
    await job;
    expect(phone.saved, isEmpty);
    hold.complete();
  });

  test('a connection that ended while the dialog was open leaves nothing', () async {
    connected = false;
    await n.download('c', '/srv/big.bin');
    expect(phase(), TransferPhase.failed);
    expect(phone.saved, isEmpty);
  });

  PhoneFile onPhone(String name, List<int> content) {
    final f = PhoneFile(uri: 'content://in/$name', name: name);
    phone.toOpen[f] = content;
    return f;
  }

  test('an upload arrives under its name; a new file belongs to root', () async {
    await n.upload('c', '/srv', [onPhone('new.bin', big), onPhone('b.txt', [5])]);
    expect((phase(), n.state!.title), (TransferPhase.done, 'Uploaded 2 files'));
    expect(d.files['/srv/new.bin'], big);
    expect(d.files['/srv/b.txt'], [5]);
    expect(d.owner['/srv/new.bin'], '0:0 644');
    expect(d.files.keys.where((k) => k.contains('upload')), isEmpty);
    expect(n.state!.message, contains('belong to root'));
  });

  const known = FileEntry(name: 'old.txt', kind: FileKind.file, mode: 0x1a0, uid: 7, gid: 8);

  test('one whose owner is not known is written into, so that it keeps them', () async {
    d.owner['/srv/old.txt'] = '33:33 600';
    await n.upload('c', '/srv', [onPhone('old.txt', [9])], replaced: {'old.txt': const FileEntry(name: 'old.txt', kind: FileKind.file)});
    expect(d.placed, ['into']);
    expect(d.owner['/srv/old.txt'], '33:33 600');
    expect(d.files['/srv/old.txt'], [9]);
  });

  test('one that came up in the container meanwhile is left alone', () async {
    final f = onPhone('late.txt', [9]);
    d.files['/srv/late.txt'] = [1];
    await n.upload('c', '/srv', [f]);
    expect(d.files['/srv/late.txt'], [1]);
    expect(n.state!.message, contains('come up in the container'));
  });

  test('a file that cannot be written: what was there stays, the part goes', () async {
    d.placeCode = 50;
    await n.upload('c', '/srv', [onPhone('old.txt', [9])], replaced: {'old.txt': known});
    expect(n.state!.message, contains('What was there is as it was'));
    expect(d.dropped, 1);
  });

  test('when even that failed nothing is removed, and it says where both are', () async {
    d.placeCode = 51;
    await n.upload('c', '/srv', [onPhone('old.txt', [9])], replaced: {'old.txt': known});
    expect(phase(), TransferPhase.failed);
    expect(n.state!.message, allOf(contains('/srv/.upload-'), contains('"old"')));
    expect(d.dropped, 0);
    final part = d.files.keys.singleWhere((k) => k.endsWith('/part'));
    expect(d.files[part], [9]);
    expect(d.owner[part], '0:0 600', reason: 'nobody else may read it on its way');
  });

  test('a drive that cannot keep a file private gets none', () async {
    d.stageCode = 52;
    await n.upload('c', '/srv', [onPhone('b.txt', [9])]);
    expect(n.state!.message, contains('Put the file there on the server'));
    expect(d.calls.where((c) => c.method == 'PUT'), isEmpty);
    expect(phone.reading, 0);
  });

  test('the file on the phone is closed in every case', () async {
    await n.upload('c', '/srv', [onPhone('a', [1])]);
    expect(phone.reading, 0);
    d.down = true; // before anything is read
    await n.upload('c', '/srv', [onPhone('b', [1])]);
    expect(phase(), TransferPhase.failed);
    expect(phone.reading, 0);
  });

  test('one that is replaced keeps owner and mode', () async {
    await n.upload('c', '/srv', [onPhone('old.txt', [9])],
        replaced: {'old.txt': const FileEntry(name: 'old.txt', kind: FileKind.file, mode: 0x1a0, uid: 7, gid: 8)});
    expect(d.files['/srv/old.txt'], [9]);
    expect(d.owner['/srv/old.txt'], '7:8 640');
    expect(n.state!.message, isNull);
  });

  test('a cut upload leaves the old file as it was, and says what may be left', () async {
    d.cutAfter = 2000;
    await n.upload('c', '/srv', [onPhone('old.txt', big)], replaced: {'old.txt': const FileEntry(name: 'old.txt', kind: FileKind.file)});
    expect(phase(), TransferPhase.failed);
    expect(d.files['/srv/old.txt'], [1, 2, 3]);
    expect(n.state!.message, contains('A part of it may be left there, in the hidden folder .upload-'));
  });

  test('Stop leaves the old file and takes the part away', () async {
    d.hold = Completer<void>().future;
    final job = n.upload('c', '/srv', [onPhone('old.txt', big)], replaced: {'old.txt': const FileEntry(name: 'old.txt', kind: FileKind.file)});
    await pumpEventQueue();
    n.stop();
    await job;
    expect(phase(), TransferPhase.stopped);
    expect(d.files['/srv/old.txt'], [1, 2, 3]);
    expect(d.files.keys.where((k) => k.contains('upload')), isEmpty);
    expect(d.dropped, 1);
  });

  test('a mistake with the second file says that the first one arrived', () async {
    final second = onPhone('two', big);
    final files = [onPhone('one', [1]), second];
    d.cutAfter = 3000;
    await n.upload('c', '/srv', files);
    expect(n.state!.message, allOf(contains('two:'), contains('The 1 before it arrived')));
    expect(d.files['/srv/one'], [1]);
  });
}
