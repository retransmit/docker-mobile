import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/models/docker_container.dart';
import '../../state/container_actions.dart';
import '../../state/container_view.dart';
import '../../state/update_check.dart';
import '../../update/unfinished.dart';
import '../../theme/app_theme.dart';
import 'resource_widgets.dart';

/// The line above the containers that need attention.
class AttentionHeaderRow extends StatelessWidget {
  final int count;
  const AttentionHeaderRow({super.key, required this.count});

  @override
  Widget build(BuildContext context) {
    final color = StatusColors.of(context).danger;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Row(children: [
        Icon(Icons.warning_amber_rounded, size: 20, color: color),
        const SizedBox(width: 8),
        Expanded(
          child: Text('Needs attention ($count)',
              style: Theme.of(context).textTheme.titleSmall?.copyWith(color: color, fontWeight: FontWeight.w600)),
        ),
      ]),
    );
  }
}

/// The line above the containers of a Compose stack. Touching it folds them;
/// holding it, or its button, opens what can be done with all of them.
class StackHeaderRow extends StatelessWidget {
  final StackHeader header;
  final VoidCallback onTap;
  final VoidCallback onActions;
  const StackHeaderRow({super.key, required this.header, required this.onTap, required this.onActions});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final problems = switch (header.problems) {
      0 => '',
      1 => ', 1 needs attention',
      final n => ', $n need attention',
    };
    return Semantics(
      button: true,
      expanded: !header.folded,
      child: InkWell(
        onTap: onTap,
        onLongPress: onActions,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 4, 0),
          child: Row(children: [
            Icon(Icons.layers_outlined, size: 20, color: scheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(header.name, style: text.titleMedium),
                Text('${header.running} of ${header.total} running$problems',
                    style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
              ]),
            ),
            Icon(header.folded ? Icons.expand_more : Icons.expand_less, color: scheme.onSurfaceVariant),
            IconButton(
              tooltip: 'Actions for ${header.name}',
              icon: const Icon(Icons.more_vert),
              onPressed: onActions,
            ),
          ]),
        ),
      ),
    );
  }
}

/// An update that was cut off, with the ways on. Without [onFinish] and
/// [onUndo] there is nothing this phone may do about it.
class UnfinishedUpdateRow extends StatelessWidget {
  final UnfinishedUpdate update;
  final VoidCallback? onFinish;
  final VoidCallback? onUndo;
  const UnfinishedUpdateRow({super.key, required this.update, this.onFinish, this.onUndo});

  @override
  Widget build(BuildContext context) => _UpdateCard(
        text: 'Update of ${update.name} not finished',
        note: 'Unless another phone is doing it right now.',
        actions: [
          // The likely one first.
          for (final (label, action) in update.forward
              ? [('Finish', onFinish), ('Undo', onUndo)]
              : [('Undo', onUndo), ('Finish', onFinish)])
            if (action != null) (label, action),
        ],
      );
}

/// The update that runs now, with the way back to its page.
class RunningUpdateRow extends StatelessWidget {
  final String name;
  final VoidCallback onShow;
  const RunningUpdateRow({super.key, required this.name, required this.onShow});

  @override
  Widget build(BuildContext context) => _UpdateCard(text: 'Update of $name is running', actions: [('Show', onShow)]);
}

class _UpdateCard extends StatelessWidget {
  final String text;
  final String? note;
  final List<(String, VoidCallback)> actions;
  const _UpdateCard({required this.text, this.note, required this.actions});

  @override
  Widget build(BuildContext context) => Card(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(Icons.upgrade, color: StatusColors.of(context).paused),
              const SizedBox(width: 12),
              Expanded(child: Text(text, style: const TextStyle(fontWeight: FontWeight.w600))),
            ]),
            if (note != null)
              Padding(
                padding: const EdgeInsets.only(left: 36, bottom: 4),
                child: Text(note!, style: Theme.of(context).textTheme.bodySmall),
              ),
            if (actions.isNotEmpty)
              Wrap(spacing: 8, children: [
                for (final (i, (label, action)) in actions.indexed)
                  i == 0
                      ? FilledButton.tonal(onPressed: action, child: Text(label))
                      : TextButton(onPressed: action, child: Text(label)),
              ]),
          ]),
        ),
      );
}

/// One container in the list. Holding it opens what can be done with it.
class ContainerRow extends ConsumerWidget {
  final DockerContainer container;
  final bool inStack;
  final VoidCallback onTap;
  final VoidCallback onHold;
  const ContainerRow(
      {super.key, required this.container, this.inStack = false, required this.onTap, required this.onHold});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = container;
    final doing = ref.watch(containerActionsProvider.select((all) => all[c.id]?.last));
    final update = ref.watch(updateMarksProvider.select((m) => m.updates.contains(c.id)));
    final small = Theme.of(context).textTheme.bodySmall;
    final colors = StatusColors.of(context);
    final up = c.state == 'running';
    final color = isProblem(c)
        ? colors.danger
        : up && c.health == ContainerHealth.starting || c.state == 'paused'
            ? colors.paused
            : up
                ? colors.running
                : colors.stopped;
    final label = !up
        ? c.state
        : switch (c.health) {
            ContainerHealth.unhealthy => 'unhealthy',
            ContainerHealth.starting => 'starting',
            _ => c.state,
          };
    final ports = portText(c.ports);
    return Padding(
      padding: EdgeInsets.only(left: inStack ? 16 : 0),
      child: MergeSemantics(
        child: Semantics(
          customSemanticsActions: {const CustomSemanticsAction(label: 'Actions'): onHold},
          child: Card(
            child: ListTile(
              isThreeLine: true,
              leading: LeadingAvatar(
                icon: up ? Icons.play_arrow_rounded : Icons.stop_rounded,
                background: color.withValues(alpha: 0.18),
                foreground: color,
              ),
              title: Text(c.name, style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  MonoText(c.image, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
                  Wrap(spacing: 12, children: [
                    Text(c.status, style: small),
                    if (ports.isNotEmpty) MonoText(ports, style: small),
                    if (update) const MetaChip('update', icon: Icons.upgrade),
                  ]),
                ],
              ),
              trailing: StatusPill(label: doing ?? label, color: doing == null ? color : colors.paused),
              onTap: onTap,
              onLongPress: onHold,
            ),
          ),
        ),
      ),
    );
  }
}
