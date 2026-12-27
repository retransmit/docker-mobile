import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import '../../state/usage.dart';
import 'error_view.dart';
import 'list_search.dart';
import 'skeletons.dart';

/// Reads [provider] again, and the containers with it: they say what is in use.
void refreshResources(WidgetRef ref, ProviderOrFamily provider) {
  ref.invalidate(provider);
  ref.invalidate(containersProvider);
}

/// The body of a list whose things containers can use: images, volumes and
/// networks. Loading, errors, pulling to refresh, search, and the chips
/// All, In use and Unused.
class ResourceList<T> extends ConsumerWidget {
  final FutureProvider<List<T>> provider;
  final String listKey;

  /// Shown when the daemon has none at all.
  final Widget empty;

  /// The list is sorted by this, ignoring case.
  final String Function(T) sortKey;

  /// What the search looks at.
  final List<String> Function(T) texts;

  /// Null when it is neither in use nor unused.
  final bool? Function(Usage usage, T item) used;
  final Widget Function(BuildContext context, T item, {required bool unused}) row;

  const ResourceList({
    super.key,
    required this.provider,
    required this.listKey,
    required this.empty,
    required this.sortKey,
    required this.texts,
    required this.used,
    required this.row,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(provider);
    Future<void> reload() async {
      try {
        refreshResources(ref, provider);
        await ref.read(provider.future);
      } catch (_) {}
    }

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 300),
      child: items.when(
        loading: () => const SkeletonList(key: ValueKey('loading')),
        error: (e, _) => RefreshIndicator(
          key: const ValueKey('error'),
          onRefresh: reload,
          child: ErrorView(error: e, scrollable: true, onRetry: () => refreshResources(ref, provider), busy: items.isRefreshing),
        ),
        data: (list) => KeyedSubtree(
          key: const ValueKey('data'),
          child: list.isEmpty
              ? RefreshIndicator(
                  onRefresh: reload,
                  child: ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    children: [SizedBox(height: 480, child: empty)],
                  ),
                )
              : _list(ref, list, reload),
        ),
      ),
    );
  }

  Widget _list(WidgetRef ref, List<T> list, Future<void> Function() reload) {
    final query = ref.watch(listQueryProvider(listKey));
    final usage = ref.watch(usageProvider);
    final found = [
      for (final item in list)
        if (query.matches(texts(item))) (item, sortKey(item).toLowerCase(), usage == null ? null : used(usage, item)),
    ]..sort((a, b) => a.$2.compareTo(b.$2));
    final shown = switch (usage == null ? 0 : query.filter) {
      1 => found.where((f) => f.$3 == true).toList(),
      2 => found.where((f) => f.$3 == false).toList(),
      _ => found,
    };
    return Column(children: [
      FilterChips(
        listKey: listKey,
        labels: const ['All', 'In use', 'Unused'],
        counts: usage == null
            ? null
            : [found.length, found.where((f) => f.$3 == true).length, found.where((f) => f.$3 == false).length],
        enabled: usage != null,
      ),
      Expanded(
        child: RefreshIndicator(
          onRefresh: reload,
          child: shown.isEmpty
              ? NothingMatches(listKey: listKey)
              : ListView.builder(
                  physics: const AlwaysScrollableScrollPhysics(),
                  itemCount: shown.length,
                  // A context of its own per row: the list's own does not rebuild
                  // open rows when the phone goes from light to dark.
                  itemBuilder: (_, i) =>
                      Builder(builder: (context) => row(context, shown[i].$1, unused: shown[i].$3 == false)),
                ),
        ),
      ),
    ]);
  }
}
