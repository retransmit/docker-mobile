import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models/container_detail.dart';
import '../state/container_actions.dart';
import '../state/container_limits.dart';
import '../state/providers.dart';
import 'widgets/container_sheet.dart';
import 'widgets/error_view.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/skeletons.dart';
import 'widgets/write_gate.dart';

const _mb = 1024 * 1024;

/// Memory, CPUs, processes and restart policy of a container as it runs.
class ContainerLimitsScreen extends ConsumerStatefulWidget {
  final String containerId, containerName;
  const ContainerLimitsScreen({super.key, required this.containerId, required this.containerName});

  @override
  ConsumerState<ContainerLimitsScreen> createState() => _ContainerLimitsScreenState();
}

class _ContainerLimitsScreenState extends ConsumerState<ContainerLimitsScreen> {
  final _memory = TextEditingController(), _cpus = TextEditingController(), _pids = TextEditingController(), _retries = TextEditingController();
  String _restart = 'no';

  /// What the fields were filled from; a change made elsewhere fills them anew.
  ContainerLimits? _from;
  String? _problem;

  @override
  void dispose() {
    for (final c in [_memory, _cpus, _pids, _retries]) {
      c.dispose();
    }
    super.dispose();
  }

  static String _number(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2).replaceFirst(RegExp(r'0+$'), '');

  void _fill(ContainerLimits l) {
    _from = l;
    _memory.text = l.memory == null ? '' : _number(l.memory! / _mb);
    _cpus.text = l.nanoCpus == null ? '' : _number(l.nanoCpus! / 1e9);
    _pids.text = l.pids?.toString() ?? '';
    _retries.text = l.retries == 0 ? '' : '${l.retries}';
    _restart = kRestartPolicies.contains(l.restart) ? l.restart : 'no';
  }

  /// The number of a field; null when blank. [same] is kept when its text was
  /// not touched, so that rounding for the screen changes nothing.
  int? _read(TextEditingController field, String what, double unit, int? same) {
    final text = field.text.trim().replaceFirst(',', '.');
    if (text.isEmpty) return null;
    if (same != null && text == _number(same / unit)) return same;
    final value = double.tryParse(text);
    if (value == null || !value.isFinite || value < 0 || value > 1e9) throw FormatException('"$what" has to be a number.');
    return (value * unit).round();
  }

  Future<void> _apply(ContainerDetail c, ServerSize server, int? memoryNow) async {
    FocusScope.of(context).unfocus();
    final from = c.limits;
    final ContainerLimits to;
    try {
      to = ContainerLimits(
        memory: _read(_memory, 'Memory', _mb.toDouble(), from.memory),
        nanoCpus: _read(_cpus, 'CPUs', 1e9, from.nanoCpus),
        pids: _read(_pids, 'Processes', 1, from.pids),
        restart: _restart,
        retries: _read(_retries, 'Tries', 1, from.retries) ?? 0,
      );
    } on FormatException catch (e) {
      return setState(() => _problem = e.message);
    }
    final why = whyNotLimits(from, to, server);
    if (why != null) return setState(() => _problem = why);
    final body = updateFor(from: from, to: to, server: server);
    setState(() => _problem = body.isEmpty ? 'Nothing was changed.' : null);
    if (body.isEmpty) return;

    final warnings = limitWarnings(from: from, body: body, memoryNow: memoryNow, isAgent: looksLikeAgent(c.image, c.labels));
    if (warnings.isNotEmpty) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Change it?'),
          content: SingleChildScrollView(child: Text(warnings.join('\n\n'))),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Change')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    final client = ref.read(dockerClientProvider);
    if (client == null) return;
    var told = const <String>[];
    await runContainerAction(context, widget.containerId, () async => told = await client.updateContainer(widget.containerId, body),
        name: widget.containerName, doing: 'Changing...', done: 'changed');
    if (!mounted) return;
    ref.invalidate(memoryNowProvider(widget.containerId));
    if (told.isNotEmpty) setState(() => _problem = 'Docker says: ${told.join('\n')}');
  }

