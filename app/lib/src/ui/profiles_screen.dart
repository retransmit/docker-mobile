import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../connect/connection_launcher.dart';
import '../connect/pair_flow.dart';
import '../session/session_state.dart';
import '../state/providers.dart';
import '../state/server_status.dart';
import '../storage/last_seen_store.dart';
import '../storage/profile_store.dart';
import 'connection_screen.dart';
import 'settings_screen.dart';
import 'widgets/error_view.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/server_card.dart';
import 'widgets/skeletons.dart';

class ProfilesScreen extends ConsumerStatefulWidget {
  const ProfilesScreen({super.key});

  @override
  ConsumerState<ProfilesScreen> createState() => _ProfilesScreenState();
}

/// Last used first; those never used after them, as they were added.
List<ConnectionProfile> _byLastUse(List<ConnectionProfile> profiles, Map<String, LastSeen> seen) => [
      ...profiles.where((p) => seen.containsKey(p.id)).toList()
        ..sort((a, b) => seen[b.id]!.at.compareTo(seen[a.id]!.at)),
      ...profiles.where((p) => !seen.containsKey(p.id)),
    ];

class _ProfilesScreenState extends ConsumerState<ProfilesScreen> {
  late final StreamSubscription<AppLifecycleState> _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = ref.read(lifecycleSourceProvider).changes.listen((state) {
      // While connected this list is under the other screens.
      if (state == AppLifecycleState.resumed && ref.read(sessionProvider).status == SessionStatus.disconnected) {
        ref.invalidate(reachProvider);
      }
    });
  }

  @override
  void dispose() {
    _lifecycle.cancel();
    super.dispose();
  }

  Future<void> _lookAgain() async {
    ref.invalidate(reachProvider);
    ref.invalidate(profilesProvider);
    try {
      final profiles = await ref.read(profilesProvider.future);
      await Future.wait([
        for (final p in profiles)
          if (p.port case final port? when mounted) ref.read(reachProvider((p.host, port)).future),
      ]);
    } catch (_) {
      // The list shows it.
    }
  }

  Future<void> _delete(ConnectionProfile p) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${p.name}?'),
        content: Text(p.agent?.isDeviceToken ?? false
            ? 'You will have to pair again to use it.'
            : 'Its address and login are removed from this phone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    unawaited(ref.read(lastSeenProvider.notifier).forget(p.id));
    await ref.read(profileStoreProvider).delete(p.id);
    if (mounted) ref.invalidate(profilesProvider);
  }

  /// Opens the editor. "Save & Connect" there returns the saved profile; the
  /// connect runs here so its progress and any error show on the list.
  Future<void> _openEditor(BuildContext context, WidgetRef ref, {ConnectionProfile? editing}) async {
    final saved = await Navigator.of(context).push<ConnectionProfile>(
      MaterialPageRoute(builder: (_) => ConnectionScreen(editing: editing)),
    );
    if (saved != null && context.mounted) await launchConnection(context, ref, saved);
  }

  @override
  Widget build(BuildContext context) {
    final profiles = ref.watch(profilesProvider);
    final seen = ref.watch(lastSeenProvider);
    ref.listen(sessionProvider.select((s) => s.status), (_, status) {
      if (status == SessionStatus.disconnected) ref.invalidate(reachProvider);
    });
    final (status, sessionProfileId, sessionProfileName, sessionError, removed) = ref.watch(
        sessionProvider.select((s) => (s.status, s.profile?.id, s.profile?.name, s.error, s.removedFromAgent)));
    // While a connect is in flight the screen is busy: nothing on it reacts but Settings and
    // the Cancel in the bar at the bottom.
    final connecting = status == SessionStatus.connecting;
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Connections'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: 'Settings',
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SettingsScreen())),
          ),
        ],
      ),
      // Not shown while connecting: a FAB with a null handler looks enabled.
      // Nor on an empty list, which has a button of its own.
      floatingActionButton: connecting || (profiles.valueOrNull?.isEmpty ?? false)
          ? null
          : FloatingActionButton(
              // No hero: when a connect succeeds, this button comes back in the frame that pushes
              // Home, while the Scaffold still animates the previous one out. Two heroes with one
              // tag in the route being left is an error.
              heroTag: null,
              tooltip: 'Add connection',
              onPressed: () => _openEditor(context, ref),
              child: const Icon(Icons.add),
            ),
      bottomNavigationBar: connecting
          ? Material(
              elevation: 3,
              color: scheme.surfaceContainerHigh,
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
                  child: Row(
                    children: [
                      const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          'Connecting to ${sessionProfileName ?? 'the daemon'}...',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      TextButton(
                        onPressed: () => ref.read(sessionProvider.notifier).disconnect(),
                        child: const Text('Cancel'),
                      ),
                    ],
                  ),
                ),
              ),
            )
          : null,
      body: AnimatedSwitcher(
        duration: const Duration(milliseconds: 300),
        child: profiles.when(
          loading: () => const SkeletonList(key: ValueKey('loading')),
          error: (e, _) => ErrorView(key: const ValueKey('error'), error: e, onRetry: () => ref.invalidate(profilesProvider), busy: profiles.isRefreshing),
          data: (list) => KeyedSubtree(
            key: const ValueKey('data'),
            child: list.isEmpty
              ? EmptyState(
                icon: Icons.dns,
                title: 'No connections',
                message: 'Add a Docker host to get started.',
                action: FilledButton.icon(
                  onPressed: connecting ? null : () => _openEditor(context, ref),
                  icon: const Icon(Icons.add),
                  label: const Text('Add connection'),
                ),
              )
            : RefreshIndicator(
                onRefresh: _lookAgain,
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  // Room for the add button below the last card.
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 88),
                  children: [
                    for (final p in _byLastUse(list, seen))
                      ServerCard(
                        key: ValueKey(p.id),
                        profile: p,
                        reach: p.port == null ? null : ref.watch(reachProvider((p.host, p.port!))).valueOrNull,
                        seen: seen[p.id],
                        connecting: connecting && sessionProfileId == p.id,
                        error: status == SessionStatus.disconnected && sessionProfileId == p.id ? sessionError?.message : null,
                        onPairAgain: status == SessionStatus.disconnected && removed && sessionProfileId == p.id
                            ? () => pairAndConnect(context, ref, replacing: p)
                            : null,
                        onTap: connecting ? null : () { HapticFeedback.lightImpact(); launchConnection(context, ref, p); },
                        onMenu: connecting
                            ? null
                            : (choice) => switch (choice) {
                                  ServerMenu.edit => _openEditor(context, ref, editing: p),
                                  ServerMenu.pair => pairAndConnect(context, ref, replacing: p),
                                  ServerMenu.delete => _delete(p),
                                },
                      ),
                  ],
                ),
              ),
          ),
        ),
      ),
    );
  }
}
