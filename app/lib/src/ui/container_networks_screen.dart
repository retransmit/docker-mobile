import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models/container_detail.dart';
import '../api/models/docker_network.dart';
import '../state/container_actions.dart';
import '../state/container_networks.dart';
import '../state/providers.dart';
import 'widgets/app_text_field.dart';
import 'widgets/container_sheet.dart';
import 'widgets/error_view.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/skeletons.dart';
import 'widgets/write_gate.dart';

/// The networks of a container: what it is on, and how to change that.
class ContainerNetworksScreen extends ConsumerWidget {
  final String containerId, containerName;
  const ContainerNetworksScreen({super.key, required this.containerId, required this.containerName});

  Future<void> _disconnect(BuildContext context, WidgetRef ref, ContainerDetail c, ContainerNetwork n) async {
    final last = c.attached.length == 1;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Disconnect from ${n.name}?'),
        content: Text(last
            ? 'It is the only network of $containerName. Nothing will reach the container any more, also not through its '
                'published ports, and it will reach nothing.'
            : '$containerName and the others in this network will no longer reach each other through it.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Disconnect')),
        ],
      ),
    );
    final client = ref.read(dockerClientProvider);
    if (ok != true || client == null || !context.mounted) return;
    await runContainerAction(context, containerId, () => client.disconnectNetwork(n.id.isEmpty ? n.name : n.id, containerId),
        name: containerName, doing: 'Disconnecting...', done: 'disconnected from ${n.name}');
  }

  Future<void> _connect(BuildContext context, WidgetRef ref, ContainerDetail c) async {
    final choice = await showModalBottomSheet<(DockerNetwork, Map<String, dynamic>)>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _ConnectSheet(detail: c),
    );
    final client = ref.read(dockerClientProvider);
    if (choice == null || client == null || !context.mounted) return;
    await runContainerAction(context, containerId, () => client.connectNetwork(choice.$1.id, containerId, choice.$2),
        name: containerName, doing: 'Connecting...', done: 'connected to ${choice.$1.name}');
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final detail = ref.watch(containerDetailProvider(containerId));
    final busy = ref.watch(containerActionsProvider.select((all) => all[containerId]))?.isNotEmpty ?? false;
    return Scaffold(
      appBar: AppBar(title: const Text('Networks')),
      body: detail.when(
        skipError: true,
        loading: () => const SkeletonCards(),
        error: (e, _) => ErrorView(
            error: e, onRetry: () => ref.invalidate(containerDetailProvider(containerId)), busy: detail.isRefreshing),
        data: (c) {
          final why = whyNotNetworks(c);
          final agent = looksLikeAgent(c.image, c.labels);
          final small = Theme.of(context).textTheme.bodySmall;
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (busy) const Padding(padding: EdgeInsets.only(bottom: 12), child: LinearProgressIndicator()),
              if (why != null) Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(why)),
              if (why == null && c.attached.isEmpty)
                const Padding(padding: EdgeInsets.only(bottom: 12), child: Text('It is not on any network.')),
              if (why == null)
                for (final n in c.attached)
                  Card(
                    child: ListTile(
                      title: Text(n.name),
                      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        if (n.addresses.isEmpty)
                          Text('No address while it is not running', style: small)
                        else
                          for (final a in n.addresses) MonoText(a, style: small),
                        if (n.aliases.isNotEmpty) Text('Also called ${n.aliases.join(', ')}', style: small),
                      ]),
                      trailing: agent
                          ? null
                          : WriteGate(
                              child: IconButton(
                                tooltip: 'Disconnect from ${n.name}',
                                icon: const Icon(Icons.link_off),
                                onPressed: busy ? null : () => _disconnect(context, ref, c, n),
                              ),
                            ),
                    ),
                  ),
              if (why == null) ...[
                if (agent)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text('This looks like the agent the app is connected through. Change its networks on the server, or the app could lose its way there.', style: small),
                  )
                else
                WriteGate(
                  child: FilledButton.tonalIcon(
                    icon: const Icon(Icons.add_link),
                    label: const Text('Connect to a network'),
                    onPressed: busy ? null : () => _connect(context, ref, c),
                  ),
                ),
                if (c.stack != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: Text('It belongs to the stack "${c.stack}". The next time you run Compose there, it can put back what its file says.',
                        style: small),
                  ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _ConnectSheet extends ConsumerStatefulWidget {
  final ContainerDetail detail;
  const _ConnectSheet({required this.detail});

  @override
  ConsumerState<_ConnectSheet> createState() => _ConnectSheetState();
}

class _ConnectSheetState extends ConsumerState<_ConnectSheet> {
  DockerNetwork? _network;
  final _alias = TextEditingController();
  final _address = TextEditingController();

  @override
  void dispose() {
    _alias.dispose();
    _address.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final networks = ref.watch(networksProvider);
    final offered = joinable(networks.valueOrNull ?? const [], widget.detail);
    final chosen = _network;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Text('Connect to a network', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 16),
          if (networks.hasError)
            Text('${networks.error}')
          else if (networks.isLoading && !networks.hasValue)
            const LinearProgressIndicator()
          else if (offered.isEmpty)
            const Text('There is no other network it could join.')
          else
            DropdownButtonFormField<String>(
              isExpanded: true,
              initialValue: chosen?.id,
              decoration: const InputDecoration(labelText: 'Network'),
              items: [
                for (final n in offered) DropdownMenuItem(value: n.id, child: Text(n.name, overflow: TextOverflow.ellipsis)),
              ],
              onChanged: (id) => setState(() => _network = offered.firstWhere((n) => n.id == id)),
            ),
          if (chosen != null && takesNames(chosen)) ...[
            const SizedBox(height: 12),
            AppTextField(controller: _alias, label: 'Extra name in it (optional)', icon: Icons.label_outline),
            AppTextField(controller: _address, label: 'Fixed address (optional)', icon: Icons.pin_outlined, last: true),
          ],
          const SizedBox(height: 16),
          FilledButton(
            onPressed: chosen == null
                ? null
                : () => Navigator.pop(context, (
                      chosen,
                      takesNames(chosen) ? endpointFor(alias: _alias.text, address: _address.text) : <String, dynamic>{},
                    )),
            child: const Text('Connect'),
          ),
        ]),
      ),
    );
  }
}
