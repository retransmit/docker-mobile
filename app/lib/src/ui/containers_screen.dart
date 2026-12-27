import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models/docker_container.dart';
import '../state/container_view.dart';
import '../state/providers.dart';
import '../state/update_check.dart';
import '../state/update_notifier.dart';
import '../update/unfinished.dart';
import 'container_detail_screen.dart';
import 'create_container_screen.dart';
import 'update_screen.dart';
import 'widgets/container_row.dart';
import 'widgets/container_sheet.dart';
import 'widgets/error_view.dart';
import 'widgets/list_search.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/skeletons.dart';
import 'widgets/stack_sheet.dart';
import 'widgets/write_gate.dart';

const _listKey = 'containers';

/// The stacks that are folded, by name, until the app is closed.
final foldedStacksProvider = StateProvider<Set<String>>((ref) => const {});

class ContainersScreen extends ConsumerStatefulWidget {
  /// Whether this tab is the one that shows.
  final bool active;
  const ContainersScreen({super.key, this.active = true});

  @override
  ConsumerState<ContainersScreen> createState() => _ContainersScreenState();
}

class _ContainersScreenState extends ConsumerState<ContainersScreen> {
  /// Docker's list says "Up 5 minutes" and never when a container started, so
  /// the only way to keep it true is to ask again.
  late final Timer _refresh;

  /// The last refresh was the timer's. When that fails the list stays: nobody
  /// asked for it.
  bool _quiet = false;

  @override
  void initState() {
    super.initState();
    _refresh = Timer.periodic(const Duration(seconds: 60), (_) {
      if (widget.active &&
          ref.read(sessionProvider).isLive &&
          (ModalRoute.of(context)?.isCurrent ?? true) &&
          !ref.read(containersProvider).isLoading) {
        _quiet = true;
        ref.invalidate(containersProvider);
      }
    });
  }

  @override
  void dispose() {
    _refresh.cancel();
    super.dispose();
  }

  void _again() {
    _quiet = false;
    ref.invalidate(containersProvider);
  }

