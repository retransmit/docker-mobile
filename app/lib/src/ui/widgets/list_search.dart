import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import 'resource_widgets.dart';

/// What a list is narrowed to. [filter] is the index of the chosen chip; 0 is
/// always "All".
class ListQuery {
  final bool searching;
  final String search;
  final int filter;
  const ListQuery({this.searching = false, this.search = '', this.filter = 0});

  bool get narrowed => search.trim().isNotEmpty || filter != 0;

  /// Whether any of [texts] contains the search, ignoring case.
  bool matches(Iterable<String> texts) {
    final needle = search.trim().toLowerCase();
    return needle.isEmpty || texts.any((t) => t.toLowerCase().contains(needle));
  }
}

class ListQueryNotifier extends StateNotifier<ListQuery> {
  ListQueryNotifier() : super(const ListQuery());

  void open() => state = ListQuery(searching: true, search: state.search, filter: state.filter);
  void close() => state = ListQuery(filter: state.filter);
  void search(String text) => state = ListQuery(searching: true, search: text, filter: state.filter);
  void filter(int index) => state = ListQuery(searching: state.searching, search: state.search, filter: index);
  void clear() => state = const ListQuery();
}

/// The query of each list, by the list's name. It outlives a reconnect; a new
/// connection starts without one.
final listQueryProvider = StateNotifierProvider.family<ListQueryNotifier, ListQuery, String>((ref, listKey) {
  ref.watch(connectionScopeProvider);
  return ListQueryNotifier();
});

/// An app bar whose title gives way to a search field.
class SearchAppBar extends ConsumerStatefulWidget implements PreferredSizeWidget {
  final String title;
  final String listKey;
  final List<Widget> actions;
  const SearchAppBar({super.key, required this.title, required this.listKey, this.actions = const []});

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  ConsumerState<SearchAppBar> createState() => _SearchAppBarState();
}

class _SearchAppBarState extends ConsumerState<SearchAppBar> {
  late final TextEditingController _text;

  @override
  void initState() {
    super.initState();
    _text = TextEditingController(text: ref.read(listQueryProvider(widget.listKey)).search);
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final provider = listQueryProvider(widget.listKey);
    ref.listen(provider, (_, query) {
      if (_text.text != query.search) _text.text = query.search;
    });
    final searching = ref.watch(provider.select((q) => q.searching));
    return AppBar(
      title: searching
          ? TextField(
              controller: _text,
              autofocus: true,
              autocorrect: false,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(hintText: 'Search ${widget.title.toLowerCase()}', isDense: true),
              onChanged: (text) => ref.read(provider.notifier).search(text),
            )
          : Text(widget.title),
      actions: [
        searching
            ? IconButton(
                tooltip: 'Close search', icon: const Icon(Icons.close), onPressed: () => ref.read(provider.notifier).close())
            : IconButton(
                tooltip: 'Search', icon: const Icon(Icons.search), onPressed: () => ref.read(provider.notifier).open()),
        ...widget.actions,
      ],
    );
  }
}

/// One chip per filter with its count; the first is "All". When not [enabled]
/// the others cannot be chosen: what they need to know is not there.
class FilterChips extends ConsumerWidget {
  final String listKey;
  final List<String> labels;
  final List<int>? counts;
  final bool enabled;
  const FilterChips({super.key, required this.listKey, required this.labels, this.counts, this.enabled = true});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final filter = ref.watch(listQueryProvider(listKey).select((q) => q.filter));
    // The chosen chip can be gone, or not usable for now.
    final chosen = enabled && filter < labels.length ? filter : 0;
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
        child: Row(children: [
          for (final (i, label) in labels.indexed)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text(counts == null ? label : '$label ${counts![i]}'),
                selected: i == chosen,
                onSelected: enabled || i == 0 ? (_) => ref.read(listQueryProvider(listKey).notifier).filter(i) : null,
              ),
            ),
        ]),
      ),
    );
  }
}

/// Shown in place of a list that the query leaves nothing of.
class NothingMatches extends ConsumerWidget {
  final String listKey;
  const NothingMatches({super.key, required this.listKey});

  @override
  Widget build(BuildContext context, WidgetRef ref) => ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(top: 48),
        children: [
          EmptyState(
            icon: Icons.search_off,
            title: 'Nothing matches',
            action: FilledButton.tonal(
              onPressed: () => ref.read(listQueryProvider(listKey).notifier).clear(),
              child: const Text('Clear search and filter'),
            ),
          ),
        ],
      );
}
