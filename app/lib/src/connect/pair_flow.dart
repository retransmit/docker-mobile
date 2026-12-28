import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../lock/app_lock.dart';
import '../pairing/pairing_link.dart';
import '../storage/profile_store.dart';
import '../ui/pairing/pair_screen.dart';
import '../ui/pairing/scan_screen.dart';
import 'connection_launcher.dart';
import 'disconnect.dart';

/// Opens the pairing step and connects to what it saved. A connection that is
/// up is left only then: a link opened by mistake costs nothing.
Future<void> pairAndConnect(BuildContext context, WidgetRef ref,
    {PairingLink? link, ConnectionProfile? replacing}) async {
  final saved = await _openPairing(context, link: link, replacing: replacing);
  if (saved != null && context.mounted) await _connectInstead(context, ref, saved);
}

Future<ConnectionProfile?> _openPairing(BuildContext context,
        {PairingLink? link, ConnectionProfile? replacing, bool fromOutside = false}) =>
    Navigator.of(context).push<ConnectionProfile>(
      MaterialPageRoute(builder: (_) => PairScreen(link: link, replacing: replacing, fromOutside: fromOutside)),
    );

/// Connects to [profile], leaving the connection that is up.
Future<void> _connectInstead(BuildContext context, WidgetRef ref, ConnectionProfile profile) async {
  await disconnect(context, ref);
  // Home closed with that, and whoever opened it disconnects as well. Let
  // that happen before the new connection starts, not after.
  await Future<void>.delayed(Duration.zero);
  if (context.mounted) await launchConnection(context, ref, profile);
}

/// Links the system opens the app with, the one that started it included
/// (overridden in tests).
final openedLinksProvider = Provider<Stream<String>>((ref) => AppLinks().stringLinkStream);

/// Takes a `dockermobile://pair` link to the pairing step, wherever the user is.
class PairLinkHost extends ConsumerStatefulWidget {
  const PairLinkHost({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<PairLinkHost> createState() => _PairLinkHostState();
}

class _PairLinkHostState extends ConsumerState<PairLinkHost> {
  StreamSubscription<String>? _sub;

  /// A link opened a screen. Known at once, while the screen counts itself
  /// only when it is built: two links can come before that.
  bool _open = false;

  /// Came while the app was locked, and waits for the unlock.
  String? _waiting;

  @override
  void initState() {
    super.initState();
    _sub = ref.read(openedLinksProvider).listen(_onLink, onError: (_) {});
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _onLink(String text) async {
    if (!mounted || !PairingLink.looksLikeOne(text)) return;
    if (ref.read(appLockProvider).locked) {
      _waiting = text;
      return;
    }
    // Nothing may slip in under the user's finger.
    if (_open || ref.read(pairingInProgressProvider).screens > 0) return;
    final PairingLink link;
    try {
      link = PairingLink.parse(text);
    } on FormatException catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
      return;
    }
    _open = true;
    final ConnectionProfile? saved;
    try {
      saved = await _openPairing(context, link: link, fromOutside: true);
    } finally {
      _open = false;
    }
    if (saved != null && mounted) await _connectInstead(context, ref, saved);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(appLockProvider.select((s) => s.locked), (_, locked) {
      final link = _waiting;
      if (locked || link == null) return;
      _waiting = null;
      _onLink(link);
    });
    return widget.child;
  }
}
