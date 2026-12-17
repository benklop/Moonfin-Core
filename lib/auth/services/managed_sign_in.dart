import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:logger/logger.dart';
import 'package:server_core/server_core.dart';

import '../../data/services/media_server_client_factory.dart';
import '../../util/server_url.dart';
import '../models/server.dart';
import '../models/user.dart';
import '../repositories/server_repository.dart';
import '../repositories/session_repository.dart';
import '../store/authentication_preferences.dart';
import '../store/authentication_store.dart';
import 'managed_provisioning.dart';

/// Signs a device that was set up for someone else in, without a login
/// screen and without any credentials in its configuration.
///
/// The provisioning says which server to use and how many users to sign in.
/// For each user still missing, the app starts an ordinary Jellyfin Quick
/// Connect request. If the server approves it straight away (for instance
/// because its admin armed a grant for this device), the user is stored like
/// any other. If not, nothing more happens here, and the person signs in the
/// normal way, Quick Connect code included.
///
/// Users added this way are remembered, so they are signed out again when
/// the provisioning is withdrawn, while users someone added by hand are left
/// alone.
class ManagedSignIn {
  final ServerRepository _serverRepo;
  final AuthenticationStore _authStore;
  final AuthenticationPreferences _authPrefs;
  final PreferenceStore _store;
  final MediaServerClientFactory _clientFactory;
  final SessionRepository Function() _session;
  final Future<ManagedProvisioning?> Function() _read;
  final Future<void> Function(Duration) _wait;

  final _logger = Logger();

  static const _managedUsersKey = 'managed_provisioning_users';

  /// How often, and how far apart, a request is checked for approval after
  /// it was started. An armed grant approves it before the start returns, so
  /// this only covers approvals that land a moment later.
  static const _checks = 3;
  static const _checkInterval = Duration(seconds: 1);

  ManagedProvisioning? _current;
  Future<bool>? _inFlight;

  ManagedSignIn(
    this._serverRepo,
    this._authStore,
    this._authPrefs,
    this._store,
    this._clientFactory,
    this._session, {
    Future<ManagedProvisioning?> Function()? read,
    Future<void> Function(Duration)? wait,
  }) : _read = read ?? ManagedProvisioning.read,
       _wait = wait ?? Future<void>.delayed;

  /// The provisioning last read, or null when the device has none.
  ManagedProvisioning? get current => _current;

  /// Whether sign-in is locked to the provisioned users.
  bool get isLocked => _current?.lockServer ?? false;

  /// [isLocked] for screens, false where no instance is registered.
  static bool get locked =>
      GetIt.instance.isRegistered<ManagedSignIn>() &&
      GetIt.instance<ManagedSignIn>().isLocked;

  /// Re-applies whenever the provisioning changes while the app is open.
  void listenForChanges() => ManagedProvisioning.listen(() async {
    await apply();
  });

  /// Reads the provisioning and signs in any users still missing. Returns
  /// whether any user was added or removed.
  Future<bool> apply() => _inFlight ??= _apply().whenComplete(() {
    _inFlight = null;
  });

  Future<bool> _apply() async {
    final provisioning = await _read();
    _current = provisioning;

    if (provisioning == null || provisioning.userCount == 0) {
      // Withdrawn: whoever it signed in is signed out again.
      return _removeManagedUsers();
    }

    final address = provisioning.serverUrl;
    if (address == null) {
      _logger.w('Provisioning asks for users but has no server_url; ignored');
      return false;
    }

    final server = await _ensureServer(address);
    if (server == null) {
      // Probably offline. Tried again on the next launch or change.
      _logger.w('Provisioned server $address could not be reached');
      return false;
    }

    final present = _authStore
        .getUsers(server.id)
        .map((u) => _key(server.id, u.id))
        .toSet();
    final managed = _managedUsers().intersection(present);
    var missing = provisioning.userCount - managed
        .where((k) => k.startsWith('${server.id}/'))
        .length;

    final added = <String>[];
    while (missing > 0) {
      final user = await _signInWithQuickConnect(server);
      if (user == null) break;
      await _authStore.putUser(user);
      final key = _key(server.id, user.id);
      if (managed.add(key)) {
        added.add(user.id);
        missing--;
      } else {
        // Approved for someone already here: the server has no more distinct
        // users lined up for this device.
        break;
      }
    }

    await _store.setStringList(_managedUsersKey, managed.toList());

    // Open on the provisioned server's user picker when no server was in use
    // yet. Nobody is chosen for the people at the TV: they pick themselves.
    if (added.isNotEmpty && _authPrefs.savedLastServerId.isEmpty) {
      await _authPrefs.setLastServerId(server.id);
    }

    return added.isNotEmpty;
  }

