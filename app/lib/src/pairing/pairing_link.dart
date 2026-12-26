import 'dart:io';

import '../transport/server_identity.dart';
import 'pairing_proof.dart';

/// How the phone and the agent it pairs with know each other.
enum PairingSecurity {
  /// The agent's own certificate; its fingerprint goes into the proof.
  agentCertificate,

  /// A proxy in front with a certificate the phone checks as usual.
  proxy,

  /// Plain HTTP: nothing is encrypted.
  none;

  String get scheme => this == none ? 'http' : 'https';
  int get defaultPort => switch (this) { agentCertificate => 8443, proxy => 443, none => 80 };
}

/// What a scanned code or an opened link says. Whoever made it is not known,
/// so every field is checked here, and [name] is for display only.
class PairingLink {
  final PairingSecurity security;

  /// Null when the agent knows no address of its own: the user is asked. It
  /// can be a name with letters beyond ASCII, which [hostProblem] turns down:
  /// then the user is asked as well.
  final String? host;
  final int? port;

  /// Set exactly for [PairingSecurity.agentCertificate].
  final String? fingerprint;
  final String code;
  final String name;

  const PairingLink({
    required this.security,
    required this.code,
    this.host,
    this.port,
    this.fingerprint,
    this.name = '',
  });

  static const _maxLength = 2048;
  static const _maxName = 64;

  /// Whether [text] claims to be a pairing link at all.
  static bool looksLikeOne(String text) => text.startsWith('dockermobile:');

  /// Throws a [FormatException] with words for the user.
  factory PairingLink.parse(String text) {
    const broken = FormatException('This is not a valid pairing code of a docker-mobile agent');
    if (text.length > _maxLength) throw broken;
    final Map<String, List<String>> all;
    final Uri uri;
    try {
      uri = Uri.parse(text);
      all = uri.queryParametersAll;
    } on FormatException {
      throw broken;
    } on ArgumentError {
      throw broken;
    }
    if (uri.scheme != 'dockermobile' || uri.host != 'pair' || (uri.path != '' && uri.path != '/')) throw broken;
    if (uri.hasPort || uri.userInfo.isNotEmpty || uri.hasFragment) throw broken;
    // Twice the same field: two readers could take a different one each.
    if (all.values.any((v) => v.length != 1)) throw broken;
    String? field(String key) => all[key]?.single;

    if (field('v') != '1') {
      throw const FormatException('This pairing code is of a newer kind. Update the app and try again.');
    }
    final code = field('c') ?? '';
    if (normalizeCode(code) != code) throw broken;

    final fingerprint = field('f');
    final scheme = field('s');
    final PairingSecurity security;
    if (fingerprint != null) {
      if (scheme != null || fingerprintBytes(fingerprint) == null) throw broken;
      security = PairingSecurity.agentCertificate;
    } else {
      security = switch (scheme) {
        'https' => PairingSecurity.proxy,
        'http' => PairingSecurity.none,
        _ => throw broken,
      };
    }

    final host = field('h');
    if (host != null && hostProblem(host.replaceAll(RegExp(r'[^\x00-\x7F]'), 'x')) != null) throw broken;
    final portText = field('p');
    final port = portText == null ? null : parsePort(portText);
    if (portText != null && port == null) throw broken;

    // Control characters could reorder or hide what the user reads.
    var name = (field('n') ?? '').replaceAll(RegExp(r'[\p{C}\p{Zl}\p{Zp}]', unicode: true), '').trim();
    if (name.length > _maxName) name = String.fromCharCodes(name.runes.take(_maxName ~/ 2));
    return PairingLink(security: security, host: host, port: port, fingerprint: fingerprint, code: code, name: name);
  }
}

/// A port as decimal digits, 1 to 65535, or null.
int? parsePort(String text) {
  if (!RegExp(r'^[0-9]{1,5}$').hasMatch(text)) return null;
  final port = int.parse(text);
  return port >= 1 && port <= 65535 ? port : null;
}

/// Why [host] cannot be connected to, or null when it is a bare host name or
/// IP address.
String? hostProblem(String host) {
  if (host.isEmpty) return 'Enter the address of the agent';
  if (host.contains(':')) {
    final ip = InternetAddress.tryParse(host);
    return ip?.type == InternetAddressType.IPv6 ? null : 'Enter the host alone, without a scheme or a port';
  }
  if (host.codeUnits.any((u) => u > 127)) return 'Write this host name in its xn-- form';
  if (host.length > 253 || !RegExp(r'^[A-Za-z0-9_]([A-Za-z0-9_.-]*[A-Za-z0-9_.])?$').hasMatch(host)) {
    return 'This is not a host name or an IP address';
  }
  return null;
}
