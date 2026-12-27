import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

import '../api/ansi.dart';
import '../api/models/log_line.dart';
import '../session/session_state.dart';
import '../state/log_wrap_provider.dart';
import '../state/log_buffer.dart';
import '../state/log_view.dart';
import '../state/providers.dart';
import 'widgets/log_line_view.dart';
import 'widgets/resource_widgets.dart';

/// The lines of a log with the search and the other ways to look at them.
class LogBody<N extends LogView> extends ConsumerStatefulWidget {
  final AutoDisposeStateNotifierProvider<N, LogsState> provider;

  /// Shown above the lines, below the buttons.
  final Widget? header;

  /// The colour of each container's name, in a view of several.
  final Map<String, AnsiColor> nameColors;
  const LogBody({super.key, required this.provider, this.header, this.nameColors = const {}});

  @override
  ConsumerState<LogBody<N>> createState() => _LogBodyState<N>();
}

class _LogBodyState<N extends LogView> extends ConsumerState<LogBody<N>> {
  final _scroll = ScrollController();
  final _sideways = ScrollController();
  final _list = ListController();
  final _searchCtl = TextEditingController();
  bool _searching = false;

  /// The view stays with the newest line. Only the user's own scrolling and
  /// the search change this, not where the list happens to be.
  bool _pinned = true;
  bool _touched = false;
  double _height = 0;

  N get _notifier => ref.read(widget.provider.notifier);

  @override
  void dispose() {
    _scroll.dispose();
    _sideways.dispose();
    _list.dispose();
    _searchCtl.dispose();
    super.dispose();
  }

  void _pin(bool value) {
    if (value == _pinned) return;
    setState(() => _pinned = value);
    _notifier.setHolding(!value);
  }

  bool _onScroll(ScrollNotification n) {
    if (n.metrics.axis != Axis.vertical) return false;
    if (n is UserScrollNotification) {
      if (n.direction != ScrollDirection.idle) _touched = true;
    } else if (n is ScrollUpdateNotification && _touched) {
      _pin(n.metrics.pixels >= n.metrics.maxScrollExtent - 8);
    } else if (n is ScrollEndNotification && _touched) {
      _touched = false;
      if (_pinned) WidgetsBinding.instance.addPostFrameCallback((_) => _toNewest());
    }
    return false;
  }

  void _toNewest() {
    // A jump would take the list out of the user's hand.
    if (_touched) return;
    if (!mounted || !_scroll.hasClients || !_list.isAttached || _list.numberOfItems == 0) return;
    _list.jumpToItem(index: _list.numberOfItems - 1, scrollController: _scroll, alignment: 1);
  }

