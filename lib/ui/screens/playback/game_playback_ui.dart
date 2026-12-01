import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';

import '../../../l10n/app_localizations.dart';
import '../../../preference/preference_constants.dart';
import '../../../preference/user_preferences.dart';
import '../../../util/system_ui.dart';

/// How long Start is held before it opens the in-game menu, and the length of
/// the Select+Start fallback chord. Shared by every backend so the gesture
/// feels identical no matter who reads the controller.
const Duration kGameMenuHoldDuration = Duration(milliseconds: 1500);

/// Decides when the in-game menu opens from start/select/home edges.
///
/// The menu can be opened three ways, strongest first:
/// - the Home/Guide button, on press (instant);
/// - Start held for [holdDuration];
/// - Select pressed while Start is held (the chord, instant).
///
/// It is pure Dart and holds no platform notion of a controller, so the same
/// instance drives the Dart gamepad path, the mirrored Android/Apple button
/// events, and the unit tests. Presses that do not form the chord are reported
/// through [onPassThrough] so the caller can relay them to the core untouched.
class GameMenuChordDetector {
  GameMenuChordDetector({
    this.holdDuration = kGameMenuHoldDuration,
    required this.onOpenMenu,
    required this.onPassThrough,
  });

  /// How long Start is held before it opens the menu on its own.
  final Duration holdDuration;

  /// Fires the moment a menu gesture completes. The caller decides what
  /// "opening" means (and may toggle an already-open menu shut).
  final VoidCallback onOpenMenu;

  /// A start/select edge that was not part of the chord: [isStart] says which
  /// button, [pressed] its direction. Relay these to the core.
  final void Function(bool isStart, bool pressed) onPassThrough;

  bool _startDown = false;
  bool _startFired = false;
  bool _startSwallowed = false;
  bool _selectDown = false;
  bool _selectSwallowed = false;
  Timer? _holdTimer;

  /// Whether Start is currently held and not yet spent, so the UI can show a
  /// hold-in-progress affordance.
  bool get isStartHeld => _startDown && !_startFired;

  void start(bool pressed) {
    if (pressed) {
      if (_startDown) return;
      _startDown = true;
      _startFired = false;
      _startSwallowed = false;
      _holdTimer?.cancel();
      _holdTimer = Timer(holdDuration, () {
        if (!_startDown) return;
        // The hold completed: the menu opens and both buttons are spent, so a
        // later physical release must not pulse Start at the core.
        _startDown = false;
        _startFired = true;
        _selectSwallowed = false;
        onOpenMenu();
      });
      return;
    }
    if (!_startDown) return;
    _startDown = false;
    _holdTimer?.cancel();
    _holdTimer = null;
    if (_startSwallowed) {
      _startSwallowed = false;
    } else if (!_startFired) {
      // A quick tap that never became a hold: pulse Start at the core.
      onPassThrough(true, false);
    }
    _startFired = false;
  }

  void select(bool pressed) {
    if (pressed) {
      if (_selectDown) return;
      _selectDown = true;
      if (_startDown && !_startFired) {
        // Chord: Start is mid-hold, so the menu opens now and neither button
        // is relayed to the core.
        _selectSwallowed = true;
        _startSwallowed = true;
        _holdTimer?.cancel();
        _holdTimer = null;
        onOpenMenu();
        return;
      }
      onPassThrough(false, true);
      return;
    }
    if (!_selectDown) return;
    _selectDown = false;
    if (_selectSwallowed) {
      _selectSwallowed = false;
      return;
    }
    onPassThrough(false, false);
  }

  /// The Home/Guide button opens the menu on press, no hold required.
  void home(bool pressed) {
    if (pressed) onOpenMenu();
  }

  /// Drops any in-progress gesture, for when the overlay is closed by other
  /// means or the screen is disposed. Swallows nothing further afterwards.
  void reset() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _startDown = false;
    _startFired = false;
    _startSwallowed = false;
    _selectDown = false;
    _selectSwallowed = false;
  }
}

/// Wraps an index-driven game menu selection, including reverse navigation.
///
/// Game overlays intentionally do not use Flutter focus because their game
/// surface may be a platform view or a native texture. Both playback backends
/// therefore drive their menus with an integer selection.
int wrapGamePlaybackMenuSelection(int current, int delta, int itemCount) {
  if (itemCount <= 0) return 0;
  return ((current + delta) % itemCount + itemCount) % itemCount;
}

