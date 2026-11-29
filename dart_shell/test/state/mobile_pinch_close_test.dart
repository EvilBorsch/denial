import 'package:flutter_test/flutter_test.dart';

import '../support/mobile_shell_harness.dart';

void main() {
  final term = phoneWindow(1, 'org.gnome.Console');
  final firefox = phoneWindow(2, 'firefox', title: 'GitHub');

  /// The terminal used before, Firefox in front.
  Future<MobileShellHarness> withFirefoxInFront(WidgetTester tester) async {
    final shell = MobileShellHarness();
    addTearDown(shell.dispose);
    await shell.publish(tester, [term, firefox]);
    for (final window in [term, firefox]) {
      shell.controller.focusWindow(window);
      await tester.pump();
    }
    await shell.settle(tester);
    shell.bridge.requests.clear();
    return shell;
  }

  Iterable<String> closes(MobileShellHarness shell) =>
      shell.bridge.requests.where((request) => request.startsWith('close '));

  testWidgets('four fingers pinched in send the app home and then close it', (
    tester,
  ) async {
    final shell = await withFirefoxInFront(tester);
    shell.bridge.pinchClose();
    await tester.pump();
    // Home shows at once beneath the app flying into its icon; the app
    // closes once it has landed.
    expect(shell.controller.state.foregroundObjectId, isNull);
    expect(shell.controller.state.homeTransitionActive, isTrue);
    expect(closes(shell), isEmpty);
    shell.controller.completeHomeTransition();
    expect(closes(shell), ['close ${firefox.objectId}']);
    expect(shell.controller.state.foregroundObjectId, isNull);
    await shell.finish(tester);
  });

  testWidgets('an app brought back before landing is not closed', (
    tester,
  ) async {
    final shell = await withFirefoxInFront(tester);
    shell.bridge.pinchClose();
    await tester.pump();
    shell.controller.focusWindow(firefox);
    await tester.pump();
    shell.controller.completeHomeTransition();
    expect(closes(shell), isEmpty);
    await shell.finish(tester);
  });

  testWidgets('with no app in front or Recents open the pinch closes nothing', (
    tester,
  ) async {
    final shell = await withFirefoxInFront(tester);
    shell.controller.openOverview();
    await tester.pump();
    shell.bridge.pinchClose();
    await tester.pump();
    expect(shell.controller.state.overviewVisible, isTrue);
    shell.controller.closeOverview();
    await shell.settle(tester);
    shell.bridge.pinchClose();
    await tester.pump();
    shell.controller.completeHomeTransition();
    expect(closes(shell), isEmpty);
    await shell.finish(tester);
  });
}
