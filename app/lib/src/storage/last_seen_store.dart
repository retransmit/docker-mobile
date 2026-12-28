import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// What a server looked like when its containers were last loaded.
class LastSeen {
  final DateTime at;
  final int containers, problems;
  const LastSeen({required this.at, required this.containers, required this.problems});

  Map<String, dynamic> toJson() => {'at': at.toIso8601String(), 'containers': containers, 'problems': problems};

  factory LastSeen.fromJson(Map<String, dynamic> json) => LastSeen(
        at: DateTime.parse(json['at'] as String),
        containers: json['containers'] as int,
        problems: json['problems'] as int,
      );
}

/// Kept by the id of the connection.
abstract class LastSeenStore {
  Future<Map<String, LastSeen>> all();
  Future<void> put(String id, LastSeen seen);
  Future<void> remove(String id);
}

class InMemoryLastSeenStore implements LastSeenStore {
  final _seen = <String, LastSeen>{};
  @override
  Future<Map<String, LastSeen>> all() async => Map.of(_seen);
  @override
  Future<void> put(String id, LastSeen seen) async => _seen[id] = seen;
  @override
  Future<void> remove(String id) async => _seen.remove(id);
}

class SecureLastSeenStore implements LastSeenStore {
  static const _key = 'last_seen';
  final FlutterSecureStorage _storage;
  SecureLastSeenStore([FlutterSecureStorage? storage]) : _storage = storage ?? const FlutterSecureStorage();

  /// Changes run one after the other: each writes everything back.
  Future<void> _last = Future.value();
  Future<void> _change(void Function(Map<String, LastSeen> seen) change) {
    final done = _last.then((_) async {
      final seen = await all();
      change(seen);
      await _storage.write(key: _key, value: jsonEncode(seen));
    });
    _last = done.then((_) {}, onError: (_) {});
    return done;
  }

  @override
  Future<Map<String, LastSeen>> all() async {
    final text = await _storage.read(key: _key);
    if (text == null) return {};
    try {
      return (jsonDecode(text) as Map<String, dynamic>)
          .map((id, seen) => MapEntry(id, LastSeen.fromJson(seen as Map<String, dynamic>)));
    } catch (_) {
      return {}; // only a convenience, so it starts over
    }
  }

  @override
  Future<void> put(String id, LastSeen seen) => _change((all) => all[id] = seen);
  @override
  Future<void> remove(String id) => _change((all) => all.remove(id));
}
