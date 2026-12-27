/// Where the update of a container stands and what comes next, only from
/// what Docker says right now. Going on after a lost connection is the same
/// as going on: look, and take the next step.
library;

import 'recreate.dart';

/// What matters about one of the two containers.
class ContainerFacts {
  final String id, name;

  /// Docker's word: created, running, restarting, paused, exited, dead.
  final String status;
  final int exitCode;
  final int restarts;

  /// Null without a health check.
  final String? health;
  final Set<String> networks;

  /// The name of its restart policy.
  final String policy;
  const ContainerFacts({
    required this.id,
    required this.name,
    required this.status,
    this.exitCode = 0,
    this.restarts = 0,
    this.health,
    this.networks = const {},
    this.policy = 'no',
  });

  factory ContainerFacts.of(Map<String, dynamic> raw) {
    final state = raw['State'] as Map? ?? const {};
    return ContainerFacts(
      id: raw['Id'] as String,
      name: nameOf(raw),
      status: state['Status'] as String? ?? '',
      exitCode: state['ExitCode'] as int? ?? 0,
      restarts: raw['RestartCount'] as int? ?? 0,
      health: switch ((state['Health'] as Map?)?['Status']) { final String h when h != 'none' && h != '' => h, _ => null },
      policy: policyName((raw['HostConfig'] as Map?)?['RestartPolicy'] as Map?),
      networks: {...((raw['NetworkSettings'] as Map?)?['Networks'] as Map? ?? const {}).keys.cast<String>()},
    );
  }

  /// Docker is removing it, or tried to: it cannot be used any more.
  bool get leaving => status == 'removing' || status == 'dead';

  bool get up => const {'running', 'restarting', 'paused'}.contains(status);
}

/// Older versions of Docker call no policy "".
String policyName(Map<dynamic, dynamic>? policy) =>
    switch (policy?['Name']) { final String name when name.isNotEmpty => name, _ => 'no' };

/// The new one is called this until it takes the name.
String temporaryName(String name, String oldId) => '$name-new-${shortId(oldId)}';

/// The old one is called this until it is removed.
String retiredName(String name, String oldId) => '$name-old-${shortId(oldId)}';

class UpdateSituation {
  final ContainerFacts? old, fresh;
  final String wantedName, oldId;

  /// Whether the old one ran when the update began.
  final bool oldRan;

  /// The name of the restart policy the container had, and is to have.
  final String policy;
  const UpdateSituation({
    required this.old,
    required this.fresh,
    required this.wantedName,
    required this.oldId,
    required this.oldRan,
    this.policy = 'no',
  });
}

enum UpdateStep { create, connect, compare, calmOld, stopOld, renameOld, renameNew, policyNew, startNew, watch, removeOld, done }

/// The new one goes last: its labels are what tells another phone, or this
/// app after a crash, that there is something left to do.
enum UndoStep { stopNew, calmNew, renameNew, renameOld, startOld, restorePolicy, removeNew, done }

/// Both have the names they had before the switch, whether the old one runs
/// or not: the machine can have been started again since.
bool isUntouched(UpdateSituation s) => s.old?.name == s.wantedName && s.fresh?.name != s.wantedName;

/// [connected]: the new one is attached to all the networks it needs.
/// [compared]: it was found to have the settings of the old one.
/// [started]: it was started since the update began or went on.
/// [kept]: it was watched long enough, or the user wants to keep it.
UpdateStep nextStep(UpdateSituation s, {required bool connected, required bool compared, required bool started, required bool kept}) {
  final old = s.old?.leaving == true ? null : s.old, fresh = s.fresh;
  if (fresh == null) return UpdateStep.create;
  if (old != null) {
    if (isUntouched(s)) {
      if (!connected) return UpdateStep.connect;
      if (!compared) return UpdateStep.compare;
    }
    // With these Docker starts it again after a restart of the machine, though
    // it was stopped, and both would run on the same data.
    if (const {'always', 'on-failure'}.contains(old.policy)) return UpdateStep.calmOld;
    // Also when it runs again because Docker itself was restarted.
    if (old.up) return UpdateStep.stopOld;
    if (old.name == s.wantedName) return UpdateStep.renameOld;
  }
  if (fresh.name != s.wantedName) return UpdateStep.renameNew;
  if (fresh.policy != s.policy) return UpdateStep.policyNew;
  if (s.oldRan) {
    if (!fresh.up && !started) return UpdateStep.startNew;
    // Whatever was found or wished before: with the new one down, the old one
    // is the only way back.
    if (old != null && (!kept || !fresh.up)) return UpdateStep.watch;
  }
  // Docker is at it already, unless it gave up half way.
  return s.old == null || s.old!.status == 'removing' ? UpdateStep.done : UpdateStep.removeOld;
}

