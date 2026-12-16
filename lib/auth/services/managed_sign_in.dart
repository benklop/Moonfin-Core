import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:logger/logger.dart';

import '../../data/services/media_server_client_factory.dart';
import '../../util/server_url.dart';
import '../models/server.dart';
import '../models/user.dart';
import '../repositories/server_repository.dart';
import '../repositories/session_repository.dart';
import '../store/authentication_preferences.dart';
import '../store/authentication_store.dart';
import 'managed_provisioning.dart';

/// Signs the device in with the users it was provisioned with, so a TV set up
/// for someone else opens on their account without a login screen.
///
/// The users are stored like any other signed-in user. Those added this way
/// are remembered, so that a user later withdrawn from the provisioning is
/// signed out again, while users someone added by hand are left alone.
class ManagedSignIn {
  final ServerRepository _serverRepo;
  final AuthenticationStore _authStore;
  final AuthenticationPreferences _authPrefs;
  final PreferenceStore _store;
  final MediaServerClientFactory _clientFactory;
  final SessionRepository Function() _session;
  final Future<ManagedProvisioning?> Function() _read;

  final _logger = Logger();

  static const _appliedKey = 'managed_provisioning_applied';
  static const _managedUsersKey = 'managed_provisioning_users';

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
  }) : _read = read ?? ManagedProvisioning.read;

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

  /// Reads the provisioning and applies it if it changed since the last time.
  /// Returns whether any user was added or removed.
  Future<bool> apply() => _inFlight ??= _apply().whenComplete(() {
    _inFlight = null;
  });

  Future<bool> _apply() async {
    final provisioning = await _read();
    _current = provisioning;

    if (provisioning == null || provisioning.users.isEmpty) {
      // Withdrawn: whoever it signed in is signed out again.
      final removed = await _removeManagedUsers(keep: const {});
      if (provisioning == null) await _store.remove(_appliedKey);
      return removed;
    }

    final revision = provisioning.revision;
    final marker = '${provisioning.source}:$revision';
    if (revision != null && _store.getString(_appliedKey) == marker) {
      return false;
    }

    final address = provisioning.serverUrl;
    if (address == null) {
      _logger.w('Provisioning has users but no server_url; ignored');
      return false;
    }

    final server = await _ensureServer(address);
    if (server == null) {
      // Probably offline. Without the marker it is tried again next launch.
      _logger.w('Provisioned server $address could not be reached');
      return false;
    }

    final added = <String>{};
    for (final provisioned in provisioning.users) {
      final user = await _signIn(server, provisioned);
      if (user == null) continue;
      await _authStore.putUser(user);
      added.add(_key(server.id, user.id));
    }

    final previous = _managedUsers();
    final removed = await _removeManagedUsers(keep: added);
    await _store.setStringList(_managedUsersKey, added.toList());

    // Open on the requested user, or else on a provisioned one when nobody
    // has been signed in yet.
    final defaultId = provisioning.defaultUserId;
    final opening = defaultId != null && added.contains(_key(server.id, defaultId))
        ? defaultId
        : (_authPrefs.savedLastUserId.isEmpty && added.isNotEmpty
              ? added.first.substring(server.id.length + 1)
              : null);
    if (opening != null) {
      await _authPrefs.setLastServerId(server.id);
      await _authPrefs.setLastUserId(opening);
    }

    // Every user that failed is tried again on the next launch.
    if (added.length == provisioning.users.length) {
      await _store.setString(_appliedKey, marker);
    } else {
      await _store.remove(_appliedKey);
    }

    return removed || !added.containsAll(previous) || !previous.containsAll(added);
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

  /// Checks [provisioned]'s token with the server and builds the user from
  /// the answer. A client of its own does the asking, so a session already
  /// open on the same server keeps its token.
  Future<PrivateUser?> _signIn(Server server, ProvisionedUser provisioned) async {
    final clientKey = '${server.id}#provisioning';
    final client = _clientFactory.getClient(
      serverId: clientKey,
      serverType: server.serverType,
      baseUrl: server.address,
    );
    client.accessToken = provisioned.accessToken;
    client.userId = provisioned.userId;
    try {
      final current = await client.usersApi.getCurrentUser();
      final id = current.id.trim().isNotEmpty ? current.id : provisioned.userId;
      if (id.toLowerCase() != provisioned.userId.toLowerCase()) {
        _logger.w('Provisioned token belongs to another user; skipped');
        return null;
      }
      final name = (current.name ?? '').trim();
      final policy = current.policy;
      return PrivateUser(
        id: id,
        name: name.isNotEmpty ? name : 'Moonfin User',
        serverId: server.id,
        accessToken: provisioned.accessToken,
        lastUsed: DateTime.now(),
        imageTag: current.primaryImageTag,
        isAdministrator: policy?.isAdministrator ?? false,
        canDownload: policy?.enableContentDownloading ?? false,
        canManageSubtitles: policy?.canFetchRemoteSubtitles ?? false,
        canManageCollections: policy?.enableCollectionManagement ?? false,
        canManageLiveTv: policy?.enableLiveTvManagement ?? false,
      );
    } catch (e) {
      _logger.w('Provisioned user ${provisioned.userId} was refused', error: e);
      return null;
    } finally {
      _clientFactory.removeClient(clientKey);
    }
  }

  Set<String> _managedUsers() =>
      (_store.getStringList(_managedUsersKey) ?? const <String>[]).toSet();

  /// Signs out every user this class signed in that isn't in [keep].
  Future<bool> _removeManagedUsers({required Set<String> keep}) async {
    final stale = _managedUsers().difference(keep);
    if (stale.isEmpty) return false;
    final session = _session();
    for (final entry in stale) {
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
    await _store.setStringList(
      _managedUsersKey,
      _managedUsers().intersection(keep).toList(),
    );
    return true;
  }

  static String _key(String serverId, String userId) => '$serverId/$userId';
}
