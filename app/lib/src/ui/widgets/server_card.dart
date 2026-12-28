import 'package:flutter/material.dart';

import '../../state/server_status.dart';
import '../../storage/credential_store.dart';
import '../../storage/last_seen_store.dart';
import '../../storage/profile_store.dart';
import '../../theme/app_theme.dart';
import 'resource_widgets.dart';

enum ServerMenu { edit, pair, delete }

/// One saved connection in the list.
class ServerCard extends StatelessWidget {
  final ConnectionProfile profile;

  /// Whether something answers at its address; null while that is not known.
  final bool? reach;
  final LastSeen? seen;
  final bool connecting;
  final String? error;

  /// Set when the agent has removed this phone.
  final VoidCallback? onPairAgain;
  final VoidCallback? onTap;
  final void Function(ServerMenu choice)? onMenu;

  const ServerCard({
    super.key,
    required this.profile,
    this.reach,
    this.seen,
    this.connecting = false,
    this.error,
    this.onPairAgain,
    this.onTap,
    this.onMenu,
  });

  static String _seenText(LastSeen seen) {
    final age = ageText(DateTime.now().difference(seen.at));
    return [
      seen.containers == 1 ? '1 container' : '${seen.containers} containers',
      if (seen.problems > 0) seen.problems == 1 ? '1 problem' : '${seen.problems} problems',
      ?age,
    ].join(', ');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final small = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final agent = profile.agent;
    final (icon, kind) = switch (profile.kind) {
      ConnectionKind.agent => (Icons.dns, 'Agent'),
      ConnectionKind.tls => (Icons.lock, 'TLS'),
      ConnectionKind.ssh => (Icons.terminal, 'SSH'),
    };
    return Card(
      child: ListTile(
        contentPadding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
        leading: SizedBox(
          width: 48,
          height: 48,
          child: connecting
              ? const Center(
                  child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                )
              : Stack(
                  children: [
                    LeadingAvatar(icon: icon),
                    if (reach != null) Positioned(right: 0, bottom: 0, child: _ReachDot(reach!)),
                  ],
                ),
        ),
        title: Text(profile.name, style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            MonoText(profile.address, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
            if (seen != null)
              Padding(padding: const EdgeInsets.only(top: 2), child: Text(_seenText(seen!), style: small)),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 4, children: [
              MetaChip(kind),
              if (agent != null)
                agent.isEncrypted
                    ? const MetaChip('Encrypted', icon: Icons.lock_outline)
                    : MetaChip('Not encrypted', icon: Icons.lock_open, color: StatusColors.of(context).paused),
              if (agent?.role == AgentRole.readonly) const MetaChip('Read-only', icon: Icons.visibility),
            ]),
            if (error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(error!, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
              ),
            if (onPairAgain != null) TextButton(onPressed: onPairAgain, child: const Text('Pair again')),
          ],
        ),
        onTap: onTap,
        trailing: PopupMenuButton<ServerMenu>(
          enabled: onMenu != null,
          onSelected: (choice) => onMenu?.call(choice),
          itemBuilder: (_) => [
            const PopupMenuItem(value: ServerMenu.edit, child: Text('Edit')),
            if (profile.kind == ConnectionKind.agent)
              const PopupMenuItem(value: ServerMenu.pair, child: Text('Pair again')),
            const PopupMenuItem(value: ServerMenu.delete, child: Text('Delete')),
          ],
        ),
      ),
    );
  }
}

/// Filled when the server answers, a ring when not, so that it does not take
/// colour to tell them apart.
class _ReachDot extends StatelessWidget {
  final bool answers;
  const _ReachDot(this.answers);

  @override
  Widget build(BuildContext context) {
    final status = StatusColors.of(context);
    final card = Theme.of(context).colorScheme.surfaceContainerHigh;
    return Semantics(
      label: answers ? 'Answers' : 'No answer',
      child: Container(
        width: 16,
        height: 16,
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(color: card, shape: BoxShape.circle),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: answers ? status.running : card,
            shape: BoxShape.circle,
            border: answers ? null : Border.all(color: status.stopped, width: 2.5),
          ),
        ),
      ),
    );
  }
}
