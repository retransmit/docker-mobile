import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';
import 'network_create_sheet.dart';
import 'network_detail_screen.dart';
import 'widgets/error_view.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/skeletons.dart';
import 'widgets/write_gate.dart';

class NetworksScreen extends ConsumerWidget {
  const NetworksScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final networks = ref.watch(networksProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Networks'),
        actions: [
          WriteGate(child: IconButton(
            tooltip: 'Create',
            icon: const Icon(Icons.add),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const NetworkCreateSheet())),
          )),
          WriteGate(child: IconButton(tooltip: 'Prune', icon: const Icon(Icons.cleaning_services), onPressed: () => _prune(context, ref))),
          IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: () => ref.invalidate(networksProvider)),
        ],
      ),
      body: AnimatedSwitcher(
        duration: const Duration(milliseconds: 300),
        child: networks.when(
          loading: () => const SkeletonList(key: ValueKey('loading')),
          error: (e, _) => RefreshIndicator(
            key: const ValueKey('error'),
            onRefresh: () async {
              try {
                ref.invalidate(networksProvider);
                await ref.read(networksProvider.future);
              } catch (_) {}
            },
            child: ErrorView(error: e, scrollable: true, onRetry: () => ref.invalidate(networksProvider), busy: networks.isRefreshing),
          ),
          data: (list) => RefreshIndicator(
            key: const ValueKey('data'),
            onRefresh: () async {
              try {
                ref.invalidate(networksProvider);
                await ref.read(networksProvider.future);
              } catch (_) {}
            },
            child: list.isEmpty
                ? ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    children: const [
                      SizedBox(
                        height: 480,
                        child: EmptyState(icon: Icons.hub, title: 'No networks'),
                      ),
                    ],
                  )
                : ListView.builder(
                    physics: const AlwaysScrollableScrollPhysics(),
                    itemCount: list.length,
                    itemBuilder: (context, i) {
                      final n = list[i];
            return Card(
              child: ListTile(
                leading: const LeadingAvatar(icon: Icons.hub),
                title: Text(n.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(children: [MetaChip(n.driver), const SizedBox(width: 8), MetaChip(n.scope)]),
                ),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => NetworkDetailScreen(networkId: n.id, title: n.name)),
                ),
              ),
            );
                    },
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
