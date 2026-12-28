import 'dart:async';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../session/lifecycle_source.dart';
import '../state/providers.dart';
import '../storage/lock_store.dart';
import 'unlocker.dart';

class AppLockState {
  final LockSettings settings;

  /// False until the setting is read; nothing may be shown before.
  final bool known;
  final bool locked;

  /// The prompt of the phone is open.
  final bool asking;

  /// Why it could not be unlocked, or switched on or off.
  final String? message;
  const AppLockState({
    this.settings = const LockSettings(),
    this.known = false,
    this.locked = true,
    this.asking = false,
    this.message,
  });

  AppLockState _to({LockSettings? settings, bool? known, bool? locked, bool? asking, String? message}) => AppLockState(
        settings: settings ?? this.settings,
        known: known ?? this.known,
        locked: locked ?? this.locked,
        asking: asking ?? this.asking,
        message: message,
      );
}

/// Locks the app at the start and after it was away for a while. What runs in
/// the app goes on: only looking at it and touching it is locked.
class AppLock extends StateNotifier<AppLockState> {
  final LockStore _store;
  final Unlocker _unlocker;
  final DateTime Function() _now;
  final bool Function() _inFront;
  late final StreamSubscription<AppLifecycleState> _lifecycle;

  AppLock({
    required this._store,
    required this._unlocker,
    required LifecycleSource lifecycle,
    DateTime Function()? now,
    bool Function()? inFront,
  })  : _now = now ?? DateTime.now,
        _inFront = inFront ?? _isInFront,
        super(const AppLockState()) {
    _lifecycle = lifecycle.changes.listen(_onLifecycle);
    _load();
  }

  static bool _isInFront() =>
      const {null, AppLifecycleState.resumed}.contains(WidgetsBinding.instance.lifecycleState);

  /// The clock can be set back; this cannot, but it stands still while the
  /// phone sleeps. The longer of the two counts.
  final _steady = Stopwatch()..start();
  (DateTime, Duration)? _left;

  /// It was the prompt or a dialog of this app that took the screen.
  bool _ownDialog = false;
  bool _promptedPause = false;

  /// The setting could not be read. It may be on, or never have been.
  bool _unsure = false;

  /// Asked by itself for this locking already.
  bool _askedItself = false;

  static const _ownDialogTime = Duration(minutes: 1);

  @override
  void dispose() {
    _lifecycle.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    LockSettings settings;
    try {
      settings = await _store.load();
    } catch (_) {
      _unsure = true;
      settings = const LockSettings(on: true);
    }
    if (!mounted) return;
    state = state._to(settings: settings, known: true, locked: settings.on);
    _askItself();
  }

  AppLifecycleState _last = AppLifecycleState.resumed;

  void _onLifecycle(AppLifecycleState now) {
    final before = _last;
    _last = now;
    switch (now) {
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        // It is hidden on the way back, too.
        if (_left != null || before == AppLifecycleState.paused) return;
        _left = (_now(), _steady.elapsed);
        _promptedPause = state.asking;
      case AppLifecycleState.inactive:
        // On the way back, before the first picture.
        _lockIfAwayTooLong();
      case AppLifecycleState.resumed:
        _lockIfAwayTooLong();
        if (state.asking) return;
        final ownPause = _promptedPause;
        if (_left != null && !ownPause) _askedItself = false;
        _back();
        _askItself();
      case AppLifecycleState.detached:
        break;
    }
  }

  void _back() {
    _left = null;
    _ownDialog = _promptedPause = false;
  }

  void _lockIfAwayTooLong() {
    final left = _left;
    if (left == null || !state.settings.on || state.locked) return;
    final byClock = _now().difference(left.$1), steady = _steady.elapsed - left.$2;
    final own = _ownDialog || _promptedPause;
    final allowed = Duration(
        microseconds: own ? max(state.settings.after.inMicroseconds, _ownDialogTime.inMicroseconds) : state.settings.after.inMicroseconds);
    final away = byClock > steady ? byClock : steady;
    if (byClock.isNegative || away >= allowed) {
      _askedItself = false;
      state = state._to(locked: true);
    }
  }

  /// A dialog of the phone that this app opens now, such as the one to save a
  /// file, does not count as leaving for a minute.
  void opensDialog([bool opens = true]) => _ownDialog = opens;

