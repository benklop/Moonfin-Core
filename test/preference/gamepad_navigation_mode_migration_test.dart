import 'package:flutter_test/flutter_test.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const legacyKey = 'pref_gamepad_navigation_enabled';

  Future<PreferenceStore> storeWith(Map<String, Object> values) async {
    SharedPreferences.setMockInitialValues(values);
    final store = PreferenceStore();
    await store.init();
    return store;
  }

  group('gamepad navigation mode migration', () {
    test('an explicit legacy off migrates to off', () async {
      final store = await storeWith({legacyKey: false});

      UserPreferences(store);
      await store.flushPendingWrites();

      expect(
        store.getString(UserPreferences.gamepadNavigationMode.key),
        GamepadNavigationMode.off.name,
      );
      // A stored false is a deliberate choice and must not fall to auto.
      expect(store.containsKey(legacyKey), isFalse);
    });

    test('an explicit legacy on migrates to on', () async {
      final store = await storeWith({legacyKey: true});

      UserPreferences(store);
      await store.flushPendingWrites();

      expect(
        store.getString(UserPreferences.gamepadNavigationMode.key),
        GamepadNavigationMode.on.name,
      );
      expect(store.containsKey(legacyKey), isFalse);
    });

    test('a never-touched switch leaves the new default in place', () async {
      final store = await storeWith({});

      UserPreferences(store);

      expect(
        store.containsKey(UserPreferences.gamepadNavigationMode.key),
        isFalse,
        reason: 'no stored value means the platform default (auto) applies',
      );
      expect(store.containsKey(legacyKey), isFalse);
    });

    test('an already-migrated store is left alone', () async {
      final store = await storeWith({
        UserPreferences.gamepadNavigationMode.key:
            GamepadNavigationMode.auto.name,
      });

      UserPreferences(store);

      expect(
        store.getString(UserPreferences.gamepadNavigationMode.key),
        GamepadNavigationMode.auto.name,
      );
    });
  });
}
