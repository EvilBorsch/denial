import 'package:denial_desktop/src/desktop/desktop_panel_edges.dart';
import 'package:denial_desktop/src/desktop/desktop_workspace.dart';
import 'package:denial_desktop/src/features/default_shell/panel_composition.dart';
import 'package:denial_flutter_sdk/input.dart';
import 'package:denial_flutter_sdk/launcher.dart';
import 'package:denial_flutter_sdk/models.dart';
import 'package:denial_flutter_sdk/settings.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Launcher implements ShellLauncher {
  const _Launcher();

  @override
  Widget build(BuildContext context, {required LauncherContext launcher}) =>
      const SizedBox.shrink();
}

void main() {
  const strip = Rect.fromLTWH(0, 100, 14, 600);

  test('a closed strip keeps one pixel above windows at a free edge', () {
    expect(
      DesktopMetrics.triggerOverWindows(
        strip,
        anchor: ShellPopupAnchor.topLeft,
        otherOutputs: const [Rect.fromLTWH(1000, 0, 1000, 800)],
      ),
      const Rect.fromLTWH(0, 100, 1, 600),
    );
    expect(
      DesktopMetrics.triggerOverWindows(
        const Rect.fromLTWH(986, 100, 14, 600),
        anchor: ShellPopupAnchor.topRight,
      ),
      const Rect.fromLTWH(999, 100, 1, 600),
    );
  });

  test('an edge the pointer can cross keeps the whole strip', () {
    expect(
      DesktopMetrics.triggerOverWindows(
        strip,
        anchor: ShellPopupAnchor.topLeft,
        otherOutputs: const [Rect.fromLTWH(-1000, 0, 1000, 800)],
      ),
      strip,
    );
  });

  /// The strips below and above the windows, as the desktop's scene stands
  /// them, with [launcher] provided by a plugin.
  Future<ProviderContainer> pumpStrips(
    WidgetTester tester, {
    required ShellLauncher? launcher,
    required void Function(DesktopWorkspaceController workspace) onOpenLauncher,
  }) async {
    final container = ProviderContainer(
      overrides: [desktopLauncherProvider.overrideWithValue(launcher)],
    );
    addTearDown(container.dispose);
    // In the middle of the screen, where it is by default, it has no edge.
    container
        .read(shellSettingsProvider.notifier)
        .setOverlayPlacement(
          ShellOverlaySurface.launcher,
          const ShellPopupPlacement(
            anchor: ShellPopupAnchor.topLeft,
            width: 680,
            height: 400,
            margin: 8,
          ),
        );
    final workspace = container.read(desktopWorkspaceProvider.notifier);
    final pointer = DesktopPanelEdgePointer();
    DesktopPanelEdgeTriggers triggers({required bool overWindows}) =>
        DesktopPanelEdgeTriggers(
          overWindows: overWindows,
          pointer: pointer,
          viewSize: const Size(800, 600),
          shellOutputRect: const Rect.fromLTWH(0, 0, 800, 600),
          shellMonitorId: null,
          onOpenLauncher: () => onOpenLauncher(workspace),
          onSchedulePanelClose: () {},
        );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Stack(
            fit: StackFit.expand,
            children: [
              triggers(overWindows: false),
              triggers(overWindows: true),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    return container;
  }

  testWidgets('the strips give way to windows until the launcher opens', (
    tester,
  ) async {
    var opened = 0;
    final container = await pumpStrips(
      tester,
      launcher: const _Launcher(),
      onOpenLauncher: (workspace) {
        opened += 1;
        workspace.showPanel(DesktopPanel.launcher);
      },
    );
    double widthOf({required bool belowWindows}) => container
        .read(shellInteractionRegistryProvider)
        .surfaces
        .values
        .singleWhere(
          (surface) =>
              surface.debugLabel == 'Desktop launcher edge trigger' &&
              surface.belowWindows == belowWindows,
        )
        .bounds!
        .width;
    expect(widthOf(belowWindows: true), DesktopMetrics.edgeTriggerWidth);
    expect(widthOf(belowWindows: false), 1);

    final strip = tester.getRect(
      find.byKey(const ValueKey('desktop-launcher-edge-trigger')).first,
    );
    final inside = strip.center;
    const away = Offset(400, 300);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: away);
    await mouse.moveTo(inside);
    expect(opened, greaterThan(0));
    await tester.pump();
    await tester.pump();
    expect(widthOf(belowWindows: false), DesktopMetrics.edgeTriggerWidth);

    // Closed with the pointer at rest in the strip: it stays closed.
    opened = 0;
    container.read(desktopWorkspaceProvider.notifier).closePanels();
    await tester.pump();
    await tester.pump();
    expect(widthOf(belowWindows: false), 1);
    expect(opened, 0);
    await mouse.moveTo(away);
    await mouse.moveTo(inside);
    expect(opened, greaterThan(0));

    // The settings read has no compositor to answer it: let it time out.
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a pointer resting at an edge opens nothing without a launcher '
      'plugin: the control centre has no strip', (tester) async {
    var opened = 0;
    final container = await pumpStrips(
      tester,
      launcher: null,
      onOpenLauncher: (_) => opened += 1,
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: const Offset(400, 300));
    for (final edge in const [
      Offset(0, 300),
      Offset(799, 300),
      Offset(400, 0),
      Offset(400, 599),
    ]) {
      await mouse.moveTo(edge);
      await tester.pump(const Duration(milliseconds: 600));
    }
    expect(opened, 0);
    expect(container.read(desktopWorkspaceProvider).dashboardOpen, isFalse);
    expect(
      container.read(shellInteractionRegistryProvider).surfaces.values,
      isEmpty,
    );
    await tester.pump(const Duration(seconds: 3));
  });
}
