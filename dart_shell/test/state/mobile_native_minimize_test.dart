import 'package:flutter_test/flutter_test.dart';

import '../support/mobile_shell_harness.dart';

void main() {
  final term = phoneWindow(1, 'org.gnome.Console');
  final telegram = phoneWindow(2, 'org.telegram.messenger.web');

  /// Терминал открывали раньше, Telegram впереди.
  Future<MobileShellHarness> withTelegramInFront(WidgetTester tester) async {
    final shell = MobileShellHarness();
    addTearDown(shell.dispose);
    await shell.publish(tester, [term, telegram]);
    for (final window in [term, telegram]) {
      shell.controller.focusWindow(window);
      await tester.pump();
    }
    await shell.settle(tester);
    shell.controller.deck.geometry = tabletDeckGeometry;
    shell.bridge.requests.clear();
    return shell;
  }

  testWidgets('an app deniald minimizes itself leaves for home, and opening '
      'it again restores it', (tester) async {
    final shell = await withTelegramInFront(tester);
    // Alt+M или просьба самого приложения: deniald уже свернул окно.
    shell.bridge.minimizeNatively(telegram);
    await tester.pump();
    // Планшет не держит впереди приложение, которое больше не рисует.
    expect(shell.controller.state.foregroundObjectId, isNull);
    expect(shell.controller.state.homeTransitionActive, isTrue);
    final flight = shell.controller.deck.takeFlight()!;
    expect(flight.objectId, telegram.objectId);
    expect(flight.closes, isFalse);
    shell.controller.completeHomeTransition();
    await shell.publish(tester, [
      term,
      phoneWindow(2, 'org.telegram.messenger.web', minimized: true),
    ]);
    await shell.settle(tester);
    expect(
      shell.bridge.requests,
      isNot(contains('close ${telegram.objectId}')),
    );

    // Из «Недавних» оно открывается снова: deniald восстанавливает его по
    // фокусу.
    shell.bridge.requests.clear();
    shell.controller.openOverview();
    await tester.pump();
    await shell.settle(tester);
    shell.controller.openFromRecents(telegram);
    await tester.pump();
    await shell.settle(tester);
    expect(shell.controller.state.foregroundObjectId, telegram.objectId);
    expect(shell.bridge.requests, contains('focus ${telegram.objectId}'));
    await shell.finish(tester);
  });

  testWidgets('the minimize of an app the user left sends nothing home', (
    tester,
  ) async {
    final shell = await withTelegramInFront(tester);
    // Быстрое переключение на терминал: оболочка сама сворачивает Telegram,
    // и deniald сообщает об этом.
    shell.controller.focusWindow(term);
    await tester.pump();
    expect(shell.bridge.requests, contains('minimize ${telegram.objectId}'));
    shell.bridge.minimizeNatively(telegram);
    await tester.pump();
    expect(shell.controller.state.foregroundObjectId, term.objectId);
    expect(shell.controller.state.homeTransitionActive, isFalse);
    expect(shell.controller.deck.takeFlight(), isNull);
    await shell.finish(tester);
  });

  testWidgets('the app that leaves Split View is minimized, and the one that '
      'stays keeps the screen', (tester) async {
    final (left, right) = splitWindows(
      (3, 'org.gnome.Nautilus'),
      (4, 'firefox'),
    );
    final shell = MobileShellHarness();
    addTearDown(shell.dispose);
    await shell.publish(tester, [left, right]);
    shell.controller.focusWindow(right);
    await tester.pump();
    await shell.settle(tester);
    shell.bridge.requests.clear();

    // Пара разъединяется, правое остаётся; deniald сворачивает левое, пока
    // оболочка ещё видит пару.
    shell.controller.leaveSplit(
      shell.controller.state.primarySplit!,
      stays: right,
    );
    await tester.pump();
    expect(shell.bridge.requests, contains('minimize ${left.objectId}'));
    shell.bridge.minimizeNatively(left);
    await tester.pump();
    expect(shell.controller.state.foregroundObjectId, right.objectId);
    expect(shell.controller.state.homeTransitionActive, isFalse);
    await shell.finish(tester);
  });
}