/// Scrolls an index-driven menu row into view without taking focus from the
/// active game surface.
void ensureGamePlaybackMenuSelectionVisible(
  ScrollController controller,
  int index, {
  required double rowExtent,
}) {
  if (!controller.hasClients) return;
  final position = controller.position;
  final top = index * rowExtent;
  final bottom = top + rowExtent;
  var target = position.pixels;
  if (top < position.pixels) {
    target = top;
  } else if (bottom > position.pixels + position.viewportDimension) {
    target = bottom - position.viewportDimension;
  }
  target = target.clamp(position.minScrollExtent, position.maxScrollExtent);
  if (target == position.pixels) return;
  controller.animateTo(
    target,
    duration: const Duration(milliseconds: 150),
    curve: Curves.easeOut,
  );
}

/// Centers an index-driven menu row after returning from a nested editor.
void centerGamePlaybackMenuSelection(
  ScrollController controller,
  int index, {
  required double rowExtent,
}) {
  if (!controller.hasClients) return;
  final position = controller.position;
  final target = (index * rowExtent) -
      (position.viewportDimension - rowExtent) / 2;
  final clampedTarget = target
      .clamp(position.minScrollExtent, position.maxScrollExtent)
      .toDouble();
  if ((clampedTarget - position.pixels).abs() < 0.5) return;
  controller.animateTo(
    clampedTarget,
    duration: const Duration(milliseconds: 150),
    curve: Curves.easeOut,
  );
}

/// Displays a short non-blocking playback failure message.
void showGamePlaybackMessage(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(message), duration: const Duration(seconds: 3)),
  );
}

/// The orientations a game screen allows for a [GamePlaybackOrientation].
List<DeviceOrientation> deviceOrientationsFor(GamePlaybackOrientation o) =>
    switch (o) {
      GamePlaybackOrientation.landscape => const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ],
      GamePlaybackOrientation.portrait => const [DeviceOrientation.portraitUp],
      GamePlaybackOrientation.auto => DeviceOrientation.values,
    };

/// The user's orientation choice. Landscape when preferences aren't wired up,
/// which is how the player widget tests build the screens.
GamePlaybackOrientation currentGamePlaybackOrientation() {
  if (!GetIt.instance.isRegistered<UserPreferences>()) {
    return GamePlaybackOrientation.landscape;
  }
  return GetIt.instance<UserPreferences>().get(
    UserPreferences.gamePlaybackOrientation,
  );
}

Future<void> saveGamePlaybackOrientation(GamePlaybackOrientation o) async {
  if (!GetIt.instance.isRegistered<UserPreferences>()) return;
  await GetIt.instance<UserPreferences>().set(
    UserPreferences.gamePlaybackOrientation,
    o,
  );
}

/// Steps to the next orientation choice, applies it to the device and saves
/// it. Returns the new choice for the caller's state.
GamePlaybackOrientation cycleGamePlaybackOrientation(
  GamePlaybackOrientation current,
) {
  const values = GamePlaybackOrientation.values;
  final next = values[(current.index + 1) % values.length];
  GamePlaybackSystemUi.apply(deviceOrientationsFor(next));
  unawaited(saveGamePlaybackOrientation(next));
  return next;
}

/// Label for an orientation choice. English when no localizations are at hand,
/// as in the native player's context-free menu list.
String gamePlaybackOrientationLabel(
  GamePlaybackOrientation o,
  AppLocalizations? l10n,
) => switch (o) {
  GamePlaybackOrientation.landscape => l10n?.landscape ?? 'Landscape',
  GamePlaybackOrientation.portrait => l10n?.portrait ?? 'Portrait',
  GamePlaybackOrientation.auto => l10n?.auto ?? 'Auto',
};

/// Shared full-screen system UI lifecycle for game players.
///
/// The flags preserve each backend's platform policy: EmulatorJS hides system
/// UI on every host while native playback does so only with touch controls.
/// A null [orientations] leaves the device alone (TV and desktop).
abstract final class GamePlaybackSystemUi {
  static void enter(
    ImmersiveSystemUi screen, {
    required bool immersive,
    List<DeviceOrientation>? orientations,
  }) {
    if (!immersive) return;
    screen.setImmersive(true);
    if (orientations != null) apply(orientations);
  }

  /// Re-applies an orientation choice mid-game, for the in-game menu row.
  static void apply(List<DeviceOrientation> orientations) =>
      SystemChrome.setPreferredOrientations(orientations);

  static Future<void> restore(
    ImmersiveSystemUi screen, {
    required bool immersive,
  }) async {
    if (!immersive) return;
    screen.setImmersive(false);
    await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
  }
}
