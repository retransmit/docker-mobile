import 'dart:convert';
import 'dart:io';

import 'package:docker_mobile/src/transport/server_identity.dart';

/// A TLS server with the given certificate chain, on this machine.
Future<HttpServer> serveTls(String chain, String key, void Function(HttpRequest) onRequest) async {
  final context = SecurityContext()
    ..useCertificateChainBytes(utf8.encode(chain))
    ..usePrivateKeyBytes(utf8.encode(key));
  final server = await HttpServer.bindSecure('127.0.0.1', 0, context);
  server.listen(onRequest);
  return server;
}

/// The fingerprint of the first certificate in [pem].
String fingerprintOfPem(String pem) {
  final body = pem.split('-----BEGIN CERTIFICATE-----')[1].split('-----END')[0];
  return fingerprintOfCertificate(base64.decode(body.replaceAll(RegExp(r'\s'), '')));
}
