import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/transfer_notifier.dart';
import 'resource_widgets.dart';

/// How a download or an upload is getting on; nothing when there is none.
class TransferBar extends ConsumerWidget {
  const TransferBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(transferProvider);
    if (t == null) return const SizedBox.shrink();
    final notifier = ref.read(transferProvider.notifier);
    final scheme = Theme.of(context).colorScheme;
    final running = t.phase == TransferPhase.running;
    return Material(
      color: t.phase == TransferPhase.failed ? scheme.errorContainer : scheme.surfaceContainerHigh,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Row(children: [
            Expanded(
              child: Semantics(
                liveRegion: !running,
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  Text(t.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                  if (running) ...[
                    const SizedBox(height: 6),
                    LinearProgressIndicator(value: t.part),
                    const SizedBox(height: 4),
                    Text(
                      '${formatImageSize(t.moved)}${t.total == null ? '' : ' of ${formatImageSize(t.total!)}'}. Keep the app open.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                  if (t.message != null) Text(t.message!, style: Theme.of(context).textTheme.bodySmall),
                ]),
              ),
            ),
            TextButton(onPressed: running ? notifier.stop : notifier.clear, child: Text(running ? 'Stop' : 'OK')),
          ]),
        ),
      ),
    );
  }
}
