import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';

import '../../../auth/repositories/session_repository.dart';
import '../../../data/repositories/multi_server_repository.dart';

/// Tracks whether the signed-in user has a games library, for the
/// gamepad-navigation "auto" mode.
///
/// The library list is only authoritative for whoever is signed in, so it is
/// re-queried on every session change; the repository coalesces the resulting
/// duplicates. A transient failure keeps the last known answer, since a flaky
/// server must not flap navigation on and off.
class GamesLibraryPresence extends ChangeNotifier implements ValueListenable<bool> {
  GamesLibraryPresence({
    MultiServerRepository? libraries,
    SessionRepository? sessions,
  })  : _libraries = libraries ?? GetIt.instance<MultiServerRepository>(),
        _sessions = sessions ?? GetIt.instance<SessionRepository>() {
    _subscription = _sessions.stateStream.listen((_) => unawaited(_refresh()));
    unawaited(_refresh());
  }

  final MultiServerRepository _libraries;
  final SessionRepository _sessions;

  StreamSubscription<dynamic>? _subscription;
  var _disposed = false;

  bool _value = false;

  /// Whether the current user has at least one games library.
  @override
  bool get value => _value;

  Future<void> _refresh() async {
    try {
      final libraries = await _libraries.getAggregatedLibraries();
      final hasGames = libraries.any((library) =>
          library.collectionType == 'games');
      if (!_disposed && hasGames != _value) {
        _value = hasGames;
        notifyListeners();
      }
    } catch (_) {
      // Keep the last known answer.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _subscription?.cancel();
    super.dispose();
  }
}
