// Networks, limits and files of real containers on a real Docker daemon,
// through an agent. Not part of `flutter test`; see `options.sh`.
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/api/models/container_detail.dart';
import 'package:docker_mobile/src/files/container_files.dart';
import 'package:docker_mobile/src/files/listing.dart';
import 'package:docker_mobile/src/files/tar.dart';
import 'package:docker_mobile/src/session/transport_factory.dart';
import 'package:docker_mobile/src/state/container_limits.dart';
import 'package:docker_mobile/src/state/container_networks.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

final _env = Platform.environment;
final _docker = (_env['E2E_DOCKER'] ?? 'docker').split(' ');
const _mb = 1024 * 1024;

Future<String> docker(List<String> args, {String? input}) async {
  final p = await Process.start(_docker.first, [..._docker.skip(1), ...args]);
  final out = p.stdout.transform(const Utf8Decoder(allowMalformed: true)).join();
  final err = p.stderr.transform(const Utf8Decoder(allowMalformed: true)).join();
  if (input != null) p.stdin.write(input);
  await p.stdin.close();
  if (await p.exitCode != 0) fail('docker ${args.join(' ')}: ${await out}${await err}');
  return (await out).replaceAll('\x00', '').trim();
}

/// Runs a script in a container; it goes in by stdin, past every shell between.
Future<String> inside(String name, String script) => docker(['exec', '-i', name, 'sh', '-s'], input: script);

late Transport agent;
late DockerApiClient client;

Future<ContainerDetail> detail(String id) => client.inspectContainerDetail(id);

Stream<List<int>> _bytes(int size) async* {
  final piece = List.generate(64 * 1024, (i) => i % 251);
  for (var left = size; left > 0; left -= piece.length) {
    yield left >= piece.length ? piece : piece.sublist(0, left);
  }
}

/// An upload as the app does it.
Future<void> upload(String name, String folder, String file, List<int> content, Placing how) async {
  final stage = await makeStage(client, name, folder);
  try {
    await client.writeArchive(name, joinPath(folder, stage.name),
        tar: tarOf(name: kPart, size: content.length, content: Stream.value(content), mode: stage.isSafe ? 0x180 : 0x1a4, uid: stage.uid, gid: stage.gid, changed: DateTime.utc(2021)),
        length: tarLength(kPart, content.length));
    await placeUpload(client, name, folder, stage, file, how: how);
  } catch (_) {
    await removeStage(client, name, folder, stage, file);
    rethrow;
  }
}

