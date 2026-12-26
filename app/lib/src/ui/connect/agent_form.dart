import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../storage/credential_store.dart';
import '../../storage/profile_store.dart';
import '../pairing/pair_screen.dart';
import '../pairing/scan_screen.dart';
import '../../pairing/pairing_link.dart';
import '../route_is_open.dart';
import '../widgets/app_text_field.dart';
import 'profile_form_save.dart';

class AgentForm extends ConsumerStatefulWidget {
  final ConnectionProfile? editing;
  const AgentForm({super.key, this.editing});
  @override
  ConsumerState<AgentForm> createState() => _AgentFormState();
}

class _AgentFormState extends ConsumerState<AgentForm> with ProfileFormSave<AgentForm> {
  final _name = TextEditingController();
  final _host = TextEditingController();
  final _port = TextEditingController(text: '8080');
  final _token = TextEditingController();
  bool _useTls = false;

  @override
  void initState() {
    super.initState();
    final e = widget.editing;
    if (e?.agent != null) {
      _name.text = e!.name;
      final uri = Uri.tryParse(e.agent!.baseUri);
      _host.text = uri?.host ?? '';
      _port.text = '${uri?.port ?? 8080}';
      _token.text = e.agent!.token;
      _useTls = uri?.scheme == 'https';
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _host.dispose();
    _port.dispose();
    _token.dispose();
    super.dispose();
  }

  @override
  bool get isEditing => widget.editing != null;

  /// The port follows the switch until the user has entered one.
  void _setTls(bool on) => setState(() {
        if (_port.text.trim() == (_useTls ? '8443' : '8080')) _port.text = on ? '8443' : '8080';
        _useTls = on;
      });

  Future<void> _scan() async {
    final link = await Navigator.of(context).push<PairingLink>(MaterialPageRoute(builder: (_) => const ScanScreen()));
    if (link != null && mounted) await _pair(link);
  }

  /// The pairing step saves the connection; the editor hands it on to the
  /// list, which connects to it as after "Save & Connect".
  Future<void> _pair([PairingLink? link]) async {
    final saved = await Navigator.of(context)
        .push<ConnectionProfile>(MaterialPageRoute(builder: (_) => PairScreen(link: link)));
    if (saved != null && mounted) closeRoute(context, saved);
  }

  @override
  ConnectionProfile? buildProfile() {
    final name = _name.text.trim();
    final host = _host.text.trim();
    final port = int.tryParse(_port.text.trim());
    if (name.isEmpty || host.isEmpty || port == null || port < 1 || port > 65535) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Enter a name, host, and port (1-65535).')));
      return null;
    }
    final baseUri = Uri(scheme: _useTls ? 'https' : 'http', host: host, port: port);
    final old = widget.editing?.agent;
    // The token is what the agent knows the phone by.
    final samePhone = old != null && old.token == _token.text;
    return ConnectionProfile(
      id: widget.editing?.id ?? newProfileId(),
      name: name,
      kind: ConnectionKind.agent,
      agent: AgentCredentials(
        baseUri: baseUri.toString(),
        token: _token.text,
        // Kept also for another address: an agent that moved has the same
        // identity, and for one that has not the user is asked.
        // Over plain HTTP it has no use, and waits for the switch to go back.
        pinnedFingerprint: old?.pinnedFingerprint,
        role: samePhone ? old.role : AgentRole.full,
        deviceId: samePhone ? old.deviceId : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        if (!isEditing) ...[
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _scan,
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('Scan QR code'),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _pair,
              icon: const Icon(Icons.password),
              label: const Text('Enter pairing code'),
            ),
          ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Row(children: [
              Expanded(child: Divider()),
              Padding(padding: EdgeInsets.symmetric(horizontal: 12), child: Text('or with a token')),
              Expanded(child: Divider()),
            ]),
          ),
        ],
        AppTextField(controller: _name, label: 'Name', icon: Icons.label),
        AppTextField(controller: _host, label: 'Host / IP', icon: Icons.dns),
        AppTextField(controller: _port, label: 'Port', icon: Icons.numbers, keyboardType: TextInputType.number),
        AppTextField(controller: _token, label: 'Token', icon: Icons.key, obscure: true, last: true, onSubmit: saveAndConnect),
        SwitchListTile(title: const Text('Use TLS (https)'), value: _useTls, onChanged: _setTls),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(child: OutlinedButton(onPressed: save, child: const Text('Save'))),
          const SizedBox(width: 8),
          Expanded(child: FilledButton(onPressed: saveAndConnect, child: const Text('Save & Connect'))),
        ]),
      ],
    );
  }
}
