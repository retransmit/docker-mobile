import 'dart:async';

import 'package:docker_mobile/src/lock/unlocker.dart';
import 'package:flutter_test/flutter_test.dart';

/// The test answers each prompt.
class FakeUnlocker implements Unlocker {
  final asked = <String>[];
  Completer<UnlockResult>? _open;

  @override
  Future<UnlockResult> ask(String reason) {
    asked.add(reason);
    return (_open = Completer()).future;
  }

  int givenUp = 0;
  @override
  void giveUp() {
    givenUp++;
    _open = null;
  }

  Future<void> answer(UnlockResult result) async {
    if (_open == null) await pumpEventQueue();
    _open!.complete(result);
    _open = null;
    await pumpEventQueue();
  }
}
