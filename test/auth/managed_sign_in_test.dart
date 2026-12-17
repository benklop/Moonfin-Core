import 'package:flutter_test/flutter_test.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:server_core/server_core.dart';

import 'package:moonfin/auth/models/login_state.dart';
import 'package:moonfin/auth/models/server.dart';
import 'package:moonfin/auth/models/silo_native_offer.dart';
import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/auth_repository.dart';
import 'package:moonfin/auth/repositories/server_repository.dart';
import 'package:moonfin/auth/services/managed_sign_in.dart';
import 'package:moonfin/auth/store/authentication_preferences.dart';
import 'package:moonfin/auth/store/authentication_store.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';

final _server = Server(
  id: 'srv',
  name: 'Home',
  address: 'https://jellyfin.example.test',
  version: '10.11.0',
  serverType: ServerType.jellyfin,
  dateAdded: DateTime(2026),
);

class _Servers extends Fake implements ServerRepository {
  final known = <Server>[];

  @override
  List<Server> get servers => known;

  @override
  Future<void> loadStoredServers() async {}

  @override
  Future<Server?> addServer(
    String address, {
    SiloNativeOfferHandler? offerSiloNative,
  }) async {
    known.add(_server);
    return _server;
  }
}

class _Store extends Fake implements AuthenticationStore {
  final users = <String>[];

  @override
  List<PrivateUser> getUsers(String serverId) => [
    for (final id in users)
      PrivateUser(
        id: id,
        name: id,
        serverId: serverId,
        accessToken: 't',
        lastUsed: DateTime(2026),
      ),
  ];
}

/// Quick Connect on a server with [grants] armed: each request is approved
/// as the next one until none are left.
class _Auth extends Fake implements AuthRepository {
  final _Store store;
  final List<String> grants;
  final pending = <String, String>{};
  int started = 0;
  _Auth(this.store, this.grants);

  Map<String, dynamic> initiate() {
    final secret = 's${started++}';
    if (grants.isEmpty) return {'Secret': secret, 'Authenticated': false};
    pending[secret] = grants.removeAt(0);
    return {'Secret': secret, 'Authenticated': true};
  }

  @override
  Future<LoginState> authenticateWithQuickConnect({
    required MediaServerClient client,
    required String serverId,
    required String secret,
  }) async {
    final user = pending.remove(secret)!;
    store.users.add(user);
    return Authenticated(userId: user, serverId: serverId);
  }
}

class _AuthApi extends Fake implements AuthApi {
  final _Auth auth;
  _AuthApi(this.auth);

  @override
  Future<Map<String, dynamic>> initiateQuickConnect() async => auth.initiate();
}

class _Client extends Fake implements MediaServerClient {
  final _Auth auth;
  _Client(this.auth);

  @override
  AuthApi get authApi => _AuthApi(auth);
}

class _Clients extends Fake implements MediaServerClientFactory {
  final _Auth auth;
  _Clients(this.auth);

  @override
  MediaServerClient getClient({
    required String serverId,
    required ServerType serverType,
    required String baseUrl,
  }) => _Client(auth);
}

void main() {
  late _Servers servers;
  late _Store store;
  late _Auth auth;
  late PreferenceStore prefs;

  Future<void> apply(Map<Object?, Object?>? config) => ManagedSignIn(
    servers,
    store,
    auth,
    _Clients(auth),
    prefs,
    readConfig: () async => config,
  ).apply();

  final config = {'server_url': _server.address, 'user_count': 2};

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = PreferenceStore();
    await prefs.init();
    servers = _Servers();
    store = _Store();
    auth = _Auth(store, ['mom', 'dad']);
  });

  test('signs in each missing user with an approved Quick Connect', () async {
    await apply(config);
    expect(servers.known, [_server]);
    expect(store.users, ['mom', 'dad']);
  });

  test('stops at a request the server did not approve', () async {
    auth.grants.removeLast();
    await apply(config);
    expect(store.users, ['mom']);
    expect(auth.started, 2);
  });

  test('users already signed in are not requested again', () async {
    servers.known.add(_server);
    store.users.add('mom');
    await apply(config);
    expect(store.users, ['mom', 'mom']);
    expect(auth.started, 1);
  });

  test('does nothing without a usable configuration', () async {
    await apply(null);
    await apply({'server_url': _server.address});
    await apply({'user_count': 2});
    expect(auth.started, 0);
    expect(servers.known, isEmpty);
  });

  test('auto_sign_in sets the auto sign-in behaviour', () async {
    await apply({'auto_sign_in': 'disabled'});
    expect(
      prefs.get(AuthenticationPreferences.autoLoginUserBehavior),
      UserSelectBehavior.disabled,
    );
    await apply({'auto_sign_in': 'bogus'});
    expect(
      prefs.get(AuthenticationPreferences.autoLoginUserBehavior),
      UserSelectBehavior.disabled,
    );
  });
}
