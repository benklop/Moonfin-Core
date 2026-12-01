import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/util/focus/gamepad/gamepad_suppressor.dart';

void main() {
  group('GamepadSuppressor depth', () {
    tearDown(() {
      while (GamepadSuppressor.suppressed) {
        GamepadSuppressor.pop();
      }
    });

    test('push and pop balance, floored at zero', () {
      GamepadSuppressor.push();
      GamepadSuppressor.push();
      expect(GamepadSuppressor.depth.value, 2);
      GamepadSuppressor.pop();
      GamepadSuppressor.pop();
      GamepadSuppressor.pop();
      expect(GamepadSuppressor.depth.value, 0);
    });
  });

  group('popAfterRelease', () {
    late int probeCalls;
    late bool held;

    setUp(() {
      probeCalls = 0;
      held = true;
      GamepadSuppressor.heldButtonsProbe = () async {
        probeCalls++;
        return held;
      };
    });

    tearDown(() {
      while (GamepadSuppressor.suppressed) {
        GamepadSuppressor.pop();
      }
    });

    testWidgets('waits for a held button to release, then lifts', (
      tester,
    ) async {
      GamepadSuppressor.push();
      GamepadSuppressor.push();
      GamepadSuppressor.popAfterRelease();
      await tester.pump(const Duration(milliseconds: 50));
      expect(GamepadSuppressor.suppressed, isTrue);

      held = false;
      await tester.pump(const Duration(milliseconds: 50));
      expect(GamepadSuppressor.depth.value, 1);
      expect(probeCalls, greaterThanOrEqualTo(2));
    });

    testWidgets('caps the wait when a release never arrives', (
      tester,
    ) async {
      GamepadSuppressor.push();
      GamepadSuppressor.popAfterRelease(maxWait: const Duration(milliseconds: 400));
      held = true;
      await tester.pump(const Duration(milliseconds: 450));
      expect(GamepadSuppressor.depth.value, 0);
    });

    testWidgets('a probe that cannot answer falls back to the immediate pop',
        (tester) async {
      GamepadSuppressor.heldButtonsProbe = () async => throw StateError('x');
      GamepadSuppressor.push();
      GamepadSuppressor.popAfterRelease(maxWait: const Duration(milliseconds: 100));
      await tester.pump();
      expect(GamepadSuppressor.depth.value, 0);
    });
  });
}
