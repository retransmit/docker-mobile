import 'package:docker_mobile/src/storage/last_seen_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final at = DateTime.utc(2026, 12, 28, 10);

  test('keeps an entry for each server and removes one', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = SecureLastSeenStore();
    await Future.wait([
      store.put('a', LastSeen(at: at, containers: 21, problems: 1)),
      store.put('b', LastSeen(at: at, containers: 2, problems: 0)),
    ]);
    final all = await SecureLastSeenStore().all();
    expect(all.keys, unorderedEquals(['a', 'b']));
    expect((all['a']!.at, all['a']!.containers, all['a']!.problems), (at, 21, 1));
    await store.remove('a');
    expect((await store.all()).keys, ['b']);
  });

  for (final bad in ['nonsense', '[]', '{"a": 3}', '{"a": {"at": "x"}}']) {
    test('reads $bad as nothing', () async {
      FlutterSecureStorage.setMockInitialValues({'last_seen': bad});
      expect(await SecureLastSeenStore().all(), isEmpty);
    });
  }
}
