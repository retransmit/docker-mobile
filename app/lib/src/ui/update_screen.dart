import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../state/providers.dart';
import '../state/update_check.dart';
import '../state/update_notifier.dart';
import 'widgets/resource_widgets.dart';

/// Keeps the screen on, or stops doing so. Several can want it at once: it
/// goes off again when the last one is done.
final keepAwakeProvider = Provider<void Function(bool on)>((ref) {
  var wanted = 0;
  return (on) {
    wanted = on ? wanted + 1 : wanted > 0 ? wanted - 1 : 0;
    unawaited(WakelockPlus.toggle(enable: wanted > 0).catchError((Object _) {}));
  };
});

/// Looks for a newer image of one container and puts it in place. The update
/// itself belongs to the connection and goes on without this page.
class UpdateScreen extends ConsumerStatefulWidget {
  final String containerId;
  final String containerName;

  /// Shows what is under way or was just begun, instead of looking.
  final bool attach;
  const UpdateScreen({super.key, required this.containerId, required this.containerName, this.attach = false});

  @override
  ConsumerState<UpdateScreen> createState() => _UpdateScreenState();
}

class _UpdateScreenState extends ConsumerState<UpdateScreen> {
  late final void Function(bool) _keepAwake = ref.read(keepAwakeProvider);
  bool _awake = false;

  /// The image was removed, or that failed.
  String? _imageNote;

  @override
  void initState() {
    super.initState();
    _keepAwake; // while ref can be used
    if (!widget.attach) {
      Future(() {
        if (mounted) ref.read(updateProvider.notifier).look(widget.containerId, widget.containerName);
      });
    }
  }

  @override
  void dispose() {
    if (_awake) _keepAwake(false);
    super.dispose();
  }

  static bool _busy(UpdateRun? run) =>
      run != null && (run.switching || run.phase == UpdatePhase.downloading);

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
        content: const Text('The update goes on as long as the app stays open. The container list leads back here.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Stay')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Leave')),
        ],
      ),
    );
    if (leave == true && mounted) Navigator.of(context).pop();
  }

  Future<void> _removeImage(String id) async {
    try {
      await ref.read(dockerClientProvider)?.removeImage(id);
      if (mounted) setState(() => _imageNote = 'The old image is removed.');
      ref.invalidate(imagesProvider);
    } catch (e) {
      if (mounted) setState(() => _imageNote = 'The old image stays: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    // After a change of the connection there may be none, or none yet.
    final run = ref.watch(updateProvider) ??
        UpdateRun(oldId: widget.containerId, name: widget.containerName, phase: UpdatePhase.interrupted);
    ref.listen(updateProvider, (_, now) => _stayAwake(_busy(now)));
    if (widget.attach && _busy(run) && !_awake) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _stayAwake(_busy(ref.read(updateProvider)));
      });
    }
    return PopScope(
      canPop: !_busy(run),
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _askToLeave();
      },
      child: Scaffold(
        appBar: AppBar(title: Text('Update ${run.name}')),
        body: ListView(padding: const EdgeInsets.all(16), children: _content(context, run)),
      ),
    );
  }

  List<Widget> _content(BuildContext context, UpdateRun run) {
    final notifier = ref.read(updateProvider.notifier);
    final close = OutlinedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close'));
    switch (run.phase) {
      case UpdatePhase.looking:
        return const [_Working('Asking the registry...')];

      case UpdatePhase.refused:
        return [
          const _Title(Icons.block, 'Cannot be updated here'),
          _Text(run.reason ?? ''),
          close,
        ];

      case UpdatePhase.ready:
        return switch (run.check) {
          UpToDate(:final digest) => [
              const _Title(Icons.check_circle_outline, 'Up to date'),
              _Facts([('Image', run.image), ('Version', shortDigest(digest))]),
              close,
            ],
          CannotCheck(:final reason, :final canPull) => [
              const _Title(Icons.help_outline, 'Could not ask for a newer image'),
              _Text(reason),
              if (canPull) ...[
                _Plan(run.name),
                FilledButton(onPressed: notifier.start, child: const Text('Download anyway')),
                const SizedBox(height: 8),
              ],
              close,
            ],
          UpdateAvailable(:final have, :final newest, :final downloaded) => [
              const _Title(Icons.upgrade, 'A newer image is there'),
              _Facts([
                ('Image', run.image),
                ('You have', shortDigest(have)),
                ('Newest', '${shortDigest(newest)}${downloaded ? ', already downloaded' : ''}'),
              ]),
              _Plan(run.name),
              FilledButton(onPressed: notifier.start, child: const Text('Update')),
              const SizedBox(height: 8),
              close,
            ],
          null => [close],
        };

      case UpdatePhase.downloading:
        final percent = run.progress == null ? '' : ' ${(run.progress! * 100).round()}%';
        return [
          _Working('Downloading$percent', value: run.progress),
          const _Text('The container runs on meanwhile.'),
          OutlinedButton(onPressed: notifier.cancelDownload, child: const Text('Cancel')),
        ];

      case UpdatePhase.working:
        final watching = run.step == UpdateStep.watch;
        return [
          _Working(switch (run.step) {
            UpdateStep.calmOld || UpdateStep.stopOld || UpdateStep.renameOld => 'Stopping the old container...',
            UpdateStep.renameNew || UpdateStep.policyNew || UpdateStep.startNew => 'Starting the new container...',
            UpdateStep.watch => 'Watching the new container... ${run.watched.inSeconds} s',
            UpdateStep.removeOld || UpdateStep.done => 'Removing the old container...',
            _ => 'Preparing the new container...',
          }),
          const _Text('Keep the app open until this is done.'),
          if (watching) ...[
            _Text(run.slow
                ? 'Its health check still says that it is starting. Keep waiting, keep it as it is, or go back. '
                    'It may be changing its data: stopping it in the middle can damage that.'
                : 'If it ends, restarts or becomes unhealthy, the old container comes back by itself.'),
            Wrap(spacing: 8, runSpacing: 8, children: [
              FilledButton.tonal(onPressed: notifier.keepNow, child: const Text('Keep it')),
              OutlinedButton(onPressed: notifier.goBack, child: const Text('Go back')),
            ]),
          ],
        ];

      case UpdatePhase.undoing:
        return [
          const _Working('Going back to the old container...'),
          const _Text('Keep the app open until this is done.'),
          if (run.reason != null) _Text(run.reason!),
        ];

      case UpdatePhase.done:
        return [
          _Title(Icons.check_circle_outline, '${run.name} has the new image'),
          if (run.reason != null) _Text(run.reason!),
          if (_imageNote != null)
            _Text(_imageNote!)
          else if (run.oldImage != null) ...[
            const _Text('The old image is still on the server.'),
            OutlinedButton(onPressed: () => _removeImage(run.oldImage!), child: const Text('Remove the old image')),
            const SizedBox(height: 8),
          ],
          close,
        ];

      case UpdatePhase.undone:
        return [
          _Title(Icons.undo, 'The old container is back${run.oldTrouble == null ? '' : ', but does not run'}'),
          if (run.oldTrouble != null) _Labelled('The old container', run.oldTrouble!),
          if (run.reason != null) _Labelled('Why it went back', run.reason!),
          if (run.log.isNotEmpty) _Log(run.log),
          close,
        ];

      case UpdatePhase.failed:
        return [
          const _Title(Icons.error_outline, 'The update did not work'),
          _Text(run.reason ?? ''),
          if (run.log.isNotEmpty) _Log(run.log),
          close,
        ];

      case UpdatePhase.interrupted:
        return [
          const _Title(Icons.cloud_off, 'The connection has ended'),
          const _Text('Connect again. If something is left to do, the container list shows it at the top.'),
          close,
        ];
    }
  }
}

