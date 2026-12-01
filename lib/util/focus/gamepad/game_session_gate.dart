import 'package:flutter/foundation.dart';

/// Marks the span during which a game session is running.
///
/// The navigation scope reads it as a safety net: even with gamepad
/// navigation set to off (or auto resolving to off), a player who started a
/// game must always be able to get back out with the pad they played with --
/// a fatal error screen in particular has to be escapable by it. The gate
/// clears when the session ends and when the app backgrounds, so it can never
/// switch navigation on for someone who opted out and is merely browsing.
class GameSessionGate {
  GameSessionGate._();

  static final ValueNotifier<bool> active = ValueNotifier<bool>(false);

  static void begin() => active.value = true;

  static void end() => active.value = false;
}
