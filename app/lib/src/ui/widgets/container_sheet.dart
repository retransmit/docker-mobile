import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/docker_api_client.dart';
import '../../api/models/docker_container.dart';
import '../../state/container_actions.dart';
import '../../state/container_view.dart';
import '../../state/providers.dart';
import '../container_detail_screen.dart';
import '../exec_screen.dart';
import '../logs_screen.dart';
import 'write_gate.dart';

/// Runs [action] on container [id], called [name], and reports how it went at the bottom of
/// the screen. True after a success. [removes] says that there is nothing
/// left to read again afterwards.
Future<bool> runContainerAction(BuildContext context, String id, Future<void> Function() action,
    {required String name, required String doing, required String done, bool removes = false}) async {
  // The screen can be gone by the time the action ends.
  final messenger = ScaffoldMessenger.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  try {
    await container.read(containerActionsProvider.notifier).run(id, doing, () async {
      await action();
      messenger.showSnackBar(SnackBar(content: Text('$name: $done')));
      container.invalidate(containersProvider);
      if (removes) return;
      container.invalidate(containerDetailProvider(id));
      // It stays under way until the screens know the new state; the old one
      // would show again in between.
      try {
        await Future.wait([
          if (container.exists(containersProvider)) container.read(containersProvider.future),
          if (container.exists(containerDetailProvider(id))) container.read(containerDetailProvider(id).future),
        ]).timeout(const Duration(seconds: 5));
      } catch (_) {} // the screens show that themselves
    });
    return true;
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('$name: failed - $e')));
    return false;
  }
}

/// Asks before something that would cut the app's own connection. True at
/// once for any container that is not the agent.
Future<bool> confirmIfAgent(BuildContext context, {required String image, required Map<String, String> labels, required String verb}) async {
  if (!looksLikeAgent(image, labels)) return true;
  final ending = switch (verb) {
    'Restart' => '',
    'Pause' => ' A paused agent can only be unpaused on the server.',
    _ => ' A stopped or removed agent can only be started again on the server.',
  };
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('$verb the agent?'),
      content: Text('This looks like the agent the app is connected through. The app loses its connection.$ending'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(verb)),
      ],
    ),
  );
  return ok ?? false;
}

enum _Choice {
  start('Start', Icons.play_arrow_rounded, changes: true),
  stop('Stop', Icons.stop_rounded, changes: true),
  restart('Restart', Icons.restart_alt, changes: true),
  unpause('Unpause', Icons.play_arrow_rounded, changes: true),
  logs('Logs', Icons.article),
  terminal('Terminal', Icons.terminal, changes: true),
  details('Details', Icons.info_outline);

  final String label;
  final IconData icon;

  /// Not for a phone with read-only access.
  final bool changes;
  const _Choice(this.label, this.icon, {this.changes = false});
}

/// What can be done with [c], from below. It acts on the container it was
/// opened for, however the list moves in the meantime.
Future<void> showContainerSheet(BuildContext context, WidgetRef ref, DockerContainer c) async {
  final doing = ref.read(containerActionsProvider)[c.id]?.last;
  final readOnly = ref.read(readOnlyProvider);
  final choices = [
    if (doing == null)
      ...switch (c.state) {
        'paused' => const [_Choice.unpause],
        _ when isRunning(c) => const [_Choice.stop, _Choice.restart],
        _ => const [_Choice.start],
      },
    _Choice.logs,
    if (c.state == 'running') _Choice.terminal,
    _Choice.details,
  ];
  final choice = await showModalBottomSheet<_Choice>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (sheet) => SafeArea(
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(c.name, style: Theme.of(sheet).textTheme.titleLarge),
              Text(doing ?? c.status, style: Theme.of(sheet).textTheme.bodySmall),
              if (readOnly)
                Padding(padding: const EdgeInsets.only(top: 8), child: const Text(WriteGate.message)),
            ]),
          ),
          for (final choice in choices)
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: Icon(choice.icon),
              title: Text(choice.label),
              enabled: !(readOnly && choice.changes),
              onTap: () => Navigator.pop(sheet, choice),
            ),
        ]),
      ),
    ),
  );
  if (choice == null || !context.mounted) return;

  void open(Widget screen) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => screen));
  Future<void> run(Future<void> Function(DockerApiClient client) action, String doing, String done) async {
    final client = ref.read(dockerClientProvider);
    if (client == null) return;
    await runContainerAction(context, c.id, () => action(client), name: c.name, doing: doing, done: done);
  }

  switch (choice) {
    case _Choice.start:
      await run((client) => client.startContainer(c.id), 'Starting...', 'started');
    case _Choice.stop:
      if (await confirmIfAgent(context, image: c.image, labels: c.labels, verb: 'Stop') && context.mounted) {
        await run((client) => client.stopContainer(c.id), 'Stopping...', 'stopped');
      }
    case _Choice.restart:
      if (await confirmIfAgent(context, image: c.image, labels: c.labels, verb: 'Restart') && context.mounted) {
        await run((client) => client.restartContainer(c.id), 'Restarting...', 'restarted');
      }
    case _Choice.unpause:
      await run((client) => client.unpauseContainer(c.id), 'Unpausing...', 'unpaused');
    case _Choice.logs:
      open(LogsScreen(containerId: c.id, containerName: c.name));
    case _Choice.terminal:
      open(ExecScreen(containerId: c.id, containerName: c.name));
    case _Choice.details:
      open(ContainerDetailScreen(containerId: c.id, containerName: c.name));
  }
}
