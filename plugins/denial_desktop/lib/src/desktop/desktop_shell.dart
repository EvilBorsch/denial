import 'dart:async';

import 'package:denial_desktop/src/state/reference_shell_controller.dart';
import 'package:denial_flutter_sdk/actions.dart';
import 'package:denial_flutter_sdk/applications.dart';
import 'package:denial_flutter_sdk/environment.dart';
import 'package:denial_flutter_sdk/models.dart';
import 'package:denial_flutter_sdk/motion.dart';
import 'package:denial_flutter_sdk/platform.dart';
import 'package:denial_flutter_sdk/settings.dart';
import 'package:denial_flutter_sdk/shell.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';
import 'package:denial_flutter_sdk/system_services.dart';
import 'package:denial_flutter_sdk/wallpaper.dart';
import 'package:denial_flutter_sdk/window_frames.dart' show ShellWindowFrame;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/shell_plugin_services.dart';
import '../features/default_shell/panel_composition.dart';
import '../state/clipboard_tray.dart';
import '../state/desktop_app_switcher.dart';
import '../state/desktop_visibility.dart';
import '../state/desktop_window_switcher.dart';
import '../widgets/desktop_app_switcher.dart';
import '../widgets/mobile_screenshot_flash.dart';
import '../state/quick_settings.dart';
import '../widgets/shell_frame_time_overlay.dart';
import 'desktop_overview_keyboard.dart';
import 'desktop_overview_hub.dart';
import 'desktop_overview_layout.dart';
import 'desktop_overview_motion.dart';
import 'desktop_overview_target.dart';
import 'desktop_panel_hover_controller.dart';
import 'settings_application.dart';
import '../color_tuning/color_tuning_action.dart';
import '../color_tuning/color_tuning_controller.dart';
import '../t3_code/t3_code_controller.dart';
import '../t3_code/t3_voice_action.dart';
import 'desktop_scene.dart';
import 'desktop_scene_selection.dart';
import 'desktop_screens_overview_layout.dart';
import 'desktop_shell_search.dart';
import 'desktop_window_coordinator.dart';
import 'desktop_workspace.dart';
import '../state/phone_desk.dart';

class DesktopShell extends ConsumerStatefulWidget {
  const DesktopShell({super.key});

