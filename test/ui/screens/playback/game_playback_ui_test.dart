import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/screens/playback/game_playback_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('game orientation', () {
    test('maps each choice to the device orientations it allows', () {
      expect(deviceOrientationsFor(GamePlaybackOrientation.landscape), [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      expect(deviceOrientationsFor(GamePlaybackOrientation.portrait), [
        DeviceOrientation.portraitUp,
      ]);
      expect(
        deviceOrientationsFor(GamePlaybackOrientation.auto),
        DeviceOrientation.values,
      );
    });

    test('is landscape without preferences and stored otherwise', () async {
      expect(
        currentGamePlaybackOrientation(),
        GamePlaybackOrientation.landscape,
      );
      SharedPreferences.setMockInitialValues({
        'pref_game_playback_orientation': 'portrait',
      });
      final store = PreferenceStore();
      await store.init();
      GetIt.instance.registerSingleton<PreferenceStore>(store);
      GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
      addTearDown(GetIt.instance.reset);
      expect(
        currentGamePlaybackOrientation(),
        GamePlaybackOrientation.portrait,
      );
      await saveGamePlaybackOrientation(GamePlaybackOrientation.auto);
      expect(currentGamePlaybackOrientation(), GamePlaybackOrientation.auto);
    });
  });

  group('GameMenuChordDetector', () {
    late List<Object?> passthrough;
    late int menuOpens;
    late GameMenuChordDetector detector;

    setUp(() {
      passthrough = [];
      menuOpens = 0;
      detector = GameMenuChordDetector(
        onOpenMenu: () => menuOpens++,
        onPassThrough: (isStart, pressed) =>
            passthrough.add((isStart, pressed)),
      );
    });

    testWidgets('a quick Start tap pulses Start at the core', (tester) async {
      detector.start(true);
      detector.start(false);
      expect(menuOpens, 0);
      expect(passthrough, [(true, false)]);
    });

    testWidgets('holding Start past the threshold opens the menu, unpulsed',
        (tester) async {
      detector.start(true);
      expect(detector.isStartHeld, isTrue);
      await tester.pump(kGameMenuHoldDuration);
      expect(menuOpens, 1);
      detector.start(false);
      expect(passthrough, isEmpty);
    });

    testWidgets('Select during the Start hold opens the menu at once',
        (tester) async {
      detector.start(true);
      detector.select(true);
      expect(menuOpens, 1);
      detector.select(false);
      detector.start(false);
      expect(passthrough, isEmpty);
    });

    testWidgets('Select alone is relayed to the core, both edges', (
      tester,
    ) async {
      detector.select(true);
      detector.select(false);
      expect(menuOpens, 0);
      expect(passthrough, [(false, true), (false, false)]);
    });

    testWidgets('Select before Start falls back to the Start hold', (
      tester,
    ) async {
      detector.select(true);
      detector.start(true);
      expect(menuOpens, 0);
      await tester.pump(kGameMenuHoldDuration);
      expect(menuOpens, 1);
      detector.start(false);
      detector.select(false);
      // Only the lone Select press went to the core before the hold fired.
      expect(passthrough, [(false, true), (false, false)]);
    });

    testWidgets('Home opens the menu on press without a hold', (tester) async {
      detector.home(true);
      expect(menuOpens, 1);
      detector.home(false);
      expect(menuOpens, 1);
    });

    testWidgets('a chord released early never pulses either button', (
      tester,
    ) async {
      detector.start(true);
      detector.select(true);
      detector.select(false);
      detector.start(false);
      expect(menuOpens, 1);
      expect(passthrough, isEmpty);
    });

    testWidgets('reset spends a pending hold so its release is silent', (
      tester,
    ) async {
      detector.start(true);
      detector.reset();
      detector.start(false);
      expect(menuOpens, 0);
      expect(passthrough, isEmpty);
    });

    testWidgets('repeated edges do not re-trigger', (tester) async {
      detector.select(true);
      detector.select(true);
      detector.select(false);
      expect(passthrough, [(false, true), (false, false)]);
    });
  });

  group('wrapGamePlaybackMenuSelection', () {
    test('wraps forward and backward through index-driven menus', () {
      expect(wrapGamePlaybackMenuSelection(2, 1, 3), 0);
      expect(wrapGamePlaybackMenuSelection(0, -1, 3), 2);
      expect(wrapGamePlaybackMenuSelection(1, 7, 3), 2);
    });

    test('keeps an empty menu on its safe default index', () {
      expect(wrapGamePlaybackMenuSelection(4, -1, 0), 0);
    });
  });

  testWidgets('scroll helper reveals a selected row', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 100,
            child: ListView.builder(
              controller: controller,
              itemExtent: 20,
              itemCount: 20,
              itemBuilder: (_, index) => Text('Row $index'),
            ),
          ),
        ),
      ),
    );

    ensureGamePlaybackMenuSelectionVisible(controller, 8, rowExtent: 20);
    await tester.pumpAndSettle();

    expect(controller.offset, greaterThan(0));
  });

  testWidgets('message helper uses the surrounding scaffold messenger', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (buildContext) {
              context = buildContext;
              return const SizedBox();
            },
          ),
        ),
      ),
    );

    showGamePlaybackMessage(context, 'Could not save state.');
    await tester.pump();

    expect(find.text('Could not save state.'), findsOneWidget);
  });
}
