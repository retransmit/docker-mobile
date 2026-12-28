import 'dart:async';

import 'package:docker_mobile/src/lock/unlocker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_auth/local_auth.dart';

void main() {
  LocalAuthUnlocker unlocker(Future<bool> Function(String reason) ask) => LocalAuthUnlocker(ask: ask);

  test('a yes unlocks, a no does not', () async {
    expect(await unlocker((_) async => true).ask('x'), UnlockResult.unlocked);
    expect(await unlocker((_) async => false).ask('x'), UnlockResult.cancelled);
  });

  for (final code in LocalAuthExceptionCode.values) {
    test('${code.name} never unlocks', () async {
      final result = await unlocker((_) async => throw LocalAuthException(code: code)).ask('x');
      expect(
          result,
          switch (code) {
            LocalAuthExceptionCode.noCredentialsSet => UnlockResult.noScreenLock,
            LocalAuthExceptionCode.userCanceled ||
            LocalAuthExceptionCode.systemCanceled ||
            LocalAuthExceptionCode.timeout ||
            LocalAuthExceptionCode.userRequestedFallback ||
            LocalAuthExceptionCode.authInProgress =>
              UnlockResult.cancelled,
            LocalAuthExceptionCode.temporaryLockout || LocalAuthExceptionCode.biometricLockout => UnlockResult.tooOften,
            _ => UnlockResult.failed,
          });
    });
  }

  test('anything else that goes wrong does not unlock', () async {
    expect(await unlocker((_) async => throw StateError('x')).ask('x'), UnlockResult.failed);
  });

  test('after giving up there can be another prompt, and the old answer changes nothing', () async {
    final answers = <Completer<bool>>[];
    var closed = 0;
    final u = LocalAuthUnlocker(ask: (_) => (answers..add(Completer())).last.future, close: () async => closed++);
    unawaited(u.ask('a'));
    u.giveUp();
    final second = u.ask('b');
    expect((answers.length, closed), (2, 1));
    answers.first.complete(true);
    await pumpEventQueue();
    expect(u.ask('c'), same(second));
    answers.last.complete(false);
    expect(await second, UnlockResult.cancelled);
  });

  test('two asks at once make one prompt', () async {
    final answer = Completer<bool>();
    var prompts = 0;
    final u = unlocker((_) {
      prompts++;
      return answer.future;
    });
    final both = Future.wait([u.ask('a'), u.ask('b')]);
    answer.complete(true);
    expect(await both, [UnlockResult.unlocked, UnlockResult.unlocked]);
    expect(prompts, 1);
    await u.ask('c');
    expect(prompts, 2);
  });
}
