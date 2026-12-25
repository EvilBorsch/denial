import 'dart:math' as math;

import 'package:denial_desktop/src/launcher/home_grid_geometry.dart'
    show HomeTileMetrics;
import 'package:denial_desktop/src/state/app_deck.dart';
import 'package:denial_desktop/src/state/reference_shell_metrics.dart';
import 'package:denial_desktop/src/widgets/overview/app_deck_layer.dart';
import 'package:denial_flutter_sdk/applications.dart';
import 'package:denial_flutter_sdk/localization.dart';
import 'package:denial_flutter_sdk/models.dart';
import 'package:denial_flutter_sdk/motion.dart' show ShellSprings;
import 'package:denial_flutter_sdk/platform.dart' show DenialBridge;
import 'package:denial_flutter_sdk/rendering.dart'
    show PosedWindow, WindowPose, WindowSurface;
import 'package:denial_flutter_sdk/glass_configuration.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';
import 'package:denial_flutter_sdk/state.dart' show denialBridgeProvider;
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/mobile_shell_harness.dart';

DesktopApp _app(String id, String name) => DesktopApp(
  id: id,
  name: name,
  exec: id,
  desktopPath: '/usr/share/applications/$id.desktop',
  categories: const <String>[],
);

class _Grid extends HomeGridController {
  @override
  Future<HomeGridState> build() async => HomeGridState(
    slots: [
      HomeGridItem.app(_app('firefox', 'Firefox')),
      HomeGridItem.app(_app('org.gnome.Console', 'Terminal')),
    ],
  );
}

class _Bridge implements DenialBridge {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final l10n = AppLocalizationsEn();
  final term = phoneWindow(
    1,
    'org.gnome.Console',
    title: 'pingv@pad: ~',
    texture: false,
  );
  final github = phoneWindow(2, 'firefox', title: 'GitHub', texture: false);
  final inbox = phoneWindow(3, 'firefox', title: 'Inbox', texture: false);

