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

  group('once the new one is found good, nothing takes it back', () {
    void expectDone() {
      expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
      expect(d.named('web')!['Image'], d.v2);
      expect(StatefulDaemon.runs(d.named('web')), isTrue);
    }

    test('a removal that takes long and goes on behind a gateway that gave up', () async {
      use(StatefulDaemon()..removalTakes = 6);
      await update();
      expectDone();
      expect(d.containers, hasLength(1));
      expect(n.state!.reason, isNull);
    });
    test('a removal that Docker refuses is told, with the name that is left', () async {
      use(StatefulDaemon());
      d.refuse['DELETE /containers/${d.oldId}'] = (500, 'device or resource busy');
      await update();
      expectDone();
      expect(n.state!.reason, allOf(contains('web-old-'), contains('busy')));
    });
    test('one that never ends being removed', () async {
      use(StatefulDaemon()..removalTakes = 1000);
      await update();
      expectDone();
      expect(d.calls.length, lessThan(400));
    });
  });

  group('an old one that does not stay up after going back', () {
    test('is started once, and the page says how it ended', () async {
      use(StatefulDaemon(next: Behaviour.crashes));
      d.behaviour['v1'] = Behaviour.crashes;
      await update();
      expect(n.state!.phase, UpdatePhase.undone);
      expect(d.posts.where((c) => c.path == '/containers/${d.oldId}/start'), hasLength(1));
      expect(n.state!.oldTrouble, contains('code 3'));
      expect(d.containers.keys, [d.oldId]);
      expect(d.named('web'), isNotNull);
    });
    test('is not called back when it restarts again and again', () async {
      use(StatefulDaemon(next: Behaviour.crashes));
      d.behaviour['v1'] = Behaviour.restarts;
      await update();
      expect(n.state!.phase, UpdatePhase.undone);
      expect(n.state!.oldTrouble, contains('again and again'));
    });
    test('and nothing is said of one that runs', () async {
      use(StatefulDaemon(next: Behaviour.crashes));
      await update();
      expect(n.state!.oldTrouble, isNull);
    });
  });

  test('a step that is never answered ends, and says what is there', () async {
    use(StatefulDaemon()..givesUpUndone = true);
    d.onCreated = (c) => d.givesUp['POST /containers/${c['Id']}/start'] = 1000;
    await update();
    expect(n.state!.phase, UpdatePhase.failed);
    expect(n.state!.reason, allOf(contains('did not answer'), contains('web: created')));
    expect(d.calls.length, lessThan(100));
  });

  test('a health check that takes long is waited for, and the user is asked', () async {
    use(StatefulDaemon(next: Behaviour.startsForEver));
    var slow = false;
    n.addListener((s) {
      if (s?.step != UpdateStep.watch) return;
      slow = s!.slow;
      if (s.watched > const Duration(minutes: 9)) n.keepNow();
    });
    await update();
    expect(slow, isTrue);
    expect(n.state!.phase, UpdatePhase.done);
  });

  group('a machine that starts again in between', () {
    /// Everything up to [until], then the phone is gone.
    Future<void> upTo(UpdateStep until, {String policy = 'unless-stopped', String? api}) async {
      d = StatefulDaemon();
      d.setPolicy(d.oldId, policy);
      final first = notifierFor(d, apiVersion: api, connected: () async => d.down ? null : DockerApiClient(d));
      await first.look(d.oldId, 'web');
      first.addListener((s) {
        if (s?.step == until) d.down = true;
      });
      await first.start();
      expect(first.state!.phase, UpdatePhase.interrupted);
      first.dispose();
      d
        ..down = false
        ..reboot();
      n = notifierFor(d, apiVersion: api);
      addTearDown(n.dispose);
    }

    test('after "create", with an old one that is down now: Finish still connects and compares', () async {
      await upTo(UpdateStep.connect, policy: 'no', api: '1.41');
      expect(StatefulDaemon.runs(d.named('web')), isFalse);
      await n.resume(oldId: d.oldId, name: 'web', undo: false);
      expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
      expect(((d.named('web')!['NetworkSettings'] as Map)['Networks'] as Map).keys, unorderedEquals(['shop_back', 'shop_front']));
    });
    test('policy "always": never both, and going back restores it', () async {
      for (final undo in [false, true]) {
        await upTo(UpdateStep.removeOld, policy: 'always');
        expect(d.containers.values.where(StatefulDaemon.runs), hasLength(1));
        await n.resume(oldId: d.oldId, name: 'web', undo: undo);
        expect(n.state!.phase, undo ? UpdatePhase.undone : UpdatePhase.done, reason: n.state!.reason);
        expect(d.policyOf(d.named('web')!), 'always');
        expect(d.named('web')!['Image'], undo ? d.v1 : d.v2);
      }
    });
  });

  test('the name is taken from Docker, not from a list that is old', () async {
    use(StatefulDaemon());
    d.named('web')!['Name'] = '/shop';
    await update();
    expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
    expect(n.state!.name, 'shop');
    expect(d.named('shop')!['Image'], d.v2);
  });

  test('"Keep it" just after it ended does not call that running', () async {
    use(StatefulDaemon(next: Behaviour.startsForEver));
    n.addListener((s) {
      if (s?.step != UpdateStep.watch || s!.watched.inSeconds != 3) return;
      final web = d.named('web')!;
      (web['State'] as Map)
        ..['Status'] = 'exited'
        ..['Running'] = false;
      n.keepNow();
    });
    await update();
    expect(n.state!.phase, UpdatePhase.undone);
  });

  test('the old image is offered only when nobody else uses it', () async {
    use(StatefulDaemon());
    d.containers['e' * 64] = copyOf(d.named('web')!)
      ..['Id'] = 'e' * 64
      ..['Name'] = '/other'
      ..['State'] = {'Status': 'exited', 'Running': false};
    await update();
    expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
    expect(n.state!.oldImage, isNull);
  });

  test('the mark in the list goes only with the update', () async {
    d = StatefulDaemon(next: Behaviour.crashes);
    final done = <String>[];
    n = UpdateNotifier(
        client: () => DockerApiClient(d), connected: () async => DockerApiClient(d), manyEndpoints: () => true,
        pause: (_) async {}, updated: done.add);
    addTearDown(n.dispose);
    await update();
    expect(done, isEmpty);
    d.behaviour['v2'] = Behaviour.healthy;
    await update();
    expect(done, [d.oldId]);
  });

  test('a MAC address goes along, but not on a network that takes none', () async {
    use(StatefulDaemon());
    await update();
    final sent = d.posts.firstWhere((c) => c.path == '/containers/create').body! as Map;
    expect((((sent['NetworkingConfig'] as Map)['EndpointsConfig'] as Map)['shop_back'] as Map)['MacAddress'], isNotNull);
    use(StatefulDaemon()..networkDriver = 'some/dhcp-plugin');
    await update();
    final plugin = d.posts.firstWhere((c) => c.path == '/containers/create').body! as Map;
    expect((((plugin['NetworkingConfig'] as Map)['EndpointsConfig'] as Map)['shop_back'] as Map)['MacAddress'], isNotNull);
    use(StatefulDaemon()..networkDriver = 'ipvlan');
    await update();
    final other = d.posts.firstWhere((c) => c.path == '/containers/create').body! as Map;
    expect((((other['NetworkingConfig'] as Map)['EndpointsConfig'] as Map)['shop_back'] as Map).keys, isNot(contains('MacAddress')));
  });

  group('the old one is removed only while the new one runs', () {
    void crash() => (d.named('web')!['State'] as Map)
      ..['Status'] = 'exited'
      ..['Running'] = false
      ..['ExitCode'] = 9;

    test('it ends while the connection is gone, just before the old one is removed', () async {
      d = StatefulDaemon();
      d.onRemove = (id) {
        // Did the app send this after seeing the new one down?
        if (id == d.oldId) expect(StatefulDaemon.runs(d.named('web')), isTrue);
      };
      n = notifierFor(d, connected: () async {
        if (d.down) crash();
        d.down = false;
        return DockerApiClient(d);
      });
      addTearDown(n.dispose);
      await n.look(d.oldId, 'web');
      n.addListener((s) {
        if (s?.step == UpdateStep.removeOld && StatefulDaemon.runs(d.named('web'))) d.down = true;
      });
      await n.start();
      expect(n.state!.phase, UpdatePhase.undone, reason: n.state!.reason);
      expectUndone();
    });

    test('"Keep it" while the connection is gone, and it ends meanwhile', () async {
      d = StatefulDaemon(next: Behaviour.startsForEver);
      n = notifierFor(d, connected: () async {
        if (d.down) {
          n.keepNow();
          crash();
        }
        d.down = false;
        return DockerApiClient(d);
      });
      addTearDown(n.dispose);
      await n.look(d.oldId, 'web');
      n.addListener((s) {
        if (s?.step == UpdateStep.watch && s!.watched.inSeconds == 2) d.down = true;
      });
      await n.start();
      expect(n.state!.phase, UpdatePhase.undone, reason: n.state!.reason);
      expectUndone();
    });

    test('it ends after the old one is gone for good: the page says that it does not run', () async {
      use(StatefulDaemon());
      d.onRemove = (_) => crash();
      await update();
      expect(n.state!.phase, UpdatePhase.done);
      expect(n.state!.reason, allOf(contains('does not run'), contains('code 9')));
    });
  });

  test('a step without an answer ends also when the looks in between fail', () async {
    d = StatefulDaemon()..givesUpUndone = true;
    d.onCreated = (c) => d.givesUp['POST /containers/${c['Id']}/start'] = 1000;
    var asked = 0;
    n = notifierFor(d, connected: () async {
      // Every other look finds nobody.
      asked++;
      d.down = asked.isEven && d.posts.any((c) => c.path.endsWith('/start'));
      return DockerApiClient(d);
    });
    addTearDown(n.dispose);
    await n.look(d.oldId, 'web');
    await n.start();
    expect(n.state!.phase, UpdatePhase.failed);
    expect(d.calls.length, lessThan(150));
  });

  test('a long watch may lose the connection as often as it likes', () async {
    d = StatefulDaemon(next: Behaviour.startsForEver);
    n = notifierFor(d, connected: () async {
      d.down = false;
      return DockerApiClient(d);
    });
    addTearDown(n.dispose);
    await n.look(d.oldId, 'web');
    var drops = 0;
    n.addListener((s) {
      if (s?.step != UpdateStep.watch || s!.watched.inSeconds != 3) return;
      if (++drops > 12) return n.keepNow();
      d.down = true;
    });
    await n.start();
    expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
  });

  test('an old one that restarted by itself some time ago is not in trouble', () async {
    use(StatefulDaemon()..refuse['POST /containers/create'] = (400, 'bad'));
    d.named('web')!['RestartCount'] = 7;
    await update();
    expect(n.state!.phase, UpdatePhase.undone);
    expect(n.state!.oldTrouble, isNull);
  });

  test('a policy that cannot be given back does not keep the old one down', () async {
    use(StatefulDaemon(next: Behaviour.crashes));
    d.setPolicy(d.oldId, 'always');
    n.addListener((s) {
      if (s?.phase == UpdatePhase.undoing) d.refuseUpdate = d.named('web')?['Image'] == d.v1;
    });
    await update();
    expect(n.state!.phase, UpdatePhase.undone, reason: n.state!.reason);
    expect(StatefulDaemon.runs(d.named('web')), isTrue);
    expect(n.state!.reason, contains('restart policy'));
  });

  test('a dead old one is removed by Finish', () async {
    use(StatefulDaemon());
    final first = notifierFor(d, connected: () async => d.down ? null : DockerApiClient(d));
    addTearDown(first.dispose);
    await first.look(d.oldId, 'web');
    first.addListener((s) {
      if (s?.step == UpdateStep.removeOld) d.down = true;
    });
    await first.start();
    d.down = false;
    (d.containers[d.oldId]!['State'] as Map)
      ..['Status'] = 'dead'
      ..['Running'] = false;
    await n.resume(oldId: d.oldId, name: 'web', undo: false);
    expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
    expect(d.containers, hasLength(1));
  });

  test('an old Docker that calls no policy "" is no reason to go round and round', () async {
    use(StatefulDaemon());
    d.setPolicy(d.oldId, '');
    await update();
    expect(n.state!.phase, UpdatePhase.done, reason: n.state!.reason);
    expect(n.state!.reason, isNull);
  });

  test('a step that Docker accepts but does not do ends', () async {
    use(StatefulDaemon()..ignoreRenames = true);
    await update();
    expect(n.state!.phase, UpdatePhase.failed);
    expect(n.state!.reason, contains('had no effect'));
    expect(d.calls.length, lessThan(150));
  });

  test('a create that is refused says nothing about restart policies', () async {
    use(StatefulDaemon()..refuse['POST /containers/create'] = (400, 'bad mount'));
    await update();
    expect(n.state!.reason, 'bad mount');
  });
}
