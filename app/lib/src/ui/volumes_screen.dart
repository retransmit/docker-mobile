import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';
import 'volume_create_sheet.dart';
import 'volume_detail_screen.dart';
import 'widgets/error_view.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/skeletons.dart';
import 'widgets/write_gate.dart';

class VolumesScreen extends ConsumerWidget {
  const VolumesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final volumes = ref.watch(volumesProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Volumes'),
        actions: [
          WriteGate(child: IconButton(
            tooltip: 'Create',
            icon: const Icon(Icons.add),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const VolumeCreateSheet())),
          )),
          WriteGate(child: IconButton(tooltip: 'Prune', icon: const Icon(Icons.cleaning_services), onPressed: () => _prune(context, ref))),
          IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: () => ref.invalidate(volumesProvider)),
        ],
      ),
      body: AnimatedSwitcher(
        duration: const Duration(milliseconds: 300),
        child: volumes.when(
          loading: () => const SkeletonList(key: ValueKey('loading')),
          error: (e, _) => RefreshIndicator(
            key: const ValueKey('error'),
            onRefresh: () async {
              try {
                ref.invalidate(volumesProvider);
                await ref.read(volumesProvider.future);
              } catch (_) {}
            },
            child: ErrorView(error: e, scrollable: true, onRetry: () => ref.invalidate(volumesProvider), busy: volumes.isRefreshing),
          ),
          data: (list) => RefreshIndicator(
            key: const ValueKey('data'),
            onRefresh: () async {
              try {
                ref.invalidate(volumesProvider);
                await ref.read(volumesProvider.future);
              } catch (_) {}
            },
            child: list.isEmpty
                ? ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    children: const [
                      SizedBox(
                        height: 480,
                        child: EmptyState(icon: Icons.storage, title: 'No volumes'),
                      ),
                    ],
                  )
                : ListView.builder(
                    physics: const AlwaysScrollableScrollPhysics(),
                    itemCount: list.length,
                    // A context of its own per row: the list's own does not rebuild
                    // open rows when the phone goes from light to dark.
                    itemBuilder: (_, i) => Builder(builder: (context) {
                      final v = list[i];
            return Card(
              child: ListTile(
                leading: const LeadingAvatar(icon: Icons.storage),
                title: MonoText(v.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: MonoText(v.mountpoint, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall),
                trailing: MetaChip(v.driver),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => VolumeDetailScreen(volumeName: v.name)),
                ),
              ),
            );
                    }),
                  ),
          ),
        ),
      ),
    );
  }

  Future<void> _prune(BuildContext context, WidgetRef ref) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Prune volumes'),
        content: const Text('Remove the volumes that no container uses? Docker 23 and newer keeps those with a name.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Prune')),
        ],
      ),
    );
    if (ok != true) return;
    final client = ref.read(dockerClientProvider);
    if (client == null) return;
    try {
      HapticFeedback.mediumImpact();
      await client.pruneVolumes();
      ref.invalidate(volumesProvider);
      messenger.showSnackBar(const SnackBar(content: Text('Pruned')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Failed: $e')));
    }
  }
}