class _Title extends StatelessWidget {
  final IconData icon;
  final String text;
  const _Title(this.icon, this.text);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Row(children: [
          Icon(icon, size: 28, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 12),
          Expanded(child: Semantics(liveRegion: true, child: Text(text, style: Theme.of(context).textTheme.titleLarge))),
        ]),
      );
}

class _Text extends StatelessWidget {
  final String text;
  const _Text(this.text);

  @override
  Widget build(BuildContext context) =>
      Padding(padding: const EdgeInsets.only(bottom: 16), child: SelectableText(text));
}

class _Labelled extends StatelessWidget {
  final String label, text;
  const _Labelled(this.label, this.text);

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(label, style: Theme.of(context).textTheme.bodySmall),
        _Text(text),
      ]);
}

class _Working extends StatelessWidget {
  final String text;
  final double? value;
  const _Working(this.text, {this.value});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(text, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          LinearProgressIndicator(value: value),
        ]),
      );
}

class _Facts extends StatelessWidget {
  final List<(String, String)> facts;
  const _Facts(this.facts);

  @override
  Widget build(BuildContext context) => Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (final (label, value) in facts) ...[
              Text(label, style: Theme.of(context).textTheme.bodySmall),
              MonoText(value),
              const SizedBox(height: 8),
            ],
          ]),
        ),
      );
}

/// What will happen, before it does.
class _Plan extends StatelessWidget {
  final String name;
  const _Plan(this.name);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final line in [
            'The new container gets the same settings and volumes.',
            '$name is down for a few seconds.',
            'The old container is removed only when the new one runs. Otherwise it comes back.',
            'That brings back the container, not its data: if the new version changes its database, '
                'the old one may not work with it any more.',
            'Compose files are not changed.',
            'If this phone reaches the server through $name, for example a VPN or a proxy, do not update it here: '
                'the connection would end half way.',
          ])
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('-  '),
                Expanded(child: Text(line)),
              ]),
            ),
        ]),
      );
}

class _Log extends StatelessWidget {
  final List<String> lines;
  const _Log(this.lines);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('The last lines of the new one', style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 4),
          SelectableText(lines.join('\n'), style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
        ]),
      );
}
