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

class _UsersApi extends Fake implements UsersApi {
  final _Client client;
  _UsersApi(this.client);

  @override
  Future<ServerUser> getCurrentUser() async {
    final owner = client.tokens[client.accessToken];
    if (owner == null) throw Exception('401');
    return ServerUser(id: owner, name: 'Name of $owner');
  }
}

class _Client extends Fake implements MediaServerClient {
  final Map<String, String> tokens;
  _Client(this.tokens);

  @override
  String? accessToken;

  @override
  String? userId;

  @override
  UsersApi get usersApi => _UsersApi(this);
}

class _Factory extends Fake implements MediaServerClientFactory {
  final Map<String, String> tokens;
  _Factory(this.tokens);

  @override
  MediaServerClient getClient({
    required String serverId,
    required ServerType serverType,
    required String baseUrl,
  }) => _Client(tokens);

  @override
  void removeClient(String serverId) {}
}

String _config({
  List<Map<String, String>> users = const [],
  int? revision = 1,
  String? defaultUser,
  bool lock = false,
  String source = 'managed',
}) => jsonEncode({
  'source': source,
  'server_url': _url,
  'device_id': 'mdm-7',
  'users': users,
  'default_user_id': ?defaultUser,
  'config_revision': ?revision,
  'lock_server': lock,
});

Map<String, String> _user(String id) => {
  'user_id': id,
  'access_token': 'token-$id',
};

void main() {
  group('ManagedProvisioning.parse', () {
    test('reads every key', () {
      final parsed = ManagedProvisioning.parse(
        _config(
          users: [_user('a'), _user('b')],
          revision: 4,
          defaultUser: 'b',
          lock: true,
        ),
      )!;
      expect(parsed.source, 'managed');
      expect(parsed.serverUrl, _url);
      expect(parsed.deviceId, 'mdm-7');
      expect(parsed.users.map((u) => u.userId), ['a', 'b']);
      expect(parsed.users.first.accessToken, 'token-a');
      expect(parsed.defaultUserId, 'b');
      expect(parsed.revision, 4);
      expect(parsed.lockServer, isTrue);
    });

    test('skips incomplete and repeated users', () {
      final parsed = ManagedProvisioning.parse(jsonEncode({
        'users': [
          {'user_id': 'a'},
          {'access_token': 't'},
          _user('b'),
          {'user_id': 'B', 'access_token': 'other'},
          'nonsense',
        ],
      }))!;
      expect(parsed.users.map((u) => u.userId), ['b']);
    });

    test('accepts a revision sent as text', () {
      final parsed = ManagedProvisioning.parse('{"config_revision":"12"}')!;
      expect(parsed.revision, 12);
    });

    test('returns null for nothing usable', () {
      expect(ManagedProvisioning.parse(null), isNull);
      expect(ManagedProvisioning.parse(''), isNull);
      expect(ManagedProvisioning.parse('not json'), isNull);
      expect(ManagedProvisioning.parse('[1,2]'), isNull);
    });
  });

  group('ManagedSignIn', () {
    late PreferenceStore store;
    late AuthenticationPreferences authPrefs;
    late _Servers servers;
    late _AuthStore authStore;
    late _Session session;
    late Map<String, String> validTokens;
    String? config;

    ManagedSignIn build() => ManagedSignIn(
      servers,
      authStore,
      authPrefs,
      store,
      _Factory(validTokens),
      () => session,
      read: () async => ManagedProvisioning.parse(config),
    );

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      store = PreferenceStore();
      await store.init();
      authPrefs = AuthenticationPreferences(store);
      servers = _Servers();
      authStore = _AuthStore();
      session = _Session();
      validTokens = {'token-a': 'a', 'token-b': 'b'};
      config = null;
    });

    test('signs in every provisioned user and opens on the default', () async {
      config = _config(users: [_user('a'), _user('b')], defaultUser: 'b');
      final changed = await build().apply();

      expect(changed, isTrue);
      expect(servers.added, 1);
      expect(authStore.users.keys, unorderedEquals(['a', 'b']));
      expect(authStore.users['a']!.accessToken, 'token-a');
      expect(authStore.users['a']!.name, 'Name of a');
      expect(authPrefs.savedLastServerId, 'srv');
      expect(authPrefs.savedLastUserId, 'b');
    });

    test('does nothing again for the same revision', () async {
      config = _config(users: [_user('a')]);
      await build().apply();
      authStore.users.clear();

      expect(await build().apply(), isFalse);
      expect(authStore.users, isEmpty);
    });

    test('a new revision drops a user that was withdrawn', () async {
      config = _config(users: [_user('a'), _user('b')]);
      await build().apply();

      config = _config(users: [_user('a')], revision: 2);
      expect(await build().apply(), isTrue);
      expect(authStore.users.keys, ['a']);
    });

    test('withdrawing the active user ends that session', () async {
      config = _config(users: [_user('a'), _user('b')]);
      await build().apply();
      session.active = 'b';

      config = _config(users: [_user('a')], revision: 2);
      await build().apply();
      expect(session.destroyed, 1);
    });

    test('removing the provisioning signs its users out', () async {
      config = _config(users: [_user('a')]);
      await build().apply();

      config = null;
      expect(await build().apply(), isTrue);
      expect(authStore.users, isEmpty);
    });

    test('leaves users added by hand alone', () async {
      authStore.users['manual'] = PrivateUser(
        id: 'manual',
        name: 'Manual',
        serverId: 'srv',
        accessToken: 'x',
        lastUsed: DateTime(2026),
      );
      config = _config(users: [_user('a')]);
      await build().apply();
      config = null;
      await build().apply();
      expect(authStore.users.keys, ['manual']);
    });

    test('a refused token is skipped and retried next launch', () async {
      validTokens.remove('token-b');
      config = _config(users: [_user('a'), _user('b')]);
      await build().apply();
      expect(authStore.users.keys, ['a']);

      validTokens['token-b'] = 'b';
      await build().apply();
      expect(authStore.users.keys, unorderedEquals(['a', 'b']));
    });

    test('a token for another user is refused', () async {
      validTokens['token-a'] = 'someone-else';
      config = _config(users: [_user('a')]);
      await build().apply();
      expect(authStore.users, isEmpty);
    });

    test('reports the lock', () async {
      config = _config(users: [_user('a')], lock: true);
      final signIn = build();
      expect(signIn.isLocked, isFalse);
      await signIn.apply();
      expect(signIn.isLocked, isTrue);
    });
  });
}