  /// Scrolls to the current match once the list has what it needs for it.
  void _reveal() {
    final state = ref.read(widget.provider);
    final current = state.current;
    if (current == null) return;
    final match = state.matches[current];
    _pin(false);
    _show(match.position);
    if (ref.read(logWrapProvider)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_sideways.hasClients) return;
      final line = ref.read(widget.provider).lines.where((l) => l.seq == match.seq).firstOrNull;
      if (line == null) return;
      final left = _characterWidth(context) * (cellsOf(line.text.substring(0, match.start)) + _prefixCells(line));
      final view = _sideways.position;
      if (left < view.pixels || left > view.pixels + view.viewportDimension * 0.8) {
        _sideways.jumpTo((left - view.viewportDimension / 2).clamp(0, view.maxScrollExtent).toDouble());
      }
    });
  }

  /// Puts the line at [position] in the middle, once it is laid out.
  void _show((int, int) position) => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scroll.hasClients || !_list.isAttached) return;
        final index = findPosition(ref.read(widget.provider).visibleLines, position, (l) => l.position);
        if (index < 0 || index >= _list.numberOfItems) return;
        _list.jumpToItem(index: index, scrollController: _scroll, alignment: 0.5);
      });

  void _setSearching(bool value) {
    setState(() => _searching = value);
    if (value) return;
    final state = ref.read(widget.provider);
    final position = state.current == null ? null : state.matches[state.current!].position;
    _searchCtl.clear();
    _notifier.setSearch('');
    // All lines are back: stay where the match was.
    if (position != null && !_pinned) _show(position);
  }

  /// What stands in front of the text, in characters.
  int _prefixCells(LogLine line) =>
      (ref.read(widget.provider).timestamps && line.timestamp != null ? 27 : 0) +
      (line.from == null ? 0 : cellsOf(line.from!) + 1);

  static double _characterWidth(BuildContext context) {
    final painter = TextPainter(
      text: const TextSpan(text: 'MMMMMMMMMM', style: TextStyle(fontFamily: 'monospace', fontSize: 12)),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = painter.width / 10;
    painter.dispose();
    return width;
  }

  double _widthOf(LogsState state) =>
      _characterWidth(context) * (state.widest + (state.timestamps ? 27 : 0) + 1) + 24;

  Future<void> _copy(LogLine line) async {
    final messenger = ScaffoldMessenger.of(context);
    final stamp = line.timestamp;
    final text = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: MonoText(line.text, maxLines: 3, overflow: TextOverflow.ellipsis,
                style: Theme.of(sheet).textTheme.bodySmall),
          ),
          ListTile(
            leading: const Icon(Icons.copy),
            title: const Text('Copy'),
            onTap: () => Navigator.pop(sheet, line.text),
          ),
          if (stamp != null)
            ListTile(
              leading: const Icon(Icons.schedule),
              title: const Text('Copy with time'),
              onTap: () => Navigator.pop(sheet, '${LogLineView.stampOf(stamp)} ${line.from == null ? '' : '${line.from} '}${line.text}'),
            ),
        ]),
      ),
    );
    if (text == null) return;
    await Clipboard.setData(ClipboardData(text: text));
    messenger.showSnackBar(const SnackBar(content: Text('Copied')));
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(widget.provider);
    final notifier = _notifier;
    final lines = state.visibleLines;
    final wrap = ref.watch(logWrapProvider);
    // The stream waits for the session, so it still reports reconnecting once the session has given up.
    final sessionFailed = ref.watch(sessionProvider.select((s) => s.status == SessionStatus.failed));

    if (_pinned && state.following) WidgetsBinding.instance.addPostFrameCallback((_) => _toNewest());

    final current = state.current == null ? null : state.matches[state.current!];
    final list = NotificationListener<ScrollNotification>(
      onNotification: _onScroll,
      child: SuperListView.builder(
        listController: _list,
        controller: _scroll,
        itemCount: lines.length,
        // Lines keep their widget while older ones drop out above them, so a
        // press stays with the line it began on.
        findChildIndexCallback: (key) {
          final index = findPosition(lines, (key as ValueKey<(int, int)>).value, (l) => l.position);
          return index < 0 ? null : index;
        },
        itemBuilder: (_, i) {
          final line = lines[i];
          return LogLineView(
            key: ValueKey(line.position),
            line: line,
            query: state.search,
            showTimestamp: state.timestamps,
            current: current?.seq == line.seq ? current!.start : null,
            wrap: wrap,
            nameColor: widget.nameColors[line.from],
            onHold: () => _copy(line),
          );
        },
      ),
    );

    return Stack(
      children: [
        Column(
          children: [
            _Controls(
              state: state,
              wrap: wrap,
              searching: _searching,
              onFollow: notifier.setFollowing,
              onTimestamps: notifier.setTimestamps,
              onTail: (value) {
                _pin(true);
                notifier.setTail(value);
              },
              onWrap: ref.read(logWrapProvider.notifier).toggle,
              onSearching: _setSearching,
              onShare: () => SharePlus.instance.share(ShareParams(text: notifier.snapshot())),
            ),
            if (_searching)
              _SearchRow(
                state: state,
                controller: _searchCtl,
                onChanged: (text) {
                  notifier.setSearch(text);
                  _reveal();
                },
                onPrevious: () {
                  notifier.previousMatch();
                  _reveal();
                },
                onNext: () {
                  notifier.nextMatch();
                  _reveal();
                },
                onOnlyMatches: () {
                  notifier.setOnlyMatches(!state.onlyMatches);
                  _reveal();
                },
              ),
            ?widget.header,
            if (state.status == LogsStatus.error)
              LogErrorBanner(message: state.error ?? 'stream error', onRetry: notifier.retry),
            if (state.status == LogsStatus.reconnecting)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(children: [
                  if (sessionFailed)
                    const Icon(Icons.cloud_off, size: 16)
                  else
                    const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 8),
                  Text(sessionFailed ? 'Connection lost' : 'Reconnecting stream...'),
                ]),
              ),
            Expanded(
              child: LayoutBuilder(
                // One tree for both: the list keeps its place when wrapping
                // is switched.
                builder: (context, view) {
                  if (view.maxHeight != _height) {
                    // The keyboard came or went.
                    _height = view.maxHeight;
                    if (_pinned) WidgetsBinding.instance.addPostFrameCallback((_) => _toNewest());
                  }
                  return SingleChildScrollView(
                  controller: _sideways,
                  scrollDirection: Axis.horizontal,
                  physics: wrap ? const NeverScrollableScrollPhysics() : null,
                  child: SizedBox(
                    width: wrap ? view.maxWidth : math.max(view.maxWidth, _widthOf(state)),
                    child: list,
                  ),
                );
                },
              ),
            ),
          ],
        ),
        if (!_pinned)
          Positioned(
            right: 16,
            bottom: 16,
            child: FloatingActionButton.small(
              tooltip: 'Newest line',
              onPressed: () {
                _touched = false; // it can still be rolling
                _pin(true);
                _toNewest();
              },
              child: const Icon(Icons.arrow_downward),
            ),
          ),
      ],
    );
  }
}

