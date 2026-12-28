import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/docker_api_client.dart';
import '../api/models/docker_container.dart';
import '../compose/compose_file.dart' show Dependency;
import '../compose/stack_plan.dart';
import 'container_view.dart';
import 'image_download.dart';
import 'providers.dart';

/// On everything a run makes, with an id of that run: it tells its own things
/// from others of the same name, also when an answer was lost.
const kRunLabel = 'dev.retransmit.docker-mobile.run';

enum ComposePhase {
  making,

  /// It stopped; the reason says why. What was made is still there.
  failed,
  removing,
  removed,
  done,

  /// The connection ended for good.
  interrupted,
}

class ComposeRun {
  final StackPlan plan;
  final ComposePhase phase;

  /// What is being done: "Downloading nginx...".
  final String step;

  /// Of the download, 0 to 1; null while it is not known.
  final double? progress;

  /// The services that were started.
  final Set<String> started;

  /// Why it stopped; at the end, what is wrong with a container.
  final String? reason;

  /// Volumes that this run made and that stay.
  final List<String> volumesLeft;

  /// It was the removing that stopped: only that can go on.
  final bool removal;
  const ComposeRun({
    required this.plan,
    required this.phase,
    this.step = '',
    this.progress,
    this.started = const {},
    this.reason,
    this.volumesLeft = const [],
    this.removal = false,
  });

  bool get busy => phase == ComposePhase.making || phase == ComposePhase.removing;
}

class _Stop implements Exception {
  final String reason;
  _Stop(this.reason);
}

/// The connection ended, or the user is on another server.
class _Gone implements Exception {}

/// Makes what a [StackPlan] says. It belongs to the connection, not to the
/// page that shows it. It looks at the server before every step, so it can go
/// on after a lost connection or a failure without making anything twice.
class ComposeNotifier extends StateNotifier<ComposeRun?> {
  /// Waits until the daemon can be reached; null when the connection ended.
  final Future<DockerApiClient?> Function() _connected;
  final Future<void> Function(Duration) _pause;
  final void Function() _changed;

  ComposeNotifier({
    required this._connected,
    Future<void> Function(Duration)? pause,
    void Function()? changed,
  })  : _pause = pause ?? Future<void>.delayed,
        _changed = changed ?? (() {}),
        super(null);

  String _run = '';
  String _step = '';
  Completer<void> _stop = Completer<void>();
  final _downloaded = <String>{};
  bool _removing = false;
  final _started = <String>{};

  void _show(ComposePhase phase, {String step = '', double? progress, String? reason, List<String> volumesLeft = const []}) {
    if (!mounted) return;
    _step = step;
    state = ComposeRun(
        plan: state!.plan, phase: phase, step: step, progress: progress, started: {..._started}, reason: reason, volumesLeft: volumesLeft, removal: _removing);
  }

  Future<void> start(StackPlan plan) async {
    if (state?.busy ?? false) return;
    final random = Random.secure();
    _run = [for (var i = 0; i < 16; i++) random.nextInt(16).toRadixString(16)].join();
    _started.clear();
    _removing = false;
    state = ComposeRun(plan: plan, phase: ComposePhase.making);
    await _make();
  }

  /// Goes on with what is missing, or with the removing.
  Future<void> tryAgain() async {
    if (state?.phase != ComposePhase.failed) return;
    await (_removing ? removeMade() : _make());
  }

  /// Ends the work after the present step.
  void stop() {
    if (!_stop.isCompleted) _stop.complete();
  }

  /// Forgets a run that is over.
  void clear() {
    if (!(state?.busy ?? false)) state = null;
  }

  Future<void> _make() async {
    _stop = Completer<void>();
    _waitingFor = null;
    // An image can be gone again since.
    _downloaded.clear();
    _show(ComposePhase.making, step: 'Looking at the server...');
    try {
      final reason = await _untilNothingIsLeft(_nextStep);
      _show(ComposePhase.done, reason: reason);
    } on _Stop catch (e) {
      _show(ComposePhase.failed, reason: e.reason);
    } on _Gone {
      _show(ComposePhase.interrupted);
    } finally {
      _changed();
    }
  }

  /// Removes the containers and networks this run made. Volumes stay.
  Future<void> removeMade() async {
    if (state?.phase != ComposePhase.failed) return;
    _stop = Completer<void>();
    _removing = true;
    _show(ComposePhase.removing, step: 'Removing...');
    var left = const <String>[];
    try {
      await _untilNothingIsLeft((client) async {
        final containers = (await client.listContainers()).where(_isMine).toList();
        if (containers.isNotEmpty) {
          _show(ComposePhase.removing, step: 'Removing ${containers.last.name}...');
          // By its id, and never with its volumes.
          await _orGone(client.removeContainer(containers.last.id, force: true, removeVolumes: false));
          return ('remove ${containers.last.id}', null);
        }
        final networks = (await client.listNetworks()).where((n) => n.labels[kRunLabel] == _run).toList();
        if (networks.isNotEmpty) {
          _show(ComposePhase.removing, step: 'Removing ${networks.last.name}...');
          await _orGone(client.removeNetwork(networks.last.id));
          return ('remove ${networks.last.id}', null);
        }
        left = [for (final v in await client.listVolumes()) if (v.labels[kRunLabel] == _run) v.name];
        return (null, null);
      });
      _started.clear();
      _show(ComposePhase.removed, volumesLeft: left);
    } on _Stop catch (e) {
      _show(ComposePhase.failed, reason: e.reason);
    } on _Gone {
      _show(ComposePhase.interrupted);
    } finally {
      _changed();
    }
  }

