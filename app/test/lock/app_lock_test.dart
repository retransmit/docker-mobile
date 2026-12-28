import 'dart:async';

import 'package:docker_mobile/src/lock/app_lock.dart';
import 'package:docker_mobile/src/lock/unlocker.dart';
import 'package:docker_mobile/src/storage/lock_store.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_session.dart';
import '../support/fake_unlocker.dart';

class _BrokenStore extends InMemoryLockStore {
  bool canSave = false;
  @override
  Future<LockSettings> load() => Future.error(StateError('broken'));
  @override
  Future<void> save(LockSettings settings) => canSave ? super.save(settings) : Future.error(StateError('broken'));
}

void main() {
  late FakeUnlocker unlocker;
  late ManualLifecycleSource lifecycle;
  late DateTime clock;
  late AppLock lock;

  Future<void> start(LockStore store) async {
    unlocker = FakeUnlocker();
    lifecycle = ManualLifecycleSource();
    clock = DateTime(2026, 1, 1, 12);
    lock = AppLock(store: store, unlocker: unlocker, lifecycle: lifecycle, now: () => clock, inFront: () => true);
    addTearDown(lock.dispose);
    expect((lock.state.known, lock.state.locked), (false, true));
    await pumpEventQueue();
  }

  Future<void> open({Duration after = const Duration(minutes: 1)}) async {
    await start(InMemoryLockStore(LockSettings(on: true, after: after)));
    await unlocker.answer(UnlockResult.unlocked);
    expect(lock.state.locked, isFalse);
  }

  void leave() => [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused].forEach(lifecycle.emit);
  Future<void> comeBack() async {
    [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed].forEach(lifecycle.emit);
    await pumpEventQueue();
  }

  test('off: open at once, and for ever', () async {
    await start(InMemoryLockStore());
    expect((lock.state.known, lock.state.locked), (true, false));
    leave();
    clock = clock.add(const Duration(days: 9));
    await comeBack();
    expect(lock.state.locked, isFalse);
    expect(unlocker.asked, isEmpty);
  });

  test('on: locked at the start, asks by itself once', () async {
    await start(InMemoryLockStore(const LockSettings(on: true)));
    expect(lock.state.locked, isTrue);
    expect(unlocker.asked, hasLength(1));
    await unlocker.answer(UnlockResult.cancelled);
    expect((lock.state.locked, lock.state.asking), (true, false));
    expect(unlocker.asked, hasLength(1));
    unawaited(lock.unlock());
    await unlocker.answer(UnlockResult.unlocked);
    expect(lock.state.locked, isFalse);
  });

  for (final minutes in [0, 1, 5, 15]) {
    test('locks after $minutes minutes away, not before', () async {
      await open(after: Duration(minutes: minutes));
      if (minutes > 0) {
        leave();
        clock = clock.add(Duration(minutes: minutes) - const Duration(seconds: 1));
        await comeBack();
        expect(lock.state.locked, isFalse);
      }
      leave();
      clock = clock.add(Duration(minutes: minutes));
      lifecycle.emit(AppLifecycleState.hidden);
      lifecycle.emit(AppLifecycleState.inactive);
      expect(lock.state.locked, isTrue, reason: 'before the first picture');
      expect(unlocker.asked, hasLength(1));
      lifecycle.emit(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(unlocker.asked, hasLength(2));
    });
  }

  test('time away does not add up', () async {
    await open();
    for (var i = 0; i < 5; i++) {
      leave();
      clock = clock.add(const Duration(seconds: 40));
      await comeBack();
      clock = clock.add(const Duration(minutes: 5));
    }
    expect(lock.state.locked, isFalse);
  });

  test('a glance at the notifications is not leaving', () async {
    await open(after: Duration.zero);
    lifecycle.emit(AppLifecycleState.inactive);
    clock = clock.add(const Duration(minutes: 9));
    lifecycle.emit(AppLifecycleState.resumed);
    expect(lock.state.locked, isFalse);
  });

  test('a clock that was set back locks', () async {
    await open(after: const Duration(minutes: 15));
    leave();
    clock = clock.subtract(const Duration(seconds: 1));
    await comeBack();
    expect(lock.state.locked, isTrue);
  });

  for (final order in ['before', 'after']) {
    test('the prompt takes the screen itself: a no $order the return does not ask again', () async {
      await start(InMemoryLockStore(const LockSettings(on: true, after: Duration.zero)));
      leave(); // the PIN page of the phone
      if (order == 'before') await unlocker.answer(UnlockResult.cancelled);
      await comeBack();
      if (order == 'after') await unlocker.answer(UnlockResult.cancelled);
      await pumpEventQueue();
      expect(lock.state.locked, isTrue);
      expect(unlocker.asked, hasLength(1));
      // Really leaving and coming back asks again.
      leave();
      await comeBack();
      expect(unlocker.asked, hasLength(2));
    });

    test('the prompt takes the screen itself: a yes $order the return stays open', () async {
      await start(InMemoryLockStore(const LockSettings(on: true, after: Duration.zero)));
      leave();
      if (order == 'before') await unlocker.answer(UnlockResult.unlocked);
      await comeBack();
      if (order == 'after') await unlocker.answer(UnlockResult.unlocked);
      await pumpEventQueue();
      expect(lock.state.locked, isFalse);
    });
  }

  test('a dialog of the app itself is no leaving for a minute', () async {
    await open(after: Duration.zero);
    lock.opensDialog();
    leave();
    clock = clock.add(const Duration(seconds: 59));
    await comeBack();
    expect(lock.state.locked, isFalse);
    leave(); // only that once
    await comeBack();
    expect(lock.state.locked, isTrue);
    await unlocker.answer(UnlockResult.unlocked);
    lock.opensDialog();
    leave();
    clock = clock.add(const Duration(minutes: 1));
    await comeBack();
    expect(lock.state.locked, isTrue);
  });

  test('leaving during the question to switch it off locks after a while', () async {
    await open();
    unawaited(lock.turnOff());
    await pumpEventQueue();
    leave();
    clock = clock.add(const Duration(hours: 1));
    await comeBack();
    await unlocker.answer(UnlockResult.cancelled);
    expect((lock.state.locked, lock.state.settings.on), (true, true));
  });

  test('leaving during that question locks at once on the return, and a yes to it opens again', () async {
    await open();
    unawaited(lock.turnOff());
    await pumpEventQueue();
    leave();
    clock = clock.add(const Duration(hours: 1));
    await comeBack();
    expect(lock.state.locked, isTrue);
    await unlocker.answer(UnlockResult.unlocked);
    expect((lock.state.locked, lock.state.settings.on), (false, false));
  });

  group('a prompt that Android drops without a word', () {
    void later(FakeAsync time, void Function(AppLock lock, FakeUnlocker unlocker, ManualLifecycleSource lifecycle, InMemoryLockStore store) body, {bool on = true}) {
      final unlocker = FakeUnlocker(), lifecycle = ManualLifecycleSource();
      final store = InMemoryLockStore(LockSettings(on: on, after: Duration.zero));
      final lock = AppLock(store: store, unlocker: unlocker, lifecycle: lifecycle, inFront: () => true);
      time.flushMicrotasks();
      body(lock, unlocker, lifecycle, store);
      lock.dispose();
    }

    test('leaves the Unlock button usable', () => fakeAsync((time) => later(time, (lock, unlocker, _, _) {
          expect(lock.state.asking, isTrue);
          time.elapse(const Duration(seconds: 11));
          expect((lock.state.asking, lock.state.locked, unlocker.givenUp), (false, true, 1));
          lock.unlock();
          expect(unlocker.asked, hasLength(2));
        })));

    test('does not keep the app open for ever', () => fakeAsync((time) => later(time, on: false, (lock, unlocker, lifecycle, store) {
          store.settings = const LockSettings(on: true, after: Duration.zero);
          lock.turnOn();
          time.elapse(const Duration(seconds: 11));
          expect(lock.state.asking, isFalse);
          lock.turnOn();
          expect(unlocker.asked, hasLength(2));
        })));

    test('one that is shown may take as long as it likes', () => fakeAsync((time) => later(time, (lock, unlocker, lifecycle, _) {
          lifecycle.emit(AppLifecycleState.inactive); // the prompt is over the app
          time.elapse(const Duration(minutes: 5));
          expect((lock.state.asking, unlocker.givenUp), (true, 0));
        })));
  });

  test('switching it on and off needs the unlock', () async {
    final store = InMemoryLockStore();
    await start(store);
    unawaited(lock.turnOn());
    await unlocker.answer(UnlockResult.cancelled);
    expect((lock.state.settings.on, store.settings.on), (false, false));
    unawaited(lock.turnOn());
    await unlocker.answer(UnlockResult.unlocked);
    expect((lock.state.settings.on, store.settings.on, lock.state.locked), (true, true, false));
    unawaited(lock.turnOff());
    await unlocker.answer(UnlockResult.cancelled);
    expect(store.settings.on, isTrue);
    unawaited(lock.turnOff());
    await unlocker.answer(UnlockResult.unlocked);
    expect(store.settings.on, isFalse);
  });

  test('a phone without a screen lock cannot switch it on, and says why', () async {
    await start(InMemoryLockStore());
    unawaited(lock.turnOn());
    await unlocker.answer(UnlockResult.noScreenLock);
    expect(lock.state.settings.on, isFalse);
    expect(lock.state.message, contains('no screen lock'));
  });

  test('a screen lock that was removed later keeps it locked', () async {
    await start(InMemoryLockStore(const LockSettings(on: true)));
    await unlocker.answer(UnlockResult.noScreenLock);
    expect(lock.state.locked, isTrue);
    expect(lock.state.message, contains('no screen lock'));
  });

  test('a setting that cannot be read counts as on, but shuts nobody out for ever', () async {
    await start(_BrokenStore());
    expect(lock.state.locked, isTrue);
    await unlocker.answer(UnlockResult.cancelled);
    expect(lock.state.locked, isTrue);
    unawaited(lock.unlock());
    await unlocker.answer(UnlockResult.noScreenLock);
    expect(lock.state.locked, isFalse);
  });

  test('a setting that cannot be saved is not shown as set', () async {
    await start(_BrokenStore());
    await unlocker.answer(UnlockResult.unlocked);
    await lock.setDelay(const Duration(minutes: 5));
    expect(lock.state.settings.after, const Duration(minutes: 1));
    expect(lock.state.message, contains('could not be saved'));
  });

  test('nothing can be set while it is locked', () async {
    final store = InMemoryLockStore(const LockSettings(on: true));
    await start(store);
    await unlocker.answer(UnlockResult.cancelled);
    await lock.turnOff();
    await lock.setDelay(const Duration(minutes: 15));
    expect(store.settings.on, isTrue);
    expect(store.settings.after, const Duration(minutes: 1));
  });
}
