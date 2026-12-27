import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

import '../api/models/log_line.dart';
import '../session/session_state.dart';
import '../state/log_wrap_provider.dart';
import '../state/logs_notifier.dart';
import '../state/providers.dart';
import 'widgets/log_line_view.dart';
import 'widgets/resource_widgets.dart';

class LogsScreen extends ConsumerWidget {
  final String containerId;
  final String containerName;
  const LogsScreen({super.key, required this.containerId, required this.containerName});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final inspect = ref.watch(containerInspectProvider(containerId));
    return Scaffold(
      appBar: AppBar(title: Text(containerName)),
      body: inspect.when(
        // The inspect only tells the TTY flag. Once the body is up, a reload or a failed refetch
        // must not take the log buffer away; a container that is gone shows in the stream's own
        // error banner.
        skipLoadingOnReload: true,
        skipError: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => _ErrorBanner(
          message: '$e',
          onRetry: () => ref.invalidate(containerInspectProvider(containerId)),
        ),
        data: (info) => _LogsBody(key: ValueKey(info.id), id: containerId, tty: info.tty),
      ),
    );
  }
}

class _LogsBody extends ConsumerStatefulWidget {
  final String id;
  final bool tty;
  const _LogsBody({super.key, required this.id, required this.tty});

  @override
  ConsumerState<_LogsBody> createState() => _LogsBodyState();
}

class _LogsBodyState extends ConsumerState<_LogsBody> {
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

  /// The longest line so far, in characters, up to line [_measured].
  int _widest = 0;
  int _measured = -1;

  ({String id, bool tty}) get _key => (id: widget.id, tty: widget.tty);
  LogsNotifier get _notifier => ref.read(logsProvider(_key).notifier);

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
    final state = ref.read(logsProvider(_key));
    final current = state.current;
    if (current == null) return;
    final match = state.matches[current];
    _pin(false);
    _show(match.seq);
    if (ref.read(logWrapProvider)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_sideways.hasClients) return;
      final line = ref.read(logsProvider(_key)).lines.where((l) => l.seq == match.seq).firstOrNull;
      if (line == null) return;
      final left = _characterWidth(context) * (_cells(line.text.substring(0, match.start)) + _stampCells(line));
      final view = _sideways.position;
      if (left < view.pixels || left > view.pixels + view.viewportDimension * 0.8) {
        _sideways.jumpTo((left - view.viewportDimension / 2).clamp(0, view.maxScrollExtent).toDouble());
      }
    });
  }

  /// Where line [seq] is in [lines], which are in the order of their numbers;
  /// -1 when it is gone.
  static int _indexOf(List<LogLine> lines, int seq) {
    var low = 0, high = lines.length - 1;
    while (low <= high) {
      final middle = (low + high) >> 1;
      final found = lines[middle].seq;
      if (found == seq) return middle;
      found < seq ? low = middle + 1 : high = middle - 1;
    }
    return -1;
  }

  /// Puts line [seq] in the middle, once it is laid out.
  void _show(int seq) => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scroll.hasClients || !_list.isAttached) return;
        final index = _indexOf(ref.read(logsProvider(_key)).visibleLines, seq);
        if (index < 0 || index >= _list.numberOfItems) return;
        _list.jumpToItem(index: index, scrollController: _scroll, alignment: 0.5);
      });

  void _setSearching(bool value) {
    setState(() => _searching = value);
    if (value) return;
    final state = ref.read(logsProvider(_key));
    final seq = state.current == null ? null : state.matches[state.current!].seq;
    _searchCtl.clear();
    _notifier.setSearch('');
    // All lines are back: stay where the match was.
    if (seq != null && !_pinned) _show(seq);
  }

  int _stampCells(LogLine line) => ref.read(logsProvider(_key)).timestamps && line.timestamp != null ? 27 : 0;

  /// How many characters wide [text] is; the letters of some languages, and
  /// emoji, take two.
  static int _cells(String text) {
    var cells = 0;
    for (final c in text.codeUnits) {
      cells += c < 0x1100 || c >= 0xd800 && c < 0xe000 ? 1 : 2;
    }
    return cells;
  }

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

  double _widthOf(List<LogLine> lines) {
    for (var i = lines.length - 1; i >= 0 && lines[i].seq > _measured; i--) {
      final cells = _cells(lines[i].text);
      if (cells > _widest) _widest = cells;
    }
    if (lines.isNotEmpty) _measured = lines.last.seq;
    final stamp = ref.read(logsProvider(_key)).timestamps ? 27 : 0;
    return _characterWidth(context) * (_widest + stamp + 1) + 24;
  }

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
              onTap: () => Navigator.pop(sheet, '${LogLineView.stampOf(stamp)} ${line.text}'),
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
    final state = ref.watch(logsProvider(_key));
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
          final index = _indexOf(lines, (key as ValueKey<int>).value);
          return index < 0 ? null : index;
        },
        itemBuilder: (_, i) {
          final line = lines[i];
          return LogLineView(
            key: ValueKey(line.seq),
            line: line,
            query: state.search,
            showTimestamp: state.timestamps,
            current: current?.seq == line.seq ? current!.start : null,
            wrap: wrap,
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
            if (state.status == LogsStatus.error)
              _ErrorBanner(message: state.error ?? 'stream error', onRetry: notifier.retry),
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
                    width: wrap ? view.maxWidth : math.max(view.maxWidth, _widthOf(state.lines)),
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

class _ErrorBanner extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;
  const _ErrorBanner({required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return MaterialBanner(
      content: Text(message),
      backgroundColor: Theme.of(context).colorScheme.errorContainer,
      actions: [TextButton(onPressed: onRetry, child: const Text('Retry'))],
    );
  }
}
