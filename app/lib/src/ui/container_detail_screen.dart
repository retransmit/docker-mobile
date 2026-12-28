import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models/container_detail.dart';
import '../state/container_actions.dart';
import '../state/providers.dart';
import '../theme/app_theme.dart';
import 'widgets/container_sheet.dart';
import 'widgets/error_view.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/skeletons.dart';
import 'widgets/write_gate.dart';
import 'files_screen.dart';
import 'logs_screen.dart';
import 'route_is_open.dart';
import 'exec_screen.dart';
import 'update_screen.dart';
import 'container_limits_screen.dart';
import 'container_networks_screen.dart';
import 'container_stats_screen.dart';

/// Runs [action] and reports how it went. [doing] is shown until it is done;
/// [leaves] closes the screen after a success, when there is nothing left to
/// show.
typedef _Run = Future<void> Function(Future<void> Function() action,
    {required String doing, required String done, bool leaves});

class ContainerDetailScreen extends ConsumerWidget {
  final String containerId;
  final String containerName;
  const ContainerDetailScreen({super.key, required this.containerId, required this.containerName});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final detail = ref.watch(containerDetailProvider(containerId));
    // The name can have changed since the list was read.
    final known = detail.valueOrNull?.name ?? '';
    final containerName = known.isEmpty ? this.containerName : known;
    return Scaffold(
      appBar: AppBar(
        title: Text(containerName),
        actions: [
          IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: () => ref.invalidate(containerDetailProvider(containerId))),
        ],
      ),
      body: AnimatedSwitcher(
        duration: const Duration(milliseconds: 300),
        child: detail.when(
          loading: () => const SkeletonCards(key: ValueKey('loading')),
          error: (e, _) => ErrorView(key: const ValueKey('error'), error: e, onRetry: () => ref.invalidate(containerDetailProvider(containerId)), busy: detail.isRefreshing),
          data: (c) => KeyedSubtree(
            key: const ValueKey('data'),
            child: _Body(detail: c, containerId: containerId, containerName: containerName, doing: ref.watch(containerActionsProvider.select((all) => all[containerId])) ?? const [],
                run: (action, {required doing, required done, leaves = false}) async {
                  final ok = await runContainerAction(context, containerId, action, name: containerName, doing: doing, done: done, removes: leaves);
                  if (ok && leaves && context.mounted) closeRoute(context);
                }),
          ),
        ),
      ),
    );
  }
}