class _Controls extends StatelessWidget {
  final LogsState state;
  final bool wrap;
  final bool searching;
  final ValueChanged<bool> onFollow;
  final ValueChanged<bool> onTimestamps;
  final ValueChanged<int?> onTail;
  final VoidCallback onWrap;
  final ValueChanged<bool> onSearching;
  final VoidCallback onShare;
  const _Controls({
    required this.state,
    required this.wrap,
    required this.searching,
    required this.onFollow,
    required this.onTimestamps,
    required this.onTail,
    required this.onWrap,
    required this.onSearching,
    required this.onShare,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Follow',
            icon: Icon(state.following ? Icons.pause : Icons.play_arrow),
            onPressed: () => onFollow(!state.following),
          ),
          IconButton(
            tooltip: 'Timestamps',
            icon: Icon(state.timestamps ? Icons.schedule : Icons.schedule_outlined),
            onPressed: () => onTimestamps(!state.timestamps),
          ),
          PopupMenuButton<int>(
            tooltip: 'Tail',
            icon: const Icon(Icons.format_list_numbered),
            // 0 stands for "all": a null value would read as a dismissed menu.
            onSelected: (v) => onTail(v == 0 ? null : v),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 100, child: Text('Tail 100')),
              PopupMenuItem(value: 500, child: Text('Tail 500')),
              PopupMenuItem(value: 1000, child: Text('Tail 1000')),
              PopupMenuItem(value: 0, child: Text('All')),
            ],
          ),
          IconButton(
            tooltip: wrap ? 'Do not wrap lines' : 'Wrap lines',
            isSelected: wrap,
            icon: const Icon(Icons.wrap_text),
            onPressed: onWrap,
          ),
          IconButton(tooltip: 'Share', icon: const Icon(Icons.ios_share), onPressed: onShare),
          const Spacer(),
          IconButton(
            tooltip: searching ? 'Close search' : 'Search',
            icon: Icon(searching ? Icons.close : Icons.search),
            onPressed: () => onSearching(!searching),
          ),
        ],
      ),
    );
  }
}

class _SearchRow extends StatelessWidget {
  final LogsState state;
  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final VoidCallback onPrevious;
  final VoidCallback onNext;
  final VoidCallback onOnlyMatches;
  const _SearchRow({
    required this.state,
    required this.controller,
    required this.onChanged,
    required this.onPrevious,
    required this.onNext,
    required this.onOnlyMatches,
  });

  @override
  Widget build(BuildContext context) {
    final total = state.matches.length;
    final any = total > 0;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 4),
      child: Row(children: [
        Expanded(
          child: TextField(
            controller: controller,
            autofocus: true,
            autocorrect: false,
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(hintText: 'Search', isDense: true),
            onChanged: onChanged,
          ),
        ),
        if (state.search.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Semantics(
              liveRegion: true,
              child: Text('${any ? state.current! + 1 : 0} of $total', style: Theme.of(context).textTheme.bodySmall),
            ),
          ),
        IconButton(
          tooltip: 'Previous match',
          icon: const Icon(Icons.keyboard_arrow_up),
          onPressed: any ? onPrevious : null,
        ),
        IconButton(
          tooltip: 'Next match',
          icon: const Icon(Icons.keyboard_arrow_down),
          onPressed: any ? onNext : null,
        ),
        IconButton(
          tooltip: 'Only matching lines',
          isSelected: state.onlyMatches,
          icon: const Icon(Icons.filter_alt_outlined),
          selectedIcon: const Icon(Icons.filter_alt),
          onPressed: onOnlyMatches,
        ),
      ]),
    );
  }
}

class LogErrorBanner extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;
  const LogErrorBanner({super.key, required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return MaterialBanner(
      content: Text(message),
      backgroundColor: Theme.of(context).colorScheme.errorContainer,
      actions: [TextButton(onPressed: onRetry, child: const Text('Retry'))],
    );
  }
}
