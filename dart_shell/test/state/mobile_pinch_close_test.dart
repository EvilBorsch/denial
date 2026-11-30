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
    shell.controller.deck.geometry = tabletDeckGeometry;
    shell.bridge.requests.clear();
    return shell;
  }

  Iterable<String> closes(MobileShellHarness shell) =>
      shell.bridge.requests.where((request) => request.startsWith('close '));

  testWidgets('four fingers pinched in send the app home, and it closes '
      'once it has landed', (tester) async {
    final shell = await withFirefoxInFront(tester);
    shell.bridge.pinchClose();
    await tester.pump();
    // Home shows at once beneath the app flying into its icon.
    expect(shell.controller.state.foregroundObjectId, isNull);
    expect(shell.controller.state.homeTransitionActive, isTrue);
    // The flight takes the app, and the close with it.
    final flight = shell.controller.deck.takeFlight()!;
    expect(flight.objectId, firefox.objectId);
    expect(flight.closes, isTrue);
    shell.controller.completeHomeTransition();
    expect(closes(shell), isEmpty);
    shell.controller.closeLanded(flight.objectId);
    expect(closes(shell), ['close ${firefox.objectId}']);
    // Closing, it is off the home pill's row at once.
    expect(shell.controller.deck.order, [term.objectId]);
    await shell.finish(tester);
  });

  testWidgets('the swipe home after a pinch taken back closes nothing', (
    tester,
  ) async {
    final shell = await withFirefoxInFront(tester);
    shell.bridge.pinchClose();
    await tester.pump();
    expect(shell.controller.deck.takeFlight()!.closes, isTrue);
    // Recents takes the app back before it lands, and it is opened again.
    shell.controller.openOverview();
    await tester.pump();
    await shell.settle(tester);
    shell.controller.openFromRecents(firefox);
    await tester.pump();
    await shell.settle(tester);
    // An ordinary swipe home only sends it home.
    shell.controller.goHome();
    await tester.pump();
    expect(shell.controller.deck.takeFlight()!.closes, isFalse);
    shell.controller.completeHomeTransition();
    await shell.settle(tester);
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
    expect(shell.controller.state.homeTransitionActive, isFalse);
    expect(shell.controller.deck.takeFlight(), isNull);
    expect(closes(shell), isEmpty);
    await shell.finish(tester);
  });
}
