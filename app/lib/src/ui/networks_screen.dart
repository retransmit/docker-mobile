import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';
import 'network_create_sheet.dart';
import 'network_detail_screen.dart';
import 'widgets/list_search.dart';
import 'widgets/resource_list.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/write_gate.dart';

const _listKey = 'networks';

class NetworksScreen extends ConsumerWidget {
  const NetworksScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      appBar: SearchAppBar(
        title: 'Networks',
        listKey: _listKey,
        actions: [
          WriteGate(child: IconButton(
            tooltip: 'Create',
            icon: const Icon(Icons.add),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const NetworkCreateSheet())),
          )),
          WriteGate(child: IconButton(tooltip: 'Prune', icon: const Icon(Icons.cleaning_services), onPressed: () => _prune(context, ref))),
          IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: () => refreshResources(ref, networksProvider)),
        ],
      ),
      body: ResourceList(
        provider: networksProvider,
        listKey: _listKey,
        empty: const EmptyState(icon: Icons.hub, title: 'No networks'),
        sortKey: (n) => n.name,
        texts: (n) => [n.name, n.driver],
        used: (usage, n) => usage.network(n),
        row: (context, n, {required unused}) => Card(
          child: ListTile(
            leading: const LeadingAvatar(icon: Icons.hub),
            title: Text(n.name, style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(spacing: 8, runSpacing: 4, children: [
                MetaChip(n.driver),
                MetaChip(n.scope),
                if (unused) const MetaChip('unused'),
              ]),
            ),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => NetworkDetailScreen(networkId: n.id, title: n.name)),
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
        title: const Text('Prune networks'),
        content: const Text('Remove all unused networks?'),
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
      await client.pruneNetworks();
      ref.invalidate(networksProvider);
      messenger.showSnackBar(const SnackBar(content: Text('Pruned')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Failed: $e')));
    }
  }
}
