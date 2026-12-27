import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/models/docker_container.dart';
import '../../state/container_actions.dart';
import '../../state/providers.dart';
import '../../state/stack_actions.dart';
import '../stack_logs_screen.dart';
import 'write_gate.dart';

String _count(int n) => n == 1 ? '1 container' : '$n containers';

/// What can be done with the whole Compose stack [stack], from below.
Future<void> showStackSheet(BuildContext context, WidgetRef ref, String stack) async {
  // The list can change while the sheet and the question are open.
  List<DockerContainer> members() =>
      [for (final c in ref.read(containersProvider).valueOrNull ?? const <DockerContainer>[]) if (c.stack == stack) c];
  final now = members();
  final readOnly = ref.read(readOnlyProvider);
  // No action means the logs.
  final choice = await showModalBottomSheet<({StackAction? action})>(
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
              Text(stack, style: Theme.of(sheet).textTheme.titleLarge),
              if (readOnly) const Padding(padding: EdgeInsets.only(top: 8), child: Text(WriteGate.message)),
            ]),
          ),
          for (final (action, icon) in const [
            (StackAction.start, Icons.play_arrow_rounded),
            (StackAction.stop, Icons.stop_rounded),
            (StackAction.restart, Icons.restart_alt),
          ])
            if (stackTargets(now, action) case final targets when targets.isNotEmpty)
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                leading: Icon(icon),
                title: Text('${action.verb} all'),
                subtitle: Text(_count(targets.length)),
                enabled: !readOnly,
                onTap: () => Navigator.pop(sheet, (action: action)),
              ),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 24),
            leading: const Icon(Icons.article),
            title: const Text('Logs'),
            onTap: () => Navigator.pop(sheet, (action: null)),
          ),
        ]),
      ),
    ),
  );
  if (choice == null || !context.mounted) return;
  final action = choice.action;
  if (action == null) {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => StackLogsScreen.of(stack, members())));
    return;
  }
  if (action != StackAction.start && !await _confirm(context, stack, members(), action)) return;
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  final result = await runStackAction(ProviderScope.containerOf(context, listen: false), members(), action);
  messenger.showSnackBar(SnackBar(content: Text(result.message(stack, action))));
}

Future<bool> _confirm(BuildContext context, String stack, List<DockerContainer> members, StackAction action) async {
  final agents = [for (final c in members) if (looksLikeAgent(c.image, c.labels)) c.name];
  final verb = '${action.verb} all';
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('$verb ${_count(stackTargets(members, action).length)} of $stack?'),
      content: agents.isEmpty
          ? null
          : Text('${agents.join(', ')} is left out: it looks like the agent the app is connected through.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(verb)),
      ],
    ),
  );
  return ok ?? false;
}