  /// Somebody else removing it first is as good, and one that Docker is still
  /// removing only needs a moment.
  Future<void> _orGone(Future<void> removal) async {
    try {
      await removal;
    } on DockerError catch (e) {
      if (e.statusCode == 409 && e.message.contains('already in progress')) return _pause(const Duration(seconds: 1));
      if (e.statusCode != 404) rethrow;
    }
  }

  bool _isMine(DockerContainer c) => c.labels[kRunLabel] == _run;

  /// The agent and proxies say 502 to 504 when Docker itself does not answer.
  static bool _isLost(DockerError e) => e.statusCode == null || const {502, 503, 504}.contains(e.statusCode);

  /// Runs [next] until it has nothing left to do, over lost connections.
  /// It names the step it did, or null at the end, then with a last word.
  Future<String?> _untilNothingIsLeft(Future<(String?, String?)> Function(DockerApiClient client) next) async {
    var lost = 0;
    String? repeated;
    var repeats = 0;
    while (true) {
      if (_stop.isCompleted) throw _Stop('You stopped it.');
      final client = await Future.any([_connected(), _stop.future.then((_) => throw _Stop('You stopped it.'))]);
      if (client == null || !mounted) throw _Gone();
      try {
        final (step, word) = await next(client);
        if (step == null) return word;
        lost = 0;
        repeats = step == repeated && step != 'wait' ? repeats + 1 : 0;
        repeated = step;
        // Docker says yes and does nothing.
        if (repeats > 8) throw _Stop('Docker accepts the step but it has no effect. $_step'.trim());
      } on _Stop {
        rethrow;
      } catch (error) {
        // An answer that is no answer of Docker, such as a page of a proxy, counts as lost.
        final e = DockerError.wrap(error);
        if (!_isLost(e)) throw _Stop('$_step\n$e'.trim());
        if (++lost > 20) throw _Stop('Docker does not answer: $e');
        await _pause(const Duration(seconds: 1));
      }
    }
  }

  Future<(String?, String?)> _nextStep(DockerApiClient client) async {
    final plan = state!.plan;
    void say(String step, [double? progress]) => _show(ComposePhase.making, step: step, progress: progress);

    final containers = await client.listContainers();
    if (containers.any((c) => c.stack == plan.name && !_isMine(c))) {
      throw _Stop('There is a stack "${plan.name}" on the server now that was made by someone else.');
    }
    for (final s in plan.services) {
      final other = containers.where((c) => c.names.contains('/${s.containerName}')).firstOrNull;
      if (other != null && !_isMine(other)) throw _Stop('There is a container "${s.containerName}" on the server now that was made by someone else.');
    }

    DockerContainer? of(String service) => containers.where((c) => _isMine(c) && c.labels['com.docker.compose.service'] == service).firstOrNull;

    // Images first: that takes longest, and nothing is made if one fails.
    if (plan.services.any((s) => of(s.service.name) == null)) {
      final look = ServerLook(images: await client.listImages());
      for (final s in plan.services) {
        final ref = s.service.image;
        if (of(s.service.name) != null || _downloaded.contains(ref) || look.hasImage(ref)) continue;
        say('Downloading $ref...');
        final (error, lost) =
            await downloadImage(client, ref, cancel: _stop.future, progress: (part) => say('Downloading $ref...', part));
        if (_stop.isCompleted) return ('stopped', null);
        if (lost) throw DockerError(DockerErrorKind.network, error!);
        if (error != null) throw _Stop('$ref could not be downloaded: $error');
        _downloaded.add(ref);
        return ('download $ref', null);
      }
    }

    if (plan.networks.isNotEmpty) {
      final networks = await client.listNetworks();
      for (final n in plan.networks) {
        final there = networks.where((o) => o.name == n.name).firstOrNull;
        if (n.there) {
          if (there == null) throw _Stop('The network "${n.name}" is no longer on the server.');
        } else if (there == null) {
          say('Making the network ${n.name}...');
          await client.createNetworkRaw({..._marked(n.body), 'CheckDuplicate': true});
          return ('network ${n.name}', null);
        } else if (there.labels[kRunLabel] != _run) {
          throw _Stop('There is a network "${n.name}" on the server now that was made by someone else.');
        }
      }
    }
    if (plan.volumes.isNotEmpty) {
      final volumes = await client.listVolumes();
      for (final v in plan.volumes) {
        final there = volumes.where((o) => o.name == v.name).firstOrNull;
        if (v.there) {
          if (there == null) throw _Stop('The volume "${v.name}" is no longer on the server.');
        } else if (there == null) {
          say('Making the volume ${v.name}...');
          await client.createVolumeRaw(_marked(v.body));
          return ('volume ${v.name}', null);
        } else if (there.labels[kRunLabel] != _run) {
          throw _Stop('There is a volume "${v.name}" on the server now that was made by someone else.');
        }
      }
    }

    for (final s in plan.services) {
      final name = s.service.name;
      final c = of(name);
      if (c == null) {
        if (_started.contains(name)) throw _Stop('The container ${s.containerName} is gone.');
        for (final MapEntry(key: other, value: d) in s.service.dependsOn.entries) {
          await _waitFor(other, d, () => of(other));
          if (_mustLookAgain) return ('wait', null);
        }
        say('Making ${s.containerName}...');
        await client.createContainerRaw(_marked(_withIds(s.body, (service) => of(service)?.id)), name: s.containerName);
        return ('create $name', null);
      }
      // It ran already, also if the answer to its start was lost.
      if (c.state != 'created') {
        _started.add(name);
        continue;
      }
      for (final MapEntry(key: network, value: endpoint) in s.moreNetworks.entries) {
        if (c.networkNames.contains(network)) continue;
        say('Connecting ${s.containerName} to $network...');
        await client.connectNetwork(network, c.id, endpoint);
        return ('connect $name $network', null);
      }
      say('Starting ${s.containerName}...');
      await client.startContainer(c.id);
      return ('start $name', null);
    }

    // A container that ends right away was still made as the file says.
    say('Checking that everything runs...');
    await _pause(const Duration(seconds: 4));
    final after = (await client.listContainers()).where((c) => _isMine(c) && isProblem(c)).toList();
    return (
      null,
      after.isEmpty ? null : [for (final c in after) '${c.name} does not run as it should: ${c.status}. Its logs say more.'].join('\n'),
    );
  }

