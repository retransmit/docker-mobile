import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

/// Wraps what changes something on the daemon. On a phone with read-only
/// access it is dimmed, cannot be used, and says why when it is tapped. The
/// agent would refuse the request in any case.
class WriteGate extends ConsumerWidget {
  const WriteGate({super.key, required this.child});

  final Widget child;

  static const message = 'This phone has read-only access';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(readOnlyProvider)) return child;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text(message))),
      child: ExcludeFocus(child: Opacity(opacity: 0.4, child: IgnorePointer(child: child))),
    );
  }
}
