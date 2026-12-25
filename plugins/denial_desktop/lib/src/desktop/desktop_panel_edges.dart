import 'package:denial_flutter_sdk/input.dart';
import 'package:denial_flutter_sdk/settings.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../features/default_shell/panel_composition.dart';
import 'desktop_workspace.dart';

/// Where the pointer was when the strip above the windows let go of it.
///
/// That strip narrows when its panel closes, and hands a resting pointer to
/// the strip below the windows. The pointer has not moved, so it must not open
/// the panel again.
class DesktopPanelEdgePointer {
  Offset? _released;

  void release(Offset position) => _released = position;

  /// Whether the pointer came to [position] by moving there.
  bool arrivesAt(Offset position) {
    final moved = position != _released;
    _released = null;
    return moved;
  }
}

/// The strip along the screen's edge that opens the launcher when the pointer
/// reaches it, where a plugin provides one. The control centre has none: a
/// pointer resting at the edge never opens it.
///
/// It stands twice in the scene. Below the windows it has its whole width, and
/// a window over it keeps the pointer. With [overWindows] it keeps what
/// [DesktopMetrics.triggerOverWindows] leaves it, and its whole width while the
/// launcher is open: the pointer crosses it on its way into the panel.
class DesktopPanelEdgeTriggers extends ConsumerWidget {
  const DesktopPanelEdgeTriggers({
    super.key,
    required this.overWindows,
    required this.pointer,
    required this.viewSize,
    required this.shellOutputRect,
    required this.shellMonitorId,
    this.otherOutputs = const <Rect>[],
    required this.onOpenLauncher,
    required this.onSchedulePanelClose,
  });

  final bool overWindows;

  /// Shared by the strip above and the one below the windows.
  final DesktopPanelEdgePointer pointer;
  final Size viewSize;
  final Rect? shellOutputRect;

  /// The output that holds the panels; null before the display layout.
  final int? shellMonitorId;

  /// The other outputs the pointer can cross to, in [shellOutputRect]'s units.
  final List<Rect> otherOutputs;
  final VoidCallback onOpenLauncher;
  final VoidCallback onSchedulePanelClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final overlays = ref.watch(
      shellSettingsProvider.select((settings) => settings.overlays),
    );
    final (:open, :resting) = ref.watch(
      desktopWorkspaceProvider.select(
        (state) => (
          open: state.launcherOpen,
          resting:
              state.overviewActive ||
              state.placements.values.any((placement) => placement.dragging) ||
              (!overlays.openOverFullscreen &&
                  state.showsFullscreenOn(shellMonitorId)),
        ),
      ),
    );
    final hasLauncher = ref.watch(desktopLauncherProvider) != null;
    if (resting || !hasLauncher) {
      return const SizedBox.shrink();
    }
    final trigger = DesktopMetrics.launcherTriggerRect(
      viewSize,
      outputRect: shellOutputRect,
      placement: overlays.launcher,
    );
    final shown = overWindows && !open
        ? DesktopMetrics.triggerOverWindows(
            trigger,
            anchor: overlays.launcher.anchor,
            otherOutputs: otherOutputs,
          )
        : trigger;
    if (shown.isEmpty) {
      return const SizedBox.shrink();
    }
    final strip = Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fromRect(
          key: const ValueKey<String>('desktop-launcher-edge-trigger'),
          rect: shown,
          child: ShellInputRegion(
            debugLabel: 'Desktop launcher edge trigger',
            child: DesktopPanelEdgeTrigger(
              onEnter: (position) {
                if (overWindows || pointer.arrivesAt(position)) {
                  onOpenLauncher();
                }
              },
              onExit: (position) {
                if (overWindows) {
                  pointer.release(position);
                }
                onSchedulePanelClose();
              },
            ),
          ),
        ),
      ],
    );
    return overWindows ? strip : ShellInputBelowWindows(child: strip);
  }
}

class DesktopPanelEdgeTrigger extends StatelessWidget {
  const DesktopPanelEdgeTrigger({
    super.key,
    required this.onEnter,
    required this.onExit,
  });

  /// Called with the pointer's position in the scene.
  final ValueChanged<Offset> onEnter;
  final ValueChanged<Offset> onExit;

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: MouseRegion(
        opaque: true,
        onEnter: (event) => onEnter(event.position),
        onExit: (event) => onExit(event.position),
        child: const SizedBox.expand(),
      ),
    );
  }
}

/// Opens a panel when a finger swipes in from [edge] across this strip.
///
/// Touch only: a mouse opens the panel by hovering its edge. Translucent, so
/// a mouse hover still reaches the hover trigger beneath.
class DesktopPanelEdgeSwipe extends StatefulWidget {
  const DesktopPanelEdgeSwipe({
    super.key,
    required this.edge,
    required this.onSwipe,
  });

  /// Inward travel that opens the panel.
  static const double openDistance = 40.0;

  final InputEdge edge;
  final VoidCallback onSwipe;

  @override
  State<DesktopPanelEdgeSwipe> createState() => _DesktopPanelEdgeSwipeState();
}

class _DesktopPanelEdgeSwipeState extends State<DesktopPanelEdgeSwipe> {
  static const _touch = <PointerDeviceKind>{PointerDeviceKind.touch};

  Offset? _start;

  void _begin(DragStartDetails details) {
    _start = details.globalPosition;
  }

  void _update(DragUpdateDetails details) {
    final start = _start;
    if (start == null) {
      return;
    }
    final travel = details.globalPosition - start;
    final inward = switch (widget.edge) {
      InputEdge.left => travel.dx,
      InputEdge.right => -travel.dx,
      InputEdge.top => travel.dy,
      InputEdge.bottom => -travel.dy,
    };
    if (inward >= DesktopPanelEdgeSwipe.openDistance) {
      _start = null;
      widget.onSwipe();
    }
  }

  void _end() {
    _start = null;
  }

  @override
  Widget build(BuildContext context) {
    final horizontal =
        widget.edge == InputEdge.left || widget.edge == InputEdge.right;
    return ExcludeSemantics(
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        supportedDevices: _touch,
        onHorizontalDragStart: horizontal ? _begin : null,
        onHorizontalDragUpdate: horizontal ? _update : null,
        onHorizontalDragEnd: horizontal ? (_) => _end() : null,
        onHorizontalDragCancel: horizontal ? _end : null,
        onVerticalDragStart: horizontal ? null : _begin,
        onVerticalDragUpdate: horizontal ? null : _update,
        onVerticalDragEnd: horizontal ? null : (_) => _end(),
        onVerticalDragCancel: horizontal ? null : _end,
        child: const SizedBox.expand(),
      ),
    );
  }
}

Offset desktopPanelEntryDirection(int horizontal, int vertical) {
  if (horizontal != 0) {
    return Offset(horizontal.toDouble(), 0);
  }
  if (vertical != 0) {
    return Offset(0, vertical.toDouble());
  }
  return Offset.zero;
}
