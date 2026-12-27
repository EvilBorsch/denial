import 'package:denial_desktop/src/state/reference_input_layout_coordinator.dart';
import 'package:denial_desktop/src/state/reference_shell_controller.dart';
import 'package:denial_desktop/src/state/reference_shell_metrics.dart';
import 'package:denial_desktop/src/state/reference_shell_state.dart';
import 'package:denial_desktop/src/widgets/back_gesture_layer.dart';
import 'package:denial_desktop/src/widgets/bottom_gesture_handle.dart';
import 'package:denial_desktop/src/widgets/edge_panel_layer.dart';
import 'package:denial_desktop/src/widgets/shade/status_bar.dart';
import 'package:denial_flutter_sdk/glass_configuration.dart';
import 'package:denial_flutter_sdk/input.dart';
import 'package:denial_flutter_sdk/localization.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/mobile_shell_harness.dart';

/// Края экрана планшета: свайп от нижнего края, кнопка клавиатуры и шторка.
void main() {
  final notes = phoneWindow(1, 'org.gnome.TextEditor');

  /// Середина чёрточки клавиатуры.
  final keyboardPill = Offset(tabletView.width - 110, tabletView.height - 12);

  /// Нажатия, которые прошли сквозь жесты к тому, что под ними.
  var tapsBelow = 0;
  setUp(() => tapsBelow = 0);

  /// Оболочка с открытым редактором и её жестами поверх него.
  Future<MobileShellHarness> mount(
    WidgetTester tester, {
    bool desktop = false,
  }) async {
    tester.view
      ..physicalSize = tabletView
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = MobileShellHarness();
    addTearDown(shell.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: shell.container,
        child: DenialLocalizationScope(
          locale: const Locale('ru'),
          child: MediaQuery(
            data: const MediaQueryData(size: tabletView),
            child: ShellTheme(
              data: const ShellThemeData(
                transparencyMode: ShellTransparencyMode.off,
              ),
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => tapsBelow += 1,
                      ),
                    ),
                    if (!desktop) const MobileBackGestureLayer(),
                    if (!desktop) const ShadeStatusBar(),
                    EdgePanelLayer(hints: !desktop),
                    if (!desktop) const BottomGestureHandle(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await shell.publish(tester, [notes]);
    shell.controller.focusWindow(notes);
    await tester.pump();
    await shell.settle(tester);
    return shell;
  }

  ReferenceShellState stateOf(MobileShellHarness shell) =>
      shell.container.read(referenceShellProvider);

  /// Области, которые оболочка сообщает композитору.
  InputLayoutSnapshot layoutOf(MobileShellHarness shell) {
    ReferenceInputLayoutCoordinator(shell.bridge).publish(
      state: stateOf(shell),
      viewSize: tabletView,
      interactions: ShellInteractionSnapshot.empty(),
      keyboardShape: (split: true, height: 1),
    );
    return shell.bridge.inputLayouts.last;
  }

  /// Композитор отдаёт оболочке касание, которое началось над программой:
  /// первой области под пальцем, от места, где палец опустился.
  InputEdge? edgeAt(InputLayoutSnapshot layout, Offset finger) => layout
      .edgeSwipeRegions
      .where((region) => region.rect.contains(finger))
      .firstOrNull
      ?.edge;

  /// Где для оболочки начинается свайп, который отдал ей композитор: он узнаёт
  /// его за 12 точек, а рывок к ближайшему кадру успевает уйти ещё дальше.
  const claimed = Offset(0, -45);

  /// Палец ведёт [count] шагов по [step], по [milliseconds] на шаг, и
  /// поднимается через [hold].
  Future<void> drag(
    WidgetTester tester,
    Offset from,
    Offset step, {
    required int count,
    required int milliseconds,
    int hold = 0,
  }) async {
    final finger = await tester.startGesture(from);
    for (var index = 0; index < count; index += 1) {
      await tester.pump(Duration(milliseconds: milliseconds));
      await finger.moveBy(step);
    }
    await tester.pump(Duration(milliseconds: hold));
    await finger.up();
    await tester.pump();
  }

  for (final across in const [0.01, 0.05, 0.25, 0.75, 0.99]) {
    testWidgets('рывок вверх от нижнего края на ${across * 100} % ширины '
        'уводит программу домой', (tester) async {
      final shell = await mount(tester);
      final finger = Offset(tabletView.width * across, tabletView.height - 23);
      final layout = layoutOf(shell);
      expect(edgeAt(layout, finger), InputEdge.bottom);
      // Обычное нажатие там же по-прежнему достаётся программе.
      expect(
        layout.shellRegions.any((region) => region.contains(finger)),
        isFalse,
      );

      await drag(
        tester,
        finger + claimed,
        const Offset(4, -32),
        count: 8,
        milliseconds: 10,
      );

      expect(stateOf(shell).foregroundWindow, isNull);
      expect(stateOf(shell).overviewVisible, isFalse);
      await shell.settle(tester);
      await shell.finish(tester);
    });
  }

  testWidgets(
    'рывок «назад» с любого места полосы у края доходит до программы',
    (tester) async {
      final shell = await mount(tester);
      for (final (from, inward) in [
        (const Offset(1, 400), 1.0),
        (const Offset(31, 400), 1.0),
        (Offset(tabletView.width - 31, 400), -1.0),
      ]) {
        shell.bridge.backs.clear();
        expect(
          edgeAt(layoutOf(shell), from),
          inward > 0 ? InputEdge.left : InputEdge.right,
        );
        await drag(
          tester,
          from + Offset(45 * inward, 0),
          Offset(24 * inward, 0),
          count: 6,
          milliseconds: 10,
        );
        expect(shell.bridge.backs, [notes.objectId]);
        await shell.settle(tester);
      }
      await shell.finish(tester);
    },
  );

  testWidgets('медленное движение от угла открывает «Недавние»', (
    tester,
  ) async {
    final shell = await mount(tester);
    await drag(
      tester,
      Offset(70, tabletView.height - 6),
      const Offset(1, -20),
      count: 12,
      milliseconds: 30,
      hold: 120,
    );
    expect(stateOf(shell).overviewVisible, isTrue);
    await shell.settle(tester);
    // В «Недавних» край снова принадлежит карточкам.
    expect(layoutOf(shell).edgeSwipeRegions, isEmpty);
    await shell.finish(tester);
  });

  testWidgets('выше края и на домашнем экране жеста нет', (tester) async {
    final shell = await mount(tester);
    expect(
      edgeAt(layoutOf(shell), Offset(300, tabletView.height - 40)),
      isNull,
    );
    shell.controller.goHome();
    await tester.pump();
    await shell.settle(tester);
    expect(layoutOf(shell).edgeSwipeRegions, isEmpty);
    await tester.flingFrom(
      Offset(300, tabletView.height - 6),
      const Offset(0, -260),
      2400,
    );
    await tester.pump();
    expect(stateOf(shell).overviewVisible, isFalse);
    await shell.settle(tester);
    await shell.finish(tester);
  });

  testWidgets('под открытой клавиатурой край достаётся пробелу', (
    tester,
  ) async {
    final shell = await mount(tester);
    shell.controller.openEdgePanel();
    await tester.pumpAndSettle();
    expect(edgeAt(layoutOf(shell), Offset(300, tabletView.height - 6)), isNull);
    await tester.flingFrom(
      Offset(300, tabletView.height - 6),
      const Offset(0, -120),
      2400,
    );
    await tester.pump();
    expect(stateOf(shell).edgePanelVisible, isTrue);
    expect(stateOf(shell).foregroundObjectId, notes.objectId);
    await tester.pump(const Duration(seconds: 1));
    await shell.finish(tester);
  });

  testWidgets('рывок вверх с самой кнопки клавиатуры открывает её', (
    tester,
  ) async {
    final shell = await mount(tester);
    await tester.flingFrom(keyboardPill, const Offset(0, -260), 2400);
    await tester.pumpAndSettle();
    expect(stateOf(shell).edgePanelVisible, isTrue);
    expect(stateOf(shell).foregroundObjectId, notes.objectId);
    await shell.finish(tester);
  });

  testWidgets('рядом с кнопкой клавиатуры свайп открывает её, а нажатие '
      'достаётся программе', (tester) async {
    final shell = await mount(tester);
    final finger = keyboardPill + const Offset(-44, -31);
    final layout = layoutOf(shell);
    expect(edgeAt(layout, finger), InputEdge.bottom);
    expect(
      [
        ...layout.shellRegions,
        ...layout.softwareKeyboardRegions,
      ].any((region) => region.contains(finger)),
      isFalse,
    );
    await tester.flingFrom(finger + claimed, const Offset(0, -140), 1200);
    await tester.pumpAndSettle();
    expect(stateOf(shell).edgePanelVisible, isTrue);
    expect(stateOf(shell).foregroundObjectId, notes.objectId);
    await shell.finish(tester);
  });

  testWidgets('на домашнем экране нажатие рядом с кнопкой клавиатуры '
      'достаётся значку', (tester) async {
    final shell = await mount(tester);
    shell.controller.goHome();
    await tester.pump();
    await shell.settle(tester);
    await tester.tapAt(keyboardPill + const Offset(-44, -20));
    await tester.pump();
    expect(tapsBelow, 1);
    await shell.finish(tester);
  });

  testWidgets('на рабочем столе кнопка клавиатуры ловит ровно те касания, '
      'которые оболочка забрала у окон', (tester) async {
    final shell = await mount(tester, desktop: true);
    final zone = ReferenceShellMetrics.softwareKeyboardRegions(
      tabletView,
      progress: 0,
      scrollStripVisible: false,
      shortcuts: false,
      shape: (split: true, height: 1),
    ).single;
    expect(zone.contains(keyboardPill), isTrue);
    for (final point in [
      zone.topLeft + const Offset(1, 1),
      zone.bottomRight - const Offset(1, 1),
    ]) {
      await tester.tapAt(point);
    }
    expect(tapsBelow, 0);
    for (final point in [
      zone.topLeft - const Offset(1, 1),
      zone.topRight + const Offset(1, -1),
    ]) {
      await tester.tapAt(point);
    }
    expect(tapsBelow, 2);
    await shell.finish(tester);
  });

  testWidgets('меню питания над программой закрывается нажатием у нижнего '
      'края', (tester) async {
    final shell = await mount(tester);
    final interactions = shell.container.read(
      shellInteractionRegistryProvider.notifier,
    );
    interactions.upsert(
      ShellInteractionSurface(
        id: interactions.reserveSurfaceId(),
        debugLabel: 'Mobile power menu',
        pointerPolicy: ShellPointerPolicy.fullScene,
        keyboardPolicy: ShellKeyboardPolicy.capture,
        compositorPolicy: ShellCompositorPolicy.normal,
      ),
    );
    await tester.pump();
    await tester.tapAt(Offset(300, tabletView.height - 6));
    await tester.tapAt(keyboardPill + const Offset(-44, -20));
    await tester.pump();
    expect(tapsBelow, 2);
    await shell.finish(tester);
  });

  testWidgets('в шторке над программой нажатие рядом с кнопкой клавиатуры '
      'достаётся шторке', (tester) async {
    final shell = await mount(tester);
    shell.controller.openQuickSettings();
    await tester.pump();
    await tester.tapAt(keyboardPill + const Offset(-44, -20));
    await tester.pump();
    expect(tapsBelow, 1);
    await shell.finish(tester);
  });

  testWidgets('в полноэкранной программе у нижнего края забирается только '
      'свайп от самого края', (tester) async {
    final shell = await mount(tester);
    await shell.publish(tester, [
      phoneWindow(notes.objectId, notes.appId, fullscreen: true),
    ]);
    await tester.pump();
    final layout = layoutOf(shell);
    expect(
      edgeAt(layout, Offset(keyboardPill.dx, tabletView.height - 6)),
      InputEdge.bottom,
    );
    expect(edgeAt(layout, keyboardPill - const Offset(0, 28)), isNull);
    await shell.finish(tester);
  });

  testWidgets('шторку открывает медленное движение на 20 мм, а не на 15', (
    tester,
  ) async {
    final shell = await mount(tester);
    // На планшете 1 мм — 6.2 логических пикселя.
    Future<void> pull(double millimetres) async {
      await tester.timedDragFrom(
        const Offset(300, 10),
        Offset(0, millimetres * 6.2),
        const Duration(milliseconds: 1500),
      );
      await tester.pump();
    }

    await pull(15);
    expect(stateOf(shell).quickSettingsVisible, isFalse);
    await pull(21);
    expect(stateOf(shell).quickSettingsVisible, isTrue);
    await shell.finish(tester);
  });
}
