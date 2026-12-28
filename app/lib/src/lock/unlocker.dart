import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_auth/local_auth.dart';

enum UnlockResult {
  unlocked,
  cancelled,

  /// The phone has no PIN, pattern or password.
  noScreenLock,

  /// The phone wants a pause after too many wrong tries.
  tooOften,
  failed,

  /// Another prompt has taken the place of this one.
  replaced,
}

/// Asks for the unlock of the phone itself.
abstract class Unlocker {
  Future<UnlockResult> ask(String reason);

  /// Forgets a prompt that does not answer, so that there can be another one.
  void giveUp();
}

class LocalAuthUnlocker implements Unlocker {
  final Future<bool> Function(String reason) _ask;
  final Future<void> Function() _close;
  LocalAuthUnlocker({Future<bool> Function(String reason)? ask, Future<void> Function()? close})
      : _ask = ask ?? _prompt,
        _close = close ?? _stop;

  static Future<void> _stop() => LocalAuthentication().stopAuthentication();

  /// Fingerprint, face, or the PIN of the phone.
  static Future<bool> _prompt(String reason) =>
      LocalAuthentication().authenticate(localizedReason: reason, persistAcrossBackgrounding: false, sensitiveTransaction: false);

  Future<UnlockResult>? _open;

  /// While a prompt is open there is no second one.
  @override
  Future<UnlockResult> ask(String reason) {
    final open = _open;
    if (open != null) return open;
    late final Future<UnlockResult> mine;
    mine = _run(reason).whenComplete(() {
      if (identical(_open, mine)) _open = null;
    });
    return _open = mine;
  }

  @override
  void giveUp() {
    _open = null;
    unawaited(_close().catchError((Object _) {}));
  }

  Future<UnlockResult> _run(String reason) async {
    try {
      return await _ask(reason) ? UnlockResult.unlocked : UnlockResult.cancelled;
    } on LocalAuthException catch (e) {
      return switch (e.code) {
        LocalAuthExceptionCode.noCredentialsSet => UnlockResult.noScreenLock,
        LocalAuthExceptionCode.userCanceled ||
        LocalAuthExceptionCode.systemCanceled ||
        LocalAuthExceptionCode.timeout ||
        LocalAuthExceptionCode.userRequestedFallback ||
        LocalAuthExceptionCode.authInProgress =>
          UnlockResult.cancelled,
        LocalAuthExceptionCode.temporaryLockout || LocalAuthExceptionCode.biometricLockout => UnlockResult.tooOften,
        _ => UnlockResult.failed,
      };
    } catch (_) {
      return UnlockResult.failed;
    }
  }
}

/// Overridden with a fake in tests.
final unlockerProvider = Provider<Unlocker>((ref) => LocalAuthUnlocker());
