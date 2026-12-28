import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../compose/compose_file.dart';
import '../compose/stack_plan.dart';
import '../state/compose_notifier.dart';
import '../theme/app_theme.dart';
import 'update_screen.dart' show keepAwakeProvider;
import 'widgets/resource_widgets.dart';
import 'widgets/write_gate.dart';

/// What keeps a file from being used, each with the way to its line.
class ProblemList extends StatelessWidget {
  final List<Problem> problems;
  final void Function(int line)? onLine;
  const ProblemList(this.problems, {super.key, this.onLine});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      color: scheme.errorContainer,
      margin: const EdgeInsets.only(bottom: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (final p in problems)
          ListTile(
            dense: true,
            textColor: scheme.onErrorContainer,
            iconColor: scheme.onErrorContainer,
            leading: const Icon(Icons.error_outline),
            title: Text(p.text),
            subtitle: p.line == null ? null : Text('Line ${p.line}'),
            onTap: p.line == null || onLine == null ? null : () => onLine!(p.line!),
          ),
      ]),
    );
  }
}

/// Shows what a Compose file will make, and makes it. The making belongs to
/// the connection; without a [plan] this shows the one that is under way.
class ComposeReviewScreen extends ConsumerStatefulWidget {
  final StackPlan? plan;

  /// The file, for the user to keep.
  final String? text;
  const ComposeReviewScreen({super.key, this.plan, this.text});

  @override
  ConsumerState<ComposeReviewScreen> createState() => _ComposeReviewScreenState();
}

class _ComposeReviewScreenState extends ConsumerState<ComposeReviewScreen> {
  late final void Function(bool) _keepAwake = ref.read(keepAwakeProvider);
  bool _awake = false;

