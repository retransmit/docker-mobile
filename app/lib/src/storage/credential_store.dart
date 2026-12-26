class TlsCredentials {
  final String host;
  final int port;
  final String clientCertPem;
  final String clientKeyPem;
  final String? caPem;
  final bool insecure;

  const TlsCredentials({
    required this.host,
    required this.port,
    required this.clientCertPem,
    required this.clientKeyPem,
    this.caPem,
    this.insecure = false,
  });

  Map<String, dynamic> toJson() => {
        'host': host,
        'port': port,
        'clientCertPem': clientCertPem,
        'clientKeyPem': clientKeyPem,
        'caPem': caPem,
        'insecure': insecure,
      };

  factory TlsCredentials.fromJson(Map<String, dynamic> json) => TlsCredentials(
        host: json['host'] as String,
        port: (json['port'] as num).toInt(),
        clientCertPem: json['clientCertPem'] as String,
        clientKeyPem: json['clientKeyPem'] as String,
        caPem: json['caPem'] as String?,
        insecure: json['insecure'] as bool? ?? false,
      );
}

/// What an agent lets this phone do.
enum AgentRole {
  full,
  readonly;

  /// An agent that says nothing, or something new, gets the app without
  /// limits: it is the agent that refuses, the app only shows it early.
  static AgentRole parse(Object? value) => value == 'readonly' ? readonly : full;
}

class AgentCredentials {
  final String baseUri;
  final String token;

  /// The agent's own certificate, by fingerprint; null when the agent has
  /// none (plain HTTP, or a proxy with a certificate checked as usual).
  final String? pinnedFingerprint;
  final AgentRole role;

  /// What the agent calls this phone, when the token came from pairing.
  final String? deviceId;

  const AgentCredentials({
    required this.baseUri,
    required this.token,
    this.pinnedFingerprint,
    this.role = AgentRole.full,
    this.deviceId,
  });

  /// The token belongs to this phone alone and can be revoked on the agent.
  bool get isDeviceToken => token.startsWith('dm1.');

  bool get isEncrypted => baseUri.startsWith('https:');

  AgentCredentials copyWith({String? pinnedFingerprint, AgentRole? role}) => AgentCredentials(
        baseUri: baseUri,
        token: token,
        pinnedFingerprint: pinnedFingerprint ?? this.pinnedFingerprint,
        role: role ?? this.role,
        deviceId: deviceId,
      );

  Map<String, dynamic> toJson() => {
        'baseUri': baseUri,
        'token': token,
        'pinnedFingerprint': pinnedFingerprint,
        'role': role.name,
        'deviceId': deviceId,
      };

  factory AgentCredentials.fromJson(Map<String, dynamic> json) => AgentCredentials(
        baseUri: json['baseUri'] as String,
        token: json['token'] as String? ?? '',
        pinnedFingerprint: json['pinnedFingerprint'] as String?,
        role: AgentRole.parse(json['role']),
        deviceId: json['deviceId'] as String?,
      );
}

enum SshAuthMethod { password, key }

class SshCredentials {
  final String host;
  final int port;
  final String username;
  final SshAuthMethod authMethod;
  final String? password;
  final String? privateKeyPem;
  final String? passphrase;
  final String? pinnedHostKey;

  const SshCredentials({
    required this.host,
    required this.port,
    required this.username,
    required this.authMethod,
    this.password,
    this.privateKeyPem,
    this.passphrase,
    this.pinnedHostKey,
  });

  Map<String, dynamic> toJson() => {
        'host': host,
        'port': port,
        'username': username,
        'authMethod': authMethod.name,
        'password': password,
        'privateKeyPem': privateKeyPem,
        'passphrase': passphrase,
        'pinnedHostKey': pinnedHostKey,
      };

  factory SshCredentials.fromJson(Map<String, dynamic> json) => SshCredentials(
        host: json['host'] as String,
        port: (json['port'] as num).toInt(),
        username: json['username'] as String,
        authMethod: SshAuthMethod.values.byName(json['authMethod'] as String),
        password: json['password'] as String?,
        privateKeyPem: json['privateKeyPem'] as String?,
        passphrase: json['passphrase'] as String?,
        pinnedHostKey: json['pinnedHostKey'] as String?,
      );
}