  Future<({AppDeck deck, List<String> calls})> recents(
    WidgetTester tester, {
    List<DenialWindow>? windows,
    Map<int, List<DenialWindow>> over = const {},
    ShellThemeData theme = const ShellThemeData(
      transparencyMode: ShellTransparencyMode.off,
    ),
  }) async {
    tester.view
      ..physicalSize = tabletView
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final deck = AppDeck();
    addTearDown(deck.dispose);
    final calls = <String>[];
    final open = windows ?? [term, github, inbox];
    deck.arrange([
      for (final window in open) window.objectId,
    ], rowAt: (open.length - 1).clamp(0, open.length).toDouble());
    deck.open.jump(1);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          denialBridgeProvider.overrideWithValue(_Bridge()),
          homeGridControllerProvider.overrideWith(_Grid.new),
        ],
        child: DenialLocalizationScope(
          locale: const Locale('en'),
          child: MediaQuery(
            data: const MediaQueryData(size: tabletView),
            child: ShellTheme(
              data: theme,
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: Stack(
                  children: [
                    AppDeckLayer(
                      homeIconSize: HomeTileMetrics.icon,
                      deck: deck,
                      windows: open,
                      windowsOver: over,
                      recents: true,
                      onPresentationChanged: (_) {},
                      onCloseRecents: () => calls.add('home'),
                      onLeaveWindow: (window) =>
                          calls.add('leave ${window.objectId}'),
                      onDismissWindow: (window) =>
                          calls.add('close ${window.objectId}'),
                      onOpenWindow: (window) =>
                          calls.add('open ${window.objectId}'),
                      canPair: (window, target) =>
                          window.splitViewPartnerObjectId == null &&
                          target.splitViewPartnerObjectId == null,
                      onPair: (window, target, {required onLeft}) => calls.add(
                        'pair ${window.objectId} ${target.objectId} '
                        '${onLeft ? 'left' : 'right'}',
                      ),
                      onUnpair: (window) =>
                          calls.add('unpair ${window.objectId}'),
                      onLift: () => calls.add('lift'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    return (deck: deck, calls: calls);
  }

  testWidgets('recents cards keep the shell roundness while apps sliding '
      'side by side follow the windows', (tester) async {
    WindowPose middle(AppDeck deck, {required double open, double row = 2}) =>
        deck.geometry.pose(
          2,
          count: 3,
          open: open,
          row: row,
          homeward: 0,
          attached: 1,
        );
    const card = 28 * 1.6;

    // The tablet's owner: shell roundness 1.6, square windows.
    final square = await recents(
      tester,
      theme: const ShellThemeData(
        transparencyMode: ShellTransparencyMode.off,
        cornerRadiusScale: 1.6,
      ),
    );
    expect(middle(square.deck, open: 1).radius, closeTo(card, 1e-9));
    expect(middle(square.deck, open: 0, row: 2.5).radius, 0);

    final rounded = await recents(
      tester,
      theme: const ShellThemeData(
        transparencyMode: ShellTransparencyMode.off,
        cornerRadiusScale: 1.6,
        roundedWindowFrame: true,
        windowCornerRadiusScale: 0.5,
      ),
    );
    expect(middle(rounded.deck, open: 1).radius, closeTo(card, 1e-9));
    expect(middle(rounded.deck, open: 0, row: 2.5).radius, 9);
    // At rest an app fills the screen with square corners either way.
    expect(middle(rounded.deck, open: 0).radius, 0);
  });

  testWidgets('cards of an app with several windows name their window', (
    tester,
  ) async {
    await recents(tester);
    expect(find.text('Firefox'), findsWidgets);
    expect(find.text('GitHub'), findsOneWidget);
    expect(find.text('Inbox'), findsOneWidget);
    // One window: the app's name alone, as before.
    expect(find.text('Terminal'), findsOneWidget);
    expect(find.text('pingv@pad: ~'), findsNothing);
  });

  testWidgets('a close-all closes every window of the app', (tester) async {
    final shown = await recents(tester);
    final closeAll = find.bySemanticsLabel(
      l10n.recentsCloseAppWindows('Firefox', 2),
    );
    expect(closeAll, findsWidgets);
    expect(
      find.bySemanticsLabel(l10n.recentsCloseAppWindows('Terminal', 1)),
      findsNothing,
    );
    await tester.tap(closeAll.first);
    await tester.pump();
    for (var i = 0; i < 120; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(shown.calls, containsAll(['leave 2', 'leave 3']));
    expect(shown.calls, containsAll(['close 2', 'close 3']));
    expect(shown.calls, isNot(contains('close 1')));
    expect(shown.calls, isNot(contains('open 2')));
  });

  testWidgets('Close all sits under the cards, clear of the home gesture', (
    tester,
  ) async {
    final shown = await recents(tester);
    final button = find.byType(RecentsCloseAllButton);
    expect(button, findsOneWidget);
    expect(find.text('Close all'), findsOneWidget);
    expect(find.bySemanticsLabel(l10n.recentsCloseAll), findsOneWidget);
    final rect = tester.getRect(button);
    final gesture = ReferenceShellMetrics.gestureRect(tabletView);
    // Big enough for a finger, in the middle under the cards.
    expect(rect.height, greaterThanOrEqualTo(48));
    expect(rect.width, greaterThanOrEqualTo(RecentsCloseAllButton.minWidth));
    // A pill around its label, not a bar across the screen.
    expect(rect.width, lessThan(tabletView.width / 4));
    expect(rect.center.dx, closeTo(tabletView.width / 2, 0.5));
    final lowest = [
      for (final id in shown.deck.order) shown.deck.poseOf(id).rect.bottom,
    ].reduce(math.max);
    expect(rect.top, greaterThan(lowest));
    expect(
      rect.bottom,
      lessThanOrEqualTo(gesture.top - RecentsCloseAllButton.gestureClearance),
    );
  });

  test('Close all keeps clear of the cards and the gesture upright too', () {
    for (final size in [tabletView, tabletView.flipped]) {
      final geometry = DeckGeometry(
        homeIconSize: HomeTileMetrics.icon,
        size: size,
        padding: EdgeInsets.zero,
        windowRadius: 20,
        switchRadius: 18,
        ltr: true,
      );
      final top = recentsCloseAllTop(geometry);
      final gesture = ReferenceShellMetrics.gestureRect(size);
      expect(top, greaterThan(geometry.grid.bottom));
      expect(
        top + RecentsCloseAllButton.height,
        lessThanOrEqualTo(gesture.top - RecentsCloseAllButton.gestureClearance),
      );
    }
  });

  testWidgets('halfway open, the labels and buttons of recents fade through '
      'their colors, and once clear the buttons take no tap', (tester) async {
    final shown = await recents(tester);
    final closeApp = find.bySemanticsLabel(
      l10n.recentsCloseAppWindows('Firefox', 2),
    );
    double alphaOf(String text) =>
        tester.widget<Text>(find.text(text)).style!.color!.a;
    expect(closeApp, findsWidgets);
    final whole = alphaOf('Close all');

    shown.deck.open.jump(0.85);
    await tester.pump();
    expect(alphaOf('Close all'), closeTo(whole / 2, 0.01));
    expect(closeApp, findsWidgets);
    // An opacity layer over them would send the frame off the direct path.
    for (final text in ['Close all', 'GitHub']) {
      expect(
        find.ancestor(
          of: find.text(text),
          matching: find.byWidgetPredicate(
            (widget) => switch (widget) {
              Opacity(:final opacity) => opacity < 1,
              FadeTransition(:final opacity) => opacity.value < 1,
              _ => false,
            },
          ),
        ),
        findsNothing,
      );
    }

    shown.deck.open.jump(0.6);
    await tester.pump();
    expect(alphaOf('Close all'), 0);
    expect(closeApp, findsNothing);
  });

  testWidgets('Close all shows only when there is something to close', (
    tester,
  ) async {
    await recents(tester, windows: const []);
    expect(find.byType(RecentsCloseAllButton), findsNothing);
    expect(find.text(l10n.overviewNoWindows), findsOneWidget);
  });

  testWidgets('Close all sends every card away, closing each app, and goes '
      'home', (tester) async {
    final shown = await recents(tester);
    await tester.tap(find.byType(RecentsCloseAllButton));
    // Every card leaves the row, and Recents goes home at once.
    expect(shown.calls, containsAll(['leave 1', 'leave 2', 'leave 3']));
    expect(shown.calls.last, 'home');
    expect(shown.calls.where((call) => call.startsWith('close')), isEmpty);
    for (var i = 0; i < 120; i++) {
      await tester.pump(const Duration(milliseconds: 8));
    }
    // Each app closes once its card is gone, as a swiped card's does.
    expect(shown.calls, containsAll(['close 1', 'close 2', 'close 3']));
    expect(shown.calls.where((call) => call == 'home'), hasLength(1));
    expect(shown.calls.where((call) => call.startsWith('open')), isEmpty);
  });

  testWidgets('a card sent away by Close all flies straight up', (
    tester,
  ) async {
    await recents(tester, windows: [term]);
    // Where the card is drawn: its window, as its pose places it.
    final window = find.descendant(
      of: find.byType(PosedWindow),
      matching: find.byType(WindowSurface),
    );
    Rect card() => tester.getRect(window);
    final before = card();
    await tester.tap(find.byType(RecentsCloseAllButton));
    // The frame that starts the throw draws the card where it was.
    await tester.pump();
    var previous = card();
    var moved = 0;
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 8));
      if (window.evaluate().isEmpty) break;
      final now = card();
      // It moves on every frame, up, and keeps its place across.
      expect(now.center.dy, lessThan(previous.center.dy));
      expect(now.center.dx, closeTo(before.center.dx, 0.5));
      previous = now;
      moved++;
    }
    expect(moved, greaterThan(3));
  });

  /// Where the deck draws [id]'s card now.
  Rect cardOf(AppDeck deck, int id) => deck.poseOf(id).rect;

  testWidgets('recents shows every app in a grid of cards side by side', (
    tester,
  ) async {
    final shown = await recents(tester);
    final cards = [for (final id in shown.deck.order) cardOf(shown.deck, id)];
    final grid = shown.deck.geometry.grid;
    for (final card in cards) {
      // The cards of the last column reach the grid's right edge.
      expect(grid.expandToInclude(card), grid);
      // A card of the whole screen's shape, a third of its width at most.
      expect(
        card.width / card.height,
        closeTo(tabletView.width / tabletView.height, 0.01),
      );
      expect(card.width, lessThanOrEqualTo(tabletView.width / 3));
    }
    for (final (i, a) in cards.indexed) {
      for (final b in cards.skip(i + 1)) {
        expect(a.overlaps(b), isFalse);
      }
    }
    // Three apps fill one row, oldest first.
    expect(cards.map((card) => card.top).toSet(), hasLength(1));
    expect(cards[0].left, lessThan(cards[1].left));
    expect(cards[1].left, lessThan(cards[2].left));
  });

  test('the grid grows to hold every app, and they stay in it', () {
    final geometry = tabletDeckGeometry;
    expect(geometry.gridShape(1), (columns: 3, rows: 2));
    expect(geometry.gridShape(6), (columns: 3, rows: 2));
    expect(geometry.gridShape(7), (columns: 3, rows: 3));
    expect(geometry.gridShape(10), (columns: 4, rows: 3));
    for (final count in [1, 4, 7, 12, 20]) {
      final cards = [
        for (var slot = 0; slot < count; slot++)
          geometry.cardRect(slot.toDouble(), count.toDouble()),
      ];
      for (final (i, a) in cards.indexed) {
        expect(geometry.grid.contains(a.center), isTrue);
        for (final b in cards.skip(i + 1)) {
          expect(a.overlaps(b), isFalse, reason: '$count apps');
        }
      }
    }
  });

  test('right to left the grid mirrors within itself', () {
    // More room on the left than on the right.
    final geometry = DeckGeometry(
      homeIconSize: HomeTileMetrics.icon,
      size: tabletView,
      padding: const EdgeInsets.only(left: 60),
      windowRadius: 20,
      switchRadius: 18,
      ltr: false,
    );
    final oldest = geometry.cardRect(0, 3);
    expect(oldest.left, greaterThan(geometry.cardRect(1, 3).left));
    expect(geometry.grid.expandToInclude(oldest), geometry.grid);
    expect(
      geometry.grid.expandToInclude(geometry.cardRect(2, 3)),
      geometry.grid,
    );
  });

  testWidgets('as a card leaves, the grid re-forms in motion, not at once', (
    tester,
  ) async {
    final files = phoneWindow(4, 'org.gnome.Nautilus', texture: false);
    final shown = await recents(tester, windows: [term, github, inbox, files]);
    final before = {
      for (final id in [1, 2, 3]) id: cardOf(shown.deck, id),
    };
    // Files, alone in the second row, is thrown away: the three left share
    // one row in the middle of the grid, and they move there.
    shown.deck.leave(4, ShellSprings.appStrip);
    await tester.pump(const Duration(milliseconds: 16));
    for (final id in [1, 2, 3]) {
      final moved = cardOf(shown.deck, id).center - before[id]!.center;
      expect(moved.distance, lessThan(24));
    }
    await tester.pumpAndSettle();
    final after = [
      for (final id in [1, 2, 3]) cardOf(shown.deck, id),
    ];
    expect(after.map((card) => card.top).toSet(), hasLength(1));
    expect(after.first.top, greaterThan(before[1]!.top + 50));
  });

  testWidgets('a grid stopped as it re-forms, as the lock screen stops it, '
      'is whole the next time', (tester) async {
    final files = phoneWindow(4, 'org.gnome.Nautilus', texture: false);
    final shown = await recents(tester, windows: [term, github, inbox, files]);
    final deck = shown.deck;
    deck.leave(4, ShellSprings.appStrip);
    await tester.pump(const Duration(milliseconds: 48));
    deck
      ..halt()
      ..left(4)
      ..arrange([1, 2, 3], rowAt: 2);
    deck.open.jump(1);
    for (final (slot, id) in [1, 2, 3].indexed) {
      expect(cardOf(deck, id), deck.geometry.cardRect(slot.toDouble(), 3));
    }
  });

  testWidgets('a lifted card is drawn over the others', (tester) async {
    final shown = await recents(tester);
    List<int> drawn() => [
      for (final card in tester.widgetList(
        find.byWidgetPredicate((widget) => widget.key is ValueKey<int>),
      ))
        (card.key! as ValueKey<int>).value,
    ];
    expect(drawn(), [1, 2, 3]);
    final gesture = await tester.startGesture(cardOf(shown.deck, 1).center);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    expect(drawn(), [2, 3, 1]);
    await gesture.up();
    await tester.pump();
    expect(drawn(), [1, 2, 3]);
  });

  testWidgets('a card lifted onto another opens the two side by side', (
    tester,
  ) async {
    final shown = await recents(tester);
    final from = cardOf(shown.deck, 1).center;
    final onto = cardOf(shown.deck, 3);
    final gesture = await tester.startGesture(from);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    expect(shown.calls, ['lift']);
    // Over the left half of Inbox's card: it says whom it pairs with.
    final left = Offset(onto.left + onto.width / 4, onto.center.dy);
    for (var i = 1; i <= 10; i++) {
      await gesture.moveTo(Offset.lerp(from, left, i / 10)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text(l10n.recentsSplitWith('Firefox')), findsOneWidget);
    await gesture.up();
    await tester.pump();
    expect(shown.calls, ['lift', 'pair 1 3 left']);
    expect(find.text(l10n.recentsSplitWith('Firefox')), findsNothing);
  });

  testWidgets('dropped on the right half, it takes the right', (tester) async {
    final shown = await recents(tester);
    final onto = cardOf(shown.deck, 1);
    final gesture = await tester.startGesture(cardOf(shown.deck, 2).center);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await gesture.moveTo(Offset(onto.right - onto.width / 4, onto.center.dy));
    await tester.pump(const Duration(milliseconds: 16));
    await gesture.up();
    await tester.pump();
    expect(shown.calls, ['lift', 'pair 2 1 right']);
  });

  testWidgets('let go off the cards, a lifted card goes back', (tester) async {
    final shown = await recents(tester);
    final gesture = await tester.startGesture(cardOf(shown.deck, 3).center);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await gesture.moveTo(const Offset(40, 40));
    await tester.pump(const Duration(milliseconds: 16));
    await gesture.up();
    await tester.pump();
    expect(shown.calls, ['lift']);
  });

  testWidgets('a pair card comes apart from its button, or dropped off '
      'itself', (tester) async {
    final (files, editor) = splitWindows(
      (4, 'org.gnome.Nautilus'),
      (5, 'org.gnome.TextEditor'),
      texture: false,
    );
    final shown = await recents(
      tester,
      windows: [term, files],
      over: {
        4: [editor],
      },
    );
    final unpair = find.bySemanticsLabel(l10n.recentsUnpair);
    expect(unpair, findsOneWidget);
    await tester.tap(unpair);
    await tester.pump();
    expect(shown.calls, ['unpair 4']);
    // A pair takes no third app: over the terminal's card nothing lights,
    // and let go there it stays a pair.
    final pair = cardOf(shown.deck, 4);
    var gesture = await tester.startGesture(pair.center);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await gesture.moveTo(cardOf(shown.deck, 1).center);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.text(l10n.recentsSplitWith('Terminal')), findsNothing);
    await gesture.up();
    await tester.pump();
    expect(shown.calls, ['unpair 4', 'lift']);
    // Let go clear of every card, it comes apart.
    gesture = await tester.startGesture(pair.center);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await gesture.moveTo(Offset(pair.center.dx, pair.bottom + 40));
    await tester.pump(const Duration(milliseconds: 16));
    await gesture.up();
    await tester.pump();
    expect(shown.calls, ['unpair 4', 'lift', 'lift', 'unpair 4']);
  });
}