  @override
  void initState() {
    super.initState();
    _keepAwake; // while ref can be used
    if (widget.plan == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _stayAwake(ref.read(composeProvider)?.busy ?? false);
      });
    }
  }

  @override
  void dispose() {
    if (_awake) _keepAwake(false);
    super.dispose();
  }

  void _stayAwake(bool on) {
    if (on == _awake) return;
    _awake = on;
    _keepAwake(on);
  }

  Future<void> _askToLeave() async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Leave this page?'),
        content: const Text('The work goes on as long as the app stays open. The + in the container list leads back here.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Stay')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Leave')),
        ],
      ),
    );
    if (leave == true && mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final current = ref.watch(composeProvider);
    ref.listen(composeProvider, (_, now) => _stayAwake(now?.busy ?? false));
    final plan = widget.plan ?? current?.plan;
    final run = widget.plan == null || identical(current?.plan, widget.plan) ? current : null;
    return PopScope(
      canPop: !(run?.busy ?? false),
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _askToLeave();
      },
      child: Scaffold(
        appBar: AppBar(title: Text(plan?.name ?? 'Compose file')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: run != null
              ? _progress(run)
              : plan != null
                  ? _review(plan)
                  : const [_Say('The connection ended. The container list shows what is there.')],
        ),
        bottomNavigationBar: run == null && plan != null
            ? SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                  child: WriteGate(
                    child: FilledButton(
                      onPressed: plan.problems.isEmpty ? () => ref.read(composeProvider.notifier).start(plan) : null,
                      child: const Text('Create'),
                    ),
                  ),
                ),
              )
            : null,
      ),
    );
  }

  // Before.

  List<Widget> _review(StackPlan plan) => [
        if (plan.problems.isNotEmpty) ProblemList(plan.problems),
        if (plan.warnings.isNotEmpty) _Warnings(plan.warnings),
        for (final s in plan.services) _ServiceCard(s),
        for (final (title, icon, all) in [('Networks', Icons.hub_outlined, plan.networks), ('Volumes', Icons.storage_outlined, plan.volumes)])
          if (all.isNotEmpty)
            Card(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Text(title, style: Theme.of(context).textTheme.titleSmall),
                ),
                for (final r in all)
                  ListTile(
                    dense: true,
                    leading: Icon(icon),
                    title: Text(r.name),
                    subtitle: _settings(r) == null ? null : Text(_settings(r)!),
                    trailing: MetaChip(r.there ? 'already there' : 'new'),
                  ),
              ]),
            ),
      ];

  /// What the file sets for a network or a volume.
  static String? _settings(PlannedResource r) {
    final set = [
      for (final MapEntry(:key, :value) in r.resource.body.entries)
        if (key != 'Name' && value != false && !(value is Map && value.isEmpty)) '$key: ${value is String ? value : jsonEncode(value)}',
    ];
    return set.isEmpty ? null : set.join('\n');
  }

  // During and after.

  List<Widget> _progress(ComposeRun run) {
    final notifier = ref.read(composeProvider.notifier);
    Widget close(String label) => OutlinedButton(
          onPressed: () {
            notifier.clear();
            Navigator.of(context).pop(true);
          },
          child: Text(label),
        );
    final all = run.plan.services.length;
    switch (run.phase) {
      case ComposePhase.making || ComposePhase.removing:
        return [
          LinearProgressIndicator(value: run.progress),
          const SizedBox(height: 16),
          Semantics(liveRegion: true, child: Text(run.step, style: Theme.of(context).textTheme.titleMedium)),
          const SizedBox(height: 8),
          if (run.phase == ComposePhase.making) _Say('${run.started.length} of $all started. Keep the app open until this is done.'),
          OutlinedButton(onPressed: notifier.stop, child: const Text('Stop')),
        ];
      case ComposePhase.failed:
        return [
          _Heading(Icons.error_outline, run.removal ? 'Not everything is removed' : 'Not finished'),
          _Say(run.reason ?? ''),
          _Say(run.removal ? 'The rest is still there.' : 'What was made so far is still there.'),
          if (!run.removal) ...[
            FilledButton(onPressed: notifier.tryAgain, child: const Text('Try again')),
            const SizedBox(height: 8),
          ],
          OutlinedButton(onPressed: notifier.removeMade, child: Text(run.removal ? 'Go on removing' : 'Remove what was made')),
          const SizedBox(height: 8),
          close('Leave it as it is'),
        ];
      case ComposePhase.removed:
        return [
          const _Heading(Icons.delete_outline, 'Removed'),
          const _Say('The containers and networks that were made are gone again.'),
          if (run.volumesLeft.isNotEmpty) _Say('These volumes stay, in case there is something in them: ${run.volumesLeft.join(', ')}'),
          if (widget.text != null) ...[
            FilledButton(
              onPressed: () {
                notifier.clear();
                Navigator.of(context).pop(false);
              },
              child: const Text('Back to the text'),
            ),
            const SizedBox(height: 8),
          ],
          close('Close'),
        ];
      case ComposePhase.done:
        return [
          _Heading(run.reason == null ? Icons.check_circle_outline : Icons.warning_amber, run.reason == null ? 'Everything runs' : 'Made, but look at this'),
          if (run.reason != null) _Say(run.reason!),
          _Say('${all == 1 ? 'One container is' : '$all containers are'} in the list now.'),
          const _Say('The app does not save this file on the server. Keep it yourself. If you put it there later, use the name of the stack for its folder.'),
          if (widget.text != null) ...[
            OutlinedButton.icon(
              onPressed: () {
                unawaited(Clipboard.setData(ClipboardData(text: widget.text!)));
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Compose file copied')));
              },
              icon: const Icon(Icons.copy),
              label: const Text('Copy the file'),
            ),
            const SizedBox(height: 8),
          ],
          FilledButton(
            onPressed: () {
              notifier.clear();
              Navigator.of(context).pop(true);
            },
            child: const Text('Done'),
          ),
        ];
      case ComposePhase.interrupted:
        return [
          const _Heading(Icons.link_off, 'The connection ended'),
          const _Say('What was made so far is still there. The container list shows it.'),
          close('Close'),
        ];
    }
  }
}

class _Heading extends StatelessWidget {
  final IconData icon;
  final String text;
  const _Heading(this.icon, this.text);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Row(children: [
          Icon(icon),
          const SizedBox(width: 12),
          Expanded(child: Text(text, style: Theme.of(context).textTheme.titleLarge)),
        ]),
      );
}

class _Say extends StatelessWidget {
  final String text;
  const _Say(this.text);

  @override
  Widget build(BuildContext context) => Padding(padding: const EdgeInsets.only(bottom: 16), child: Text(text));
}

class _Warnings extends StatelessWidget {
  final List<String> warnings;
  const _Warnings(this.warnings);

  @override
  Widget build(BuildContext context) {
    final color = StatusColors.of(context).paused;
    return Card(
      color: color.withValues(alpha: 0.15),
      margin: const EdgeInsets.only(bottom: 16),
      child: Column(children: [
        for (final w in warnings) ListTile(dense: true, leading: Icon(Icons.warning_amber, color: color), title: Text(w)),
      ]),
    );
  }
}

class _ServiceCard extends StatefulWidget {
  final PlannedService planned;
  const _ServiceCard(this.planned);

  @override
  State<_ServiceCard> createState() => _ServiceCardState();
}

class _ServiceCardState extends State<_ServiceCard> {
  bool _values = false;

