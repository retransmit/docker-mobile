import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What the app needs from the phone itself.
class Phone {
  static const _channel = MethodChannel('docker_mobile/phone');

  /// Keeps the picture of the app out of the recent apps. Returns whether
  /// screenshots are blocked with it.
  Future<bool> hideInRecents(bool hide) async {
    try {
      return await _channel.invokeMethod<bool>('hideInRecents', hide) ?? false;
    } on MissingPluginException {
      return false; // not on this system
    } on PlatformException {
      return false;
    }
  }
}

/// Overridden with a fake in tests.
final phoneProvider = Provider<Phone>((ref) => Phone());