  Future<Server?> _ensureServer(String address) async {
    final wanted = normalizeServerBaseUrl(address).toLowerCase();
    if (wanted.isEmpty) return null;
    await _serverRepo.loadStoredServers();
    for (final server in _serverRepo.servers) {
      if (normalizeServerBaseUrl(server.address).toLowerCase() == wanted) {
        return server;
      }
    }
    try {
      return await _serverRepo.addServer(address);
    } catch (e) {
      _logger.w('Adding the provisioned server failed', error: e);
      return null;
    }
  }

  /// Starts one Quick Connect request and, when the server approves it right
  /// away, trades it for the user's session. Null when it wasn't approved,
  /// which leaves the person to sign in the normal way.
  Future<PrivateUser?> _signInWithQuickConnect(Server server) async {
    final clientKey = '${server.id}#provisioning';
    final client = _clientFactory.getClient(
      serverId: clientKey,
      serverType: server.serverType,
      baseUrl: server.address,
    );
    try {
      final started = await client.authApi.initiateQuickConnect();
      final secret = started['Secret'] as String?;
      if (secret == null || secret.isEmpty) return null;

      var approved = started['Authenticated'] == true;
      for (var i = 0; !approved && i < _checks; i++) {
        await _wait(_checkInterval);
        final state = await client.authApi.checkQuickConnect(secret);
        approved = state['Authenticated'] == true;
      }
      if (!approved) {
        _logger.i('Quick Connect request was not approved; normal sign-in applies');
        return null;
      }

      final result = await client.authApi.authenticateWithQuickConnect(secret);
      return _userFrom(result, server.id);
    } catch (e) {
      _logger.w('Provisioned Quick Connect sign-in failed', error: e);
      return null;
    } finally {
      _clientFactory.removeClient(clientKey);
    }
  }

  static PrivateUser? _userFrom(Map<String, dynamic> result, String serverId) {
    final token = result['AccessToken'] as String?;
    final user = result['User'];
    final userJson = user is Map ? Map<String, dynamic>.from(user) : null;
    final id = userJson?['Id']?.toString() ?? result['UserId']?.toString();
    if (token == null || token.isEmpty || id == null || id.isEmpty) return null;
    final name = (userJson?['Name'] as String? ?? '').trim();
    final policyJson = userJson?['Policy'];
    final policy = policyJson is Map
        ? UserPolicy.fromJson(Map<String, dynamic>.from(policyJson))
        : null;
    final tags = userJson?['ImageTags'];
    return PrivateUser(
      id: id,
      name: name.isNotEmpty ? name : 'Moonfin User',
      serverId: serverId,
      accessToken: token,
      lastUsed: DateTime.now(),
      imageTag:
          (userJson?['PrimaryImageTag'] as String?) ??
          (tags is Map ? tags['Primary'] as String? : null),
      isAdministrator: policy?.isAdministrator ?? false,
      canDownload: policy?.enableContentDownloading ?? false,
      canManageSubtitles: policy?.canFetchRemoteSubtitles ?? false,
      canManageCollections: policy?.enableCollectionManagement ?? false,
      canManageLiveTv: policy?.enableLiveTvManagement ?? false,
    );
  }

  Set<String> _managedUsers() =>
      (_store.getStringList(_managedUsersKey) ?? const <String>[]).toSet();

  /// Signs out every user this class signed in.
  Future<bool> _removeManagedUsers() async {
    final managed = _managedUsers();
    if (managed.isEmpty) return false;
    final session = _session();
    for (final entry in managed) {
      final split = entry.indexOf('/');
      if (split <= 0) continue;
      final serverId = entry.substring(0, split);
      final userId = entry.substring(split + 1);
      if (session.activeServerId == serverId && session.activeUserId == userId) {
        await session.destroyCurrentSession();
      } else {
        await _authStore.removeUser(serverId, userId);
      }
    }
    await _store.remove(_managedUsersKey);
    return true;
  }

  static String _key(String serverId, String userId) => '$serverId/$userId';
}
