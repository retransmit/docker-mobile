import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../pairing/pairing_link.dart';
import '../storage/profile_store.dart';
import '../ui/pairing/pair_screen.dart';
import 'connection_launcher.dart';
import 'disconnect.dart';

/// Opens the pairing step and connects to what it saved. A connection that is
/// up is left only then: a link opened by mistake costs nothing.
Future<void> pairAndConnect(BuildContext context, WidgetRef ref,
    {PairingLink? link, ConnectionProfile? replacing}) async {
  final saved = await _openPairing(context, link: link, replacing: replacing);
  if (saved != null && context.mounted) await _connectInstead(context, ref, saved);
}

Future<ConnectionProfile?> _openPairing(BuildContext context, {PairingLink? link, ConnectionProfile? replacing}) =>
    Navigator.of(context).push<ConnectionProfile>(
      MaterialPageRoute(builder: (_) => PairScreen(link: link, replacing: replacing)),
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
  bool _open = false;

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
    // One at a time: a second link must not slip in under the user's finger.
    if (!mounted || _open || !PairingLink.looksLikeOne(text)) return;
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
      saved = await _openPairing(context, link: link);
    } finally {
      _open = false;
    }
    if (saved != null && mounted) await _connectInstead(context, ref, saved);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
