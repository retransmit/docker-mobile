import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/ansi.dart';
import '../api/api_version.dart';
import '../api/docker_api_client.dart';
import '../api/models/docker_container.dart';
import '../api/models/pull_event.dart';
import '../update/recreate.dart';
import '../update/update_steps.dart';
import 'container_actions.dart';
import 'providers.dart';
import 'update_check.dart';

export '../update/update_steps.dart' show UpdateStep;

enum UpdatePhase {
  /// Asking the registry; nothing is changed.
  looking,

  /// It cannot be updated here; the reason says why.
  refused,

  /// The answer is there and waits for the user.
  ready,
  downloading,

  /// The steps of the switch, see [UpdateRun.step].
  working,
  undoing,
  done,

  /// The old container is back.
  undone,

  /// It ended badly; the reason says what is there.
  failed,

  /// The connection ended for good. The container list shows the rest.
  interrupted,
}

class UpdateRun {
  final String oldId, name, image;
  final UpdatePhase phase;
  final UpdateState? check;
  final UpdateStep? step;

  /// Of the download, 0 to 1; null while it is not known.
  final double? progress;

  /// How long the new one has been watched.
  final Duration watched;

  /// Why it was refused, undone or failed; after an update what is left over.
  final String? reason;

  /// What is wrong with the old container after going back to it.
  final String? oldTrouble;

  /// The last lines the new one wrote, when it was not kept.
  final List<String> log;

  /// The image that may be removed now.
  final String? oldImage;
  const UpdateRun({
    required this.oldId,
    required this.name,
    this.image = '',
    required this.phase,
    this.check,
    this.step,
    this.progress,
    this.watched = Duration.zero,
    this.reason,
    this.oldTrouble,
    this.log = const [],
    this.oldImage,
  });

  UpdateRun to(UpdatePhase phase,
          {String? name,
          String? image,
          UpdateState? check,
          UpdateStep? step,
          double? progress,
          Duration watched = Duration.zero,
          String? reason,
          String? oldTrouble,
          List<String>? log,
          String? oldImage}) =>
      UpdateRun(
        oldId: oldId,
        name: name ?? this.name,
        image: image ?? this.image,
        phase: phase,
        check: check ?? this.check,
        step: step,
        progress: progress,
        watched: watched,
        reason: reason,
        oldTrouble: oldTrouble,
        log: log ?? this.log,
        oldImage: oldImage,
      );

  /// It has been starting for so long that the user should decide.
  bool get slow => watched >= const Duration(minutes: 2);

  /// From the switch on, the app should stay open.
  bool get switching => phase == UpdatePhase.working || phase == UpdatePhase.undoing;
}

/// The download was stopped by the user.
class _Cancelled implements Exception {}

/// Docker accepted a step several times and nothing changed.
class _NoEffect implements Exception {}

/// Something that is no answer of Docker and ends the update.
class _Stop implements Exception {
  final String reason;
  _Stop(this.reason);
}

/// Updates one container at a time. It belongs to the connection, not to the
/// page that shows it, and goes on after a reconnect by looking at what is
/// there and taking the next step.
class UpdateNotifier extends StateNotifier<UpdateRun?> {
  final DockerApiClient? Function() _client;

  /// Waits until the daemon can be reached; null when the connection ended.
  final Future<DockerApiClient?> Function() _connected;
  final bool Function() _manyEndpoints;
  final Future<void> Function(Duration) _pause;

  /// Wraps the time in which containers are changed, for the container list.
  final Future<void> Function(String id, Future<void> Function() work) _during;
  final void Function() _changed;
  final void Function(String id) _updated;

  UpdateNotifier({
    required this._client,
    required this._connected,
    required this._manyEndpoints,
    Future<void> Function(Duration)? pause,
    Future<void> Function(String id, Future<void> Function() work)? during,
    void Function()? changed,
    void Function(String id)? updated,
  })  : _pause = pause ?? Future<void>.delayed,
        _during = during ?? ((_, work) => work()),
        _changed = changed ?? (() {}),
        _updated = updated ?? ((_) {}),
        super(null);