  @override
  Widget build(BuildContext context) {
    final detail = ref.watch(containerDetailProvider(widget.containerId));
    final size = ref.watch(serverSizeProvider);
    final memoryNow = ref.watch(memoryNowProvider(widget.containerId)).valueOrNull;
    final busy = ref.watch(containerActionsProvider.select((all) => all[widget.containerId]))?.isNotEmpty ?? false;
    final readOnly = ref.watch(readOnlyProvider);
    final error = detail.valueOrNull == null ? detail.error : size.valueOrNull == null ? size.error : null;
    final c = detail.valueOrNull, server = size.valueOrNull;
    if (c != null) {
      final l = c.limits, f = _from;
      if (f == null ||
          (f.memory, f.nanoCpus, f.pids, f.restart, f.retries) != (l.memory, l.nanoCpus, l.pids, l.restart, l.retries)) {
        _fill(l);
      }
    }
    final small = Theme.of(context).textTheme.bodySmall;

    Widget field(TextEditingController text, String label, IconData icon, String now, {String? all}) => Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            TextField(
              controller: text,
              enabled: !readOnly,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(labelText: label, hintText: 'No limit', prefixIcon: Icon(icon), helperText: now, helperMaxLines: 3),
            ),
            if (all != null && !readOnly)
              TextButton(onPressed: () => setState(() => text.text = all), child: const Text('Everything the server has')),
          ]),
        );

    return Scaffold(
      appBar: AppBar(title: const Text('Limits and restart')),
      body: c == null || server == null
          ? error == null
              ? const SkeletonCards()
              : ErrorView(
                  error: error,
                  onRetry: () {
                    ref.invalidate(containerDetailProvider(widget.containerId));
                    ref.invalidate(serverSizeProvider);
                  },
                  busy: detail.isRefreshing || size.isRefreshing)
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (busy) const Padding(padding: EdgeInsets.only(bottom: 12), child: LinearProgressIndicator()),
                Text('Changes count at once, without a restart.', style: small),
                const SizedBox(height: 16),
                field(
                  _memory,
                  'Memory in MB',
                  Icons.memory,
                  [
                    if (memoryNow != null) 'Uses ${formatImageSize(memoryNow)} now.',
                    'The server has ${formatImageSize(server.memory)}.',
                    if (c.limits.memory != null) 'Blank means all of it.',
                  ].join(' '),
                  all: c.limits.memory == null ? null : '${server.memory ~/ _mb}',
                ),
                field(_cpus, 'CPUs', Icons.speed, 'The server has ${server.cpus}. 0.5 is half of one.${c.limits.nanoCpus == null ? '' : ' Blank means all of them.'}',
                    all: c.limits.nanoCpus == null ? null : '${server.cpus}'),
                field(_pids, 'Processes', Icons.account_tree_outlined, 'How many can run in it at once.'),
                DropdownButtonFormField<String>(
                  key: ValueKey(_restart),
                  initialValue: _restart,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Start again by itself'),
                  items: const [
                    DropdownMenuItem(value: 'no', child: Text('Never')),
                    DropdownMenuItem(value: 'on-failure', child: Text('After an error')),
                    DropdownMenuItem(value: 'unless-stopped', child: Text('Always, unless you stopped it')),
                    DropdownMenuItem(value: 'always', child: Text('Always')),
                  ],
                  onChanged: readOnly ? null : (v) => setState(() => _restart = v!),
                ),
                if (_restart == 'on-failure')
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: TextField(
                      controller: _retries,
                      enabled: !readOnly,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: 'At most this many tries', hintText: 'No limit'),
                    ),
                  ),
                if (_problem != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(_problem!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                    ),
                  ),
                const SizedBox(height: 24),
                WriteGate(
                  child: FilledButton(onPressed: busy ? null : () => _apply(c, server, memoryNow), child: const Text('Change')),
                ),
                const SizedBox(height: 16),
                Text(
                  'An update in this app keeps these settings.'
                  '${c.stack == null ? '' : ' It belongs to the stack "${c.stack}": the next time you run Compose there, it can put back what its file says.'}',
                  style: small,
                ),
              ],
            ),
    );
  }
}
