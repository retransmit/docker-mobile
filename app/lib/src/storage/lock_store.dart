import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class LockSettings {
  final bool on;

  /// How long the app may be away before it locks.
  final Duration after;
  const LockSettings({this.on = false, this.after = const Duration(minutes: 1)});

  LockSettings copyWith({bool? on, Duration? after}) => LockSettings(on: on ?? this.on, after: after ?? this.after);
}

abstract class LockStore {
  /// Throws when it cannot tell: that must not pass for "off".
  Future<LockSettings> load();
  Future<void> save(LockSettings settings);
}

class InMemoryLockStore implements LockStore {
  LockSettings settings;
  InMemoryLockStore([this.settings = const LockSettings()]);
  @override
  Future<LockSettings> load() async => settings;
  @override
  Future<void> save(LockSettings settings) async => this.settings = settings;
}

class SecureLockStore implements LockStore {
  static const _key = 'app_lock';
  final FlutterSecureStorage _storage;
  SecureLockStore([FlutterSecureStorage? storage]) : _storage = storage ?? const FlutterSecureStorage();

  @override
  Future<LockSettings> load() async {
    final text = await _storage.read(key: _key);
    if (text == null) return const LockSettings();
    final json = jsonDecode(text) as Map<String, dynamic>;
    return LockSettings(on: json['on'] as bool, after: Duration(seconds: json['after'] as int));
  }

  @override
  Future<void> save(LockSettings settings) =>
      _storage.write(key: _key, value: jsonEncode({'on': settings.on, 'after': settings.after.inSeconds}));
}
