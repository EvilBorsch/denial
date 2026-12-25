import 'package:denial_desktop/src/state/reference_shell_controller.dart';
import 'package:denial_desktop/src/state/reference_shell_presentation.dart';

import 'package:denial_flutter_sdk/models.dart' show DenialWindow;
import 'package:denial_flutter_sdk/rendering.dart' show FrostedBackdrop;
import 'package:denial_flutter_sdk/settings.dart' show shellSettingsProvider;
import 'package:denial_flutter_sdk/system_services.dart'
    show hapticsServiceProvider;

import '../../launcher/home_grid_geometry.dart' show homeIconSizeProvider;
import '../../widgets/overview/app_deck_layer.dart';
import '../../widgets/shade/shade_progress.dart';

import 'package:flutter/foundation.dart'
    show ValueListenable, immutable, listEquals;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'mobile_primary_window_stage.dart';
import '../../state/app_presence.dart';
import 'mobile_split_stage.dart';
import '../../state/phone_desk.dart';
import '../../state/split_view.dart';

/// The Split View pair in front and the windows of its card, back to front.
@immutable
class _SplitScene {
  const _SplitScene(this.pair, this.windows);

  final SplitPair pair;
  final List<DenialWindow> windows;

  @override
  bool operator ==(Object other) =>
      other is _SplitScene &&
      other.pair == pair &&
      listEquals(other.windows, windows);

  @override
  int get hashCode => Object.hash(pair, Object.hashAll(windows));
}

/// The app in front at rest. While the deck presents, it draws the apps.
class MobilePrimaryWindowLayer extends ConsumerStatefulWidget {
  const MobilePrimaryWindowLayer({super.key});

  @override
  ConsumerState<MobilePrimaryWindowLayer> createState() =>
      _MobilePrimaryWindowLayerState();
}

class _MobilePrimaryWindowLayerState
    extends ConsumerState<MobilePrimaryWindowLayer> {
  bool _mountedOnce = false;
  bool _suppressNextMountAnimation = false;

  DenialWindow? _lookupWindow(int objectId) =>
      ref.read(referenceShellProvider).openAppWindowsByObjectId[objectId];

  late final AppPresence _presence;

  @override
  void initState() {
    super.initState();
    _presence = ref.read(appPresenceProvider);
  }

  void _reportArrival(double arrival) => _presence.arrival = arrival;

  @override
  Widget build(BuildContext context) {
    final visual = ref.watch(
      referenceShellProvider.select(
        (state) => _PrimaryWindowVisual(
          window: state.primaryWindow,
          behind: state.windowsBehindPrimary,
          homeActive: state.homeTransitionActive,
          launchActive: state.launchTransitionActive,
        ),
      ),
    );
    final split = ref.watch(
      referenceShellProvider.select((state) {
        final pair = state.primarySplit;
        final card = state.deckAppOf(pair?.left.objectId);
        return pair == null || card == null
            ? null
            : _SplitScene(pair, state.deckCardWindows(card));
      }),
    );
    final deck = ref.read(referenceShellProvider.notifier).deck;
    final window = visual.window;
    final topInset = ref.watch(mobilePresentationTopInsetProvider);
    final resizeApps = ref.watch(
      shellSettingsProvider.select((settings) => settings.osk.resizeApps),
    );
    // The shade's frosted glass hides the app completely once established.
    // Leaving the app in the scene would composite it, and everything above
    // it, for every frame the shade moves or the app draws behind it.
    final shadeOccludes = shadeFrostOccludes(context, ref);
    return ValueListenableBuilder<bool>(
      valueListenable: deck.presenting,
      builder: (context, presenting, _) {
        // An app left by its split was already on screen.
        final shellDriven =
            visual.launchActive ||
            visual.homeActive ||
            presenting ||
            split != null;
        if (window == null) {
          _suppressNextMountAnimation = shellDriven;
          _mountedOnce = true;
          return const SizedBox.shrink();
        }
        final hidden = presenting || visual.homeActive;
        final animateInitial =
            _mountedOnce && !_suppressNextMountAnimation && !hidden;
        _suppressNextMountAnimation = shellDriven;
        _mountedOnce = true;
        // An in-bundle app's widget tree can live in one place at a time.
        if (window.isLocalFlutter && hidden) {
          return const SizedBox.shrink();
        }
        return ValueListenableBuilder<bool>(
          valueListenable: ref.watch(shadeCoversProvider),
          builder: (context, shadeCovers, stage) => Positioned.fill(
            child: Offstage(
              offstage: shadeOccludes && shadeCovers,
              child: stage,
            ),
          ),
          child: Padding(
            padding: EdgeInsets.only(top: topInset),
            child: split != null
                ? MobileSplitStage(
                    pair: split.pair,
                    windows: split.windows,
                    foreground: window.objectId,
                    opacity: hidden ? 0.0 : 1.0,
                  )
                : MobilePrimaryWindowStage(
                    currentWindow: window,
                    behind: visual.behind,
                    opacity: hidden ? 0.0 : 1.0,
                    resizeApps: resizeApps,
                    lookupWindow: _lookupWindow,
                    animateInitial: animateInitial,
                    onArrival: _reportArrival,
                  ),
          ),
        );
      },
    );
  }
}

