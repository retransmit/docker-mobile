import 'package:docker_mobile/src/update/update_steps.dart';
import 'package:flutter_test/flutter_test.dart';

ContainerFacts f(String id, String name, String status, {String policy = 'no'}) =>
    ContainerFacts(id: id, name: name, status: status, policy: policy);

void main() {
  UpdateSituation s(ContainerFacts? old, ContainerFacts? fresh, {bool ran = true}) =>
      UpdateSituation(old: old, fresh: fresh, wantedName: 'web', oldId: 'old', oldRan: ran);
  const tmp = 'web-new-old', was = 'web-old-old';
  UpdateStep? next(UpdateSituation s, {bool connected = true, bool compared = false, bool started = false, bool kept = false}) =>
      nextStep(s, connected: connected, compared: compared, started: started, kept: kept);

  test('the names', () {
    expect(temporaryName('web', 'abcdef0123456789'), 'web-new-abcdef012345');
    expect(retiredName('web', 'abcdef0123456789'), 'web-old-abcdef012345');
  });

  test('forward, for one that ran', () {
    expect(next(s(f('old', 'web', 'running'), null)), UpdateStep.create);
    expect(next(s(f('old', 'web', 'running'), f('f', tmp, 'created')), connected: false), UpdateStep.connect);
    expect(next(s(f('old', 'web', 'running'), f('f', tmp, 'created'))), UpdateStep.compare);
    expect(next(s(f('old', 'web', 'running'), f('f', tmp, 'created')), compared: true), UpdateStep.stopOld);
    expect(next(s(f('old', 'web', 'exited'), f('f', tmp, 'created')), compared: true), UpdateStep.renameOld);
    expect(next(s(f('old', 'web', 'exited'), f('f', tmp, 'created'))), UpdateStep.compare); // after a restart of the machine
    expect(next(s(f('old', was, 'exited'), f('f', tmp, 'created'))), UpdateStep.renameNew);
    expect(next(s(f('old', was, 'exited'), f('f', 'web', 'created'))), UpdateStep.startNew);
    expect(next(s(f('old', was, 'exited'), f('f', 'web', 'running'))), UpdateStep.watch);
    expect(next(s(f('old', was, 'exited'), f('f', 'web', 'exited')), started: true), UpdateStep.watch); // which finds that it ended
    expect(next(s(f('old', was, 'exited'), f('f', 'web', 'exited'))), UpdateStep.startNew); // left by an undo that was cut off
    expect(next(s(f('old', was, 'exited'), f('f', 'web', 'running')), kept: true), UpdateStep.removeOld);
    expect(next(s(null, f('f', 'web', 'running'))), UpdateStep.done);
  });

  test('forward, for one that was stopped', () {
    UpdateStep? n(ContainerFacts? old, ContainerFacts? fresh, {bool compared = false}) =>
        next(s(old, fresh, ran: false), compared: compared);
    expect(n(f('old', 'web', 'exited'), f('f', tmp, 'created')), UpdateStep.compare);
    expect(n(f('old', 'web', 'exited'), f('f', tmp, 'created'), compared: true), UpdateStep.renameOld);
    expect(n(f('old', was, 'exited'), f('f', 'web', 'created')), UpdateStep.removeOld);
    expect(n(null, f('f', 'web', 'created')), UpdateStep.done);
  });

  test('an old one that runs again, as after a restart of Docker, is stopped again', () {
    expect(next(s(f('old', was, 'running'), f('f', tmp, 'created'))), UpdateStep.stopOld);
    expect(next(s(f('old', was, 'restarting'), f('f', 'web', 'running'))), UpdateStep.stopOld);
  });

  test('back, from every place', () {
    expect(nextUndo(s(f('old', 'web', 'running'), f('f', tmp, 'created'))), UndoStep.removeNew);
    expect(nextUndo(s(f('old', 'web', 'running'), null)), UndoStep.done);
    expect(nextUndo(s(f('old', 'web', 'exited'), null)), UndoStep.startOld);
    expect(nextUndo(s(f('old', was, 'exited'), f('f', 'web', 'running'))), UndoStep.stopNew);
    expect(nextUndo(s(f('old', was, 'exited'), f('f', 'web', 'restarting'))), UndoStep.stopNew);
    expect(nextUndo(s(f('old', was, 'exited'), f('f', 'web', 'exited'))), UndoStep.renameNew);
    expect(nextUndo(s(f('old', was, 'exited'), f('f', tmp, 'exited'))), UndoStep.renameOld);
    expect(nextUndo(s(f('old', 'web', 'exited'), f('f', tmp, 'exited'))), UndoStep.startOld);
    expect(nextUndo(s(f('old', was, 'exited'), null)), UndoStep.renameOld);
    expect(nextUndo(s(f('old', 'web', 'exited'), null, ran: false)), UndoStep.done);
    // Started once, whatever became of it.
    expect(nextUndo(s(f('old', 'web', 'exited'), f('f', tmp, 'exited')), startedOld: true), UndoStep.removeNew);
  });

  test('what it did not leave like that stops it', () {
    expect(conflictOf(s(f('old', 'renamed', 'exited'), f('f', 'web', 'running')), undoing: false), contains('renamed'));
    expect(conflictOf(s(f('old', was, 'exited'), f('f', 'other', 'running')), undoing: false), contains('other'));
    expect(conflictOf(s(f('old', was, 'exited'), null), undoing: false), contains('new container is gone'));
    expect(conflictOf(s(f('old', was, 'exited'), null), undoing: true), isNull);
    expect(conflictOf(s(null, f('f', 'web', 'running')), undoing: true), contains('nothing to go back to'));
    expect(conflictOf(s(null, null), undoing: false), isNotNull);
    expect(conflictOf(s(f('old', 'web', 'running'), f('f', tmp, 'created'), ran: false), undoing: false), contains('started'));
    expect(conflictOf(s(f('old', 'web', 'running'), f('f', tmp, 'created')), undoing: false), isNull);
  });

  group('watching', () {
    String? v(ContainerFacts x, Duration t) => (verdictOf(x, t) as Failed?)?.reason;
    const long = Duration(minutes: 3);
    test('with a health check', () {
      ContainerFacts h(String health, {String status = 'running'}) =>
          ContainerFacts(id: 'f', name: 'web', status: status, health: health);
      expect(verdictOf(h('healthy'), Duration.zero), isA<Passed>());
      expect(verdictOf(h('starting'), const Duration(seconds: 119)), isNull);
      expect(verdictOf(h('starting'), long), isNull); // the user decides
      expect(v(h('unhealthy'), Duration.zero), contains('unhealthy'));
    });
    test('without one it has to run for ten seconds', () {
      final r = f('f', 'web', 'running');
      expect(verdictOf(r, const Duration(seconds: 9)), isNull);
      expect(verdictOf(r, const Duration(seconds: 10)), isA<Passed>());
    });
    test('ends and restarts', () {
      expect(v(const ContainerFacts(id: 'f', name: 'w', status: 'exited', exitCode: 3), Duration.zero), contains('code 3'));
      expect(v(const ContainerFacts(id: 'f', name: 'w', status: 'running', restarts: 1), Duration.zero), contains('restart'));
      expect(v(f('f', 'w', 'restarting'), Duration.zero), contains('restart'));
    });
  });

  group('restart policies', () {
    const tmp = 'web-new-old', was = 'web-old-old';
    UpdateSituation p(ContainerFacts old, ContainerFacts fresh, String policy) =>
        UpdateSituation(old: old, fresh: fresh, wantedName: 'web', oldId: 'old', oldRan: true, policy: policy);
    UpdateStep forward(UpdateSituation x) => nextStep(x, connected: true, compared: true, started: false, kept: false);

    test('an old one that Docker would start by itself is told not to before it is stopped', () {
      for (final policy in ['always', 'on-failure']) {
        expect(forward(p(f('old', 'web', 'running', policy: policy), f('f', tmp, 'created'), policy)), UpdateStep.calmOld);
      }
      for (final policy in ['no', 'unless-stopped']) {
        expect(forward(p(f('old', 'web', 'running', policy: policy), f('f', tmp, 'created'), policy)), UpdateStep.stopOld);
      }
    });
    test('the new one gets the policy only when the old one is out of the way', () {
      expect(forward(p(f('old', was, 'exited'), f('f', 'web', 'created'), 'always')), UpdateStep.policyNew);
      expect(forward(p(f('old', was, 'exited'), f('f', 'web', 'created', policy: 'always'), 'always')), UpdateStep.startNew);
    });
    test('going back: the new one is calmed first, the old one runs before it gets its policy back', () {
      expect(nextUndo(p(f('old', was, 'exited'), f('f', 'web', 'exited', policy: 'always'), 'always')), UndoStep.calmNew);
      expect(nextUndo(p(f('old', 'web', 'exited', policy: 'unless-stopped'), f('f', tmp, 'exited'), 'always')), UndoStep.startOld);
      expect(nextUndo(p(f('old', 'web', 'running', policy: 'unless-stopped'), f('f', tmp, 'exited'), 'always')), UndoStep.restorePolicy);
      expect(nextUndo(p(f('old', 'web', 'running', policy: 'unless-stopped'), f('f', tmp, 'exited'), 'always'), policyTried: true),
          UndoStep.removeNew);
    });
  });

  test('a new one that is down is never enough to remove the old one', () {
    final s = UpdateSituation(
        old: f('old', 'web-old-old', 'exited'), fresh: f('f', 'web', 'exited'), wantedName: 'web', oldId: 'old', oldRan: true);
    expect(nextStep(s, connected: true, compared: true, started: true, kept: true), UpdateStep.watch);
  });

  test('an old one that is being removed counts as gone', () {
    UpdateSituation s(String status, {String freshStatus = 'running'}) => UpdateSituation(
        old: f('old', 'web-old-old', status), fresh: f('f', 'web', freshStatus), wantedName: 'web', oldId: 'old', oldRan: true);
    expect(nextStep(s('removing'), connected: true, compared: false, started: false, kept: false), UpdateStep.done);
    expect(nextStep(s('dead'), connected: true, compared: false, started: false, kept: false), UpdateStep.removeOld);
    for (final status in ['removing', 'dead']) {
      expect(nextStep(s(status, freshStatus: 'exited'), connected: true, compared: false, started: false, kept: false),
          UpdateStep.startNew);
      expect(conflictOf(s(status), undoing: true), contains('nothing to go back to'));
    }
  });
}
