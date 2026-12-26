import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'timeouts.dart';

/// The agent's identity is the SHA-256 of its certificate's public key (the
/// SubjectPublicKeyInfo), written as base64url without padding: the form in
/// pairing links and in saved profiles.
String fingerprintOfCertificate(List<int> der) =>
    base64Url.encode(sha256.convert(_subjectPublicKeyInfo(der)).bytes).replaceAll('=', '');

/// The form shown to people, the same one `docker-mobile-agent fingerprint` prints.
String displayFingerprint(String fingerprint) => 'SHA256:$fingerprint';

/// The 32 bytes of a fingerprint, or null when [text] is not one.
Uint8List? fingerprintBytes(String text) {
  if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(text)) return null;
  try {
    final bytes = base64Url.decode('$text=');
    // Only the canonical spelling: the unused bits of the last character are zero.
    return base64Url.encode(bytes) == '$text=' ? bytes : null;
  } on FormatException {
    return null;
  }
}

/// The server showed another certificate than the pinned one, or, with no
/// pin ([expected] is null), one that nobody vouches for. Nothing was sent.
class ServerIdentityException implements Exception {
  final String presented;
  final String? expected;
  const ServerIdentityException(this.presented, {this.expected});

  String get message => expected == null
      ? 'The server uses its own certificate, which this app does not know yet'
      : 'The server identity changed: it is not the agent this phone knows';

  @override
  String toString() => message;
}

/// An [HttpClient] for one agent. The certificate is judged on the finished
/// handshake of every connection and before a byte of a request is sent.
///
/// With a [pin], exactly that key is accepted, whoever signed the
/// certificate. [HttpClient.badCertificateCallback] cannot do this: it is
/// shown the certificate that failed to verify, which in a crafted chain need
/// not be the one whose key the server holds.
///
/// Without a pin the usual rules hold. A self-signed certificate then ends in
/// a [ServerIdentityException] that carries its fingerprint, so that the user
/// can be asked.
///
/// Only [origin] is ever connected to: a redirect to anywhere else ends in an
/// error, with or without a pin.
HttpClient agentHttpClient(Uri origin, {String? pin, Duration connectTimeout = kConnectTimeout}) {
  return HttpClient()
    ..connectionTimeout = connectTimeout
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = (uri, _, _) async {
      if (uri.scheme != origin.scheme || uri.host != origin.host || uri.port != origin.port) {
        throw const SocketException('The server sends this app to another address');
      }
      if (uri.scheme != 'https') return Socket.startConnect(uri.host, uri.port);
      if (pin != null) {
        return connectShowingIdentity(uri.host, uri.port, (presented) {
          if (presented != pin) throw ServerIdentityException(presented, expected: pin);
        });
      }
      final task = await SecureSocket.startConnect(uri.host, uri.port);
      return ConnectionTask.fromSocket(_orSelfSigned(task.socket, uri, connectTimeout), task.cancel);
    };
}

/// Opens a TLS 1.3 connection that trusts nobody and refuses nobody by
/// itself: [judge] gets the fingerprint of the certificate whose key the
/// server proved to hold, and throws to refuse it. The socket is only handed
/// out after that.
Future<ConnectionTask<Socket>> connectShowingIdentity(
    String host, int port, void Function(String presented) judge) async {
  final task =
      await SecureSocket.startConnect(host, port, context: _trustingNobody(), onBadCertificate: (_) => true);
  Future<Socket> judged() async {
    final socket = await task.socket;
    try {
      final certificate = socket.peerCertificate;
      if (certificate == null) throw const HandshakeException('The server showed no certificate');
      judge(fingerprintOfCertificate(certificate.der));
      return socket;
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  }

  return ConnectionTask.fromSocket(judged(), task.cancel);
}

/// The agent speaks TLS 1.3 only.
SecurityContext _trustingNobody() =>
    SecurityContext(withTrustedRoots: false)..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;

Future<Socket> _orSelfSigned(Future<Socket> socket, Uri uri, Duration timeout) async {
  try {
    return await socket;
  } on HandshakeException {
    final presented = await _selfSignedFingerprint(uri, timeout);
    if (presented != null) throw ServerIdentityException(presented);
    rethrow;
  }
}

/// What a server with a self-signed certificate calls itself, or null when
/// the certificate is of another kind (expired, for another name) or the
/// server cannot be asked.
Future<String?> _selfSignedFingerprint(Uri uri, Duration timeout) async {
  try {
    final socket = await SecureSocket.connect(uri.host, uri.port,
        context: _trustingNobody(), onBadCertificate: (_) => true, timeout: timeout);
    try {
      final c = socket.peerCertificate;
      return c == null || c.issuer != c.subject ? null : fingerprintOfCertificate(c.der);
    } finally {
      socket.destroy();
    }
  } on IOException {
    return null;
  } on FormatException {
    return null;
  }
}

/// Cuts the SubjectPublicKeyInfo out of a certificate. Nothing else is
/// looked at: not the dates, not the names, not who signed it.
Uint8List _subjectPublicKeyInfo(List<int> der) {
  final data = Uint8List.fromList(der);
  final certificate = _element(data, 0, data.length, 0x30);
  final tbs = _element(data, certificate.content, certificate.end, 0x30);
  var at = tbs.content;
  // The version is optional and tagged [0].
  if (at < tbs.end && data[at] == 0xA0) at = _element(data, at, tbs.end, 0xA0).end;
  at = _element(data, at, tbs.end, 0x02).end; // serial number
  for (var i = 0; i < 4; i++) {
    at = _element(data, at, tbs.end, 0x30).end; // signature algorithm, issuer, validity, subject
  }
  return Uint8List.sublistView(data, at, _element(data, at, tbs.end, 0x30).end);
}

({int content, int end}) _element(Uint8List data, int at, int limit, int tag) {
  const bad = FormatException('Not a certificate');
  if (at + 2 > limit || data[at] != tag) throw bad;
  var length = data[at + 1];
  var content = at + 2;
  if (length >= 0x80) {
    final count = length & 0x7F;
    if (count == 0 || count > 3 || content + count > limit) throw bad;
    length = 0;
    for (var i = 0; i < count; i++) {
      length = length << 8 | data[content++];
    }
  }
  if (content + length > limit) throw bad;
  return (content: content, end: content + length);
}
