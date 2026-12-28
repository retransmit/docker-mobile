import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A file the user chose on the phone.
class PhoneFile {
  final String uri, name;
  const PhoneFile({required this.uri, required this.name});
}

class PhoneException implements Exception {
  final String message;
  const PhoneException(this.message);
  @override
  String toString() => message;
}

/// A file on the phone that is being written. It has to be ended, one way or
/// the other.
abstract class PhoneWriter {
  Future<void> write(List<int> bytes);

  /// Keeps the file.
  Future<void> finish();

  /// Deletes it: half a file must not look like a whole one.
  Future<void> discard();
}

/// A file on the phone that is being read. It has to be closed, also when
/// nothing was read of it.
class PhoneReader {
  final int size;
  final Stream<List<int>> content;
  final Future<void> Function() close;
  const PhoneReader({required this.size, required this.content, required this.close});
}

/// What the app needs from the phone itself.
class Phone {
  static const _channel = MethodChannel('docker_mobile/phone');

  static Future<T?> _call<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      throw const PhoneException('This is not possible on this phone yet.');
    } on PlatformException catch (e) {
      throw PhoneException(switch (e.code) {
        'full' => 'There is no room left on the phone.',
        'missing' => 'This phone has no app to choose files with.',
        'busy' => 'Another dialog is still open.',
        _ => 'The phone could not read or write the file.',
      });
    }
  }

  /// Keeps the picture of the app out of the recent apps. Returns whether
  /// screenshots are blocked with it.
  Future<bool> hideInRecents(bool hide) async {
    try {
      return await _call<bool>('hideInRecents', hide) ?? false;
    } on PhoneException {
      return false; // not on this system
    }
  }

  /// Asks where to save a file called [name]. Null when the user does not.
  Future<String?> saveAs(String name) => _call<String>('saveAs', name);

  Future<List<PhoneFile>> openFiles() async => [
        for (final f in (await _call<List<Object?>>('openFiles') ?? const []).cast<Map<Object?, Object?>>())
          PhoneFile(uri: f['uri']! as String, name: f['name'] as String? ?? ''),
      ];

  Future<PhoneWriter> write(String uri) async => _Writer(await _call<int>('startWriting', uri) as int);

  /// Takes a file away that was made for a download that did not begin. One
  /// with something in it was there before, and stays.
  Future<void> deleteIfEmpty(String uri) => _call<void>('deleteIfEmpty', uri);

  /// The size of a file and what is in it, read as it is asked for.
  Future<PhoneReader> read(String uri) async {
    final start = await _call<Map<Object?, Object?>>('startReading', uri);
    final id = start!['id']! as int;
    Stream<List<int>> content() async* {
      while (true) {
        final piece = await _call<Uint8List>('read', id);
        if (piece == null || piece.isEmpty) return;
        yield piece;
      }
    }

    return PhoneReader(size: start['size']! as int, content: content(), close: () => _call<void>('endReading', id));
  }
}

class _Writer implements PhoneWriter {
  final int _id;
  _Writer(this._id);

  @override
  Future<void> write(List<int> bytes) =>
      Phone._call('write', {'id': _id, 'bytes': bytes is Uint8List ? bytes : Uint8List.fromList(bytes)});
  @override
  Future<void> finish() => Phone._call('endWriting', {'id': _id, 'whole': true});
  @override
  Future<void> discard() => Phone._call('endWriting', {'id': _id, 'whole': false});
}

/// Overridden with a fake in tests.
final phoneProvider = Provider<Phone>((ref) => Phone());
