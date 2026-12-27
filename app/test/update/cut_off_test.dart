import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/state/update_notifier.dart';
import 'package:docker_mobile/src/update/unfinished.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/stateful_daemon.dart';
import 'update_notifier_test.dart' show expectNoVolumeRemoved, notifierFor, volumesOf;

/// Runs an update that loses the connection at request [at].
Future<(StatefulDaemon, UpdateNotifier)> _cut(int at, {required bool after, required bool comesBack, Behaviour next = Behaviour.healthy, bool running = true, String? api}) async {
  final d = StatefulDaemon(next: next, running: running);
  final n = notifierFor(d, apiVersion: api, connected: () async {
    if (d.down && !comesBack) return null;
    d.down = false;
    return DockerApiClient(d);
  });
  await n.look(d.oldId, 'web');
  d
    ..requests = 0
    ..cutAt = at
    ..cutAfter = after;
  await n.start();
  return (d, n);
}

void main() {
  for (final (what, next, running, api) in const [
    ('a good update', Behaviour.healthy, true, null),
    ('a good update on an old Docker', Behaviour.healthy, true, '1.41'),
    ('the update of a stopped container', Behaviour.healthy, false, null),
    ('an update that is undone', Behaviour.crashes, true, null),
  ]) {
    group(what, () {
      late Map<String, Object?> volumes;
      late int count;
      setUpAll(() async {
        volumes = volumesOf(StatefulDaemon().named('web')!);
        final (d, _) = await _cut(0, after: false, comesBack: true, next: next, running: running, api: api);
        count = d.requests;
        expect(count, greaterThan(15));
      });

      void expectWhole(StatefulDaemon d, String image, String reason) {
        expect(d.containers, hasLength(1), reason: reason);
        final web = d.named('web')!;
        expect(web['Image'], image, reason: reason);
        expect(StatefulDaemon.runs(web), running, reason: reason);
        for (final MapEntry(key: target, value: name) in volumes.entries) {
          expect(volumesOf(web)[target], name, reason: '$reason: $target');
        }
        expectNoVolumeRemoved(d);
      }

      for (final after in [false, true]) {
        test('that is cut ${after ? 'after' : 'before'} any request goes on when the connection is back', () async {
          for (var at = 1; at <= count; at++) {
            final (d, n) = await _cut(at, after: after, comesBack: true, next: next, running: running, api: api);
            final reason = 'request $at of $count: ${n.state!.phase} ${n.state!.reason}';
            // A download that is cut off changes nothing and is not repeated.
            final expected = n.state!.phase == UpdatePhase.failed || next == Behaviour.crashes ? d.v1 : d.v2;
            if (n.state!.phase == UpdatePhase.failed) expect(n.state!.reason, contains('Nothing was changed'), reason: reason);
            expectWhole(d, expected, reason);
          }
        });

        for (final undo in [false, true]) {
          test('that is cut ${after ? 'after' : 'before'} any request can be ${undo ? 'undone' : 'finished'} by another app',
              () async {
            var unfinished = 0;
            for (var at = 1; at <= count; at++) {
              final (d, _) = await _cut(at, after: after, comesBack: false, next: next, running: running, api: api);
              final reason = 'request $at of $count';
              d
                ..down = false
                ..cutAt = null;
              final left = unfinishedUpdates(await DockerApiClient(d).listContainers());
              if (left.isEmpty) {
                expectWhole(d, d.named('web')!['Image'] as String, reason);
                continue;
              }
              unfinished++;
              expect(left.single.name, 'web', reason: reason);
              final other = notifierFor(d, apiVersion: api);
              await other.resume(oldId: left.single.oldId, name: left.single.name, undo: undo);
              expect(unfinishedUpdates(await DockerApiClient(d).listContainers()), isEmpty, reason: reason);
              expectWhole(d, undo || next == Behaviour.crashes ? d.v1 : d.v2, '$reason: ${other.state!.phase} ${other.state!.reason}');
            }
            expect(unfinished, greaterThan(5));
          });
        }
      }
    });
  }

  test('an old one that is left alone under its other name can be brought back', () async {
    final d = StatefulDaemon();
    final web = d.named('web')!;
    web['Name'] = '/web-old-${d.oldId.substring(0, 12)}';
    await d.post('/containers/${d.oldId}/stop');
    final left = unfinishedUpdates(await DockerApiClient(d).listContainers()).single;
    expect((left.name, left.canFinish), ('web', false));
    final n = notifierFor(d);
    await n.resume(oldId: left.oldId, name: left.name, undo: true);
    expect(n.state!.phase, UpdatePhase.undone, reason: n.state!.reason);
    expect(StatefulDaemon.runs(d.named('web')), isTrue);
    // With another one under the name there is nothing to repair.
    d.named('web')!['Name'] = '/web-old-${d.oldId.substring(0, 12)}';
    final other = Map<String, dynamic>.of(d.containers[d.oldId]!)
      ..['Id'] = 'e' * 64
      ..['Name'] = '/web';
    d.containers['e' * 64] = other;
    expect(unfinishedUpdates(await DockerApiClient(d).listContainers()), isEmpty);
  });

  group('a machine that starts again after any cut', () {
    for (final policy in ['always', 'on-failure', 'unless-stopped']) {
      for (final next in [Behaviour.healthy, Behaviour.crashes]) {
        for (final undo in [false, true]) {
          test('never runs both ($policy, a new one that ${next.name}), and ${undo ? 'Undo' : 'Finish'} makes it whole', () async {
            Future<(StatefulDaemon, UpdateNotifier)> cut(int at, bool after) async {
              final d = StatefulDaemon(next: next);
              d.setPolicy(d.oldId, policy);
              final n = notifierFor(d, connected: () async => d.down ? null : DockerApiClient(d));
              await n.look(d.oldId, 'web');
              d
                ..requests = 0
                ..cutAt = at
                ..cutAfter = after;
              await n.start();
              return (d, n);
            }

            final count = (await cut(0, false)).$1.requests;
            for (var at = 1; at <= count; at++) {
              for (final after in [false, true]) {
                final (d, _) = await cut(at, after);
                final reason = 'request $at of $count, ${after ? 'after' : 'before'}';
                d
                  ..down = false
                  ..cutAt = null
                  ..reboot();
                expect(d.containers.values.where(StatefulDaemon.runs).length, lessThan(2), reason: reason);
                final left = unfinishedUpdates(await DockerApiClient(d).listContainers());
                if (left.isNotEmpty) {
                  final n = notifierFor(d);
                  await n.resume(oldId: left.single.oldId, name: 'web', undo: undo);
                  expect(n.state!.phase, isNot(UpdatePhase.failed), reason: '$reason: ${n.state!.reason}');
                }
                final web = d.named('web')!;
                expect(d.containers, hasLength(1), reason: reason);
                expect(StatefulDaemon.runs(web), isTrue, reason: reason);
                expect(d.policyOf(web), policy, reason: reason);
                expectNoVolumeRemoved(d);
              }
            }
          });
        }
      }
    }
  });
}