class _Body extends ConsumerWidget {
  final ContainerDetail detail;
  final String containerId;
  final String containerName;
  final List<String> doing;
  final _Run run;
  const _Body(
      {required this.detail,
      required this.containerId,
      required this.containerName,
      required this.doing,
      required this.run});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final client = ref.read(dockerClientProvider)!;
    final s = detail.state;
    final status = StatusColors.of(context);
    final color = s.paused ? status.paused : (s.running ? status.running : status.stopped);
    final label = s.paused
        ? 'paused'
        : (!s.running && s.exitCode != null ? '${s.status} (exit ${s.exitCode})' : s.status);
    final text = Theme.of(context).textTheme;
    // One thing at a time, except that a stop which takes long can be cut
    // short with Kill.
    VoidCallback? idle(VoidCallback f) => doing.isEmpty ? f : null;
    Future<bool> agreed(String verb) async =>
        await confirmIfAgent(context, image: detail.image, labels: detail.labels, verb: verb) && context.mounted;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // Hero
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                StatusPill(label: label, color: color),
                const SizedBox(height: 12),
                MonoText(detail.image, maxLines: 2, overflow: TextOverflow.ellipsis, style: text.bodyMedium),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        // Promoted read-only actions
        Row(
          children: [
            Expanded(child: FilledButton.tonalIcon(
              icon: const Icon(Icons.article),
              label: const Text('Logs'),
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => LogsScreen(containerId: containerId, containerName: containerName))),
            )),
            const SizedBox(width: 8),
            Expanded(child: WriteGate(child: FilledButton.tonalIcon(
              icon: const Icon(Icons.terminal),
              label: const Text('Exec'),
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => ExecScreen(containerId: containerId, containerName: containerName))),
            ))),
            const SizedBox(width: 8),
            Expanded(child: FilledButton.tonalIcon(
              icon: const Icon(Icons.monitor_heart),
              label: const Text('Stats'),
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => ContainerStatsScreen(containerId: containerId, containerName: containerName))),
            )),
          ],
        ),
        const SizedBox(height: 16),
        // Configuration
        if (detail.created.isNotEmpty || detail.command.isNotEmpty || detail.restartPolicy.isNotEmpty)
          _InfoCard('Configuration', [
            if (detail.created.isNotEmpty) _InfoRow('Created', detail.created),
            if (detail.command.isNotEmpty) _InfoRow('Command', detail.command, mono: true),
            if (detail.restartPolicy.isNotEmpty) _InfoRow('Restart policy', detail.restartPolicy),
          ]),
        // Networking
        if (detail.networks.isNotEmpty || detail.ports.isNotEmpty)
          _InfoCard('Networking', [
            if (detail.networks.isNotEmpty) _InfoRow('Networks', detail.networks.join(', ')),
            if (detail.ports.isNotEmpty)
              _InfoRow('Ports',
                  detail.ports.map((p) => '${p.publicPort != null ? '${p.publicPort}->' : ''}${p.privatePort}/${p.type}').join(', '),
                  mono: true),
          ]),
        // Storage
        if (detail.mounts.isNotEmpty)
          _InfoCard('Storage', [
            _InfoRow('Mounts', detail.mounts.map((m) => '${m.source}:${m.destination}${m.rw ? '' : ' (ro)'}').join('\n'), mono: true),
          ]),
        Card(
          child: Column(children: [
            for (final (icon, title, screen) in <(IconData, String, Widget)>[
              // A container can hold passwords: not for a phone with read-only access.
              if (!ref.watch(readOnlyProvider))
                (Icons.folder_outlined, 'Files', FilesScreen(containerId: containerId, containerName: containerName)),
              (Icons.hub_outlined, 'Networks', ContainerNetworksScreen(containerId: containerId, containerName: containerName)),
              (Icons.speed, 'Limits and restart', ContainerLimitsScreen(containerId: containerId, containerName: containerName)),
            ])
              ListTile(
                leading: Icon(icon),
                title: Text(title),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => screen)),
              ),
          ]),
        ),
        // Environment (collapsed)
        if (detail.env.isNotEmpty) _EnvCard(env: detail.env),
        const SizedBox(height: 8),
        // Lifecycle actions (grouped under a titled Actions card)
        _InfoCard('Actions', [
          if (doing.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Row(children: [
                const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 12),
                Expanded(child: Semantics(liveRegion: true, child: Text(doing.last))),
              ]),
            ),
          WriteGate(child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (!s.running)
                FilledButton.tonal(onPressed: idle(() => run(() => client.startContainer(containerId), doing: 'Starting...', done: 'started')), child: const Text('Start')),
              if (s.running && !s.paused) ...[
                FilledButton.tonal(onPressed: idle(() async {
                  if (await agreed('Stop')) await run(() => client.stopContainer(containerId), doing: 'Stopping...', done: 'stopped');
                }), child: const Text('Stop')),
                FilledButton.tonal(onPressed: idle(() async {
                  if (await agreed('Restart')) await run(() => client.restartContainer(containerId), doing: 'Restarting...', done: 'restarted');
                }), child: const Text('Restart')),
                FilledButton.tonal(onPressed: idle(() async {
                  if (await agreed('Pause')) await run(() => client.pauseContainer(containerId), doing: 'Pausing...', done: 'paused');
                }), child: const Text('Pause')),
              ],
              if (s.paused)
                FilledButton.tonal(onPressed: idle(() => run(() => client.unpauseContainer(containerId), doing: 'Unpausing...', done: 'unpaused')), child: const Text('Unpause')),
              if (s.running)
                FilledButton(
                  style: FilledButton.styleFrom(
                      backgroundColor: Theme.of(context).colorScheme.error,
                      foregroundColor: Theme.of(context).colorScheme.onError),
                  onPressed: doing.any((d) => d != 'Stopping...' && d != 'Restarting...')
                      ? null
                      : () async {
                          final agent = looksLikeAgent(detail.image, detail.labels);
                          if (agent ? await agreed('Kill') : await _confirm(context, 'Kill container?', 'Sends SIGKILL immediately.')) {
                            if (!context.mounted) return;
                            HapticFeedback.mediumImpact();
                            await run(() => client.killContainer(containerId), doing: 'Killing...', done: 'killed');
                          }
                        },
                  child: const Text('Kill'),
                ),
              OutlinedButton(
                onPressed: idle(() => Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => UpdateScreen(containerId: containerId, containerName: containerName)))),
                child: const Text('Update'),
              ),
              OutlinedButton(
                onPressed: idle(() async {
                  final name = await _renameDialog(context, containerName);
                  if (name != null && name.isNotEmpty && context.mounted) {
                    await run(() => client.renameContainer(containerId, name), doing: 'Renaming...', done: 'renamed');
                  }
                }),
                child: const Text('Rename'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                    backgroundColor: Theme.of(context).colorScheme.errorContainer,
                    foregroundColor: Theme.of(context).colorScheme.onErrorContainer),
                onPressed: idle(() async {
                  if (!await agreed('Remove') || !context.mounted) return;
                  final opts = await _removeDialog(context);
                  if (opts != null && context.mounted) {
                    HapticFeedback.mediumImpact();
                    await run(() => client.removeContainer(containerId, force: opts.$1, removeVolumes: opts.$2),
                        doing: 'Removing...', done: 'removed', leaves: true);
                  }
                }),
                child: const Text('Remove'),
              ),
            ],
          )),
        ]),
      ],
    );
  }
}

