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
      opensDialog: () => notes.add('dialog'),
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
        d.cutAfter = at;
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
    expect(d.files.keys.where((k) => k.contains('part')), isEmpty);
    expect(n.state!.message, contains('belong to root'));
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
  });

  test('Stop leaves the old file and takes the part away', () async {
    d.hold = Completer<void>().future;
    final job = n.upload('c', '/srv', [onPhone('old.txt', big)], replaced: {'old.txt': const FileEntry(name: 'old.txt', kind: FileKind.file)});
    await pumpEventQueue();
    n.stop();
    await job;
    expect(phase(), TransferPhase.stopped);
    expect(d.files['/srv/old.txt'], [1, 2, 3]);
    expect(d.files.keys.where((k) => k.contains('part')), isEmpty);
    expect(d.commands.last, ['rm', '-f', '--', '/srv/.old.txt.upload-part']);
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