class MobileAppDeckLayer extends ConsumerWidget {
  const MobileAppDeckLayer({
    super.key,
    this.backdrop,
    required this.onPresentationChanged,
    this.onProgressChanged,
  });

  /// The scene behind recents, frosted once for its translucent cards.
  final ValueListenable<FrostedBackdrop?>? backdrop;
  final ValueChanged<bool> onPresentationChanged;
  final ValueChanged<double>? onProgressChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final recents = ref.watch(
      referenceShellProvider.select((state) => state.overviewVisible),
    );
    final locked = ref.watch(
      referenceShellProvider.select((state) => state.lockLayerVisible),
    );
    final controller = ref.read(referenceShellProvider.notifier);
    final deskBeside = ref.watch(phoneDeskProvider) != null;
    final deckWindows = ref.watch(
      referenceShellProvider.select(
        (state) => _DeckWindows(
          windows: state.deckApps,
          windowsOver: state.deckWindowsByApp,
        ),
      ),
    );
    return AppDeckLayer(
      deck: controller.deck,
      // The phone's apps; beside a desk the desk's stay off the deck.
      windows: deckWindows.windows,
      windowsOver: deckWindows.windowsOver,
      homeIconSize: ref.watch(homeIconSizeProvider),
      recents: recents,
      showSystemStats: !locked,
      statsOccluded: ref.watch(shadeCoversProvider),
      // Real glass: apps in recents filter the live scene, as in front.
      backdrop:
          ref.watch(
            shellSettingsProvider.select(
              (settings) => settings.appearance.appsRealGlass,
            ),
          )
          ? null
          : backdrop,
      onPresentationChanged: onPresentationChanged,
      onProgressChanged: onProgressChanged,
      onCloseRecents: controller.closeOverview,
      onLeaveWindow: controller.leaveRecents,
      onDismissWindow: controller.dismissFromRecents,
      onOpenWindow: controller.openFromRecents,
      onMoveWindowToDesk: deskBeside ? controller.moveToDesk : null,
      // Split View is the phone's alone: beside a desk apps go there.
      canPair: controller.canPair,
      onPair: deskBeside ? null : controller.pairFromRecents,
      onUnpair: controller.unpairFromRecents,
      onLift: () => ref.read(hapticsServiceProvider).pulse(),
    );
  }
}

class _PrimaryWindowVisual {
  const _PrimaryWindowVisual({
    required this.window,
    required this.behind,
    required this.homeActive,
    required this.launchActive,
  });

  final DenialWindow? window;
  final List<DenialWindow> behind;
  final bool homeActive;
  final bool launchActive;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _PrimaryWindowVisual &&
          other.window == window &&
          other.homeActive == homeActive &&
          other.launchActive == launchActive &&
          listEquals(other.behind, behind);

  @override
  int get hashCode =>
      Object.hash(window, homeActive, launchActive, Object.hashAll(behind));
}

class _DeckWindows {
  const _DeckWindows({required this.windows, required this.windowsOver});

  final List<DenialWindow> windows;
  final Map<int, List<DenialWindow>> windowsOver;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _DeckWindows &&
          listEquals(other.windows, windows) &&
          _sameWindowsOver(other.windowsOver, windowsOver);

  @override
  int get hashCode => Object.hash(Object.hashAll(windows), windowsOver.length);
}

bool _sameWindowsOver(
  Map<int, List<DenialWindow>> a,
  Map<int, List<DenialWindow>> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    final other = b[entry.key];
    if (other == null || !listEquals(entry.value, other)) return false;
  }
  return true;
}