Future<bool> _confirm(BuildContext context, String title, String message) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Confirm')),
      ],
    ),
  );
  return ok ?? false;
}

Future<String?> _renameDialog(BuildContext context, String current) =>
    showDialog<String>(context: context, builder: (_) => _RenameDialog(current: current));

class _RenameDialog extends StatefulWidget {
  final String current;
  const _RenameDialog({required this.current});
  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _ctl = TextEditingController(text: widget.current);

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Rename container'),
        content: TextField(controller: _ctl, autofocus: true, decoration: const InputDecoration(labelText: 'New name')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, _ctl.text), child: const Text('Rename')),
        ],
      );
}

/// Returns (force, removeVolumes) or null if cancelled.
Future<(bool, bool)?> _removeDialog(BuildContext context) {
  var force = false;
  var removeVolumes = false;
  return showDialog<(bool, bool)>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: const Text('Remove container?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SwitchListTile(title: const Text('Force'), value: force, onChanged: (v) => setState(() => force = v)),
            SwitchListTile(title: const Text('Remove volumes'), value: removeVolumes, onChanged: (v) => setState(() => removeVolumes = v)),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, (force, removeVolumes)), child: const Text('Remove')),
        ],
      ),
    ),
  );
}

class _InfoCard extends StatelessWidget {
  final String title;
  final List<Widget> children;
  const _InfoCard(this.title, this.children);

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            ...children,
          ],
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;
  final bool mono;
  const _InfoRow(this.label, this.value, {this.mono = false});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
          const SizedBox(height: 2),
          mono
              ? MonoText(value, style: text.bodyMedium)
              : Text(value, style: text.bodyMedium),
        ],
      ),
    );
  }
}

class _EnvCard extends StatelessWidget {
  final List<String> env;
  const _EnvCard({required this.env});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Card(
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          title: Text('Environment (${env.length})', style: text.titleMedium),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: [for (final e in env) MonoText(e, style: text.bodySmall)],
        ),
      ),
    );
  }
}