  bool _busy = false;
  bool _keep = false;
  bool _back = false;
  Completer<void>? _cancel;

  /// Containers are being changed or an image is downloaded.
  bool get busy => _busy;

  void _show(UpdateRun run) {
    if (mounted) state = run;
  }

  /// Looks whether there is a newer image for container [id]. Changes nothing.
  Future<void> look(String id, String name) async {
    if (_busy) return;
    var run = UpdateRun(oldId: id, name: name, phase: UpdatePhase.looking);
    _show(run);
    bool stale() => _busy || !identical(state, run);
    try {
      final client = _client();
      if (client == null) throw const DockerError(DockerErrorKind.unknown, 'Not connected');
      final raw = await client.inspectContainerRaw(id);
      final all = await client.listContainers();
      if (!mounted || stale()) return;
      // The list it was opened from can be older than a new name.
      _show(run = run.to(UpdatePhase.looking, name: nameOf(raw)));
      final image = (raw['Config'] as Map)['Image'] as String? ?? '';
      final why = whyNotUpdatable(raw, all);
      if (why != null) return _show(run.to(UpdatePhase.refused, image: image, reason: why));
      final check = await checkImage(client, ref: image, imageId: raw['Image'] as String);
      if (!mounted || stale()) return;
      _show(run.to(UpdatePhase.ready, image: image, check: check));
    } on DockerError catch (e) {
      if (mounted && !stale()) _show(run.to(UpdatePhase.refused, reason: '$e'));
    }
  }

  /// Downloads the image and puts a new container in the place of the old one.
  Future<void> start() async {
    final run = state;
    if (_busy || run == null || run.phase != UpdatePhase.ready) return;
    final check = run.check;
    if (check is UpToDate || check is CannotCheck && !check.canPull) return;
    _busy = true;
    try {
      if (!(check is UpdateAvailable && check.downloaded)) await _download(run);
      await _during(run.oldId, () => _switch(run, begun: false, undo: false));
    } on _Cancelled {
      _show(run);
    } on _Stop catch (e) {
      _show(run.to(UpdatePhase.failed, reason: e.reason));
    } finally {
      _busy = false;
      if (mounted) _changed();
    }
  }

  /// Goes on with an update that was cut off, or takes it back.
  Future<void> resume({required String oldId, required String name, required bool undo}) async {
    if (_busy) return;
    _busy = true;
    final run = UpdateRun(oldId: oldId, name: name, phase: undo ? UpdatePhase.undoing : UpdatePhase.working);
    _show(run);
    try {
      await _during(oldId, () => _switch(run, begun: true, undo: undo));
    } finally {
      _busy = false;
      if (mounted) _changed();
    }
  }

  void cancelDownload() {
    if (_cancel?.isCompleted == false) _cancel!.complete();
  }

  /// Ends the watching: the new container is kept as it is.
  void keepNow() => _keep = true;

  /// Ends the watching: the old container comes back.
  void goBack() => _back = true;