  static const _shown = {'Binds', 'Mounts', 'PortBindings', 'RestartPolicy', 'NetworkMode'};
  static const _hidden = {'Image', 'HostConfig', 'Env', 'ExposedPorts', 'NetworkingConfig'};

  static List<String> _ports(Map<String, dynamic> host) => [
        for (final MapEntry(key: inside, value: all) in (host['PortBindings'] as Map? ?? const {}).entries)
          for (final b in (all as List).cast<Map>())
            '${(b['HostIp'] as String? ?? '').isEmpty ? '' : '${b['HostIp']}:'}'
                '${b['HostPort'] == '' ? 'any free port' : b['HostPort']} to ${'$inside'.replaceFirst('/tcp', '')}',
      ];

  static List<String> _volumes(Map<String, dynamic> host) => [
        for (final b in (host['Binds'] as List? ?? const []).cast<String>())
          if (b.split(':') case [final from, final to, final how])
            '$from to $to${[for (final o in how.split(',')) if (o != 'rw') ', ${o == 'ro' ? 'read only' : o}'].join()}',
        for (final m in (host['Mounts'] as List? ?? const []).cast<Map>())
          '${m['Source'] ?? (m['Type'] == 'tmpfs' ? 'memory' : 'a volume without a name')} to ${m['Target']}${m['ReadOnly'] == true ? ', read only' : ''}'
              '${[for (final o in ['BindOptions', 'VolumeOptions', 'TmpfsOptions']) if (m[o] != null) ', ${jsonEncode(m[o])}'].join()}',
      ];

  @override
  Widget build(BuildContext context) {
    final s = widget.planned.service;
    final host = s.host;
    final theme = Theme.of(context);
    Widget row(String what, List<String> values) => values.isEmpty
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(what, style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
              for (final v in values) MonoText(v, style: theme.textTheme.bodySmall),
            ]),
          );
    final policy = host['RestartPolicy'] as Map?;
    final env = (s.body['Env'] as List? ?? const []).cast<String>();
    final more = <String>[
      for (final MapEntry(key: other, value: d) in s.dependsOn.entries)
        'Waits for $other${switch (d.condition) { 'service_healthy' => ' to be healthy', 'service_completed_successfully' => ' to finish', _ => '' }}',
      for (final MapEntry(key: network, value: endpoint) in s.networks.entries)
        for (final part in [
          for (final a in endpoint['Aliases'] as List)
            if (a != s.containerName && a != s.name) 'also called $a',
          for (final ip in (endpoint['IPAMConfig'] as Map? ?? const {}).values) 'address $ip',
          if (endpoint['MacAddress'] != null) 'MAC address ${endpoint['MacAddress']}',
        ])
          'In $network: $part',
      for (final MapEntry(:key, :value) in {
        for (final e in s.body.entries) if (!_hidden.contains(e.key)) e.key: e.value,
        for (final e in host.entries) if (!_shown.contains(e.key)) e.key: e.value,
      }.entries)
        if (!(value is Map && value.isEmpty)) '$key: ${value is String ? value : jsonEncode(value)}',
    ];
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(s.containerName, style: theme.textTheme.titleMedium),
          MonoText(s.image, style: theme.textTheme.bodySmall),
          if (widget.planned.download)
            const Align(alignment: Alignment.centerLeft, child: Padding(padding: EdgeInsets.only(top: 6), child: MetaChip('will be downloaded', icon: Icons.download))),
          row('Ports', _ports(host)),
          row('Volumes', _volumes(host)),
          row('Networks', s.networks.isEmpty ? ['${host['NetworkMode'] ?? ''}'] : s.networks.keys.toList()),
          row('Restart', [
            policy == null || policy['Name'] == 'no'
                ? 'never by itself'
                : '${policy['Name']}${policy['MaximumRetryCount'] == null ? '' : ', at most ${policy['MaximumRetryCount']} times'}',
          ]),
          if (env.isNotEmpty)
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: row('Environment', [for (final e in env) _values ? e : e.split('=').first])),
              IconButton(
                tooltip: _values ? 'Hide the values' : 'Show the values',
                icon: Icon(_values ? Icons.visibility : Icons.visibility_off),
                onPressed: () => setState(() => _values = !_values),
              ),
            ]),
          if (more.isNotEmpty)
            Theme(
              data: theme.copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('More'),
                expandedCrossAxisAlignment: CrossAxisAlignment.start,
                childrenPadding: const EdgeInsets.only(bottom: 8),
                children: [for (final m in more) MonoText(m, style: theme.textTheme.bodySmall)],
              ),
            ),
        ]),
      ),
    );
  }
}
