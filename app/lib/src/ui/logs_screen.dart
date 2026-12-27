import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/logs_notifier.dart';
import '../state/providers.dart';
import 'log_body.dart';

class LogsScreen extends ConsumerWidget {
  final String containerId;
  final String containerName;
  const LogsScreen({super.key, required this.containerId, required this.containerName});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final inspect = ref.watch(containerInspectProvider(containerId));
    return Scaffold(
      appBar: AppBar(title: Text(containerName)),
      body: inspect.when(
        // The inspect only tells the TTY flag. Once the body is up, a reload or a failed refetch
        // must not take the log buffer away; a container that is gone shows in the stream's own
        // error banner.
        skipLoadingOnReload: true,
        skipError: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => LogErrorBanner(
          message: '$e',
          onRetry: () => ref.invalidate(containerInspectProvider(containerId)),
        ),
        data: (info) => LogBody(
            key: ValueKey(info.id), provider: logsProvider((id: containerId, tty: info.tty))),
      ),
    );
  }
}