  void _askItself() {
    if (!state.known || !state.locked || state.asking || _askedItself || !_inFront()) return;
    _askedItself = true;
    unawaited(unlock());
  }

  Future<void> unlock() async {
    if (!state.locked || !_mayAskAgain()) return;
    final result = await _ask('Unlock Docker Mobile');
    if (!mounted || result == UnlockResult.replaced) return;
    // Without a screen lock it cannot have been switched on with this phone
    // as it is, and nobody could ever get in again.
    if (result == UnlockResult.unlocked || result == UnlockResult.noScreenLock && _unsure) {
      _back();
      state = state._to(locked: false, settings: _unsure && result != UnlockResult.unlocked ? const LockSettings() : null);
    } else {
      state = state._to(message: _why(result));
    }
  }

  /// The prompt that is open, and since when.
  Completer<UnlockResult>? _given;
  final _sinceAsked = Stopwatch();

  /// Android can drop a prompt without a word when it comes just as the app is
  /// left, and the app cannot see whether one is shown. But whoever can tap a
  /// button of the app has none over it: then the old one is forgotten. Not
  /// at once, because a prompt takes a moment to come up.
  bool _mayAskAgain() {
    final given = _given;
    if (given == null) return true;
    if (_sinceAsked.elapsed < const Duration(seconds: 2)) return false;
    _unlocker.giveUp();
    if (!given.isCompleted) given.complete(UnlockResult.cancelled);
    return true;
  }

  Future<UnlockResult> _ask(String reason) async {
    state = state._to(asking: true);
    final given = _given = Completer<UnlockResult>();
    _sinceAsked
      ..reset()
      ..start();
    unawaited(_unlocker.ask(reason).then((r) {
      if (!given.isCompleted) given.complete(r);
    }));
    final result = await given.future;
    if (!identical(_given, given)) return UnlockResult.replaced;
    _given = null;
    if (mounted) {
      state = state._to(asking: false);
      if (result != UnlockResult.unlocked && !state.locked) _lockIfAwayTooLong();
      // The return was not looked at while the prompt was open.
      if (_last == AppLifecycleState.resumed) _back();
    }
    return result;
  }

  static String? _why(UnlockResult result) => switch (result) {
        UnlockResult.unlocked || UnlockResult.cancelled || UnlockResult.replaced => null,
        UnlockResult.noScreenLock =>
          'This phone has no screen lock. Set a PIN, a pattern or a fingerprint in the settings of the phone, then come back.',
        UnlockResult.tooOften => 'Too many tries. Wait a little, or unlock the phone with its PIN first.',
        UnlockResult.failed => 'The phone could not ask for its unlock. Try again.',
      };

  Future<void> turnOn() => _set(true, 'Switch on the app lock');
  Future<void> turnOff() => _set(false, 'Switch off the app lock');

  Future<void> _set(bool on, String reason) async {
    if (!state.known || state.locked || state.settings.on == on || !_mayAskAgain()) return;
    final result = await _ask(reason);
    if (!mounted || result == UnlockResult.replaced) return;
    if (result != UnlockResult.unlocked) {
      state = state._to(message: _why(result));
      _askItself(); // it can have locked meanwhile
      return;
    }
    _back();
    // That was the unlock, too, if it has locked in the meantime.
    state = state._to(locked: false);
    await _save(state.settings.copyWith(on: on));
  }

  Future<void> setDelay(Duration after) async {
    if (state.known && !state.locked) await _save(state.settings.copyWith(after: after));
  }

  Future<void> _save(LockSettings settings) async {
    try {
      await _store.save(settings);
      _unsure = false;
      if (mounted) state = state._to(settings: settings);
    } catch (_) {
      if (mounted) state = state._to(message: 'The setting could not be saved.');
    }
  }
}

final lockStoreProvider = Provider<LockStore>((ref) => SecureLockStore());

final appLockProvider = StateNotifierProvider<AppLock, AppLockState>((ref) => AppLock(
      store: ref.watch(lockStoreProvider),
      unlocker: ref.watch(unlockerProvider),
      lifecycle: ref.watch(lifecycleSourceProvider),
    ));
