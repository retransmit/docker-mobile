import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models/docker_container.dart';
import 'container_actions.dart';
import 'container_view.dart';
import 'providers.dart';

enum StackAction {
  start('Start', 'Starting...', 'started'),
  stop('Stop', 'Stopping...', 'stopped'),
  restart('Restart', 'Restarting...', 'restarted');

  final String verb, doing, done;
  const StackAction(this.verb, this.doing, this.done);
}

/// Those of [stack] that [action] would change. The agent is never stopped or
/// restarted along with others: that would cut the app's own connection.
List<DockerContainer> stackTargets(List<DockerContainer> stack, StackAction action) => [
      for (final c in stack)
        if (switch (action) {
          StackAction.start => !isRunning(c),
          StackAction.stop => isRunning(c) && !looksLikeAgent(c.image, c.labels),
          StackAction.restart => isRunning(c) && c.state != 'paused' && !looksLikeAgent(c.image, c.labels),
        })
          c,
    ];

/// The containers in the order to act on, those of one inner list together:
/// what others depend on is started first and stopped last. A restart goes in
/// the order of a start: a container in the network of another one has to
/// come after it.
List<List<DockerContainer>> stackSteps(List<DockerContainer> stack, StackAction action) {
  if (stack.isEmpty) return const [];
  String serviceOf(DockerContainer c) => c.labels['com.docker.compose.service'] ?? '';
  final needs = <String, Set<String>>{};
  for (final c in stack) {
    (needs[serviceOf(c)] ??= {}).addAll([
      // "db:service_started:false,cache:service_healthy:true"
      for (final part in (c.labels['com.docker.compose.depends_on'] ?? '').split(',')) part.split(':').first.trim(),
      for (final other in stack)
        if (c.networkNames.contains('container:${other.id}') || c.networkNames.contains('container:${other.name}'))
          serviceOf(other),
    ]);
  }
  final steps = <List<DockerContainer>>[];
  final placed = <String>{};
  while (placed.length < needs.length) {
    final next = [
      for (final MapEntry(key: service, value: of) in needs.entries)
        if (!placed.contains(service) && !of.any((n) => n != service && needs.containsKey(n) && !placed.contains(n))) service,
    ];
    if (next.isEmpty) return [stack]; // they go in a circle
    steps.add([for (final c in stack) if (next.contains(serviceOf(c))) c]);
    placed.addAll(next);
  }
  return action == StackAction.stop ? steps.reversed.toList() : steps;
}

class StackResult {
  final int done;

  /// Name to what went wrong.
  final Map<String, String> failed;

  /// Left alone because they are paused.
  final List<String> paused;
  const StackResult({required this.done, this.failed = const {}, this.paused = const []});

  String message(String stack, StackAction action) => '$stack: ${[
        if (done > 0) '$done ${action.done}',
        for (final MapEntry(key: name, value: why) in failed.entries) '$name failed: $why',
        for (final name in paused) '$name is paused',
      ].join(', ')}';
}

/// Runs [action] on every container of [stack] it is for, at most five at a
/// time. One that fails does not keep the others from it.
Future<StackResult> runStackAction(ProviderContainer container, List<DockerContainer> stack, StackAction action) async {
  // What is left belongs to this daemon, not to the next one.
  final scope = container.read(connectionScopeProvider);
  final failed = <String, String>{};
  var done = 0;
  Future<void> one(DockerContainer c) async {
    try {
      await container.read(containerActionsProvider.notifier).run(c.id, action.doing, () async {
        final client = container.read(dockerClientProvider);
        if (client == null || container.read(connectionScopeProvider) != scope) throw StateError('the connection has ended');
        await switch (action) {
          StackAction.start => client.startContainer(c.id),
          StackAction.stop => client.stopContainer(c.id),
          StackAction.restart => client.restartContainer(c.id),
        };
        await refreshContainer(container, c.id);
      });
      done++;
    } catch (e) {
      failed[c.name] = e is StateError ? e.message : '$e';
    }
  }

  for (final step in stackSteps(stackTargets(stack, action), action)) {
    final waiting = step.iterator;
    Future<void> worker() async {
      while (waiting.moveNext()) {
        await one(waiting.current);
      }
    }

    await Future.wait([for (var i = 0; i < 5; i++) worker()]);
  }
  return StackResult(
    done: done,
    failed: failed,
    paused: [if (action == StackAction.start) for (final c in stack) if (c.state == 'paused') c.name],
  );
}
