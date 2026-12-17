import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:moonfin/auth/models/server.dart';
import 'package:moonfin/auth/models/silo_native_offer.dart';
import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/server_repository.dart';
import 'package:moonfin/auth/repositories/session_repository.dart';
import 'package:moonfin/auth/services/managed_provisioning.dart';
import 'package:moonfin/auth/services/managed_sign_in.dart';
import 'package:moonfin/auth/store/authentication_preferences.dart';
import 'package:moonfin/auth/store/authentication_store.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';

const _url = 'https://jellyfin.example.test';

final _server = Server(
  id: 'srv',
  name: 'Home',
  address: _url,
  version: '10.11.0',
  serverType: ServerType.jellyfin,
  dateAdded: DateTime(2026),
);

class _Servers extends Fake implements ServerRepository {
  final known = <Server>[];
  int added = 0;

  @override
  List<Server> get servers => List.unmodifiable(known);

  @override
  Future<void> loadStoredServers() async {}

  @override
  Future<Server?> addServer(
    String address, {
    SiloNativeOfferHandler? offerSiloNative,
  }) async {
    added++;
    known.add(_server);
    return _server;
  }
}

class _AuthStore extends Fake implements AuthenticationStore {
  final users = <String, PrivateUser>{};

  @override
  List<PrivateUser> getUsers(String serverId) =>
      users.values.where((u) => u.serverId == serverId).toList();

  @override
  Future<void> putUser(PrivateUser user) async => users[user.id] = user;

  @override
  Future<void> removeUser(String serverId, String userId) async =>
      users.remove(userId);
}

class _Session extends Fake implements SessionRepository {
  String? active;
  int destroyed = 0;

  @override
  String? get activeServerId => active == null ? null : 'srv';

  @override
  String? get activeUserId => active;

  @override
  Future<void> destroyCurrentSession({bool tokenKnownInvalid = false}) async {
    destroyed++;
    active = null;
  }
}

/// Stands in for Jellyfin's Quick Connect with grants armed on the server:
/// each request is approved as the next user in [grants] until none are left.
class _QuickConnect {
  final List<String> grants;
  int started = 0;
  int checked = 0;

  /// Approve on the first status check rather than at the start.
  bool approveLate = false;
  final _pending = <String, String?>{};

  _QuickConnect(List<String> grants) : grants = List.of(grants);

  Map<String, dynamic> initiate() {
    final secret = 'secret-${started++}';
    final user = grants.isEmpty ? null : grants.removeAt(0);
    _pending[secret] = user;
    return {
      'Code': '00000$started',
      'Secret': secret,
      'Authenticated': user != null && !approveLate,
    };
  }

  Map<String, dynamic> check(String secret) {
    checked++;
    return {'Authenticated': _pending[secret] != null};
  }

  Map<String, dynamic> authenticate(String secret) {
    final user = _pending.remove(secret);
    if (user == null) throw Exception('401');
    return {
      'AccessToken': 'token-$user',
      'User': {
        'Id': user,
        'Name': 'Name of $user',
        'Policy': {'IsAdministrator': false, 'EnableContentDownloading': true},
      },
    };
  }
}

class _AuthApi extends Fake implements AuthApi {
  final _QuickConnect qc;
  _AuthApi(this.qc);

  @override
  Future<Map<String, dynamic>> initiateQuickConnect() async => qc.initiate();

  @override
  Future<Map<String, dynamic>> checkQuickConnect(String secret) async =>
      qc.check(secret);

  @override
  Future<Map<String, dynamic>> authenticateWithQuickConnect(
    String secret,
  ) async => qc.authenticate(secret);
}

class _Client extends Fake implements MediaServerClient {
  final _QuickConnect qc;
  _Client(this.qc);

  @override
  AuthApi get authApi => _AuthApi(qc);
}

class _Factory extends Fake implements MediaServerClientFactory {
  final _QuickConnect qc;
  _Factory(this.qc);

  @override
  MediaServerClient getClient({
    required String serverId,
    required ServerType serverType,
    required String baseUrl,
  }) => _Client(qc);

  @override
  void removeClient(String serverId) {}
}

String _config({
  int userCount = 1,
  int? revision = 1,
  bool lock = false,
  String source = 'managed',
}) => jsonEncode({
  'source': source,
  'server_url': _url,
  'device_id': 'mdm-7',
  'user_count': userCount,
  'config_revision': ?revision,
  'lock_server': lock,
});

