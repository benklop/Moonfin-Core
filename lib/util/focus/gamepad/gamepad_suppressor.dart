import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:gamepads/gamepads.dart';

import 'gamepad_key_synthesizer.dart';

/// Turns gamepad UI navigation off while something else owns the controller.
///
/// A depth counter rather than a flag, so overlapping owners can't
/// un-suppress each other on the way out.
class GamepadSuppressor {
  GamepadSuppressor._();

  static final ValueNotifier<int> depth = ValueNotifier<int>(0);

  /// Answers "is any pad button physically down right now" from the gamepads
  /// package. Injectable so tests don't need a plugin.
  static Future<bool> Function() heldButtonsProbe = _probeHeldButtons;

  static Future<bool> _probeHeldButtons() async {
    final pads = await Gamepads.list();
    return pads.any((pad) =>
        pad.state.buttonInputs.values.any((pressed) => pressed));
  }

  static bool get suppressed => depth.value > 0;

  static void push() => depth.value++;

  static void pop() {
    if (depth.value > 0) depth.value--;
  }

  /// Pops a level only once every button a pad was holding is released, so the
  /// press that confirmed "Exit" in the game menu cannot land on the screen
  /// underneath as an activation and relaunch the game.
  ///
  /// Nothing held means nothing to drain, so the pop is immediate. While
  /// buttons are held, [maxWait] caps the wait (a disconnect mid-press, a
  /// stuck contact): suppression always ends. Where the probe cannot answer at
  /// all, the pre-drain immediate pop stands: an unverifiable state must not
  /// leave the UI locked out.
  static void popAfterRelease({
    Duration maxWait = const Duration(milliseconds: 400),
    Duration pollInterval = const Duration(milliseconds: 50),
  }) {
    unawaited(_drainUntilReleased(maxWait: maxWait, pollInterval: pollInterval));
  }

  static Future<void> _drainUntilReleased({
    required Duration maxWait,
    required Duration pollInterval,
  }) async {
    var settled = false;
    var ticks = 0;
    Timer? timer;
    Future<bool> probe() async {
      try {
        return !await heldButtonsProbe();
      } catch (_) {
        // Unknown, not released: bail to the immediate pop rather than
        // suppressing blind.
        throw _CannotProbe();
      }
    }

    var allReleased = false;
    try {
      allReleased = await probe();
    } on _CannotProbe {
      pop();
      return;
    }
    if (allReleased) {
      pop();
      return;
    }

    timer = Timer.periodic(pollInterval, (_) async {
      if (settled) return;
      ticks++;
      var released = false;
      try {
        released = await probe();
      } on _CannotProbe {
        released = true; // Give up on a dead probe at the cap anyway.
      }
      // Tick count, not a wall clock: the periodic timer is what guarantees
      // the probe keeps running, so deriving the cap from it stays honest even
      // where the clock it rides on is faked in tests.
      final overdue =
          Duration(microseconds: ticks * pollInterval.inMicroseconds) >=
          maxWait;
      if (!released && !overdue) return;
      settled = true;
      timer?.cancel();
      pop();
    });
  }
}

/// Internal: the probe cannot report pad state at all.
class _CannotProbe {}

/// Guards against the same physical input arriving twice.
///
/// Some setups mirror a pad onto a virtual keyboard device, so the d-pad also
/// shows up as arrow keys. The Steam Deck does this by default in desktop
/// mode. Without a guard, one press moves focus twice, once as a real key
/// event and once through our own stream.
///
/// Rather than trying to enumerate such devices, drop a synthetic direction
/// that lands within [_window] of a real one for the same key. The mirrored
/// case then just works once instead of double moving.
class GamepadDuplicateGuard {
  static const Duration _window = Duration(milliseconds: 50);

  final Map<LogicalKeyboardKey, Stopwatch> _lastReal =
      <LogicalKeyboardKey, Stopwatch>{};

  void start() => HardwareKeyboard.instance.addHandler(_onKey);

  void stop() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _lastReal.clear();
  }

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;
    // Our own output comes back through here too, so skip it.
    if (GamepadKeySynthesizer.isSynthetic(event.physicalKey)) return false;
    (_lastReal[event.logicalKey] ??= Stopwatch())
      ..reset()
      ..start();
    // Observe only. Consuming here would break the real keyboard.
    return false;
  }

  /// Whether a real key event for [key] arrived too recently to also honour a
  /// synthetic one.
  bool shouldDrop(LogicalKeyboardKey key) {
    final seen = _lastReal[key];
    return seen != null && seen.elapsed < _window;
  }
}
