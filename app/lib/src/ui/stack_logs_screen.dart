import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/ansi.dart';
import '../api/models/docker_container.dart';
import '../state/stack_logs_notifier.dart';
import 'log_body.dart';
import 'widgets/log_line_view.dart';

/// Without red, which stands for errors.
const _colors = [4, 2, 5, 6, 3, 208, 33, 71, 134, 172, 38, 168, 100, 62, 30];

/// The logs of a Compose stack in one view.
class StackLogsScreen extends ConsumerWidget {
  final String stack;
  final StackLogsKey logs;

  /// How many containers the stack has; more than [logs] when there are too many.
  final int total;
  const StackLogsScreen._(this.stack, this.logs, this.total);

  factory StackLogsScreen.of(String stack, List<DockerContainer> containers) {
    final sorted = [...containers]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return StackLogsScreen._(
        stack, StackLogsKey([for (final c in sorted.take(kStackLogLimit)) (c.id, c.name)]), sorted.length);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = stackLogsProvider(logs);
    final colors = {
      for (final (i, (_, name)) in logs.members.indexed) name: AnsiColor.indexed(_colors[i % _colors.length]),
    };
    final hidden = ref.watch(provider.select((s) => s.hidden));
    final failed = ref.watch(provider.select((s) => s.failed));
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(stack)),
      body: LogBody(
        provider: provider,
        nameColors: colors,
        header: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(children: [
              for (final (_, name) in logs.members)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: FilterChip(
                    label: Text(name, style: TextStyle(color: readableOn(ansiColor(colors[name]!, scheme.brightness), scheme.surface))),
                    backgroundColor: scheme.surface,
                    selectedColor: scheme.surface,
                    checkmarkColor: readableOn(ansiColor(colors[name]!, scheme.brightness), scheme.surface),
                    side: BorderSide(color: scheme.outlineVariant),
                    selected: !hidden.contains(name),
                    onSelected: (show) =>
                        ref.read(provider.notifier).setHidden(show ? ({...hidden}..remove(name)) : {...hidden, name}),
                  ),
                ),
            ]),
          ),
          if (total > logs.members.length) _Note('Only the first ${logs.members.length} of $total containers'),
          for (final MapEntry(key: name, value: why) in failed.entries) _Note('$name: $why'),
        ]),
      ),
    );
  }
}

class _Note extends StatelessWidget {
  final String text;
  const _Note(this.text);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
        child: Text(text, maxLines: 2, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall),
      );
}