  Future<void> _download(UpdateRun run) async {
    final client = _client();
    if (client == null) throw _Stop('Not connected');
    final cancel = _cancel = Completer<void>();
    _show(run.to(UpdatePhase.downloading));
    final ref = withTag(run.image);
    final colon = ref.lastIndexOf(':');
    final layers = <String, (int, int)>{};
    String? error;
    final done = Completer<void>();
    final sub = client.pullImage(ref.substring(0, colon), tag: ref.substring(colon + 1)).listen(
      (PullEvent e) {
        error = e.error ?? error;
        if (e.id != null && e.total != null && e.total! > 0) layers[e.id!] = (e.current ?? 0, e.total!);
        if (layers.isEmpty || cancel.isCompleted) return;
        final (now, all) = layers.values.reduce((a, b) => (a.$1 + b.$1, a.$2 + b.$2));
        _show(run.to(UpdatePhase.downloading, progress: (now / all).clamp(0, 1).toDouble()));
      },
      onError: (Object e) {
        error = '$e';
        if (!done.isCompleted) done.complete();
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );
    await Future.any([done.future, cancel.future]);
    unawaited(sub.cancel());
    if (cancel.isCompleted) throw _Cancelled();
    if (error != null) throw _Stop('The download failed: $error\n\nNothing was changed.');
    try {
      final now = await client.inspectImageRaw(ref);
      final container = await client.inspectContainerRaw(run.oldId);
      if (now['Id'] == container['Image']) {
        throw _Stop('The download brought the same image the container runs already.\n\nNothing was changed.');
      }
    } on DockerError catch (e) {
      throw _Stop('$e\n\nNothing was changed.');
    }
  }

  /// No answer of Docker: the connection, or the way to it, is gone. The
  /// agent and proxies say 502 to 504 when Docker itself does not answer.
  static bool _isLost(DockerError e) => e.statusCode == null || const {502, 503, 504}.contains(e.statusCode);

  /// Looks, takes the next step, and looks again, until it is done. [begun]:
  /// the new container has to be there already.
  Future<void> _switch(UpdateRun run, {required bool begun, required bool undo}) async {
    _keep = _back = false;
    var undoing = undo;
    var created = begun;
    var started = false;
    String? reason;
    String? compared; // the id of the new one that was
    String? oldImage;
    var log = const <String>[];
    final notes = <String>[];
    var lost = 0;
    var settled = false; // found good: from here on nothing takes it back
    var startedOld = false;
    var policyTried = false;
    Map<String, dynamic>? policy; // to have in the end; the new one keeps it
    var seenFresh = begun;
    // The step that got no answer last, and how often in a row.
    Object? silent;
    var silences = 0;
    // The step that Docker did last, and how often in a row.
    Object? repeated;
    var repeats = 0;
    var removals = 0;
    UpdateSituation? s;
    while (mounted) {
      final client = await _connected();
      if (!mounted) return;
      if (client == null || lost > 20) return _show(run.to(UpdatePhase.interrupted));
      Object? step;
      try {
        final old = await _raw(client, run.oldId);
        final all = await client.listContainers();
        final fresh = await _freshFor(client, all, run.oldId);
        oldImage = old?['Image'] as String? ?? oldImage;
        final labels = (fresh?['Config'] as Map?)?['Labels'] as Map?;
        s = UpdateSituation(
          old: old == null ? null : ContainerFacts.of(old),
          fresh: fresh == null ? null : ContainerFacts.of(fresh),
          oldId: run.oldId,
          wantedName: labels?[kNameLabel] as String? ?? run.name,
          // Without the new one nothing tells any more; then it had better run.
          oldRan: labels == null
              ? s?.oldRan ?? (begun || ContainerFacts.of(old ?? const {'Id': ''}).up)
              : labels[kWasRunningLabel] == 'true',
          policy: policyName(policy ??= fresh == null ? null : policyIn(fresh)),
        );
        lost = 0;
        if (created || undoing) {
          final conflict =
              fresh == null && seenFresh && !undoing ? 'The new container is gone.' : conflictOf(s, undoing: undoing);
          if (conflict != null) {
            return _show(run.to(UpdatePhase.failed, reason: _withFacts([?reason, conflict].join('\n\n'), s), log: log));
          }
        }
        seenFresh = seenFresh || fresh != null;

        // Every step that is done leads to another one. If not, Docker says yes
        // and does nothing, and it would go on like this for ever.
        void check(Object next) {
          if (next == UpdateStep.watch || next == UpdateStep.removeOld || next == UpdateStep.done) return;
          repeats = next == repeated ? repeats + 1 : 0;
          repeated = next;
          if (repeats > 8) throw _NoEffect();
        }

        if (undoing) {
          final back = step = nextUndo(s, startedOld: startedOld, policyTried: policyTried);
          check(back);
          _show(run.to(UpdatePhase.undoing, reason: reason, log: log));
          switch (back) {
            case UndoStep.stopNew:
              await client.stopContainer(s.fresh!.id);
            case UndoStep.removeNew:
              await client.removeContainer(s.fresh!.id, removeVolumes: false);
            case UndoStep.renameNew:
              await client.renameContainer(s.fresh!.id, temporaryName(s.wantedName, run.oldId));
            case UndoStep.renameOld:
              await client.renameContainer(run.oldId, s.wantedName);
            case UndoStep.calmNew:
              await client.setRestartPolicy(s.fresh!.id, _never);
            case UndoStep.restorePolicy:
              try {
                await client.setRestartPolicy(run.oldId, policy!);
              } on DockerError catch (e) {
                if (_isLost(e)) rethrow;
                // It runs, which matters more.
                notes.add('Its restart policy is now "${s.old!.policy}" and could not be set back to "${s.policy}": $e');
              }
              policyTried = true;
            case UndoStep.startOld:
              await client.startContainer(run.oldId);
              startedOld = true;
            case UndoStep.done:
              final trouble = s.oldRan ? await _troubleOf(client, run.oldId, justStarted: startedOld) : null;
              if (begun && policy == null) {
                notes.add('Its restart policy is "${s.old!.policy}". Check that this is what you want.');
              }
              return _show(run.to(UpdatePhase.undone, reason: _joined([?reason, ...notes]), oldTrouble: trouble, log: log));
          }
          continue;
        }

        // Needed before the switch only, when the old one is as it was.
        NewContainer? wanted;
        Map<String, dynamic>? image;
        Future<NewContainer> request() async {
          image ??= await client.inspectImageRaw(old!['Image'] as String);
          return wanted ??=
              newContainerFor(old!, image!, manyEndpoints: _manyEndpoints(), noMac: await _withoutMac(client));
        }

        final missing = fresh != null && isUntouched(s) && !s.old!.leaving && compared != s.fresh!.id
            ? (await request()).connect.keys.where((n) => !s!.fresh!.networks.contains(n)).toList()
            : const <String>[];
        final next = step = nextStep(s, connected: missing.isEmpty, compared: compared == s.fresh?.id, started: started, kept: _keep);
        check(next);
        if (next != UpdateStep.watch) _show(run.to(UpdatePhase.working, step: next));
        switch (next) {
          case UpdateStep.create:
            final body = (await request()).body;
            created = true;
            await client.createContainerRaw(body, name: temporaryName(s.wantedName, run.oldId));
          case UpdateStep.connect:
            for (final network in missing) {
              await client.connectNetwork(network, s.fresh!.id, wanted!.connect[network]!);
            }
          case UpdateStep.compare:
            final sent = (await request()).body;
            final newImage = await client.inspectImageRaw(fresh!['Image'] as String);
            final found = differences(before: old!, after: fresh, sent: sent, newImage: newImage);
            if (found.isNotEmpty) {
              throw _Stop('The new container would not have the same settings:\n${found.join('\n')}');
            }
            compared = s.fresh!.id;
          case UpdateStep.calmOld:
            // Stopped by hand, it stays down with "unless-stopped", and nearly
            // nothing is lost should it have to keep that.
            await client.setRestartPolicy(run.oldId, s.old!.up ? _unlessStopped : _never);
          case UpdateStep.policyNew:
            await client.setRestartPolicy(s.fresh!.id, policy!);
          case UpdateStep.stopOld:
            await client.stopContainer(run.oldId);
          case UpdateStep.renameOld:
            await client.renameContainer(run.oldId, retiredName(s.wantedName, run.oldId));
          case UpdateStep.renameNew:
            await client.renameContainer(s.fresh!.id, s.wantedName);
          case UpdateStep.startNew:
            await client.startContainer(s.fresh!.id);
            started = true;
          case UpdateStep.watch:
            final failed = await _watch(client, run, s.fresh!.id);
            if (failed == null) {
              _keep = true;
            } else {
              throw _Stop(failed);
            }
          case UpdateStep.removeOld:
            settled = true;
            if (++removals > 30) return _finish(run, all, null, s, _leftOver(s.old!, 'Docker is still at it'));
            await client.removeContainer(run.oldId, removeVolumes: false);
          case UpdateStep.done:
            settled = true;
            // Docker can take its time to remove it; what is left is told.
            if (s.old != null && ++removals <= 30) {
              await _pause(const Duration(seconds: 1));
              continue;
            }
            return _finish(run, all, oldImage, s, s.old == null ? null : _leftOver(s.old!, 'Docker is still at it'));
        }
      } on DockerError catch (e) {
        if (_isLost(e)) {
          lost++;
          // A look that fails says nothing about the step before it. Watching
          // is no step: it may be cut off as often as it likes.
          if (step != null) {
            silences = step == silent && step != UpdateStep.watch ? silences + 1 : 0;
            silent = step;
          }
          // The step may have been done all the same, so look first. But one
          // that is never answered must not be tried for ever.
          if (silences >= 5) {
            final text = 'Docker did not answer, several times, to one step of ${undoing ? 'going back' : 'the update'}: $e';
            return settled
                ? _finish(run, const [], null, s, s?.old == null ? null : _leftOver(s!.old!, '$e'))
                : _show(run.to(UpdatePhase.failed, reason: _withFacts(text, s), log: log));
          }
          await _pause(const Duration(seconds: 1));
          continue;
        }
        if (settled) {
          // Gone in the meantime, or on its way: look again.
          if ((e.statusCode == 404 || e.statusCode == 409) && ++removals <= 30) {
            await _pause(const Duration(seconds: 1));
            continue;
          }
          final still = await _raw(client, run.oldId).then((r) => r != null, onError: (Object _) => true);
          return _finish(run, const [], null, s, still && s?.old != null ? _leftOver(s!.old!, '$e') : null);
        }
        if (undoing) return _show(run.to(UpdatePhase.failed, reason: _withFacts('Going back failed: $e', s), log: log));
        reason = '$e';
        log = await _lastLines(client, s?.fresh);
        undoing = true;
        settled = false;
      } on _NoEffect {
        return _show(run.to(UpdatePhase.failed,
            reason: _withFacts(_joined([?reason, 'A step had no effect, though Docker accepted it.'])!, s), log: log));
      } on _Stop catch (e) {
        reason = e.reason;
        log = await _lastLines(client, s?.fresh);
        undoing = true;
        settled = false;
      }
    }
  }

  /// [all] are the containers there are, to see who else uses the old image.
  void _finish(UpdateRun run, List<DockerContainer> all, String? oldImage, UpdateSituation? s, String? leftOver) {
    final trouble = s?.oldRan == true && s!.fresh != null ? troubleOf(s.fresh!, justStarted: false) : null;
    final free = all.isNotEmpty && leftOver == null && !all.any((c) => c.imageId == oldImage && c.id != run.oldId);
    _show(run.to(UpdatePhase.done,
        reason: _joined([if (trouble != null) 'But it does not run. $trouble', ?leftOver]), oldImage: free ? oldImage : null));
    if (mounted) _updated(run.oldId);
  }

  static String? _joined(List<String> parts) => parts.isEmpty ? null : parts.join('\n\n');

  static const _never = {'Name': 'no', 'MaximumRetryCount': 0};
  static const _unlessStopped = {'Name': 'unless-stopped', 'MaximumRetryCount': 0};

  static String _leftOver(ContainerFacts old, String why) =>
      'The old container could not be removed and is still there as ${old.name}: $why';

  /// The networks whose driver refuses a MAC address.
  static Future<Set<String>> _withoutMac(DockerApiClient client) async => {
        for (final n in await client.listNetworks())
          if (const {'ipvlan', 'host', 'null'}.contains(n.driver)) n.name,
      };

  /// The old one was started again: does it stay up? Null when it does.
  Future<String?> _troubleOf(DockerApiClient client, String id, {required bool justStarted}) async {
    try {
      for (var i = 0; i < 5 && mounted; i++) {
        final raw = await _raw(client, id);
        final trouble = raw == null ? 'It is gone.' : troubleOf(ContainerFacts.of(raw), justStarted: justStarted);
        if (trouble != null) return trouble;
        await _pause(const Duration(seconds: 1));
      }
    } on DockerError {
      // The list shows how it is.
    }
    return null;
  }

  static String _withFacts(String text, UpdateSituation? s) => [
        text,
        '',
        if (s?.old case final old?) '${old.name}: ${old.status} (the old one)',
        if (s?.fresh case final fresh?) '${fresh.name}: ${fresh.status} (the new one)',
      ].join('\n').trimRight();

  static Future<Map<String, dynamic>?> _raw(DockerApiClient client, String id) async {
    try {
      return await client.inspectContainerRaw(id);
    } on DockerError catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  static Future<Map<String, dynamic>?> _freshFor(DockerApiClient client, List<DockerContainer> all, String oldId) async {
    final found = all.where((c) => c.labels[kReplacesLabel] == oldId).firstOrNull;
    return found == null ? null : _raw(client, found.id);
  }

  /// Null when the new container [id] can be kept, else why not.
  Future<String?> _watch(DockerApiClient client, UpdateRun run, String id) async {
    var time = Duration.zero;
    while (mounted) {
      _show(run.to(UpdatePhase.working, step: UpdateStep.watch, watched: time));
      if (_back) return 'You went back to the old container.';
      final raw = await _raw(client, id);
      if (raw == null) return 'The new container is gone.';
      final facts = ContainerFacts.of(raw);
      // To be kept it has to be there, whatever else is wrong with it.
      if (_keep && facts.up) return null;
      switch (verdictOf(facts, time)) {
        case Passed():
          return null;
        case Failed(:final reason):
          return reason;
        case null:
          await _pause(const Duration(seconds: 1));
          time += const Duration(seconds: 1);
      }
    }
    return null;
  }

  /// What the new container wrote last. Nice to have: a failure is ignored.
  static Future<List<String>> _lastLines(DockerApiClient client, ContainerFacts? fresh) async {
    if (fresh == null || fresh.status == 'created') return const [];
    try {
      final raw = await client.inspectContainer(fresh.id);
      final chunks = await client
          .streamContainerLogs(fresh.id, tty: raw.tty, follow: false, tail: 20)
          .toList()
          .timeout(const Duration(seconds: 10));
      final text = utf8.decode([for (final c in chunks) ...c.bytes], allowMalformed: true).trimRight();
      final parser = AnsiParser();
      return [for (final line in text.split('\n')) if (text.isNotEmpty) parser.line(line).text];
    } catch (_) {
      return const [];
    }
  }
}

/// The update of this connection, if there is one. It outlives its page and
/// a reconnect, and ends with the connection.
final updateProvider = StateNotifierProvider<UpdateNotifier, UpdateRun?>((ref) {
  final scope = ref.watch(connectionScopeProvider);
  final container = ref.container;
  Future<DockerApiClient?> connected() async {
    while (container.read(connectionScopeProvider) == scope && scope != null) {
      final client = container.read(sessionProvider.notifier).client ?? container.read(dockerClientProvider);
      if (container.read(sessionProvider).streamsUsable && client != null) return client;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return null;
  }

  return UpdateNotifier(
    client: () => currentClient(ref),
    connected: connected,
    manyEndpoints: () => compareApiVersions(container.read(sessionProvider).apiVersion ?? '0', '1.44') >= 0,
    during: (id, work) => container.read(containerActionsProvider.notifier).run(id, 'Updating...', work),
    updated: (id) => container.read(updateMarksProvider.notifier).forget(id),
    changed: () {
      container.invalidate(containersProvider);
      container.invalidate(imagesProvider);
    },
  );
});

/// Whether [c] is one of the two containers of the update that runs now.
bool belongsToUpdate(UpdateRun? run, DockerContainer c) =>
    run != null && (c.id == run.oldId || c.labels[kReplacesLabel] == run.oldId);