  @override
  ConsumerState<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends ConsumerState<DesktopShell> {
  late final DesktopPanelHoverController _panelHoverController;
  Timer? _windowSwitcherHoldTimer;
  Timer? _windowSwitcherCleanupTimer;
  Timer? _appSwitcherHoldTimer;
  Timer? _appSwitcherCleanupTimer;
  final Map<int, Timer> _workspaceTransitionTimers = <int, Timer>{};
  // Rust only focuses windows on a visible workspace. Activating one on
  // another workspace first switches there, then completes once the
  // compositor reports the new active workspace.
  ({int monitorId, int workspaceId, int? objectId})? _pendingWorkspaceRequest;
  Timer? _pendingWorkspaceRequestTimer;
  // The native drop preview requested for the current workspace-overview
  // drag. Rust keeps planning it until a commit or an explicit end.
  ({DenialWindow window, int monitorId, int workspaceId, Offset point})?
  _overviewDropPreview;
  final FocusNode _applicationSearchFocusNode = FocusNode(
    debugLabel: 'desktop-application-search',
  );
  late final StreamSubscription<DenialShellActionEvent>
  _shellActionSubscription;
  late final DesktopOverviewGestures _overviewGestures;
  List<ShellAction>? _desktopActionsSource;
  VoidCallback? _colorTuningToggle;
  List<ShellAction>? _cachedActions;
  DesktopShellServices? _cachedServices;
  Widget? _cachedActionsBinding;

  Widget _actionsBinding(
    List<ShellAction> desktopActions,
    VoidCallback colorTuningToggle,
  ) {
    final services = _cachedServices ??= DesktopShellServices(
      ref: ref,
      onOpenPowerSettings: _openPowerSettings,
      onToggleLauncher: _toggleLauncher,
      onOpenDashboard: _openDashboard,
      onToggleDashboard: _toggleDashboard,
    );
    final actionsUnchanged =
        _cachedActions != null &&
        identical(_desktopActionsSource, desktopActions) &&
        _colorTuningToggle == colorTuningToggle;
    if (!actionsUnchanged) {
      _desktopActionsSource = desktopActions;
      _colorTuningToggle = colorTuningToggle;
      _cachedActions = List<ShellAction>.unmodifiable(<ShellAction>[
        ...desktopActions,
        ColorTuningAction(colorTuningToggle),
        T3VoiceToggleAction(
          () => unawaited(
            ref.read(t3CodeControllerProvider.notifier).toggleVoice(),
          ),
        ),
      ]);
      _cachedActionsBinding = null;
    }
    return _cachedActionsBinding ??= Positioned(
      left: 0,
      top: 0,
      width: 0,
      height: 0,
      child: ShellActionsBinding(
        actions: _cachedActions!,
        services: services,
        child: const SizedBox.shrink(),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _panelHoverController = DesktopPanelHoverController(onClose: _closePanels);
    _overviewGestures = DesktopOverviewGestures(
      motion: ref.read(desktopOverviewMotionProvider),
      currentView: _openOverviewView,
      openView: (view, monitorId) => switch (view) {
        DesktopOverviewGestureView.overview => _openOverview(monitorId),
        DesktopOverviewGestureView.appWindows => _openAppWindows(monitorId),
      },
      dismiss: _dismissOverview,
    );
    ref.read(hapticsServiceProvider).prewarm();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      // Hardware-backed dashboard state should settle while the desktop is
      // idle, not during the first panel entrance animation. Deferring it
      // until after the first frame keeps startup's critical frame lean.
      ref.read(quickSettingsProvider);
      ref.read(desktopPowerModesProvider);
    });
    final bridge = ref.read(denialBridgeProvider);
    _useWindowFrame(ref.read(desktopWindowFrameProvider));
    _useOutputScales(ref.read(deskDisplayLayoutProvider));
    _declareWindowFrames();
    // A frame chosen later, such as the stacking layout's title bars turned
    // on or off, keeps every window's content where it is, as the compositor
    // does, before anything builds with it.
    ref.listenManual<ShellWindowFrame?>(desktopWindowFrameProvider, (_, next) {
      final changed = ref
          .read(desktopWorkspaceProvider.notifier)
          .changeFramesKeepingContent(() => _useWindowFrame(next));
      if (changed) {
        _declareWindowFrames();
      }
    });
    _shellActionSubscription = bridge.shellActions.listen(_handleShellAction);
  }

  /// The window frame whose margins the metrics hold.
  ShellWindowFrame? _windowFrame;

  /// Takes the margins of [frame], or the desktop's own frame's, which are
  /// none, without one. Returns whether the frame changed.
  bool _useWindowFrame(ShellWindowFrame? frame) {
    if (identical(frame, _windowFrame) && _windowFrameApplied) {
      return false;
    }
    _windowFrame = frame;
    _windowFrameApplied = true;
    DesktopMetrics.useWindowFrameMargins(
      frame?.margins,
      maximized: frame?.maximizedMargins,
      reach: frame?.reach,
    );
    return true;
  }

  bool _windowFrameApplied = false;

  /// Takes the shell's own scale on each output from [layout]. Returns
  /// whether the frames changed with it.
  bool _useOutputScales(DisplayLayout? layout) {
    final scales = <int, ({double shell, double screen})>{
      if (layout != null)
        for (final output in layout.outputs)
          if (layout.shellMetrics[output.monitorId] case final metrics?)
            output.monitorId: (shell: metrics.scale, screen: output.scale),
    };
    return DesktopMetrics.useOutputScales(scales);
  }

  /// Tells the compositor the frame this desktop draws: on every output, then
  /// on each output where the shell's own scale makes it larger. The frame
  /// has one source, and the compositor subtracts exactly this wherever it
  /// turns a window's frame into its content.
  void _declareWindowFrames() {
    final bridge = ref.read(denialBridgeProvider);
    DenialWindowFrameMargins margins(EdgeInsets insets) =>
        DenialWindowFrameMargins(
          left: insets.left,
          top: insets.top,
          right: insets.right,
          bottom: insets.bottom,
        );
    final maximizedMargins = DesktopMetrics.maximizedFrameMargins;
    bridge.configureWindowFrame(
      margins(DesktopMetrics.frameMargins),
      maximized: maximizedMargins == null ? null : margins(maximizedMargins),
    );
    for (final monitorId in DesktopMetrics.scaledOutputs) {
      final maximized = DesktopMetrics.maximizedFrameMarginsOn(monitorId);
      bridge.configureWindowFrame(
        margins(DesktopMetrics.frameMarginsOn(monitorId)),
        maximized: maximized == null ? null : margins(maximized),
        monitorId: monitorId,
      );
    }
  }

  @override
  void dispose() {
    _panelHoverController.dispose();
    _windowSwitcherHoldTimer?.cancel();
    _windowSwitcherCleanupTimer?.cancel();
    _appSwitcherHoldTimer?.cancel();
    _appSwitcherCleanupTimer?.cancel();
    for (final timer in _workspaceTransitionTimers.values) {
      timer.cancel();
    }
    _workspaceTransitionTimers.clear();
    _pendingWorkspaceRequestTimer?.cancel();
    unawaited(_shellActionSubscription.cancel());
    _applicationSearchFocusNode.dispose();
    super.dispose();
  }

  void _handleShellAction(DenialShellActionEvent event) {
    switch (event.action) {
      case DenialShellAction.applications:
      // Legacy wire events cannot bypass plugin action availability.
      case DenialShellAction.dashboard:
        _toggleDashboard();
      case DenialShellAction.overview:
        _cancelWindowSwitcher();
        _toggleOverview(event.monitorId);
      case DenialShellAction.appWindows:
        _cancelWindowSwitcher();
        _toggleAppWindows(event.monitorId);
      case DenialShellAction.focusLeft:
        _moveOverviewSelection(DesktopOverviewDirection.left);
      case DenialShellAction.focusRight:
        _moveOverviewSelection(DesktopOverviewDirection.right);
      case DenialShellAction.focusUp:
        _moveOverviewSelection(DesktopOverviewDirection.up);
      case DenialShellAction.focusDown:
        _moveOverviewSelection(DesktopOverviewDirection.down);
      case DenialShellAction.windowSwitcherNext:
        _cycleWindowSwitcher(
          event.monitorId,
          direction: DesktopWindowSwitcherDirection.next,
        );
      case DenialShellAction.windowSwitcherPrevious:
        _cycleWindowSwitcher(
          event.monitorId,
          direction: DesktopWindowSwitcherDirection.previous,
        );
      case DenialShellAction.windowSwitcherEnd:
        _finishWindowSwitcher();
      case DenialShellAction.clipboard:
        _toggleClipboardTray(event.monitorId);
      case DenialShellAction.screenshotPrepare:
        // The compositor keeps the cursor out of the frame it freezes.
        ref.read(screenshotSelectionProvider.notifier).prepare(event.requestId);
      case DenialShellAction.screenshotTextureReady:
        final textureId = event.textureId;
        if (textureId != null) {
          ref
              .read(screenshotSelectionProvider.notifier)
              .textureReady(event.requestId, textureId);
        }
      case DenialShellAction.screenshotDone:
        ref.read(screenshotSelectionProvider.notifier).done(event.requestId);
      case DenialShellAction.screenshotCaptured:
        // MobileScreenshotFlash, in the scene's stack, answers it.
        break;
      case DenialShellAction.lockScreenEditor:
        // The tablet lock screen editor belongs to the mobile shell.
        break;
      case DenialShellAction.clientPointerPressed:
        // Handled process-wide by ShellRuntimeBindings for both mobile and desktop.
        break;
      case DenialShellAction.wallpaper:
        unawaited(_showWallpaperSelector());
      case DenialShellAction.openSettings:
        _openSettings();
      case DenialShellAction.appSwitcherNext:
        _stepAppSwitcher(DesktopAppSwitcherStep.next, event.monitorId);
      case DenialShellAction.appSwitcherPrevious:
        _stepAppSwitcher(DesktopAppSwitcherStep.previous, event.monitorId);
      case DenialShellAction.appSwitcherWindowNext:
        _stepAppSwitcher(DesktopAppSwitcherStep.windowNext, event.monitorId);
      case DenialShellAction.appSwitcherWindowPrevious:
        _stepAppSwitcher(
          DesktopAppSwitcherStep.windowPrevious,
          event.monitorId,
        );
      case DenialShellAction.appSwitcherEnd:
        _finishAppSwitcher();
      case DenialShellAction.appSwitcherCancel:
        _cancelAppSwitcher();
      case DenialShellAction.search:
        _toggleSearch(event.monitorId);
      case DenialShellAction.shellGesture:
        if (event.gesture case final gesture?) {
          _cancelWindowSwitcher();
          _overviewGestures.handle(
            gesture,
            monitorId: event.monitorId,
            reduceMotion: MediaQuery.disableAnimationsOf(context),
          );
        }
      case DenialShellAction.workspaceChanged:
        final monitorId = event.monitorId;
        final workspaceId = event.workspaceId;
        if (monitorId != null && workspaceId != null) {
          _workspaceChanged(monitorId, workspaceId);
        }
      case DenialShellAction.presentationCover:
        // The presentation switch takes it (presentationSwitchProvider).
        break;
      case DenialShellAction.closeApp:
        // The tablet presentation's (ReferenceShellController).
        break;
    }
  }

  void _workspaceChanged(int monitorId, int workspaceId) {
    final controller = ref.read(desktopWorkspaceProvider.notifier);
    final previousTransition = ref
        .read(desktopWorkspaceProvider)
        .workspaceTransitions[monitorId];
    controller.applyWorkspaceChanged(monitorId, workspaceId);
    final transition = ref
        .read(desktopWorkspaceProvider)
        .workspaceTransitions[monitorId];
    if (identical(previousTransition, transition)) return;
    _workspaceTransitionTimers.remove(monitorId)?.cancel();
    if (transition == null) {
      return;
    }
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    _workspaceTransitionTimers[monitorId] = Timer(
      reduceMotion ? Duration.zero : Motion.workspaceSwitch,
      () {
        _workspaceTransitionTimers.remove(monitorId);
        if (mounted) {
          controller.finishWorkspaceTransition(monitorId, transition.serial);
        }
      },
    );
  }

  void _toggleClipboardTray(int? monitorId) {
    _cancelWindowSwitcher();
    _closePanels();
    final workspace = ref.read(desktopWorkspaceProvider);
    if (workspace.overviewActive) {
      ref.read(desktopWorkspaceProvider.notifier).closeOverview();
    }
    ref.read(clipboardTrayProvider.notifier).toggle(monitorId: monitorId);
  }

  void _cycleWindowSwitcher(
    int? preferredMonitorId, {
    required DesktopWindowSwitcherDirection direction,
  }) {
    _windowSwitcherCleanupTimer?.cancel();
    _windowSwitcherCleanupTimer = null;
    _panelHoverController.reset();
    _applicationSearchFocusNode.unfocus();

    final shell = ref.read(referenceShellProvider);
    final workspace = ref.read(desktopWorkspaceProvider);
    final windowsById = <int, DenialWindow>{
      for (final window in shell.desk.openAppWindows) window.objectId: window,
    };
    final controller = ref.read(desktopWindowSwitcherProvider.notifier);
    final previous = ref.read(desktopWindowSwitcherProvider);
    if (previous != null && previous.isSelecting) {
      final activeSessionPlacements = previous.objectIds
          .map((objectId) => workspace.placements[objectId])
          .whereType<DesktopWindowPlacement>()
          .where((placement) {
            final objectId = placement.objectId;
            return windowsById.containsKey(objectId) &&
                DesktopOverviewLayout.isUsefulPreview(placement.frame);
          })
          .toList(growable: false);
      final activeSessionIds = activeSessionPlacements
          .map((placement) => placement.objectId)
          .toList(growable: false);
      final visibleSessionIds = activeSessionPlacements
          .where((placement) => !placement.minimized)
          .map((placement) => placement.objectId)
          .toList(growable: false);
      final previousSource = previous.sourceObjectId;
      final int? sourceObjectId;
      if (previousSource != null &&
          visibleSessionIds.contains(previousSource)) {
        sourceObjectId = previousSource;
      } else if (visibleSessionIds.isNotEmpty) {
        sourceObjectId = visibleSessionIds.first;
      } else {
        sourceObjectId = null;
      }
      if (activeSessionIds.isEmpty ||
          (sourceObjectId != null && activeSessionIds.length < 2)) {
        _cancelWindowSwitcher();
        return;
      }
      final next = controller.beginOrAdvance(
        objectIds: activeSessionIds,
        sourceObjectId: sourceObjectId,
        usesDesktopMotion:
            previous.usesDesktopMotion ||
            activeSessionPlacements.any((placement) => placement.minimized),
        direction: direction,
      );
      if (next == null) {
        _cancelWindowSwitcher();
        return;
      }
      ref.read(hapticsServiceProvider).tick();
      return;
    }

    final viewSize = workspace.viewSize.isEmpty
        ? MediaQuery.sizeOf(context)
        : workspace.viewSize;
    final displayLayout = ref.read(deskDisplayLayoutProvider);
    final monitorTarget = DesktopOverviewTarget.resolve(
      viewSize: viewSize,
      displayLayout: displayLayout,
      windows: shell.desk.openAppWindows,
      workspace: workspace,
      foregroundObjectId: shell.deskForegroundObjectId,
      preferredMonitorId: preferredMonitorId,
    );
    if (monitorTarget == null) {
      return;
    }
    final placements =
        workspace.placements.values
            .where(
              (placement) =>
                  monitorTarget.objectIds.contains(placement.objectId) &&
                  windowsById.containsKey(placement.objectId),
            )
            .toList(growable: false)
          ..sort((left, right) => right.z.compareTo(left.z));
    if (placements.isEmpty) {
      return;
    }

    final placementIds = placements
        .map((placement) => placement.objectId)
        .toList(growable: true);
    final foregroundId = shell.deskForegroundObjectId;
    final visiblePlacementIds = placements
        .where((placement) => !placement.minimized)
        .map((placement) => placement.objectId)
        .toList(growable: false);
    final int? sourceObjectId;
    if (foregroundId != null && visiblePlacementIds.contains(foregroundId)) {
      sourceObjectId = foregroundId;
    } else if (visiblePlacementIds.isNotEmpty) {
      sourceObjectId = visiblePlacementIds.first;
    } else {
      sourceObjectId = null;
    }
    if (sourceObjectId != null && placementIds.length < 2) {
      return;
    }

    if (workspace.overviewActive) {
      ref.read(desktopWorkspaceProvider.notifier).closeOverview();
    }
    ref.read(desktopWorkspaceProvider.notifier).closePanels();

    final next = controller.beginOrAdvance(
      objectIds: placementIds,
      sourceObjectId: sourceObjectId,
      usesDesktopMotion: placements.any((placement) => placement.minimized),
      direction: direction,
    );
    if (next == null) {
      return;
    }
    ref.read(hapticsServiceProvider).tick();

    if (previous?.sessionId == next.sessionId) {
      return;
    }
    _windowSwitcherHoldTimer?.cancel();
    _windowSwitcherHoldTimer = Timer(Motion.windowSwitcherHoldDelay, () {
      if (mounted) {
        controller.expand(next.sessionId);
      }
    });
  }

  void _finishWindowSwitcher() {
    _windowSwitcherHoldTimer?.cancel();
    _windowSwitcherHoldTimer = null;
    final switcher = ref.read(desktopWindowSwitcherProvider);
    if (switcher == null || !switcher.isSelecting) {
      return;
    }

    DenialWindow? target;
    for (final window in ref.read(referenceShellProvider).desk.openAppWindows) {
      if (window.objectId == switcher.selectedObjectId) {
        target = window;
        break;
      }
    }
    if (target == null) {
      _cancelWindowSwitcher();
      return;
    }

    final controller = ref.read(desktopWindowSwitcherProvider.notifier);
    final expanded = switcher.usesExpandedTransition;
    if (expanded) {
      controller.beginExpandedExit(switcher.sessionId);
    } else {
      controller.beginQuickExit(switcher.sessionId);
    }
    _activateWindow(target);

    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final cleanupDelay = reduceMotion
        ? Duration.zero
        : expanded
        ? Motion.windowSwitcherCollapse
        : Motion.windowSwitcherQuick;
    if (cleanupDelay == Duration.zero) {
      controller.clear(switcher.sessionId);
      return;
    }
    _windowSwitcherCleanupTimer?.cancel();
    _windowSwitcherCleanupTimer = Timer(cleanupDelay, () {
      if (mounted) {
        controller.clear(switcher.sessionId);
      }
    });
  }

  void _cancelWindowSwitcher() {
    _windowSwitcherHoldTimer?.cancel();
    _windowSwitcherHoldTimer = null;
    _windowSwitcherCleanupTimer?.cancel();
    _windowSwitcherCleanupTimer = null;
    ref.read(desktopWindowSwitcherProvider.notifier).cancel();
  }

  /// The view of the full-screen apps layout's gestures open now.
  DesktopOverviewGestureView? _openOverviewView() {
    final overview = ref.read(desktopWorkspaceProvider).overview;
    if (overview == null) {
      return null;
    }
    return overview.appWindows != null
        ? DesktopOverviewGestureView.appWindows
        : DesktopOverviewGestureView.overview;
  }

  /// Alt+Tab and its keys while Alt is held. The first step begins a
  /// session from every open window, wherever it is; the switcher shows
  /// once Alt stays down a moment, so a quick Alt+Tab just switches.
  void _stepAppSwitcher(DesktopAppSwitcherStep step, int? monitorId) {
    final shell = ref.read(referenceShellProvider);
    final apps = desktopAppSwitcherOrder(
      windows: shell.desk.openAppWindows,
      placements: ref.read(desktopWorkspaceProvider).placements,
      focusedObjectId: shell.deskForegroundObjectId,
    );
    final controller = ref.read(desktopAppSwitcherProvider.notifier);
    final previous = ref.read(desktopAppSwitcherProvider);
    final next = controller.step(step, apps: apps, monitorId: monitorId);
    if (next == null || previous?.sessionId == next.sessionId) {
      return;
    }
    // As Spotlight gives way to Cmd+Tab: the switcher replaces the search.
    ref.read(desktopSearchOverlayProvider.notifier).close();
    _cancelWindowSwitcher();
    _appSwitcherCleanupTimer?.cancel();
    _appSwitcherCleanupTimer = null;
    _appSwitcherHoldTimer?.cancel();
    final sessionId = next.sessionId;
    _appSwitcherHoldTimer = Timer(
      MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Motion.appSwitcherHoldDelay,
      () {
        if (mounted) {
          controller.show(sessionId);
        }
      },
    );
  }

  /// Alt went up: the selected app's most recent window, or the window `
  /// chose, comes to the front, on its screen and restored if minimized.
  void _finishAppSwitcher() {
    _appSwitcherHoldTimer?.cancel();
    _appSwitcherHoldTimer = null;
    final session = ref.read(desktopAppSwitcherProvider);
    final target = ref.read(desktopAppSwitcherProvider.notifier).end();
    if (session == null || target == null) {
      return;
    }
    final shell = ref.read(referenceShellProvider);
    final window = shell.desk.openAppWindowsByObjectId[target];
    final placement = ref.read(desktopWorkspaceProvider).placements[target];
    if (window != null &&
        (target != shell.deskForegroundObjectId ||
            placement?.minimized == true)) {
      _activateWindow(window);
    }
    _clearAppSwitcherLater(session.sessionId);
  }

  /// Escape while Alt is held: nothing changes.
  void _cancelAppSwitcher() {
    _appSwitcherHoldTimer?.cancel();
    _appSwitcherHoldTimer = null;
    final session = ref.read(desktopAppSwitcherProvider);
    ref.read(desktopAppSwitcherProvider.notifier).cancel();
    if (session != null) {
      _clearAppSwitcherLater(session.sessionId);
    }
  }

  void _clearAppSwitcherLater(int sessionId) {
    final controller = ref.read(desktopAppSwitcherProvider.notifier);
    _appSwitcherCleanupTimer?.cancel();
    _appSwitcherCleanupTimer = Timer(
      MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Motion.appSwitcherClose,
      () {
        if (mounted) {
          controller.clear(sessionId);
        }
      },
    );
  }

  void _toggleOverview(int? preferredMonitorId) {
    _overviewGestures.interrupt();
    final workspaceState = ref.read(desktopWorkspaceProvider);
    if (workspaceState.overviewActive) {
      // Three fingers up close the app windows of the full-screen apps
      // layout instead of choosing one of them.
      if (workspaceState.overview!.appWindows != null) {
        _dismissOverview();
        return;
      }
      _activateOverviewSelection();
      return;
    }
    _openOverview(preferredMonitorId);
  }

  /// Opens the overview of the current window layout; false when it has
  /// nothing to show.
  bool _openOverview(int? preferredMonitorId) {
    ref.read(clipboardTrayProvider.notifier).close();
    ref.read(desktopSearchOverlayProvider.notifier).close();
    _panelHoverController.reset();
    _applicationSearchFocusNode.unfocus();

    final workspaceState = ref.read(desktopWorkspaceProvider);
    final workspace = ref.read(desktopWorkspaceProvider.notifier);
    if (workspaceState.overviewActive) {
      return false;
    }

    final viewSize = workspaceState.viewSize.isEmpty
        ? MediaQuery.sizeOf(context)
        : workspaceState.viewSize;
    final displayLayout = ref.read(deskDisplayLayoutProvider);
    final shellState = ref.read(referenceShellProvider);
    final layout = ref.read(shellSettingsProvider).layout;
    // Stacking windows overlap, so spreading them apart is the useful view.
    // Managed layouts already avoid overlap and their arrangement is the
    // information, so they show true-to-layout workspace miniatures instead.
    final workspaceOverview =
        layout.windowLayout != DesktopWindowLayout.stacking;
    final target = DesktopOverviewTarget.resolve(
      viewSize: viewSize,
      displayLayout: displayLayout,
      windows: shellState.desk.openAppWindows,
      workspace: workspaceState,
      foregroundObjectId: shellState.deskForegroundObjectId,
      preferredMonitorId: preferredMonitorId,
      allWorkspaces: workspaceOverview,
    );
    if (target == null) {
      return false;
    }

    workspace.closePanels();
    if (layout.windowLayout == DesktopWindowLayout.screens) {
      _cancelPendingWorkspaceRequest();
      workspace.openScreensOverview(
        monitorId: target.monitorId,
        // The band above the cards holds the search field.
        bounds: DesktopOverviewHubMetrics.contentBounds(target.bounds),
        backgroundBounds: target.backgroundBounds,
        viewport: target.workArea,
        selectedObjectId: shellState.deskForegroundObjectId,
      );
    } else if (workspaceOverview) {
      _cancelPendingWorkspaceRequest();
      workspace.openWorkspaceOverview(
        monitorId: target.monitorId,
        bounds: target.bounds,
        backgroundBounds: target.backgroundBounds,
        viewport: target.workArea,
        orientation: layout.workspaceSwitchingOrientation,
        selectedObjectId: shellState.deskForegroundObjectId,
      );
    } else {
      workspace.toggleOverview(
        monitorId: target.monitorId,
        bounds: target.bounds,
        backgroundBounds: target.backgroundBounds,
        objectIds: target.objectIds,
        selectedObjectId: shellState.deskForegroundObjectId,
      );
    }
    return ref.read(desktopWorkspaceProvider).overviewActive;
  }

  /// Three fingers down in the full-screen apps layout: every window of the
  /// focused app, the most recent first, wherever it is in the strip. While
  /// the screens overview is open they close it instead.
  void _toggleAppWindows(int? preferredMonitorId) {
    _overviewGestures.interrupt();
    if (ref.read(desktopWorkspaceProvider).overviewActive) {
      _dismissOverview();
      return;
    }
    _openAppWindows(preferredMonitorId);
  }

  /// Opens the app windows of the focused app; false when there is none.
  bool _openAppWindows(int? preferredMonitorId) {
    final workspaceState = ref.read(desktopWorkspaceProvider);
    if (workspaceState.overviewActive) {
      return false;
    }
    ref.read(clipboardTrayProvider.notifier).close();
    ref.read(desktopSearchOverlayProvider.notifier).close();
    _panelHoverController.reset();
    _applicationSearchFocusNode.unfocus();
    final shellState = ref.read(referenceShellProvider);
    final windows = shellState.desk.openAppWindows;
    final focusedId = shellState.deskForegroundObjectId;
    DenialWindow? focused;
    for (final window in windows) {
      if (window.objectId == focusedId) {
        focused = window;
      }
    }
    if (focused == null || focused.appId.isEmpty) {
      return false;
    }
    final appWindows = <int>{
      for (final window in windows)
        if (window.appId == focused.appId &&
            window.monitorId == focused.monitorId)
          window.objectId,
    };
    final viewSize = workspaceState.viewSize.isEmpty
        ? MediaQuery.sizeOf(context)
        : workspaceState.viewSize;
    final target = DesktopOverviewTarget.resolve(
      viewSize: viewSize,
      displayLayout: ref.read(deskDisplayLayoutProvider),
      windows: windows,
      workspace: workspaceState,
      foregroundObjectId: focusedId,
      preferredMonitorId: preferredMonitorId ?? focused.monitorId,
      allWorkspaces: true,
    );
    if (target == null) {
      return false;
    }
    final workspace = ref.read(desktopWorkspaceProvider.notifier);
    workspace.closePanels();
    workspace.toggleOverview(
      monitorId: target.monitorId,
      // The band above the windows names their app.
      bounds: DesktopOverviewHubMetrics.contentBounds(target.bounds),
      backgroundBounds: target.backgroundBounds,
      objectIds: appWindows,
      selectedObjectId: focusedId,
      appWindows: focused.appId,
    );
    return ref.read(desktopWorkspaceProvider).overviewActive;
  }

  /// The search key (Super+S, Alt+F in the Mac preset), and a bare Super and
  /// four fingers up when no launcher plugin replaces it: the one search
  /// over the desktop, opened on [monitorId]'s output, or closed again. Over
  /// the overview, whose own search finds only open windows, it opens too.
  void _toggleSearch(int? monitorId) {
    if (ref.read(desktopSearchOverlayProvider) != null) {
      ref.read(desktopSearchOverlayProvider.notifier).close();
      return;
    }
    _openSearch(monitorId);
  }

  void _openSearch(int? monitorId) {
    final shell = ref.read(referenceShellProvider);
    if (shell.locked) {
      return;
    }
    final search = ref.read(desktopSearchOverlayProvider.notifier);
    if (ref.read(desktopSearchOverlayProvider) != null) {
      return;
    }
    final workspace = ref.read(desktopWorkspaceProvider);
    _cancelWindowSwitcher();
    _overviewGestures.interrupt();
    if (workspace.overviewActive) {
      _dismissOverview();
    }
    _closePanels();
    ref.read(clipboardTrayProvider.notifier).close();
    final foreground = shell.deskForegroundObjectId == null
        ? null
        : shell.desk.openAppWindowsByObjectId[shell.deskForegroundObjectId];
    search.open(
      monitorId ??
          foreground?.monitorId ??
          ref.read(deskDisplayLayoutProvider)?.mainOutput?.monitorId ??
          0,
    );
  }

  void _moveOverviewSelection(DesktopOverviewDirection direction) {
    final moved = ref
        .read(desktopWorkspaceProvider.notifier)
        .moveOverviewSelection(direction);
    if (moved) {
      ref.read(hapticsServiceProvider).tick();
    }
  }

  void _activateOverviewSelection() {
    final overview = ref.read(desktopWorkspaceProvider).overview;
    if (overview == null) {
      return;
    }
    final selectedObjectId = overview.selectedObjectId;
    if (selectedObjectId == null) {
      _dismissOverview();
      return;
    }
    for (final window in ref.read(referenceShellProvider).desk.openAppWindows) {
      if (window.objectId == selectedObjectId) {
        _activateWindow(window);
        return;
      }
    }
    ref.read(desktopWorkspaceProvider.notifier).closeOverview();
  }

  void _dismissOverview() {
    _cancelPendingWorkspaceRequest();
    ref.read(desktopWorkspaceProvider.notifier).closeOverview();
  }

  /// Selects a workspace card. The overview closes by zooming into it once
  /// the compositor has made it active.
  void _selectOverviewWorkspace(int monitorId, int workspaceId) {
    final workspace = ref.read(desktopWorkspaceProvider);
    if (workspace.overview?.workspaces == null) {
      return;
    }
    // A screen card goes to its most recently focused window.
    final screens = workspace.overview!.workspaces!.screens;
    if (screens != null) {
      final card = screens.cardFor(workspaceId);
      final window = card == null
          ? null
          : ref
                .read(referenceShellProvider)
                .desk
                .openAppWindowsByObjectId[card.frontObjectId];
      if (window == null) {
        _dismissOverview();
      } else {
        _activateWindow(window);
      }
      return;
    }
    if (workspace.activeWorkspaceFor(monitorId) == workspaceId) {
      _dismissOverview();
      return;
    }
    _requestWorkspace(monitorId, workspaceId);
  }

  void _requestWorkspace(int monitorId, int workspaceId, {int? objectId}) {
    _pendingWorkspaceRequest = (
      monitorId: monitorId,
      workspaceId: workspaceId,
      objectId: objectId,
    );
    // A request the compositor rejects must not complete much later, after
    // the user has moved on.
    _pendingWorkspaceRequestTimer?.cancel();
    _pendingWorkspaceRequestTimer = Timer(
      const Duration(seconds: 1),
      () => _pendingWorkspaceRequest = null,
    );
    ref
        .read(denialBridgeProvider)
        .switchWorkspace(monitorId: monitorId, workspaceId: workspaceId);
  }

  void _cancelPendingWorkspaceRequest() {
    _pendingWorkspaceRequestTimer?.cancel();
    _pendingWorkspaceRequestTimer = null;
    _pendingWorkspaceRequest = null;
  }

  void _completePendingWorkspaceRequest() {
    final request = _pendingWorkspaceRequest;
    if (request == null || !mounted) {
      return;
    }
    final workspace = ref.read(desktopWorkspaceProvider);
    if (workspace.activeWorkspaceFor(request.monitorId) !=
        request.workspaceId) {
      return;
    }
    _cancelPendingWorkspaceRequest();
    final objectId = request.objectId;
    if (objectId != null) {
      for (final window
          in ref.read(referenceShellProvider).desk.openAppWindows) {
        if (window.objectId == objectId) {
          _activateWindow(window);
          return;
        }
      }
    }
    ref.read(desktopWorkspaceProvider.notifier).closeOverview();
  }

  /// Opens the launcher. [byHover]: the pointer entered its hot edge, so it
  /// closes again when the pointer leaves it; opened any other way (Super,
  /// four fingers up, a finger's edge swipe) it stays until dismissed.
  ///
  /// Without a launcher plugin (the shipped shell since eb19) the one search
  /// is the launcher.
  void _openLauncher({bool byHover = false}) {
    if (ref.read(desktopLauncherProvider) == null) {
      if (!byHover) {
        _openSearch(null);
      }
      return;
    }
    ref.read(clipboardTrayProvider.notifier).close();
    ref.read(desktopSearchOverlayProvider.notifier).close();
    final workspace = ref.read(desktopWorkspaceProvider);
    if (!workspace.overviewActive && !workspace.launcherOpen) {
      _panelHoverController.beginOpening(byHover: byHover);
    } else {
      _panelHoverController.cancelClose();
    }
    ref
        .read(desktopWorkspaceProvider.notifier)
        .showPanel(DesktopPanel.launcher);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _applicationSearchFocusNode.requestFocus();
      }
    });
  }

  void _hoverOpenLauncher() => _openLauncher(byHover: true);

  void _toggleLauncher() {
    if (ref.read(desktopLauncherProvider) == null) {
      _toggleSearch(null);
      return;
    }
    if (ref.read(desktopWorkspaceProvider).launcherOpen) {
      _closePanels();
      return;
    }
    _openLauncher();
  }

  void _closePanels() {
    _panelHoverController.reset();
    ref.read(desktopWorkspaceProvider.notifier).closePanels();
    _applicationSearchFocusNode.unfocus();
  }

  /// Opens the dashboard, the control center: from its icon or the clock in
  /// the system bar, a finger's swipe down from the top right, or the
  /// dashboard shortcut. Never from a pointer resting at an edge, so it
  /// stays open until dismissed.
  void _openDashboard() {
    ref.read(clipboardTrayProvider.notifier).close();
    ref.read(desktopSearchOverlayProvider.notifier).close();
    final workspace = ref.read(desktopWorkspaceProvider);
    if (!workspace.overviewActive && !workspace.dashboardOpen) {
      _panelHoverController.beginOpening(byHover: false);
    } else {
      _panelHoverController.cancelClose();
    }
    _applicationSearchFocusNode.unfocus();
    ref
        .read(desktopWorkspaceProvider.notifier)
        .showPanel(DesktopPanel.dashboard);
    // BlueZ is signal-driven and already initialized at the shell root. Power
    // modes have no equivalent subscription, so only refresh a stale cache.
    unawaited(ref.read(desktopPowerModesProvider.notifier).refreshIfStale());
  }

  void _toggleDashboard() {
    if (ref.read(desktopWorkspaceProvider).dashboardOpen) {
      _closePanels();
      return;
    }
    _openDashboard();
  }

  void _openSettings() {
    _openSettingsPage(null);
  }

  void _openPowerSettings() {
    _openSettingsPage('power');
  }

  /// Opens Settings, on [page] when one is named: a page id of the Settings
  /// application's catalog.
  void _openSettingsPage(String? page) {
    _closePanels();
    for (final window in ref.read(referenceShellProvider).desk.openAppWindows) {
      if (isDenialSettingsApplicationId(window.appId)) {
        _activateWindow(window);
        if (page == null) {
          return;
        }
        break;
      }
    }
    launchDenialSettings(ref, page: page);
  }

  Future<void> _showWallpaperSelector() async {
    var displayLayout = ref.read(deskDisplayLayoutProvider);
    displayLayout ??= await ref
        .read(displayLayoutProvider.notifier)
        .ensureLoaded();
    if (!mounted) {
      return;
    }
    final logicalSize = MediaQuery.sizeOf(context);
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    final fallbackPixelSize = logicalSize * pixelRatio;
    final targetPixelSize = displayLayout?.pixelSize ?? fallbackPixelSize;
    ref
        .read(wallpaperControllerProvider.notifier)
        .openSelector(targetPixelSize: targetPixelSize);
  }

  void _closeWallpaperSelector() {
    ref.read(wallpaperControllerProvider.notifier).closeSelector();
  }

  void _cancelPanelClose() {
    _panelHoverController.cancelClose();
  }

  void _schedulePanelClose() {
    _panelHoverController.scheduleClose();
  }

  Future<void> _launchApp(DesktopApp app) async {
    _closePanels();
    ref
        .read(applicationRecentsProvider.notifier)
        .record(desktopApplicationRecentId(app.id));
    final launcher = ref.read(appLauncherProvider);
    // Opened from a desk, an app running on the phone comes to the desk.
    if (ref.read(phoneDeskProvider) != null) {
      final shell = ref.read(referenceShellProvider);
      final onPhone = launcher.findOpenWindow(app, shell.openAppWindows);
      if (onPhone != null) {
        ref.read(referenceShellProvider.notifier).moveToDesk(onPhone);
        return;
      }
    }
    await launcher.launch(app);
  }

  /// Runs [action], one of [app]'s own shortcuts.
  Future<void> _launchAppAction(DesktopApp app, DesktopAppAction action) async {
    _closePanels();
    ref
        .read(applicationRecentsProvider.notifier)
        .record(desktopApplicationRecentId(app.id));
    await ref.read(appLauncherProvider).launchAction(app, action);
  }

  void _openAppInfo(DesktopApp app) => _openSettingsPage('app:${app.id}');

  void _launchLocalApp(LocalFlutterApplication app) {
    _closePanels();
    ref
        .read(applicationRecentsProvider.notifier)
        .record(localApplicationRecentId(app.id));
    final displayLayout = ref.read(deskDisplayLayoutProvider);
    final mainOutput = displayLayout?.mainOutput;
    final workspace = ref.read(desktopWorkspaceProvider);
    final viewSize = workspace.viewSize.isEmpty
        ? MediaQuery.sizeOf(context)
        : workspace.viewSize;
    final availableBounds = mainOutput == null
        ? Offset.zero & viewSize
        : displayLayout!.workAreaOf(mainOutput);
    ref
        .read(localFlutterApplicationLauncherProvider)
        .launch(
          app.id,
          availableBounds: availableBounds,
          title: app.titleFor(context),
        );
  }

  void _activateWindow(DenialWindow window) {
    final workspace = ref.read(desktopWorkspaceProvider);
    final placement = workspace.placements[window.objectId];
    if (placement != null &&
        !placement.minimized &&
        placement.monitorId >= 0 &&
        !workspace.isPlacementOnActiveWorkspace(placement)) {
      _requestWorkspace(
        placement.monitorId,
        placement.workspaceId,
        objectId: window.objectId,
      );
      return;
    }
    _cancelPendingWorkspaceRequest();
    ref.read(desktopVisibleProvider.notifier).restore();
    ref.read(desktopWorkspaceProvider.notifier).activate(window.objectId);
    ref.read(referenceShellProvider.notifier).focusWindow(window);
  }

  void _handleOverviewBarrierTap(Offset position) {
    final workspace = ref.read(desktopWorkspaceProvider);
    final overview = workspace.overview;
    if (overview == null || overview.backgroundBounds.contains(position)) {
      return;
    }
    final windowsById = <int, DenialWindow>{
      for (final window in ref.read(referenceShellProvider).desk.openAppWindows)
        window.objectId: window,
    };
    final target = desktopWindowAtPosition(
      position: position,
      workspace: workspace,
      windowsById: windowsById,
    );
    _cancelPendingWorkspaceRequest();
    ref.read(desktopWorkspaceProvider.notifier).closeOverview();
    if (target != null) {
      _activateWindow(target);
    }
  }

  void _beginOverviewDrag(DenialWindow window) {
    _endOverviewDropPreview();
    ref
        .read(desktopWorkspaceProvider.notifier)
        .beginOverviewDrag(window.objectId);
  }

  void _updateOverviewDrag(DenialWindow window, Offset delta) {
    ref
        .read(desktopWorkspaceProvider.notifier)
        .moveOverviewBy(window.objectId, delta);
    _previewOverviewDrop(window);
  }

  /// Asks the compositor to plan the drop under the dragged preview, exactly
  /// as a SUPER+drag over a tile would. Its answer arrives as layout-preview
  /// placements, which the overview projects into the cards.
  void _previewOverviewDrop(DenialWindow window) {
    final overview = ref.read(desktopWorkspaceProvider).overview;
    if (overview == null || overview.workspaces == null) {
      return;
    }
    if (overview.workspaces!.screens != null) {
      // The shell knows the screens' rules itself: only highlight.
      ref
          .read(desktopWorkspaceProvider.notifier)
          .planScreensDrop(window.objectId);
      return;
    }
    final plan = ref
        .read(desktopWorkspaceProvider.notifier)
        .planOverviewDrop(window.objectId);
    if (plan == null) {
      _endOverviewDropPreview();
      return;
    }
    final point = Offset(
      plan.point.dx.roundToDouble(),
      plan.point.dy.roundToDouble(),
    );
    final previous = _overviewDropPreview;
    if (previous != null &&
        previous.window.objectId == window.objectId &&
        previous.monitorId == overview.monitorId &&
        previous.workspaceId == plan.workspaceId &&
        previous.point == point) {
      return;
    }
    _overviewDropPreview = (
      window: window,
      monitorId: overview.monitorId,
      workspaceId: plan.workspaceId,
      point: point,
    );
    ref
        .read(denialBridgeProvider)
        .previewWindowDropOnWorkspace(
          window,
          monitorId: overview.monitorId,
          workspaceId: plan.workspaceId,
          point: point,
        );
  }

  void _endOverviewDropPreview() {
    final preview = _overviewDropPreview;
    if (preview == null) {
      return;
    }
    _overviewDropPreview = null;
    ref
        .read(denialBridgeProvider)
        .previewWindowDropOnWorkspace(
          preview.window,
          monitorId: preview.monitorId,
          workspaceId: preview.workspaceId,
        );
  }

  void _endOverviewDrag(DenialWindow window) {
    if (_dropOverviewWindowOnWorkspace(window)) {
      return;
    }
    final layout = ref.read(deskDisplayLayoutProvider);
    final outputBounds = <int, Rect>{
      for (final output in layout?.outputs ?? const <DisplayOutput>[])
        output.monitorId: output.logicalRect,
    };
    final transferred = ref
        .read(desktopWorkspaceProvider.notifier)
        .endOverviewDrag(
          window.objectId,
          outputBounds: outputBounds,
          workAreas: layout?.workAreasByMonitor() ?? const <int, Rect>{},
        );
    if (transferred) {
      final placement = ref
          .read(desktopWorkspaceProvider)
          .placements[window.objectId];
      // Restore minimized windows to the native layout before submitting the
      // drop. Otherwise Rust treats the still-detached window as floating and
      // acknowledges the free-form rectangle instead of its final tile.
      ref.read(referenceShellProvider.notifier).focusWindow(window);
      if (placement != null) {
        ref
            .read(denialBridgeProvider)
            .configureWindow(window, placement.contentRect, layoutDrop: true);
      }
    }
  }

  /// Handles drops inside a workspace overview's own output. A drop on any
  /// card is a native layout drop onto that workspace: it rearranges tiles on
  /// the window's own workspace, moves it to another one, or restores it from
  /// the shelf, all without leaving the overview. Drops outside the cards
  /// return the preview to its tile. Returns false for drops on other outputs,
  /// which use the ordinary cross-output transfer.
  bool _dropOverviewWindowOnWorkspace(DenialWindow window) {
    final workspace = ref.read(desktopWorkspaceProvider);
    final overview = workspace.overview;
    if (overview?.workspaces?.screens != null) {
      _dropOverviewWindowOnScreens(window);
      return true;
    }
    final preview = overview?.frames[window.objectId];
    if (overview == null ||
        overview.workspaces == null ||
        preview == null ||
        !workspace.placements.containsKey(window.objectId) ||
        !overview.backgroundBounds.contains(preview.center)) {
      _endOverviewDropPreview();
      return false;
    }
    final controller = ref.read(desktopWorkspaceProvider.notifier);
    final plan = controller.planOverviewDrop(window.objectId);
    if (plan == null ||
        !controller.dropOverviewWindowOnWorkspace(
          window.objectId,
          plan.workspaceId,
        )) {
      _endOverviewDropPreview();
      controller.cancelOverviewDrag(window.objectId);
      return true;
    }
    // The commit ends the native preview with each tile's final rectangle.
    _overviewDropPreview = null;
    ref
        .read(denialBridgeProvider)
        .dropWindowOnWorkspace(
          window,
          monitorId: overview.monitorId,
          workspaceId: plan.workspaceId,
          point: plan.point,
        );
    return true;
  }

  /// Ends a drag in the screens overview: joining a screen's split on the
  /// side it landed on, or taking a screen of its own in a gap or, out of
  /// its split, anywhere else. The preview returns to its card; the
  /// compositor's new arrangement moves it.
  void _dropOverviewWindowOnScreens(DenialWindow window) {
    final controller = ref.read(desktopWorkspaceProvider.notifier);
    final drop = controller.planScreensDrop(window.objectId);
    controller.cancelOverviewDrag(window.objectId);
    if (drop == null) {
      return;
    }
    final target = ref
        .read(referenceShellProvider)
        .desk
        .openAppWindowsByObjectId[drop.targetObjectId];
    if (target == null) {
      return;
    }
    final bridge = ref.read(denialBridgeProvider);
    switch (drop) {
      case DesktopScreensJoin(:final side):
        bridge.joinScreen(window, target, side: side);
      case DesktopScreensMove(:final before):
        bridge.moveToScreen(window, target, before: before);
    }
  }

  void _cancelOverviewDrag(DenialWindow window) {
    _endOverviewDropPreview();
    ref
        .read(desktopWorkspaceProvider.notifier)
        .cancelOverviewDrag(window.objectId);
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(desktopWindowCoordinatorProvider);
    ref.listen<Map<int, int>>(
      desktopWorkspaceProvider.select((state) => state.activeWorkspaces),
      (_, _) => scheduleMicrotask(_completePendingWorkspaceRequest),
    );
    ref.listen<bool>(
      desktopWorkspaceProvider.select(
        (state) => state.overview?.workspaces != null,
      ),
      (_, open) {
        if (!open) {
          _endOverviewDropPreview();
        }
      },
    );
    // The lock screen ends a search over the desktop.
    ref.listen<bool>(referenceShellProvider.select((state) => state.locked), (
      _,
      locked,
    ) {
      if (locked) {
        ref.read(desktopSearchOverlayProvider.notifier).close();
      }
    });
    ref.listen<int?>(
      referenceShellProvider.select((state) => state.deskForegroundObjectId),
      (previous, next) {
        final desktop = ref.read(desktopWorkspaceProvider);
        final nextPlacement = next == null ? null : desktop.placements[next];
        if (next != null &&
            next != previous &&
            !desktop.overviewActive &&
            nextPlacement?.minimized != true) {
          ref.read(desktopWorkspaceProvider.notifier).activate(next);
        }
      },
    );
    final desktop = ref
        .watch(desktopWorkspaceProvider.select(DesktopSceneWorkspace.new))
        .state;
    final livePlacementObjectIds = <int>{
      for (final placement in desktop.placements.values)
        if (placement.dragging || placement.resizing) placement.objectId,
    };
    final windows = ref
        .watch(
          referenceShellProvider.select(
            (state) =>
                DesktopSceneWindows(state.desk.windows, livePlacementObjectIds),
          ),
        )
        .windows;
    final layerSurfaces = ref
        .watch(
          referenceShellProvider.select(
            (state) => DesktopSceneLayerSurfaces(state.desk.layerSurfaces),
          ),
        )
        .layerSurfaces;
    final animations = ref.watch(
      shellSettingsProvider.select((settings) => settings.animations),
    );
    final minimizedWindowPlacement = ref.watch(
      shellSettingsProvider.select(
        (settings) => settings.layout.minimizedWindowPlacement,
      ),
    );
    final windowSwitcher = ref.watch(desktopWindowSwitcherProvider);
    final nativeDisplayLayout = ref.watch(deskDisplayLayoutProvider);
    // Placements read their frames from the metrics as they build, so the
    // metrics change before anything below builds.
    final frameChanged = _useWindowFrame(ref.watch(desktopWindowFrameProvider));
    if (_useOutputScales(nativeDisplayLayout) || frameChanged) {
      scheduleMicrotask(() {
        if (mounted) _declareWindowFrames();
      });
    }
    // DENIAL_SHELL_DEV_LAYOUT lets the shell run as an ordinary Wayland client
    // (no native bridge) while still rendering layout-dependent chrome such
    // as the system bar, for styling work without restarting deniald.
    final displayLayout =
        nativeDisplayLayout ??
        (ref.watch(startupEnvironmentProvider).flag('DENIAL_SHELL_DEV_LAYOUT')
            ? DisplayLayout.fallback(
                MediaQuery.sizeOf(context),
                MediaQuery.devicePixelRatioOf(context),
              )
            : null);
    final shellOutput = displayLayout?.systemBarOutput;
    final mainOutput = displayLayout?.mainOutput;
    final wallpaperSelectorVisible = ref.watch(
      wallpaperControllerProvider.select((state) => state.selectorVisible),
    );

    final scene = DefaultTextStyle(
      style: context.shellTheme.text.base,
      child: LayoutBuilder(
        builder: (context, constraints) => DesktopOverviewKeyboard(
          // The hub's search field takes the overview's keys itself.
          active:
              desktop.overviewActive &&
              !desktopOverviewIsHub(desktop.overview),
          onNavigate: _moveOverviewSelection,
          onActivate: _activateOverviewSelection,
          onDismiss: _dismissOverview,
          child: DesktopScene(
            viewSize: constraints.biggest,
            windows: windows,
            layerSurfaces: layerSurfaces,
            desktop: desktop,
            closeEffect: animations.windowCloseEffect,
            minimizedWindowPlacement: minimizedWindowPlacement,
            panelTravel: animations.panelTravel,
            windowSwitcher: windowSwitcher,
            displayLayout: displayLayout,
            showFrameTimingOverlay: ref.watch(
              shellFrameTimingOverlayProvider,
            ),
            wallpaperSelectorVisible: wallpaperSelectorVisible,
            shellOutputRect: shellOutput?.logicalRect,
            mainOutputRect: mainOutput?.logicalRect,
            applicationSearchFocusNode: _applicationSearchFocusNode,
            onOpenLauncher: _openLauncher,
            onHoverOpenLauncher: _hoverOpenLauncher,
            onDismissPanel: _closePanels,
            onOpenDashboard: _openDashboard,
            onToggleDashboard: _toggleDashboard,
            onCloseWallpaperSelector: _closeWallpaperSelector,
            onOpenSettings: _openSettings,
            onOpenPowerSettings: _openPowerSettings,
            onToggleLauncher: _toggleLauncher,
            onCancelPanelClose: _cancelPanelClose,
            onSchedulePanelClose: _schedulePanelClose,
            onPanelOpened: _panelHoverController.openingCompleted,
            onLaunchApp: _launchApp,
            onLaunchLocalApp: _launchLocalApp,
            onLaunchAppAction: _launchAppAction,
            onOpenAppInfo: _openAppInfo,
            onActivateWindow: _activateWindow,
            onCloseWindow: ref
                .read(referenceShellProvider.notifier)
                .closeWindow,
            onOverviewBarrierTap: _handleOverviewBarrierTap,
            onSelectOverviewWorkspace: _selectOverviewWorkspace,
            onDismissOverview: _dismissOverview,
            onNavigateOverview: _moveOverviewSelection,
            onActivateOverviewSelection: _activateOverviewSelection,
            onExpandScreenStack: ref
                .read(desktopWorkspaceProvider.notifier)
                .expandScreenStack,
            onBeginOverviewDrag: _beginOverviewDrag,
            onUpdateOverviewDrag: _updateOverviewDrag,
            onEndOverviewDrag: _endOverviewDrag,
            onCancelOverviewDrag: _cancelOverviewDrag,
            onCloseLeaseComplete: ref
                .read(denialBridgeProvider)
                .completeWindowClose,
          ),
        ),
      ),
    );
    final appSwitcher = ref.watch(desktopAppSwitcherProvider);
    Rect? appSwitcherBounds;
    for (final output in displayLayout?.outputs ?? const <DisplayOutput>[]) {
      if (output.monitorId == appSwitcher?.monitorId && !output.inputOnly) {
        appSwitcherBounds = output.logicalRect;
      }
    }
    appSwitcherBounds ??=
        mainOutput?.logicalRect ?? Offset.zero & MediaQuery.sizeOf(context);
    final desktopActions = ref.watch(desktopActionsProvider);
    final colorTuningToggle = ref.read(colorTuningProvider.notifier).toggle;
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        _actionsBinding(desktopActions, colorTuningToggle),
        scene,
        DesktopAppSwitcherOverlay(
          switcher: appSwitcher,
          bounds: appSwitcherBounds,
        ),
        // A screenshot of the whole screen (Alt+Shift+3 in the Mac keys)
        // has no selection to see: the shutter flash tells it happened.
        const MobileScreenshotFlash(),
      ],
    );
  }
}