void main() {
  setUp(() async {
    final factory = TransportFactory(sshConnectionFactory: (_) => throw UnimplementedError());
    agent = (await factory.build(ConnectionProfile(
            id: '1', name: 'e2e', kind: ConnectionKind.agent,
            agent: AgentCredentials(baseUri: 'http://127.0.0.1:${_env['E2E_PORT'] ?? '18474'}', token: _env['E2E_TOKEN']!))))
        .transport;
    client = DockerApiClient(agent);
    addTearDown(agent.close);
  });

  group('files in', () {
    for (final image in ['busybox:1.37', 'alpine:3.20', 'debian:12-slim']) {
      final name = 'dma-e2e-files-${image.split(':').first}';
      test(image, () async {
        await docker(['run', '-d', '--name', name, '-u', '1234', '-v', 'dma-e2e-vol-$name:/vol', image, 'sleep', '9999']);
        await docker(['exec', '-i', '-u', '0', name, 'sh', '-s'], input: r'''
mkdir -p /t/sub '/t/a folder' /t/.hidden /t/empty /t/many
cd /t
echo hello > 'a b.txt'; echo quote > "it's \"q\".txt"; echo dash > ./-n; echo star > '*'; printf x > 'line
break'; echo dots > ..dots
printf 'x' > "$(printf 'bad\377name')"; echo umlaut > ünï.txt
ln -s 'a b.txt' link; ln -s sub linkdir; ln -s /nowhere broken; ln -s ../t/link link2; ln -s circle2 circle; ln -s circle circle2
mkfifo pipe; echo secret > root.txt; chmod 600 root.txt; chown 5:6 'a b.txt'; chmod 640 'a b.txt'; touch -t 202001020304 'a b.txt'
printf 'a\000b' > binary; i=0; while [ $i -lt 2100 ]; do : > many/$i; i=$((i+1)); done
''');
        final folder = await readFolder(client, name, '/t');
        final by = {for (final e in folder.entries) e.name: e};
        expect(by.keys, containsAll(['sub', 'a folder', '.hidden', 'a b.txt', 'it\'s "q".txt', '-n', '*', 'line\nbreak', '..dots', 'ünï.txt', 'link', 'pipe']));
        expect(folder.entries.length, 22);
        expect((by['a b.txt']!.kind, by['a b.txt']!.size, by['a b.txt']!.uid, by['a b.txt']!.gid, by['a b.txt']!.mode), (FileKind.file, 6, 5, 6, 0x1a0));
        expect(by['a b.txt']!.changed!.toUtc(), DateTime.utc(2020, 1, 2, 3, 4));
        expect((by['link']!.kind, by['link']!.target), (FileKind.file, 'a b.txt'));
        expect((by['linkdir']!.kind, by['broken']!.kind, by['pipe']!.kind), (FileKind.folder, FileKind.link, FileKind.other));
        expect(folder.entries.where((e) => e.unreadableName), hasLength(1));
        expect(folder.entries.first.kind, FileKind.folder);

        expect((await readFolder(client, name, '/t/empty')).entries, isEmpty);
        final many = await readFolder(client, name, '/t/many');
        expect((many.entries.length, many.more), (kMostEntries, true));
        for (final (path, problem) in [('/nope', FolderProblem.notFound), ('/t/-n', FolderProblem.notAFolder), (r'/t/$(reboot); echo', FolderProblem.notFound)]) {
          await expectLater(readFolder(client, name, path), throwsA(isA<FolderException>().having((e) => e.problem, 'problem', problem)));
        }

        // The slow way, for a container without stat.
        final plain = await client.runCommand(name, listCommand('/t', details: false), user: '0');
        final again = parseListing(plain.out)!;
        expect({for (final e in again.entries) e.name: e.kind}, {for (final e in folder.entries) e.name: e.kind});

        expect((await readText(client, name, '/t/link2') as ShownText).text, 'hello\n');
        expect((await readText(client, name, '/t/root.txt') as ShownText).text, 'secret\n');
        expect((await readText(client, name, '/t/line\nbreak') as ShownText).text, 'x');
        expect(await readText(client, name, '/t/binary'), isA<NotShown>());
        expect(await readText(client, name, '/t/sub'), isA<NotShown>());
        await expectLater(readText(client, name, '/t/circle'), throwsA(isA<Exception>()));
        await expectLater(readText(client, name, '/t/none'), throwsA(isA<DockerError>().having((e) => e.statusCode, 'status', 404)));
      }, timeout: const Timeout(Duration(minutes: 2)));
    }

    test('a container without a shell, and one that is not running', () async {
      const name = 'dma-e2e-noshell';
      await docker(['run', '-d', '--name', name, _env['E2E_AGENT_IMAGE'] ?? 'ghcr.io/retransmit/docker-mobile-agent:0.1.0', '--insecure-http']);
      await expectLater(readFolder(client, name, '/'), throwsA(isA<FolderException>().having((e) => e.problem, 'problem', FolderProblem.noShell)));
      expect(await readText(client, name, '/etc/hosts'), isA<ShownText>());
      await docker(['stop', '-t', '1', name]);
      expect(await readText(client, name, '/etc/hosts'), isA<ShownText>());
      await expectLater(readFolder(client, name, '/'), throwsA(isA<DockerError>().having((e) => e.statusCode, 'status', 409)));
    });

    test('there and back: 50 MB, a long name, an owner, and one that is stopped', () async {
      const name = 'dma-e2e-files-busybox';
      const size = 50 * _mb + 17;
      final file = 'ä long ${'n' * 120}.bin';
      await client.writeArchive(name, '/t',
          tar: tarOf(name: file, size: size, content: _bytes(size), mode: 0x1a0, uid: 5, gid: 6, changed: DateTime.utc(2021, 2, 3)),
          length: tarLength(file, size));
      expect(await docker(['exec', name, 'stat', '-c', '%s %u %g %a %Y', '/t/$file']), '$size 5 6 640 1612310400');
      final (_, entry) = await openFile(client, name, '/t/$file');
      expect(entry.size, size);
      var got = 0;
      final want = StreamIterator(_bytes(size).expand((c) => c));
      await for (final chunk in entry.content) {
        got += chunk.length;
        // Every byte would take a minute; the first of each piece tells enough.
        if (got < 200000) {
          for (final b in chunk) {
            await want.moveNext();
            expect(b, want.current);
          }
        }
      }
      expect(got, size);
      final whole = await wholeArchive(client.readArchive(name, '/t/sub')).fold<int>(0, (a, b) => a + b.length);
      expect(whole % 512, 0);

      final stop = Completer<void>();
      Stream<List<int>> slow() async* {
        await for (final c in _bytes(size)) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          yield c;
        }
      }

      final put = client.writeArchive(name, '/t',
          tar: tarOf(name: 'half.bin', size: size, content: slow(), changed: DateTime.utc(2021)), length: tarLength('half.bin', size), cancel: stop.future);
      final failed = expectLater(put, throwsA(isA<DockerError>()));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      stop.complete();
      await failed;
    }, timeout: const Timeout(Duration(minutes: 2)));

    for (final name in ['dma-e2e-files-busybox', 'dma-e2e-files-alpine', 'dma-e2e-files-debian']) {
      test('an upload takes the place of the old file only when it is whole, in $name', () async {
        const file = "-it's \"new\" ü.txt";
        Future<void> send(List<int> content, {bool cut = false, Placing how = Placing.replace}) async {
          final stage = await makeStage(client, name, '/t');
          Stream<List<int>> body() async* {
            yield content.sublist(0, content.length ~/ 2);
            if (cut) throw const FormatException('cut');
            yield content.sublist(content.length ~/ 2);
          }

          try {
            await client.writeArchive(name, '/t/${stage.name}',
                tar: tarOf(name: kPart, size: content.length, content: body(), mode: 0x180, changed: DateTime.utc(2021)),
                length: tarLength(kPart, content.length));
            await placeUpload(client, name, '/t', stage, file, how: how, owner: '5:6', mode: 0x1a0);
          } catch (_) {
            await removeStage(client, name, '/t', stage, file);
            rethrow;
          }
        }

        await send(utf8.encode('first'), how: Placing.isNew);
        await expectLater(send(utf8.encode('other'), how: Placing.isNew), throwsA(isA<FileProblem>()));
        expect((await readText(client, name, '/t/$file') as ShownText).text, 'first');
        await inside(name, 'true');
        await send(utf8.encode('into'), how: Placing.into);
        await send(utf8.encode('second!'));
        await expectLater(send(utf8.encode('third, but cut off'), cut: true), throwsA(anything));
        expect((await readText(client, name, '/t/$file') as ShownText).text, 'second!');
        final folder = await readFolder(client, name, '/t');
        expect(folder.entries.where((e) => e.name.contains('upload')), isEmpty);
        final e = folder.entries.singleWhere((e) => e.name == file);
        expect((e.uid, e.gid, e.mode), (5, 6, 0x1a0));

        // Somebody in the container swaps what they can reach at the worst
        // moments, and as fast as it goes: from inside of the script.
        const at = '/open/.upload-x';
        final swaps = {
          'conf by a link': 'ln -sf /root/guarded /open/conf',
          'conf by a file': 'mv -f /open/theirs /open/conf',
          'conf by a pipe': 'rm -f /open/conf; mkfifo -m 666 /open/conf',
          'the folder by a link': 'mv $at /open/away; ln -s /root $at',
          'the folder by their own': 'mv $at /open/away; mkdir -m 777 $at; mv /open/theirs $at/part; chown -R 1234 $at',
          'the folder by one of root that is open': 'mv $at /open/away; mkdir $at; chmod 777 $at; ln -s /root/guarded $at/old; mv /open/theirs $at/part',
        };
        for (final MapEntry(key: what, value: swap) in swaps.entries) {
          for (final before in ['go "\$2"', 't=../', 'exec 3<', 'exec 4<', '(set -C; cat < \$f']) {
            await docker(['exec', '-i', '-u', '0', name, 'sh', '-s'], input: '''
rm -rf /open /root/part /root/old; echo guarded > /root/guarded; chmod 600 /root/guarded
mkdir -m 777 /open; echo guarded > /open/conf; mkdir -m 700 $at; echo mine > $at/part; chmod 600 /open/conf $at/part
echo evil > /open/theirs; chown 1234 /open/theirs; chmod 666 /open/theirs
''');
            final script = placeScript.replaceFirst(before, '$swap\n$before');
            expect(script, isNot(placeScript));
            final id = (await docker(['exec', '-u', '0', name, 'sh', '-c', 'cd $at; set -- \$(ls -di .) \$(ls -ldn .); echo "\$1 \$3 \$5 \$6 safe"']));
            await client.runCommand(name, ['sh', '-c', script, 'sh', '/open', '.upload-x', id, 'conf', 'into', '0:0', '600'],
                user: '0', timeout: const Duration(seconds: 20));
            final why = '$what, before $before';
            expect(await docker(['exec', '-u', '0', name, 'cat', '/root/guarded']), 'guarded', reason: why);
            expect(
                await docker(['exec', '-u', '1234', name, 'sh', '-c',
                    'for f in /open/* /open/.upload-x/* /open/away/*; do [ -f "\$f" ] && cat "\$f"; done 2>/dev/null; true']),
                isNot(contains('guarded')),
                reason: why);
            // Whoever can swap conf itself needs no upload for that.
            if (!what.startsWith('conf')) {
              expect(await docker(['exec', '-u', '0', name, 'cat', '/open/conf']), isNot(contains('evil')), reason: why);
            }
          }
        }

        // A new file must not land where a planted link leads.
        for (final link in ['/root', '/root/new', '/root/guarded']) {
          await docker(['exec', '-i', '-u', '0', name, 'sh', '-s'], input: '''
rm -rf /open /root/part /root/conf /root/new; mkdir -m 777 /open; echo old > /open/conf; mkdir -m 700 $at; echo mine > $at/part; chmod 600 $at/part
''');
          final script = placeScript.replaceFirst('  mv -f "./out', '  ln -sfn $link /open/conf\n  mv -f "./out');
          expect(script, isNot(placeScript));
          final id = await docker(['exec', '-u', '0', name, 'sh', '-c', 'cd $at; set -- \$(ls -di .) \$(ls -ldn .); echo "\$1 \$3 \$5 \$6 safe"']);
          await client.runCommand(name, ['sh', '-c', script, 'sh', '/open', '.upload-x', id, 'conf', '', '0:0', '644'], user: '0');
          expect(await docker(['exec', '-u', '0', name, 'sh', '-c', 'cat /root/guarded; ls -A /root/new /root/conf /root/part 2>/dev/null; true']), 'guarded', reason: link);
          expect(await docker(['exec', '-u', '0', name, 'sh', '-c', 'cat /open/conf; ls -A /open']), 'mine\nconf', reason: link);
        }

        // Taking away what is left must not reach through a link either.
        await docker(['exec', '-i', '-u', '0', name, 'sh', '-s'], input: '''
rm -rf /open; mkdir -m 777 /open; mkdir -m 700 $at; echo mine > $at/part; ln -s /root $at/out
''');
        final left = await docker(['exec', '-u', '0', name, 'sh', '-c', 'cd $at; set -- \$(ls -di .) \$(ls -ldn .); echo "\$1 \$3 \$5 \$6 safe"']);
        await removeStage(client, name, '/open', Stage('.upload-x', left), 'guarded').catchError((_) {});
        expect(await docker(['exec', '-u', '0', name, 'cat', '/root/guarded']), 'guarded');

        // The same while the folder is being made: then there is no upload.
        for (final MapEntry(key: what, value: swap) in swaps.entries.where((s) => s.key.startsWith('the folder'))) {
          await docker(['exec', '-i', '-u', '0', name, 'sh', '-s'], input: '''
rm -rf /open; mkdir -m 777 /open; echo evil > /open/theirs; chown 1234 /open/theirs
''');
          final script = stageScript.replaceFirst('go "\$2"', '$swap\ngo "\$2"');
          expect(script, isNot(stageScript));
          final run = await client.runCommand(name, ['sh', '-c', script, 'sh', '/open', '.upload-x'], user: '0');
          expect(run.code, anyOf(50, 52), reason: what);
          expect(run.out, isEmpty, reason: what);
        }

        // Without any special right of root it works all the same.
        final bare = '$name-bare';
        await docker(['run', '-d', '--name', bare, '--cap-drop', 'ALL', '-v', '/data', await docker(['inspect', '-f', '{{.Config.Image}}', name]), 'sleep', '9999']);
        for (final (text, how) in [('one', Placing.isNew), ('two', Placing.replace)]) {
          await upload(bare, '/data', 'x', utf8.encode(text), how);
          expect(await docker(['exec', bare, 'sh', '-c', 'cat /data/x; stat -c " %u %a" /data/x']), '$text 0 644');
        }

        // A link gives what it leads to.
        final linked = await wholeArchive(client.readArchive(name, await followLinks(client, name, '/t/linkdir'))).fold<int>(0, (a, b) => a + b.length);
        final real = await wholeArchive(client.readArchive(name, '/t/sub')).fold<int>(0, (a, b) => a + b.length);
        expect(linked, real);

        // Somebody made a folder of that name in the meantime.
        await expectLater(upload(name, '/t', 'sub', [1], Placing.replace), throwsA(isA<FileProblem>()));
        expect((await readFolder(client, name, '/t/sub')).entries, isEmpty);
      }, timeout: const Timeout(Duration(minutes: 2)));
    }

    test('a drive that is refused is left as it was', () async {
      const name = 'dma-e2e-files-busybox';
      await inside(name, 'true');
      // As if it were one of the drives that turn root into somebody else.
      final script = stageScript.replaceFirst('case "\$3 \$5" in drwx', 'case "no \$3 \$5" in drwx');
      expect(script, isNot(stageScript));
      final run = await client.runCommand(name, ['sh', '-c', script, 'sh', '/t/empty', '.upload-x'], user: '0');
      expect(run.code, 52);
      expect((await readFolder(client, name, '/t/empty')).entries, isEmpty);
    });

    test('a disk that knows no rights takes uploads too', () async {
      const name = 'dma-e2e-fat';
      final loop = await docker(['run', '--rm', '--privileged', '-v', '/dev:/dev', '-v', 'dma-e2e-image:/i', 'busybox:1.37', 'sh', '-c',
          'dd if=/dev/zero of=/i/disk bs=1M count=8 2>/dev/null; mkfs.vfat /i/disk >/dev/null; l=\$(losetup -f); losetup \$l /i/disk; echo \$l']);
      try {
        await docker(['volume', 'create', '-d', 'local', '-o', 'type=vfat', '-o', 'device=$loop', '-o', 'o=uid=1234,umask=000', 'dma-e2e-stick']);
        await docker(['run', '-d', '--name', name, '-v', 'dma-e2e-stick:/stick', 'busybox:1.37', 'sleep', '9999']);
        await upload(name, '/stick', 'x.txt', utf8.encode('one'), Placing.isNew);
        await upload(name, '/stick', 'x.txt', utf8.encode('two'), Placing.replace);
        await upload(name, '/stick', 'x.txt', utf8.encode('three'), Placing.into);
        expect((await readText(client, name, '/stick/x.txt') as ShownText).text, 'three');
        expect((await readFolder(client, name, '/stick')).entries.map((e) => e.name), ['x.txt']);
      } finally {
        await docker(['stop', '-t', '1', name]).catchError((_) => '');
        await docker(['run', '--rm', '--privileged', '-v', '/dev:/dev', 'busybox:1.37', 'losetup', '-d', loop]).catchError((_) => '');
      }
    });

    test('a file that is mounted by itself is written to, not replaced', () async {
      const name = 'dma-e2e-mounted';
      await docker(['run', '--rm', '-v', 'dma-e2e-one-file:/v', 'busybox:1.37', 'sh', '-c', 'echo old > /v/conf']);
      final at = await docker(['volume', 'inspect', '-f', '{{.Mountpoint}}', 'dma-e2e-one-file']);
      await docker(['run', '-d', '--name', name, '-v', '$at/conf:/etc/conf', 'busybox:1.37', 'sleep', '9999']);
      await upload(name, '/etc', 'conf', utf8.encode('new'), Placing.replace);
      expect((await readText(client, name, '/etc/conf') as ShownText).text, 'new');
      expect(await docker(['run', '--rm', '-v', 'dma-e2e-one-file:/v', 'busybox:1.37', 'cat', '/v/conf']), 'new');
      expect(await docker(['exec', name, 'ls', '-a', '/etc']), isNot(contains('.upload')));
    });

    test('a mounted file on a full disk keeps its old content', () async {
      const name = 'dma-e2e-full';
      // A disk of one megabyte, almost full, with the file on it.
      await docker(['volume', 'create', '-d', 'local', '-o', 'type=tmpfs', '-o', 'device=tmpfs', '-o', 'o=size=1m', 'dma-e2e-small']);
      await docker(['run', '-d', '--name', '$name-keeper', '-v', 'dma-e2e-small:/v', 'busybox:1.37', 'sh', '-c',
          'dd if=/dev/zero of=/v/fill bs=1k count=900 2>/dev/null; echo precious > /v/conf; sleep 9999']);
      await Future<void>.delayed(const Duration(seconds: 1));
      final at = await docker(['volume', 'inspect', '-f', '{{.Mountpoint}}', 'dma-e2e-small']);
      await docker(['run', '-d', '--name', name, '-v', '$at/conf:/etc/conf', 'busybox:1.37', 'sleep', '9999']);
      await expectLater(upload(name, '/etc', 'conf', List.filled(500 * 1024, 7), Placing.replace),
          throwsA(isA<FileProblem>().having((e) => e.message, 'message', contains('What was there is as it was')).having((e) => e.keepStage, 'keepStage', isFalse)));
      expect(await docker(['exec', name, 'ls', '-a', '/etc']), isNot(contains('.upload')));
      expect((await readText(client, name, '/etc/conf') as ShownText).text, 'precious\n');
    });

    test('Docker does not put a file in the place of a folder', () async {
      await expectLater(
          client.writeArchive('dma-e2e-files-busybox', '/t',
              tar: tarOf(name: 'sub', size: 1, content: Stream.value([1]), changed: DateTime.utc(2021)), length: tarLength('sub', 1)),
          throwsA(isA<DockerError>()));
      expect(await docker(['exec', 'dma-e2e-files-busybox', 'stat', '-c', '%F', '/t/sub']), 'directory');
    });
  });

  test('networks: joined with a name and an address, and left', () async {
    const name = 'dma-e2e-net';
    await docker(['network', 'create', '--subnet', '10.231.79.0/24', 'dma-e2e-one']);
    await docker(['network', 'create', 'dma-e2e-two']);
    await docker(['run', '-d', '--name', name, '--network', 'dma-e2e-two', 'busybox:1.37', 'sleep', '9999']);
    final networks = await client.listNetworks();
    final one = joinable(networks, await detail(name)).singleWhere((n) => n.name == 'dma-e2e-one');
    expect(joinable(networks, await detail(name)).map((n) => n.name), isNot(contains('dma-e2e-two')));
    await client.connectNetwork(one.id, name, endpointFor(alias: 'cache', address: '10.231.79.9'));
    var c = await detail(name);
    final on = c.attached.singleWhere((n) => n.name == 'dma-e2e-one');
    expect([...on.addresses, ...on.aliases], ['10.231.79.9', 'cache']);
    await expectLater(client.connectNetwork(one.id, name, const {}), throwsA(isA<DockerError>()));
    for (final n in c.attached) {
      await client.disconnectNetwork(n.id, name);
    }
    c = await detail(name);
    expect(c.attached, isEmpty);
    expect(whyNotNetworks(c), isNull);
    for (final n in joinable(networks, c).where((n) => n.name == 'bridge')) {
      await client.connectNetwork(n.id, name, const {});
    }
    expect((await detail(name)).networks, ['bridge']);
  });

  test('limits: set, raised, lowered, as far as they go', () async {
    const name = 'dma-e2e-limits';
    await docker(['run', '-d', '--name', name, 'busybox:1.37', 'sleep', '9999']);
    final info = await client.getInfo();
    final server = (memory: info.memTotal, cpus: info.ncpu);
    Future<ContainerLimits> change(ContainerLimits to) async {
      final from = (await detail(name)).limits;
      expect(whyNotLimits(from, to, server), isNull);
      expect(await client.updateContainer(name, updateFor(from: from, to: to, server: server)), isEmpty);
      return (await detail(name)).limits;
    }

    Future<String> cgroup(String file) => docker(['exec', name, 'cat', '/sys/fs/cgroup/$file']);
    var l = await change(const ContainerLimits(memory: 64 * _mb, nanoCpus: 500000000, pids: 50, restart: 'on-failure', retries: 3));
    expect((l.memory, l.memorySwap, l.nanoCpus, l.pids, l.restart, l.retries), (64 * _mb, 128 * _mb, 500000000, 50, 'on-failure', 3));
    expect((await cgroup('memory.max'), await cgroup('cpu.max'), await cgroup('pids.max')), ('${64 * _mb}', '50000 100000', '50'));
    l = await change(const ContainerLimits(memory: 200 * _mb, nanoCpus: 500000000, pids: 50));
    expect((l.memory, l.memorySwap, l.restart), (200 * _mb, 264 * _mb, 'no'));
    l = await change(const ContainerLimits(memory: 32 * _mb, nanoCpus: 1000000000));
    expect((l.memory, l.pids), (32 * _mb, null));
    expect(await cgroup('pids.max'), 'max');
    l = await change(const ContainerLimits());
    expect((l.memory, l.nanoCpus), (server.memory, server.cpus * 1000000000));

    await docker(['run', '-d', '--name', '$name-quota', '--cpu-quota', '50000', '--cpu-period', '50000', 'busybox:1.37', 'sleep', '9999']);
    final from = (await detail('$name-quota')).limits;
    expect(from.nanoCpus, 1000000000);
    await client.updateContainer('$name-quota', updateFor(from: from, to: const ContainerLimits(nanoCpus: 500000000), server: server));
    expect((await detail('$name-quota')).limits.nanoCpus, 500000000);
  });
}
