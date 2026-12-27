import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/state/update_check.dart';
import 'package:docker_mobile/src/state/update_notifier.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/stateful_daemon.dart';
import 'fixtures.dart';

UpdateNotifier notifierFor(StatefulDaemon d, {Future<DockerApiClient?> Function()? connected, String? apiVersion}) {
  DockerApiClient client() => DockerApiClient(d, apiVersion: null);
  return UpdateNotifier(
    client: client,
    connected: connected ?? () async => client(),
    manyEndpoints: () => apiVersion == null,
    pause: (_) async {}, // the time is counted, not waited for
  );
}

/// The volumes of a container by where they are mounted.
Map<String, Object?> volumesOf(Map<String, dynamic> c) => {
      for (final m in (c['Mounts'] as List).cast<Map>())
        if (m['Type'] == 'volume') m['Destination'] as String: m['Name'],
    };

void expectNoVolumeRemoved(StatefulDaemon d) {
  for (final call in d.deletes) {
    expect(call.query?['v'] ?? 'false', 'false', reason: '$call');
    expect(call.path, isNot(contains('volumes')));
  }
}

void main() {
  late StatefulDaemon d;
  late UpdateNotifier n;
  void use(StatefulDaemon daemon, {String? apiVersion}) {
    d = daemon;
    n = notifierFor(d, apiVersion: apiVersion);
    addTearDown(n.dispose);
  }

  Future<void> update() async {
    await n.look(d.oldId, 'web');
    await n.start();
  }

  void expectUndone() {
    expect(d.containers.keys, [d.oldId]);
    expect(d.named('web')!['Image'], d.v1);
    expect(StatefulDaemon.runs(d.named('web')), isTrue);
    expectNoVolumeRemoved(d);
  }

  test('looking changes nothing and says what there is', () async {
    use(StatefulDaemon());
    await n.look(d.oldId, 'web');
    expect(n.state!.phase, UpdatePhase.ready);
    expect(n.state!.check, isA<UpdateAvailable>());
    expect(d.calls.every((c) => c.method == 'GET'), isTrue);
    d.inRegistry = d.v1;
    await n.look(d.oldId, 'web');
    expect(n.state!.check, isA<UpToDate>());
  });

  test('a good update: the new one runs under the name, with the volumes, and only the old one is gone', () async {
    use(StatefulDaemon());
    final before = volumesOf(d.named('web')!);
    await update();
    expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
    expect(d.containers, hasLength(1));
    final web = d.named('web')!;
    expect(web['Image'], d.v2);
    expect(StatefulDaemon.runs(web), isTrue);
    expect(volumesOf(web), containsPair('/anon', before['/anon']));
    expect({...volumesOf(web)}..remove('/extra'), before); // v2 has one more of its own
    expect(d.deletes.map((c) => c.path), ['/containers/${d.oldId}']);
    expectNoVolumeRemoved(d);
    expect(n.state!.oldImage, d.v1);
  });

  test('an old Docker: the second network is attached before the switch', () async {
    use(StatefulDaemon(), apiVersion: '1.41');
    await update();
    expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
    expect(((d.named('web')!['NetworkSettings'] as Map)['Networks'] as Map).keys, unorderedEquals(['shop_back', 'shop_front']));
    final posts = d.posts.map((c) => c.path.split('/').last).toList();
    expect(posts.indexOf('connect'), lessThan(posts.indexOf('stop')));
  });

  test('a stopped container is replaced and stays stopped', () async {
    use(StatefulDaemon(running: false));
    await update();
    expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
    expect(d.named('web')!['Image'], d.v2);
    expect(d.posts.map((c) => c.path.split('/').last), isNot(anyOf(contains('start'), contains('stop'))));
  });

  group('nothing is touched when', () {
    test('the download ends with an error inside a good answer', () async {
      use(StatefulDaemon()..pullError = 'no space left on device');
      await update();
      expect(n.state!.phase, UpdatePhase.failed);
      expect(n.state!.reason, contains('no space left'));
      expect(d.posts, isEmpty);
    });
    test('the download brings the same image', () async {
      use(StatefulDaemon());
      await n.look(d.oldId, 'web');
      d.inRegistry = d.v1;
      await n.start();
      expect(n.state!.phase, UpdatePhase.failed);
      expect(n.state!.reason, contains('same image'));
      expect(d.posts, isEmpty);
    });
    test('Docker refuses the new container', () async {
      use(StatefulDaemon()..refuse['POST /containers/create'] = (400, 'bad mount'));
      await update();
      expect(n.state!.phase, UpdatePhase.undone);
      expect(n.state!.reason, contains('bad mount'));
      expect(d.posts.map((c) => c.path), ['/containers/create']);
      expectUndone();
    });
    test('it cannot be updated here', () async {
      use(StatefulDaemon());
      ((d.named('web')!['HostConfig']) as Map)['AutoRemove'] = true;
      await n.look(d.oldId, 'web');
      expect(n.state!.phase, UpdatePhase.refused);
      await n.start();
      expect(d.posts, isEmpty);
    });
  });

  test('a difference stops it before the switch, and the new one is removed', () async {
    use(StatefulDaemon());
    await n.look(d.oldId, 'web');
    d.onCreated = (c) => (c['HostConfig'] as Map)['Memory'] = 0;
    await n.start();
    expect(n.state!.phase, UpdatePhase.undone);
    expect(n.state!.reason, contains('Memory'));
    expect(d.posts.map((c) => c.path.split('/').last), ['create']);
    expectUndone();
  });

  for (final (how, reason) in const [
    (Behaviour.crashes, 'code 3'),
    (Behaviour.restarts, 'again and again'),
    (Behaviour.sick, 'unhealthy'),
    (Behaviour.startsForEver, 'two minutes'),
  ]) {
    test('a new one that ${how.name}: the old one runs again, with the reason and the last lines', () async {
      use(StatefulDaemon(next: how));
      await update();
      expect(n.state!.phase, UpdatePhase.undone);
      expect(n.state!.reason, contains(reason));
      expect(n.state!.log, ['version 2', 'no luck today']);
      expectUndone();
    });
  }

  test('one without a health check that runs for ten seconds is kept', () async {
    use(StatefulDaemon(next: Behaviour.runs));
    await update();
    expect(n.state!.phase, UpdatePhase.done);
  });

  test('"Keep it" ends the watching', () async {
    use(StatefulDaemon(next: Behaviour.startsForEver));
    n.addListener((s) {
      if (s?.step == UpdateStep.watch) n.keepNow();
    });
    await update();
    expect(n.state!.phase, UpdatePhase.done);
  });

  test('"Go back" while watching undoes it', () async {
    use(StatefulDaemon(next: Behaviour.startsForEver));
    n.addListener((s) {
      if (s?.step == UpdateStep.watch) n.goBack();
    });
    await update();
    expect(n.state!.phase, UpdatePhase.undone);
    expectUndone();
  });

  test('an undo that fails says what is there', () async {
    use(StatefulDaemon(next: Behaviour.crashes));
    d.refuse['POST /containers/${d.oldId}/start'] = (500, 'port is taken');
    await update();
    expect(n.state!.phase, UpdatePhase.failed);
    expect(n.state!.reason, allOf(contains('port is taken'), contains('web: exited')));
    expect(d.containers.keys, contains(d.oldId));
  });

  test('names that are taken: it finds its own and goes back', () async {
    use(StatefulDaemon());
    final other = copyOf(d.named('web')!)
      ..['Id'] = 'e' * 64
      ..['Name'] = '/web-old-${d.oldId.substring(0, 12)}';
    (other['State'] as Map)['Running'] = false;
    d.containers['e' * 64] = other;
    await update();
    expect(n.state!.phase, UpdatePhase.undone);
    expect(n.state!.reason, contains('already in use'));
    expect(d.containers.keys, unorderedEquals([d.oldId, 'e' * 64]));
    expect(StatefulDaemon.runs(d.named('web')), isTrue);
  });

  test('a second one is refused while one runs', () async {
    use(StatefulDaemon());
    await n.look(d.oldId, 'web');
    final running = n.start();
    expect(n.busy, isTrue);
    await n.look('other', 'other');
    expect(n.state!.name, 'web');
    await running;
    expect(n.busy, isFalse);
  });

  test('cancelling the download leaves everything', () async {
    use(StatefulDaemon());
    n.addListener((s) {
      if (s?.phase == UpdatePhase.downloading) n.cancelDownload();
    });
    await update();
    expect(n.state!.phase, UpdatePhase.ready);
    expect(d.posts, isEmpty);
  });

  test('the connection has ended for good: it says that it is not finished', () async {
    d = StatefulDaemon()..cutAt = 12;
    var gone = false;
    n = notifierFor(d, connected: () async => d.down ? (() {
          gone = true;
          return null;
        })() : DockerApiClient(d));
    addTearDown(n.dispose);
    await update();
    expect(gone, isTrue);
    expect(n.state!.phase, UpdatePhase.interrupted);
  });

  group('going on when somebody else had a hand in it changes nothing', () {
    /// An update that was cut off after the old one got its other name.
    Future<StatefulDaemon> begun() async {
      final d = StatefulDaemon();
      final n = notifierFor(d, connected: () async => d.down ? null : DockerApiClient(d));
      await n.look(d.oldId, 'web');
      d.requests = 0;
      n.addListener((s) {
        if (s?.step == UpdateStep.startNew) d.down = true;
      });
      await n.start();
      expect(n.state!.phase, UpdatePhase.interrupted);
      expect(d.named('web')!['Image'], d.v2);
      n.dispose();
      d
        ..down = false
        ..calls.clear();
      return d;
    }

    Future<String> resumed(StatefulDaemon d, {bool undo = false}) async {
      final n = notifierFor(d);
      addTearDown(n.dispose);
      await n.resume(oldId: d.oldId, name: 'web', undo: undo);
      expect(n.state!.phase, UpdatePhase.failed);
      expect(d.calls.where((c) => c.method != 'GET'), isEmpty);
      return n.state!.reason!;
    }

    test('the old one was removed: there is nothing to go back to', () async {
      final d = await begun();
      d.containers.remove(d.oldId);
      expect(await resumed(d, undo: true), contains('nothing to go back to'));
    });
    test('the old one was renamed', () async {
      final d = await begun();
      d.containers[d.oldId]!['Name'] = '/precious';
      expect(await resumed(d), contains('precious'));
      expect(await resumed(d, undo: true), contains('precious'));
    });
    test('the new one was made anew by Compose', () async {
      final d = await begun();
      final web = d.named('web')!;
      d.containers.remove(web['Id']);
      d.containers['c' * 64] = web
        ..['Id'] = 'c' * 64
        ..['Config'] = (copyOf(web)['Config'] as Map<String, dynamic>..['Labels'] = <String, dynamic>{});
      expect(await resumed(d), contains('gone'));
    });
  });
}