/// [startedOld]: once is enough, whatever becomes of it. [policyTried]: the
/// old one has its restart policy back, or Docker refused.
UndoStep nextUndo(UpdateSituation s, {bool startedOld = false, bool policyTried = false}) {
  final fresh = s.fresh;
  if (fresh != null && fresh.up) return UndoStep.stopNew;
  if (fresh != null && fresh.policy != 'no') return UndoStep.calmNew;
  if (s.old!.name != s.wantedName) {
    return fresh != null && fresh.name == s.wantedName ? UndoStep.renameNew : UndoStep.renameOld;
  }
  if (s.oldRan && !s.old!.up && !startedOld) return UndoStep.startOld;
  if (fresh != null && s.old!.policy != s.policy && !policyTried) return UndoStep.restorePolicy;
  return fresh == null ? UndoStep.done : UndoStep.removeNew;
}

/// Why neither may go on: the containers are not as an update leaves them,
/// so somebody else had a hand in it. Null when all is well.
String? conflictOf(UpdateSituation s, {required bool undoing}) {
  final old = s.old, fresh = s.fresh;
  if (undoing && (old == null || old.leaving)) return 'The old container is gone, there is nothing to go back to.';
  if (old == null && fresh == null) return 'Neither the old nor the new container is there any more.';
  if (old != null && old.name != s.wantedName && old.name != retiredName(s.wantedName, s.oldId)) {
    return 'Somebody renamed the old container, to ${old.name}.';
  }
  if (fresh != null && fresh.name != s.wantedName && fresh.name != temporaryName(s.wantedName, s.oldId)) {
    return 'Somebody renamed the new container, to ${fresh.name}.';
  }
  if (undoing) return null;
  if (fresh == null && (old!.name != s.wantedName || s.oldRan && !old.up)) return 'The new container is gone.';
  if (!s.oldRan && old != null && old.up) return 'Somebody started the old container meanwhile.';
  return null;
}

sealed class Verdict {}

class Passed extends Verdict {}

class Failed extends Verdict {
  final String reason;
  Failed(this.reason);
}

/// What to say of a container that ought to run. Null when it does. Docker
/// counts restarts until somebody starts the container by hand, so an old
/// count says nothing unless it was [justStarted].
String? troubleOf(ContainerFacts c, {required bool justStarted}) {
  if (c.status == 'restarting' || justStarted && c.restarts > 0) {
    return 'It ends and is restarted again and again (code ${c.exitCode}).';
  }
  return c.up ? null : 'It ended with code ${c.exitCode}.';
}

/// Whether the new container [c], watched for [time], does what it should.
/// Null: not known yet.
Verdict? verdictOf(ContainerFacts c, Duration time) {
  if (c.restarts > 0 || c.status == 'restarting') return Failed('It ends and is restarted again and again (code ${c.exitCode}).');
  if (c.status != 'running') return Failed('It ended with code ${c.exitCode}.');
  return switch (c.health) {
    'healthy' => Passed(),
    'unhealthy' => Failed('Its health check says unhealthy.'),
    null => time >= const Duration(seconds: 10) ? Passed() : null,
    // Still starting. Some take very long, to change a database for example:
    // stopping them in the middle is worse than waiting for the user.
    _ => null,
  };
}
