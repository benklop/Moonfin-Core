import 'package:flutter/services.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:logger/logger.dart';

import '../../data/services/media_server_client_factory.dart';
import '../../preference/preference_constants.dart';
import '../../util/platform_detection.dart';
import '../../util/server_url.dart';
import '../models/login_state.dart';
import '../repositories/auth_repository.dart';
import '../repositories/server_repository.dart';
import '../store/authentication_preferences.dart';
import '../store/authentication_store.dart';

/// Hands-off sign-in for a device an MDM set up for someone else.
///
/// The MDM's managed configuration (res/xml/app_restrictions.xml) names the
/// server, the device ID, and how many users to sign in. For each user still
/// missing, this starts an ordinary Quick Connect request and signs in if the
/// server approves it straight away, for instance through a grant its admin
/// armed for this device. Otherwise the usual sign-in, code and all, applies.
/// It may also set auto sign-in (`auto_sign_in`: `disabled` opens on the user
/// picker, `last_user` on whoever was last signed in).
class ManagedSignIn {
  final ServerRepository _servers;
  final AuthenticationStore _store;
  final AuthRepository _auth;
  final MediaServerClientFactory _clients;
  final PreferenceStore _prefs;
  final Future<Map<Object?, Object?>?> Function() _readConfig;

  ManagedSignIn(
    this._servers,
    this._store,
    this._auth,
    this._clients,
    this._prefs, {
    Future<Map<Object?, Object?>?> Function()? readConfig,
  }) : _readConfig = readConfig ?? readManagedConfig;

  static const _channel = MethodChannel('org.moonfin.androidtv/platform');

  /// The managed configuration, or null off Android or when unavailable.
  static Future<Map<Object?, Object?>?> readManagedConfig() async {
    if (!PlatformDetection.isAndroid) return null;
    try {
      return await _channel.invokeMapMethod<Object?, Object?>('managedConfig');
    } on Exception {
      return null;
    }
  }

  /// The device ID the managed configuration asks for, if any.
  static Future<String?> managedDeviceId() async {
    final id = (await readManagedConfig())?['device_id'];
    return id is String && id.trim().isNotEmpty ? id.trim() : null;
  }

  Future<void> apply() async {
    final config = await _readConfig();
    final autoSignIn = switch (config?['auto_sign_in']) {
      'disabled' => UserSelectBehavior.disabled,
      'last_user' => UserSelectBehavior.lastUser,
      _ => null,
    };
    if (autoSignIn != null) {
      await _prefs.set(
        AuthenticationPreferences.autoLoginUserBehavior,
        autoSignIn,
      );
    }

    final url = config?['server_url'];
    final count = config?['user_count'];
    if (url is! String || url.trim().isEmpty || count is! int || count <= 0) {
      return;
    }

    await _servers.loadStoredServers();
    final wanted = normalizeServerBaseUrl(url).toLowerCase();
    final server =
        _servers.servers
            .where(
              (s) => normalizeServerBaseUrl(s.address).toLowerCase() == wanted,
            )
            .firstOrNull ??
        await _servers.addServer(url.trim());
    if (server == null) return;

    final client = _clients.getClient(
      serverId: server.id,
      serverType: server.serverType,
      baseUrl: server.address,
    );
    var missing = count - _store.getUsers(server.id).length;
    while (missing-- > 0) {
      final started = await client.authApi.initiateQuickConnect();
      final secret = started['Secret'];
      if (started['Authenticated'] != true || secret is! String) return;
      final result = await _auth.authenticateWithQuickConnect(
        client: client,
        serverId: server.id,
        secret: secret,
      );
      if (result is! Authenticated) return;
    }
  }
}

/// Runs [ManagedSignIn.apply] without letting a failure or a slow server hold
/// up startup.
Future<void> applyManagedSignIn(ManagedSignIn signIn) async {
  try {
    await signIn.apply().timeout(const Duration(seconds: 15));
  } catch (e) {
    Logger().w('Managed sign-in skipped', error: e);
  }
}
