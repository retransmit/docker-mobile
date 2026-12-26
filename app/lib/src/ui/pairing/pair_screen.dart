import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../pairing/pairing_client.dart';
import '../../pairing/pairing_link.dart';
import '../../pairing/pairing_proof.dart';
import '../../state/providers.dart';
import '../../storage/credential_store.dart';
import '../../storage/profile_store.dart';
import '../../transport/server_identity.dart';
import '../route_is_open.dart';
import '../widgets/app_text_field.dart';
import 'scan_screen.dart';

/// Pairs with an agent (overridden with a fake in tests).
final pairProvider = Provider<PairFunction>((ref) => pairWithAgent);

/// The last step before pairing: what is known about the agent, and what is
/// still to be entered. Nothing is sent before the user taps Pair.
///
/// With a [link], from a scan or opened by the system, the code and the
/// agent's identity are settled. Without one the user types address and code.
/// Saves the connection and returns it. [replacing] is the connection that is
/// paired again.
class PairScreen extends ConsumerStatefulWidget {
  const PairScreen({super.key, this.link, this.replacing});

  final PairingLink? link;
  final ConnectionProfile? replacing;

  @override
  ConsumerState<PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends ConsumerState<PairScreen> {
  late PairingLink? _link = widget.link;
  final _host = TextEditingController();
  final _port = TextEditingController();
  final _code = TextEditingController();
  final _name = TextEditingController();
  final _device = TextEditingController(text: Platform.isIOS ? 'iPhone' : 'Android phone');
  PairingSecurity _security = PairingSecurity.agentCertificate;
  bool _acceptPlain = false;
  bool _busy = false;
  String? _error;

  /// What pairing gave, kept while it could not be saved: the code is used up.
  AgentCredentials? _paired;
  bool _waiting = false;
  Timer? _wait;

  @override
  void initState() {
    super.initState();
    final old = widget.replacing;
    final uri = Uri.tryParse(old?.agent?.baseUri ?? '');
    if (old != null) {
      _name.text = old.name;
      _host.text = uri?.host ?? '';
      if (uri?.scheme == 'http') {
        _security = PairingSecurity.none;
      } else if (old.agent?.pinnedFingerprint == null) {
        _security = PairingSecurity.proxy;
      }
    }
    _port.text = '${uri != null && uri.hasPort ? uri.port : _security.defaultPort}';
    _useLink();
  }

  void _useLink() {
    final link = _link;
    if (link == null) return;
    _security = link.security;
    _acceptPlain = false;
    if (link.host != null) {
      _host.text = link.host!;
      _port.text = '${link.port ?? link.security.defaultPort}';
    } else if (widget.replacing == null) {
      _port.text = '${link.port ?? link.security.defaultPort}';
    }
    if (_name.text.isEmpty) _name.text = link.name;
  }

  @override
  void dispose() {
    _wait?.cancel();
    for (final c in [_host, _port, _code, _name, _device]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _scan() async {
    final link = await Navigator.of(context).push<PairingLink>(MaterialPageRoute(builder: (_) => const ScanScreen()));
    if (link == null || !mounted) return;
    setState(() {
      _link = link;
      _error = null;
      _useLink();
    });
  }

  void _setSecurity(PairingSecurity? s) {
    if (s == null) return;
    setState(() {
      // The port follows until the user has entered one.
      if (_port.text == '${_security.defaultPort}') _port.text = '${s.defaultPort}';
      _security = s;
      _acceptPlain = false;
    });
  }

  PairingRequest? _request() {
    final host = _host.text.trim();
    final port = parsePort(_port.text.trim());
    final code = _link?.code ?? normalizeCode(_code.text);
    final problem = hostProblem(host) ??
        (port == null ? 'Enter a port (1-65535)' : null) ??
        (code == null ? 'Enter the 12 characters of the pairing code' : null) ??
        (_security == PairingSecurity.none && !_acceptPlain ? 'Confirm that the connection is not encrypted' : null);
    if (problem != null) {
      setState(() => _error = problem);
      return null;
    }
    return PairingRequest(
      security: _security,
      host: host,
      port: port!,
      code: code!,
      fingerprint: _link?.fingerprint,
      deviceName: _device.text.trim(),
    );
  }

  Future<void> _pair() async {
    if (_busy || _waiting) return;
    final request = _paired == null ? _request() : null;
    if (_paired == null && request == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final agent = _paired ??= await ref.read(pairProvider)(request!);
      final saved = await _save(agent);
      if (!mounted) return;
      closeRoute(context, saved);
    } on PairingException catch (e) {
      if (!mounted) return;
      final wait = e.retryAfter;
      if (wait != null) {
        _waiting = true;
        _wait = Timer(wait, () => setState(() => _waiting = false));
      }
      setState(() => _error = e.message);
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = _paired == null
          ? 'Pairing failed'
          : 'The phone is paired, but the connection could not be saved. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<ConnectionProfile> _save(AgentCredentials agent) async {
    final store = ref.read(profileStoreProvider);
    final old = widget.replacing;
    var name = _name.text.trim();
    if (name.isEmpty) name = Uri.parse(agent.baseUri).host;
    final ConnectionProfile profile;
    if (old != null) {
      profile = old.copyWith(name: name, agent: agent);
      await store.update(profile);
    } else {
      profile = ConnectionProfile(id: newProfileId(), name: name, kind: ConnectionKind.agent, agent: agent);
      await store.add(profile);
    }
    if (mounted) ref.invalidate(profilesProvider);
    return profile;
  }

  @override
  Widget build(BuildContext context) {
    final link = _link;
    final theme = Theme.of(context);
    final settled = _busy || _paired != null;
    return PopScope(
      // Leaving now would lose a token the agent has already given out.
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.replacing == null ? 'Pair with an agent' : 'Pair again'),
          actions: [
            if (link == null)
              IconButton(
                icon: const Icon(Icons.qr_code_scanner),
                tooltip: 'Scan QR code',
                onPressed: settled ? null : _scan,
              ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (link == null)
              const Padding(
                padding: EdgeInsets.only(bottom: 16),
                child: Text('Run "docker-mobile-agent pair" on the server. It shows an address and a code.'),
              ),
            if (link?.host != null)
              _Fact('Address', '${_host.text}:${_port.text}')
            else ...[
              AppTextField(controller: _host, label: 'Host / IP', icon: Icons.dns),
              AppTextField(controller: _port, label: 'Port', icon: Icons.numbers, keyboardType: TextInputType.number),
            ],
            if (link == null) ...[
              AppTextField(controller: _code, label: 'Pairing code', icon: Icons.password),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: DropdownButtonFormField<PairingSecurity>(
                  initialValue: _security,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Connection'),
                  items: const [
                    DropdownMenuItem(
                        value: PairingSecurity.agentCertificate, child: Text("Encrypted, the agent's own certificate")),
                    DropdownMenuItem(value: PairingSecurity.proxy, child: Text('Encrypted, through a proxy (https)')),
                    DropdownMenuItem(value: PairingSecurity.none, child: Text('Not encrypted (http)')),
                  ],
                  onChanged: settled ? null : _setSecurity,
                ),
              ),
            ],
            if (link?.fingerprint != null) _Fact('Identity', displayFingerprint(link!.fingerprint!), mono: true),
            if (link != null && link.security == PairingSecurity.proxy)
              const _Fact('Connection', 'Encrypted, through a proxy'),
            const SizedBox(height: 8),
            AppTextField(controller: _name, label: 'Name of the connection', icon: Icons.label),
            AppTextField(controller: _device, label: 'Name of this phone on the agent', icon: Icons.smartphone, last: true),
            if (_security == PairingSecurity.none)
              CheckboxListTile(
                value: _acceptPlain,
                onChanged: settled ? null : (v) => setState(() => _acceptPlain = v ?? false),
                controlAffinity: ListTileControlAffinity.leading,
                title: const Text('Nothing is encrypted on this connection'),
                subtitle: const Text('Whoever can listen on the network gets full use of this access. '
                    'Go on only on a network you trust.'),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
              ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _busy || _waiting ? null : _pair,
              child: _busy
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : Text(_paired == null ? 'Pair' : 'Save'),
            ),
          ],
        ),
      ),
    );
  }
}

class _Fact extends StatelessWidget {
  const _Fact(this.label, this.value, {this.mono = false});
  final String label;
  final String value;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: text.labelMedium),
          Text(value, style: text.bodyLarge?.copyWith(fontFamily: mono ? 'monospace' : null)),
        ],
      ),
    );
  }
}
