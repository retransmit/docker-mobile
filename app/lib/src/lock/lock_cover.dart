import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../phone/phone.dart';
import 'app_lock.dart';

/// Whether hiding the app in the recent apps blocks screenshots as well.
final screenshotsBlockedProvider = FutureProvider<bool>((ref) {
  final on = ref.watch(appLockProvider.select((s) => s.known && s.settings.on));
  return ref.watch(phoneProvider).hideInRecents(on);
});

/// Goes above the app: it hears of the back button before the app does.
class LockGuard extends ConsumerStatefulWidget {
  final Widget child;
  const LockGuard({super.key, required this.child});

  @override
  ConsumerState<LockGuard> createState() => _LockGuardState();
}

class _LockGuardState extends ConsumerState<LockGuard> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// While it is locked nothing below may close.
  @override
  Future<bool> didPopRoute() async => ref.read(appLockProvider).locked;

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Goes over every page, dialog and sheet. While the app is locked they are
/// all still there and at work, but not drawn, not touched and not read out.
class LockCover extends ConsumerWidget {
  final Widget child;
  const LockCover({super.key, required this.child});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final locked = ref.watch(appLockProvider.select((s) => s.locked));
    ref.watch(screenshotsBlockedProvider);
    return Stack(
      fit: StackFit.expand,
      children: [
        ExcludeFocus(
          excluding: locked,
          child: ExcludeSemantics(
            excluding: locked,
            child: IgnorePointer(ignoring: locked, child: Offstage(offstage: locked, child: child)),
          ),
        ),
        if (locked) const _LockScreen(),
      ],
    );
  }
}

class _LockScreen extends ConsumerWidget {
  const _LockScreen();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lock = ref.watch(appLockProvider);
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surface,
      // Until the setting is read there is nothing to say.
      child: !lock.known
          ? const SizedBox.expand()
          : SafeArea(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.lock_outline, size: 56, color: theme.colorScheme.primary),
                      const SizedBox(height: 16),
                      Text('Docker Mobile is locked', style: theme.textTheme.titleLarge, textAlign: TextAlign.center),
                      if (lock.message != null) ...[
                        const SizedBox(height: 12),
                        Semantics(liveRegion: true, child: Text(lock.message!, textAlign: TextAlign.center)),
                      ],
                      const SizedBox(height: 24),
                      FilledButton.icon(
                        onPressed: lock.asking ? null : () => ref.read(appLockProvider.notifier).unlock(),
                        icon: const Icon(Icons.fingerprint),
                        label: const Text('Unlock'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}
