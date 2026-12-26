import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import '../api/docker_error.dart';
import '../storage/credential_store.dart';
import '../transport/server_identity.dart';
import '../transport/timeouts.dart';
import 'pairing_link.dart';
import 'pairing_proof.dart';

/// How long the agent gets to answer. Someone in between who keeps the phone
/// waiting could use the time to search for the code. It leaves room for a
/// slow server, which stretches the code twice.
const Duration kPairingAnswerTimeout = Duration(seconds: 20);

const _maxAnswer = 64 * 1024;

/// Pairing did not work; [message] is for the user.
class PairingException implements Exception {
  final String message;

  /// Set when the agent said how long to wait before the next try.
  final Duration? retryAfter;
  const PairingException(this.message, {this.retryAfter});

  @override
  String toString() => message;
}

/// Where to pair, and with what.
class PairingRequest {
  final PairingSecurity security;
  final String host;
  final int port;

  /// From the link; null for a typed code. The agent's certificate is then
  /// taken as it comes, because the proof is only good for that one.
  final String? fingerprint;

  /// The canonical code.
  final String code;

  /// What the agent calls this phone.
  final String deviceName;

  const PairingRequest({
    required this.security,
    required this.host,
    required this.port,
    required this.code,
    required this.deviceName,
    this.fingerprint,
  });

  Uri get baseUri => Uri(scheme: security.scheme, host: host, port: port);
}

typedef PairFunction = Future<AgentCredentials> Function(PairingRequest request);

/// Pairs with an agent and returns the credentials to save. One request, on
/// one connection, never repeated: after a lost answer a second try could
/// only fail. Nothing of any other connection is sent along.
///
/// Throws a [PairingException].
Future<AgentCredentials> pairWithAgent(
  PairingRequest request, {
  Duration answerTimeout = kPairingAnswerTimeout,
  Duration connectTimeout = kConnectTimeout,
}) async {
  final random = Random.secure();
  final phoneNonce = Uint8List.fromList(List.generate(kNonceLength, (_) => random.nextInt(256)));
  final code = request.code;
  // Before the connection is opened, so that the agent is not kept waiting.
  final key = await Isolate.run(() => stretchCode(code, phoneNonce));

  // The identity of the connection the request goes out on and the answer
  // comes back on. There is only ever one: a second would be another server
  // for all the phone knows.
  String? identity;
  var connected = false;
  final client = HttpClient()
    ..connectionTimeout = connectTimeout
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = (uri, _, _) async {
      if (connected) throw const SocketException('The connection was lost');
      connected = true;
      return switch (request.security) {
        PairingSecurity.none => await Socket.startConnect(uri.host, uri.port),
        PairingSecurity.proxy => await SecureSocket.startConnect(uri.host, uri.port),
        PairingSecurity.agentCertificate => await connectShowingIdentity(uri.host, uri.port, (presented) {
            final expected = request.fingerprint;
            if (expected != null && presented != expected) {
              throw ServerIdentityException(presented, expected: expected);
            }
            identity = presented;
          }),
      };
    };
  try {
    final post = await client.openUrl('POST', request.baseUri.replace(path: '/agent/v1/pair'));
    final pin = identity;
    final fingerprint = pin == null ? Uint8List(0) : fingerprintBytes(pin)!;
    final body = utf8.encode(jsonEncode({
      'v': 1,
      'nonce': _encode(phoneNonce),
      'proof': _encode(phoneProof(key, fingerprint, phoneNonce)),
      'name': request.deviceName,
    }));
    post
      ..followRedirects = false
      ..persistentConnection = false
      ..headers.contentType = ContentType.json
      ..contentLength = body.length
      ..add(body);
    final (response, answer) = await _answer(post).timeout(answerTimeout);
    if (response.statusCode != 200) throw _refusal(response, answer);

    final Map<String, dynamic> json;
    final Uint8List agentNonce, proof;
    final String token;
    try {
      json = jsonDecode(answer) as Map<String, dynamic>;
      agentNonce = _decode(json['nonce'] as String);
      proof = _decode(json['proof'] as String);
      token = json['token'] as String;
    } catch (_) {
      throw const PairingException('This is not the answer of a docker-mobile agent');
    }
    if (agentNonce.length != kNonceLength ||
        proof.length != kProofLength ||
        !sameBytes(proof, agentProof(key, fingerprint, phoneNonce, agentNonce))) {
      throw const PairingException(
          'The server could not prove that it knows the code. Nothing was saved. Someone may be intercepting the connection.');
    }
    if (token.isEmpty) throw const PairingException('This is not the answer of a docker-mobile agent');
    final device = json['device'];
    return AgentCredentials(
      baseUri: request.baseUri.toString(),
      token: token,
      pinnedFingerprint: pin,
      role: AgentRole.parse(device is Map ? device['role'] : null),
      deviceId: device is Map && device['id'] is String ? device['id'] as String : null,
    );
  } on PairingException {
    rethrow;
  } on ServerIdentityException {
    throw const PairingException(
        'Another server answers at this address: its certificate is not the one in the pairing code. Nothing was sent.');
  } on TimeoutException {
    throw const PairingException('The agent did not answer in time. Start a new pairing on the server and try again.');
  } on IOException catch (e) {
    throw PairingException(DockerError.wrap(e).message.replaceFirst('the daemon', 'the agent'));
  } on FormatException {
    throw const PairingException('The server showed a certificate this app cannot read');
  } finally {
    client.close(force: true);
  }
}

Future<(HttpClientResponse, String)> _answer(HttpClientRequest post) async {
  final response = await post.close();
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in response) {
    bytes.add(chunk);
    if (bytes.length > _maxAnswer) throw const PairingException('This is not the answer of a docker-mobile agent');
  }
  return (response, utf8.decode(bytes.takeBytes(), allowMalformed: true));
}

PairingException _refusal(HttpClientResponse response, String body) {
  switch (response.statusCode) {
    case 403:
      return const PairingException('The pairing code is wrong. Check it, or start a new pairing on the server.');
    case 404:
      return const PairingException('No pairing is in progress on this agent, or the code has expired. '
          'Run "docker-mobile-agent pair" on the server and use the new code.');
    case 401:
      return const PairingException('This agent is too old to pair. Update it, or add it with its token.');
    case 429:
      final seconds = int.tryParse(response.headers.value(HttpHeaders.retryAfterHeader) ?? '');
      if (seconds == null || seconds < 0 || seconds > 86400) {
        return const PairingException('Too many failed attempts. Try again later.');
      }
      final minutes = (seconds + 59) ~/ 60;
      return PairingException(
        'Too many failed attempts. Try again in ${minutes <= 1 ? 'a minute' : '$minutes minutes'}.',
        retryAfter: Duration(seconds: seconds),
      );
    case 503:
      return const PairingException('The agent is stopping. Try again in a moment.');
    case >= 300 && < 400:
      return const PairingException('The server sends this app to another address. Enter the address of the agent itself.');
    default:
      return PairingException(DockerError.fromResponse(response.statusCode, body).message);
  }
}

String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

Uint8List _decode(String text) {
  if (text.contains('=')) throw const FormatException();
  return base64Url.decode(base64Url.normalize(text));
}