  bool _mustLookAgain = false;
  String? _waitingFor;
  var _waited = Duration.zero;

  /// Checks once whether [other] is as [d] wants it, and waits a second if not.
  Future<void> _waitFor(String other, Dependency d, DockerContainer? Function() look) async {
    _mustLookAgain = false;
    if (d.condition == 'service_started') return;
    final c = look();
    if (c == null) return;
    if (_waitingFor != other) _waited = Duration.zero;
    _waitingFor = other;
    void fail(String why) {
      if (d.required) throw _Stop('${c.name} $why, and other services wait for it. Its logs may say more.');
    }

    final ended = !isRunning(c);
    if (d.condition == 'service_completed_successfully') {
      if (ended) return c.exitCode == 0 ? null : fail('ended with an error');
    } else {
      if (ended) return fail('has stopped');
      switch (c.health) {
        case ContainerHealth.healthy:
          return;
        case ContainerHealth.unhealthy:
          return fail('is unhealthy');
        case ContainerHealth.none:
          return fail('has no health check');
        case ContainerHealth.starting:
          if (_waited >= const Duration(minutes: 2)) return fail('is not healthy after two minutes');
      }
    }
    _show(ComposePhase.making, step: d.condition == 'service_healthy' ? 'Waiting until ${c.name} is healthy...' : 'Waiting until ${c.name} has finished...');
    await Future.any([_pause(const Duration(seconds: 1)), _stop.future]);
    _waited += const Duration(seconds: 1);
    _mustLookAgain = true;
  }

  Map<String, dynamic> _marked(Map<String, dynamic> body) => {
        ...body,
        'Labels': {...?body['Labels'] as Map?, kRunLabel: _run},
      };

  /// Puts the ids of containers in for `service:NAME`.
  static Map<String, dynamic> _withIds(Map<String, dynamic> body, String? Function(String service) idOf) {
    final host = {...body['HostConfig'] as Map<String, dynamic>};
    for (final mode in const ['NetworkMode', 'PidMode', 'IpcMode']) {
      final value = host[mode];
      if (value is! String || !value.startsWith('service:')) continue;
      host[mode] = 'container:${idOf(value.substring(8)) ?? (throw _Stop('The container of "${value.substring(8)}" is gone.'))}';
    }
    return {...body, 'HostConfig': host};
  }
}

/// The making of a stack on this connection, if there is one.
final composeProvider = StateNotifierProvider<ComposeNotifier, ComposeRun?>((ref) {
  final scope = ref.watch(connectionScopeProvider);
  final container = ref.container;
  return ComposeNotifier(
    connected: () => connectedClient(container, scope),
    changed: () {
      for (final p in [containersProvider, imagesProvider, networksProvider, volumesProvider]) {
        container.invalidate(p);
      }
    },
  );
});