void main() {
  late _Servers servers;
  late _AuthStore authStore;
  late _Session session;
  late PreferenceStore store;
  late AuthenticationPreferences authPrefs;
  late _QuickConnect qc;
  String? config;

  ManagedSignIn build() => ManagedSignIn(
    servers,
    authStore,
    authPrefs,
    store,
    _Factory(qc),
    () => session,
    read: () async => ManagedProvisioning.parse(config),
    wait: (_) async {},
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = PreferenceStore();
    await store.init();
    authPrefs = AuthenticationPreferences(store);
    servers = _Servers();
    authStore = _AuthStore();
    session = _Session();
    qc = _QuickConnect(['a', 'b']);
    config = null;
  });

  group('parse', () {
    test('reads the keys and ignores secrets that are no longer used', () {
      final parsed = ManagedProvisioning.parse(jsonEncode({
        'server_url': ' $_url ',
        'device_id': 'mdm-7',
        'user_count': 2,
        'config_revision': '5',
        'lock_server': 'true',
        'users': [
          {'user_id': 'a', 'access_token': 'old'},
        ],
      }))!;
      expect(parsed.serverUrl, _url);
      expect(parsed.deviceId, 'mdm-7');
      expect(parsed.userCount, 2);
      expect(parsed.revision, 5);
      expect(parsed.lockServer, isTrue);
      expect(parsed.source, 'managed');
    });

    test('user_count is clamped and defaults to none', () {
      expect(ManagedProvisioning.parse('{"user_count": 500}')!.userCount, 20);
      expect(ManagedProvisioning.parse('{"user_count": -3}')!.userCount, 0);
      expect(ManagedProvisioning.parse('{"user_count": "2"}')!.userCount, 2);
      expect(ManagedProvisioning.parse('{}')!.userCount, 0);
    });

    test('unusable input is no provisioning', () {
      expect(ManagedProvisioning.parse(null), isNull);
      expect(ManagedProvisioning.parse(''), isNull);
      expect(ManagedProvisioning.parse('not json'), isNull);
      expect(ManagedProvisioning.parse('[1, 2]'), isNull);
    });
  });

  group('apply', () {
    test('nothing happens without provisioning', () async {
      expect(await build().apply(), isFalse);
      expect(qc.started, 0);
      expect(servers.added, 0);
    });

    test('signs in each user with an approved Quick Connect request', () async {
      config = _config(userCount: 2);

      expect(await build().apply(), isTrue);

      expect(servers.added, 1);
      expect(qc.started, 2);
      expect(authStore.users.keys, ['a', 'b']);
      expect(authStore.users['a']!.accessToken, 'token-a');
      expect(authStore.users['a']!.canDownload, isTrue);
      // Opens on the server's user picker rather than on one person.
      expect(authPrefs.savedLastServerId, 'srv');
      expect(authPrefs.savedLastUserId, isEmpty);
    });

    test('an approval landing a moment later is still taken', () async {
      config = _config();
      qc.approveLate = true;

      await build().apply();

      expect(qc.checked, 1);
      expect(authStore.users.keys, ['a']);
    });

    test('an unapproved request is left to the normal sign-in', () async {
      config = _config(userCount: 3);

      await build().apply();

      // Two grants: two users, then one request nobody approved, then stop.
      expect(qc.started, 3);
      expect(qc.checked, 3);
      expect(authStore.users.keys, ['a', 'b']);
    });

    test('users already signed in are not requested again', () async {
      config = _config(userCount: 2);
      final signIn = build();
      await signIn.apply();
      qc.grants.add('c');

      expect(await signIn.apply(), isFalse);
      expect(qc.started, 2);
    });

    test('a user signed out on the device is requested again', () async {
      config = _config(userCount: 2);
      final signIn = build();
      await signIn.apply();
      authStore.users.remove('b');
      qc.grants.add('b');

      expect(await signIn.apply(), isTrue);
      expect(authStore.users.keys, unorderedEquals(['a', 'b']));
    });

    test('an approval for a user already here stops the loop', () async {
      config = _config(userCount: 2);
      qc = _QuickConnect(['a', 'a', 'a']);

      await build().apply();

      expect(qc.started, 2);
      expect(authStore.users.keys, ['a']);
    });

    test('users added by hand are not counted or touched', () async {
      authStore.users['me'] = PrivateUser(
        id: 'me',
        name: 'Me',
        serverId: 'srv',
        accessToken: 't',
        lastUsed: DateTime(2026),
      );
      servers.known.add(_server);
      await authPrefs.setLastUserId('me');
      config = _config(userCount: 1);

      await build().apply();

      expect(authStore.users.keys, unorderedEquals(['me', 'a']));
      expect(authPrefs.savedLastUserId, 'me');

      config = null;
      await build().apply();
      expect(authStore.users.keys, ['me']);
    });

    test('withdrawing the provisioning signs its users out', () async {
      config = _config(userCount: 2);
      final signIn = build();
      await signIn.apply();
      session.active = 'a';

      config = _config(userCount: 0);
      expect(await signIn.apply(), isTrue);

      // The active user goes through the session, the other straight out.
      expect(session.destroyed, 1);
      expect(authStore.users.keys, isNot(contains('b')));
    });

    test('lock follows the provisioning', () async {
      config = _config(lock: true);
      final signIn = build();
      await signIn.apply();
      expect(signIn.isLocked, isTrue);

      config = null;
      await signIn.apply();
      expect(signIn.isLocked, isFalse);
    });

    test('concurrent calls share one run', () async {
      config = _config(userCount: 2);
      final signIn = build();
      await Future.wait([signIn.apply(), signIn.apply()]);
      expect(qc.started, 2);
    });
  });
}