  Future<void> _reload() async {
    try {
      _again();
      await ref.read(containersProvider.future);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final containers = ref.watch(containersProvider);
    return Scaffold(
      appBar: SearchAppBar(
        title: 'Containers',
        listKey: _listKey,
        actions: [
          IconButton(
            tooltip: 'Refresh', icon: const Icon(Icons.refresh),
            onPressed: _again,
          ),
          const _MoreMenu(),
        ],
      ),
      floatingActionButton: WriteGate(child: FloatingActionButton(
        tooltip: 'Create container',
        onPressed: () => Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const CreateContainerScreen()),
        ),
        child: const Icon(Icons.add),
      )),
      body: AnimatedSwitcher(
        duration: const Duration(milliseconds: 300),
        child: containers.when(
          skipError: _quiet,
          loading: () => const SkeletonList(key: ValueKey('loading')),
          error: (e, _) => RefreshIndicator(
            key: const ValueKey('error'),
            onRefresh: _reload,
            child: ErrorView(error: e, scrollable: true, onRetry: _again, busy: containers.isRefreshing),
          ),
          data: (list) => KeyedSubtree(
            key: const ValueKey('data'),
            child: list.isEmpty
                ? RefreshIndicator(
                    onRefresh: _reload,
                    child: ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      children: const [
                        SizedBox(
                          height: 480,
                          child: EmptyState(icon: Icons.inventory_2, title: 'No containers', message: 'This daemon has no containers yet.'),
                        ),
                      ],
                    ),
                  )
                : _list(list, stale: containers.hasError),
          ),
        ),
      ),
    );
  }

  Widget _list(List<DockerContainer> list, {required bool stale}) {
    final query = ref.watch(listQueryProvider(_listKey));
    final marks = ref.watch(updateMarksProvider);
    // The chip is there only while there is something behind it.
    final filters = [
      for (final f in ContainerFilter.values)
        if (f != ContainerFilter.updates || list.any((c) => marks.updates.contains(c.id))) f,
    ];
    final view = buildContainerView(list,
        search: query.search,
        filter: filters.elementAtOrNull(query.filter) ?? ContainerFilter.all,
        folded: ref.watch(foldedStacksProvider),
        updates: marks.updates);
    final update = ref.watch(updateProvider);
    final running = update != null && (update.switching || update.phase == UpdatePhase.downloading);
    final unfinished = [
      for (final u in unfinishedUpdates(list))
        if (!running || u.oldId != update.oldId) u,
    ];
    final readOnly = ref.watch(readOnlyProvider);
    return Column(children: [
      FilterChips(
        listKey: _listKey,
        labels: [
          for (final f in filters)
            switch (f) {
              ContainerFilter.all => 'All',
              ContainerFilter.running => 'Running',
              ContainerFilter.stopped => 'Stopped',
              ContainerFilter.problems => 'Problems',
              ContainerFilter.updates => 'Updates',
            },
        ],
        counts: [for (final f in filters) view.counts[f]!],
      ),
      if (marks.running)
        Padding(
          padding: const EdgeInsets.only(left: 16, right: 8),
          child: Row(children: [
            const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 8),
            Expanded(child: Text('Checking for updates: ${marks.done} of ${marks.total}')),
            TextButton(onPressed: ref.read(updateMarksProvider.notifier).cancel, child: const Text('Stop')),
          ]),
        ),
      if (stale)
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Row(children: [
            Icon(Icons.sync_problem, size: 16),
            SizedBox(width: 8),
            Expanded(child: Text('Could not refresh the list')),
          ]),
        ),
      // Always there, whatever is searched for: a container can be down.
      if (running) RunningUpdateRow(name: update.name, onShow: () => _showUpdate(update.oldId, update.name)),
      for (final u in unfinished)
        UnfinishedUpdateRow(
          update: u,
          onFinish: readOnly || running || !u.canFinish ? null : () => _resume(u, undo: false),
          onUndo: readOnly || running ? null : () => _resume(u, undo: true),
        ),
      Expanded(
        child: RefreshIndicator(
          onRefresh: _reload,
          child: view.entries.isEmpty
              ? const NothingMatches(listKey: _listKey)
              : ListView.builder(
                  physics: const AlwaysScrollableScrollPhysics(),
                  // Room for the button, so that it never covers the last row.
                  padding: const EdgeInsets.only(bottom: 88),
                  itemCount: view.entries.length,
                  // Each row is a widget of its own: the list's context does not
                  // rebuild open rows when the phone goes from light to dark.
                  itemBuilder: (_, i) => switch (view.entries[i]) {
                    AttentionHeader(:final count) => AttentionHeaderRow(count: count),
                    final StackHeader header => StackHeaderRow(
                        header: header,
                        onTap: () => _toggle(header.name),
                        onActions: () => showStackSheet(context, ref, header.name),
                      ),
                    ContainerItem(:final container, :final inStack) => ContainerRow(
                        key: ValueKey(container.id),
                        container: container,
                        inStack: inStack,
                        onTap: () => Navigator.of(context).push(MaterialPageRoute(
                            builder: (_) =>
                                ContainerDetailScreen(containerId: container.id, containerName: container.name))),
                        onHold: () => showContainerSheet(context, ref, container),
                      ),
                  },
                ),
        ),
      ),
    ]);
  }

  void _showUpdate(String id, String name) => Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => UpdateScreen(containerId: id, containerName: name, attach: true)));

  void _resume(UnfinishedUpdate u, {required bool undo}) {
    ref.read(updateProvider.notifier).resume(oldId: u.oldId, name: u.name, undo: undo);
    _showUpdate(u.oldId, u.name);
  }

  /// While a search or a chip is on, everything is unfolded and stays so.
  void _toggle(String stack) {
    if (ref.read(listQueryProvider(_listKey)).narrowed) return;
    ref.read(foldedStacksProvider.notifier).update((s) => s.contains(stack) ? ({...s}..remove(stack)) : {...s, stack});
  }
}

class _MoreMenu extends ConsumerWidget {
  const _MoreMenu();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final readOnly = ref.watch(readOnlyProvider);
    final running = ref.watch(updateMarksProvider.select((m) => m.running));
    return PopupMenuButton<void>(
      tooltip: 'More',
      itemBuilder: (_) => [
        PopupMenuItem(
          enabled: !readOnly && !running,
          onTap: () async {
            final messenger = ScaffoldMessenger.of(context);
            final result = await ref.read(updateMarksProvider.notifier).checkAll();
            if (result != null) messenger.showSnackBar(SnackBar(content: Text(result)));
          },
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Check all for updates'),
            if (readOnly) Text(WriteGate.message, style: Theme.of(context).textTheme.bodySmall),
          ]),
        ),
      ],
    );
  }
}
