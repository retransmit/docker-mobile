import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// What both sides of a pairing compute. The agent's package `pairing` is the
/// other half; `vectors.json` there pins the two together.
const _context = 'docker-mobile pair v1';
const kNonceLength = 32;
const kProofLength = 32;
const _rounds = 100000;
const _codeLength = 12;
const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

/// Turns what a person typed into the canonical code, or null when it is not
/// one: lower case is raised, hyphens and spaces are dropped, O reads as 0, I
/// and L as 1. Only ASCII is taken, before any change of case.
String? normalizeCode(String input) {
  final out = StringBuffer();
  for (var unit in input.codeUnits) {
    if (unit > 127) return null;
    if (unit >= 0x61 && unit <= 0x7A) unit -= 0x20;
    var c = String.fromCharCode(unit);
    if (c == '-' || c == ' ') continue;
    if (c == 'O') c = '0';
    if (c == 'I' || c == 'L') c = '1';
    if (!_alphabet.contains(c)) return null;
    out.write(c);
  }
  return out.length == _codeLength ? out.toString() : null;
}

/// XXXX-XXXX-XXXX, the way the agent shows a code.
String formatCode(String code) => '${code.substring(0, 4)}-${code.substring(4, 8)}-${code.substring(8)}';

/// PBKDF2-HMAC-SHA256 of the canonical [code]. This takes a moment on a
/// phone on purpose: run it in an isolate.
Uint8List stretchCode(String code, List<int> phoneNonce) {
  final hmac = Hmac(sha256, ascii.encode(code));
  var u = hmac.convert([...ascii.encode(_context), 0, ...phoneNonce, 0, 0, 0, 1]).bytes;
  final key = Uint8List.fromList(u);
  for (var i = 1; i < _rounds; i++) {
    u = hmac.convert(u).bytes;
    for (var j = 0; j < key.length; j++) {
      key[j] ^= u[j];
    }
  }
  return key;
}

List<int> phoneProof(List<int> key, List<int> fingerprint, List<int> phoneNonce) =>
    _proof(key, 'phone', fingerprint, phoneNonce);

List<int> agentProof(List<int> key, List<int> fingerprint, List<int> phoneNonce, List<int> agentNonce) =>
    _proof(key, 'agent', fingerprint, [...phoneNonce, ...agentNonce]);

List<int> _proof(List<int> key, String who, List<int> fingerprint, List<int> nonces) => Hmac(sha256, key).convert([
      ...ascii.encode(_context),
      0,
      ...ascii.encode(who),
      0,
      fingerprint.length,
      ...fingerprint,
      ...nonces,
    ]).bytes;

/// Compares without telling by its duration where the first difference is.
bool sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a[i] ^ b[i];
  }
  return difference == 0;
}
