import 'package:docker_mobile/src/storage/lock_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('is off until it was switched on', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final settings = await SecureLockStore().load();
    expect((settings.on, settings.after), (false, const Duration(minutes: 1)));
  });

  test('keeps the setting', () async {
    FlutterSecureStorage.setMockInitialValues({});
    await SecureLockStore().save(const LockSettings(on: true, after: Duration(minutes: 15)));
    final settings = await SecureLockStore().load();
    expect((settings.on, settings.after), (true, const Duration(minutes: 15)));
  });

  for (final bad in ['nonsense', '{}', '{"on": "yes", "after": 1}']) {
    test('$bad is an error, not "off"', () {
      FlutterSecureStorage.setMockInitialValues({'app_lock': bad});
      expect(SecureLockStore().load(), throwsA(anything));
    });
  }
}
