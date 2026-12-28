import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/compose_notifier.dart';
import '../compose_review_screen.dart';
import '../compose_text_screen.dart';
import '../create_container_screen.dart';

/// Asks how to make something new, and opens that.
Future<void> showCreateSheet(BuildContext context) async {
  final screen = await showModalBottomSheet<Widget>(
    context: context,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: Consumer(builder: (context, ref, _) {
        // One that is under way, or stopped halfway, is shown first.
        final run = ref.watch(composeProvider);
        final open = run != null && (run.busy || run.phase == ComposePhase.failed);
        return SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
              leading: const Icon(Icons.add_box_outlined),
              title: const Text('New container'),
              subtitle: const Text('Fill in a form'),
              onTap: () => Navigator.pop(context, const CreateContainerScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.description_outlined),
              title: const Text('From a Compose file'),
              subtitle: Text(!open
                  ? 'Paste its text'
                  : run.busy
                      ? 'Go on with "${run.plan.name}"'
                      : 'Go on with "${run.plan.name}", which is not finished'),
              onTap: () => Navigator.pop(context, open ? const ComposeReviewScreen() : const ComposeTextScreen()),
            ),
            const SizedBox(height: 8),
          ]),
        );
      }),
    ),
  );
  if (screen != null && context.mounted) {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen));
  }
}
