import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../connect/disconnect.dart';
import '../../connect/pair_flow.dart';
import '../../session/session_state.dart';
import '../../state/providers.dart';

/// Shows the session's reconnect progress or failure; nothing otherwise.
class SessionBanner extends ConsumerWidget {
  const SessionBanner({super.key, this.navigatorKey});

  /// The app's navigator when the banner sits above it (see
  /// [SessionBannerHost]); otherwise the nearest navigator is used.
  final GlobalKey<NavigatorState>? navigatorKey;

  /// Whether the banner shows anything for [status].
  static bool showsFor(SessionStatus status) => switch (status) {
        SessionStatus.reconnecting || SessionStatus.failed => true,
        SessionStatus.disconnected || SessionStatus.connecting || SessionStatus.connected => false,
      };

  /// Leaves the session first: it cannot come back, and with it this banner
  /// goes.
  Future<void> _pairAgain(BuildContext context, WidgetRef ref) async {
    final profile = ref.read(sessionProvider).profile;
    final navigator = navigatorKey?.currentState ?? Navigator.of(context);
    await disconnect(context, ref, navigator: navigator);
    if (navigator.mounted) await pairAndConnect(navigator.context, ref, replacing: profile);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (status, attempt, error, removed) =
        ref.watch(sessionProvider.select((s) => (s.status, s.attempt, s.error, s.removedFromAgent)));
    final scheme = Theme.of(context).colorScheme;
    switch (status) {
      case SessionStatus.reconnecting:
        final max = ref.watch(reconnectPolicyProvider).maxAttempts;
        return Material(
          color: scheme.secondaryContainer,
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 8, 2),
              child: Row(
                children: [
                  const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Semantics(
                      container: true,
                      liveRegion: true,
                      child: Text(
                        'Reconnecting... (attempt $attempt of $max)',
                        style: TextStyle(color: scheme.onSecondaryContainer),
                      ),
                    ),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(foregroundColor: scheme.onSecondaryContainer),
                    onPressed: () => disconnect(context, ref, navigator: navigatorKey?.currentState),
                    child: const Text('Disconnect'),
                  ),
                ],
              ),
            ),
          ),
        );
      case SessionStatus.failed:
        return Material(
          color: scheme.errorContainer,
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 8, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.cloud_off, color: scheme.onErrorContainer),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Semantics(
                          container: true,
                          liveRegion: true,
                          child: Text(
                            error?.message ?? 'Connection lost',
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: scheme.onErrorContainer),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        style: TextButton.styleFrom(foregroundColor: scheme.onErrorContainer),
                        onPressed: removed
                            ? () => _pairAgain(context, ref)
                            : () => ref.read(sessionProvider.notifier).retry(),
                        child: Text(removed ? 'Pair again' : 'Retry'),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(foregroundColor: scheme.onErrorContainer),
                        onPressed: () => disconnect(context, ref, navigator: navigatorKey?.currentState),
                        child: const Text('Disconnect'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      case SessionStatus.disconnected:
      case SessionStatus.connecting:
      case SessionStatus.connected:
        return const SizedBox.shrink();
    }
  }
}

/// Puts the [SessionBanner] above every route, so a lost connection shows
/// (and can be retried) on whatever screen the user is on.
class SessionBannerHost extends ConsumerWidget {
  const SessionBannerHost({super.key, required this.navigatorKey, required this.child});

  /// The app's navigator, which is [child].
  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final visible = ref.watch(sessionProvider.select((s) => SessionBanner.showsFor(s.status)));
    return Column(
      children: [
        SessionBanner(navigatorKey: navigatorKey),
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeTop: visible, // the banner already sits under the status bar
            // A route hides from screen readers whatever was painted before
            // it, up to the nearest container: without one, the banner too.
            child: Semantics(container: true, explicitChildNodes: true, child: child),
          ),
        ),
      ],
    );
  }
}
