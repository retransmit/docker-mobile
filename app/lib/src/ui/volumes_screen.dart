import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';
import 'volume_create_sheet.dart';
import 'volume_detail_screen.dart';
import 'widgets/list_search.dart';
import 'widgets/resource_list.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/write_gate.dart';

const _listKey = 'volumes';

class VolumesScreen extends ConsumerWidget {
  const VolumesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      appBar: SearchAppBar(
        title: 'Volumes',
        listKey: _listKey,
        actions: [
          WriteGate(child: IconButton(
            tooltip: 'Create',
            icon: const Icon(Icons.add),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const VolumeCreateSheet())),
          )),
          WriteGate(child: IconButton(tooltip: 'Prune', icon: const Icon(Icons.cleaning_services), onPressed: () => _prune(context, ref))),
          IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: () => refreshResources(ref, volumesProvider)),
        ],
      ),
      body: ResourceList(
        provider: volumesProvider,
        listKey: _listKey,
        empty: const EmptyState(icon: Icons.storage, title: 'No volumes'),
        sortKey: (v) => v.name,
        texts: (v) => [v.name],
        used: (usage, v) => usage.volume(v.name),
        row: (context, v, {required unused}) => Card(
          child: ListTile(
            leading: const LeadingAvatar(icon: Icons.storage),
            title: MonoText(v.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Row(children: [
              Flexible(child: MonoText(v.mountpoint, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall)),
              if (unused) const Padding(padding: EdgeInsets.only(left: 8), child: MetaChip('unused')),
            ]),
            trailing: MetaChip(v.driver),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => VolumeDetailScreen(volumeName: v.name)),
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
