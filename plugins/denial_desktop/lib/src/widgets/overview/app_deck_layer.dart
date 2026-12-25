import 'package:denial_desktop/src/state/app_deck.dart';
import 'package:denial_desktop/src/state/reference_shell_metrics.dart';

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart' show Icons;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:motor/motor.dart' as motor;

import 'package:denial_flutter_sdk/localization.dart';
import 'package:denial_flutter_sdk/models.dart';
import 'package:denial_flutter_sdk/motion.dart';
import 'package:denial_flutter_sdk/rendering.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';

import '../../launcher/home_icon_locator.dart' show launcherAppIdentity;
import '../../features/mobile/mobile_split_stage.dart' show CardWindows;
import '../../launcher/window_application.dart';
import 'overview_card_label.dart';
import 'overview_chrome.dart';
import 'recents_stats_panel.dart';

/// Draws the open apps wherever the [deck] has them, while it presents:
/// switching, lifting into recents, recents itself, a card opening, and
/// recents leaving for home. At rest with an app filling the screen it draws
/// nothing, and the app's own stage shows the app.
///
/// Recents is a grid of cards that holds every open app. A tap opens a card,
/// a card swiped up closes its app, and a tap beside the cards goes home. A
/// card lifted by a long press and dropped on another card opens the two
/// side by side (Split View), on the half of the other card it was dropped
/// on; the card of such a pair carries a button that separates them, as
/// does lifting it and dropping it off itself. Cards of an app with several
/// windows name their window under the app, and carry a button that closes
/// them all. «Close all» under the cards closes every app in recents: every
/// card leaves as a swiped one does, and recents goes home at once behind
/// them.
class AppDeckLayer extends StatefulWidget {
  const AppDeckLayer({
    super.key,
    required this.deck,
    required this.windows,
    this.windowsOver = const <int, List<DenialWindow>>{},
    required this.homeIconSize,
    required this.recents,
    this.backdrop,
    required this.onPresentationChanged,
    this.onProgressChanged,
    required this.onCloseRecents,
    required this.onLeaveWindow,
    required this.onDismissWindow,
    required this.onOpenWindow,
    this.onMoveWindowToDesk,
    this.canPair,
    this.onPair,
    this.onUnpair,
    this.onLift,
    this.showSystemStats = false,
    this.statsOccluded,
  });

  final AppDeck deck;

  /// The open apps.
  final List<DenialWindow> windows;

  /// The windows drawn over an app on its card, such as its dialog, by app.
  final Map<int, List<DenialWindow>> windowsOver;

  /// The size of the home icons the cards grow from.
  final double homeIconSize;

  /// Recents is open or opening, and takes touches.
  final bool recents;

  /// The scene behind recents, frosted once. Translucent apps draw slices of
  /// it as their glass instead of filtering the scene on every frame.
  final ValueListenable<FrostedBackdrop?>? backdrop;
  final ValueChanged<bool> onPresentationChanged;

  /// How far recents is open, for the launcher beneath.
  final ValueChanged<double>? onProgressChanged;
  final VoidCallback onCloseRecents;

  /// A card was thrown away and is leaving the screen.
  final ValueChanged<DenialWindow> onLeaveWindow;

  /// A thrown card has left the screen.
  final ValueChanged<DenialWindow> onDismissWindow;
  final ValueChanged<DenialWindow> onOpenWindow;

  /// Moves an app to the monitor beside the phone; none without a monitor.
  final ValueChanged<DenialWindow>? onMoveWindowToDesk;

  /// Whether [window]'s card dropped on [target]'s opens the two side by
  /// side: two apps, neither already in a pair.
  final bool Function(DenialWindow window, DenialWindow target)? canPair;

  /// A lifted card was dropped on [target]'s card, on its left ([onLeft])
  /// or right half: the two share the screen, [window] on that side.
  final void Function(
    DenialWindow window,
    DenialWindow target, {
    required bool onLeft,
  })?
  onPair;

  /// The two apps of [window]'s pair card come apart into two cards.
  final ValueChanged<DenialWindow>? onUnpair;

  /// A card was lifted by a long press, for a tap of the haptic motor.
  final VoidCallback? onLift;

  /// Whether to show live hardware charts once recents is fully open.
  final bool showSystemStats;

  /// True while another full-screen layer (such as the shade) covers recents.
  final ValueListenable<bool>? statsOccluded;

  @override
  State<AppDeckLayer> createState() => _AppDeckLayerState();
}

class _AppDeckLayerState extends State<AppDeckLayer> {
  final _open = ValueNotifier(0.0);
  late final Animation<double> _openAnimation = Animation.fromValueListenable(
    _open,
  );
  late final Animation<double> _labelOpacity = Animation.fromValueListenable(
    _open,
    transformer: const Interval(0.7, 1).transform,
  );
  var _windows = <int, DenialWindow>{};
  final _poses = <int, ValueNotifier<WindowPose>>{};

  /// The deck's windows of each app, by window: the window's app's windows.
  var _appWindows = <int, List<int>>{};

  /// Cards told to leave by a close-all: they go as a flung card goes.
  var _closing = <int>{};

  /// «Close all» was tapped: every card is leaving and recents goes home.
  /// The button fades out with recents and takes no second tap.
  bool _closingAll = false;

  /// The card the lifted one is over and would pair with: its window, where
  /// it is drawn, and whether the lifted app would take its left half.
  final _pairTarget =
      ValueNotifier<({DenialWindow window, Rect rect, bool onLeft})?>(null);

  /// The card a long press lifted, drawn over the others until let go.
  int? _lifted;

  /// The apps drawn, back to front.
  List<int> _drawn = const <int>[];
  bool _presenting = false;
  bool _recentsFullyOpen = false;

  @override
  void initState() {
    super.initState();
    _indexWindows();
    _recentsFullyOpen = _computeRecentsFullyOpen();
    widget.deck.addListener(_update);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGeometry();
  }

  void _syncGeometry() {
    final theme = context.shellTheme;
    final geometry = DeckGeometry(
      size: MediaQuery.sizeOf(context),
      padding: MediaQuery.paddingOf(context),
      windowRadius: theme.windowCardRadius,
      switchRadius: theme.scaledWindowRadius(18),
      ltr: Directionality.of(context) == TextDirection.ltr,
      homeIconSize: widget.homeIconSize,
    );
    if (geometry != widget.deck.geometry) {
      widget.deck.geometry = geometry;
      WidgetsBinding.instance.addPostFrameCallback((_) => _update());
    }
  }

  @override
  void didUpdateWidget(covariant AppDeckLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.deck != oldWidget.deck) {
      oldWidget.deck.removeListener(_update);
      widget.deck.addListener(_update);
    }
    if (widget.homeIconSize != oldWidget.homeIconSize) _syncGeometry();
    if (!identical(widget.windows, oldWidget.windows)) _indexWindows();
    // Recents opened again, even over cards still leaving: what is left in
    // it can be closed again.
    if (widget.recents && !oldWidget.recents) _closingAll = false;
    final fullyOpen = _computeRecentsFullyOpen();
    if (fullyOpen != _recentsFullyOpen) {
      _recentsFullyOpen = fullyOpen;
    }
  }

  @override
  void dispose() {
    widget.deck.removeListener(_update);
    for (final pose in _poses.values) {
      pose.dispose();
    }
    _open.dispose();
    _pairTarget.dispose();
    super.dispose();
  }

  Offset _local(Offset global) {
    final box = context.findRenderObject();
    return box is RenderBox && box.hasSize ? box.globalToLocal(global) : global;
  }

  /// The card under [position] other than lifted [window]'s, the newest
  /// drawn first, with where it is drawn.
  ({DenialWindow window, Rect rect})? _cardAt(
    DenialWindow window,
    Offset position,
  ) {
    for (final id in _drawn.reversed) {
      final rect = _poses[id]?.value.rect;
      final card = _windows[id];
      if (id != window.objectId &&
          card != null &&
          rect != null &&
          rect.contains(position)) {
        return (window: card, rect: rect);
      }
    }
    return null;
  }

  /// The card under [position] that lifted [window] would pair with, and
  /// the half it is over; none over no card, over its own, or over one it
  /// cannot pair with.
  ({DenialWindow window, Rect rect, bool onLeft})? _pairTargetAt(
    DenialWindow window,
    Offset position,
  ) {
    final card = _cardAt(window, position);
    if (card == null || !(widget.canPair?.call(window, card.window) ?? false)) {
      return null;
    }
    return (
      window: card.window,
      rect: card.rect,
      onLeft: position.dx < card.rect.center.dx,
    );
  }

  /// A card was lifted (`started`) or its finger moved, or it was let go
  /// elsewhere (null).
  void _liftMoved(DenialWindow window, Offset? global, {bool started = false}) {
    if (started) {
      widget.onLift?.call();
      setState(() => _lifted = window.objectId);
    } else if (global == null) {
      setState(() => _lifted = null);
    }
    _pairTarget.value = global == null
        ? null
        : _pairTargetAt(window, _local(global));
  }

  void _liftDropped(DenialWindow window, Offset global) {
    setState(() => _lifted = null);
    _pairTarget.value = null;
    // Recents left under the finger: nothing pairs or parts behind it.
    if (!widget.recents) return;
    final position = _local(global);
    final target = _pairTargetAt(window, position);
    if (target != null) {
      widget.onPair?.call(window, target.window, onLeft: target.onLeft);
      return;
    }
    // A pair dropped clear of every card, its own too, comes apart.
    final own = _poses[window.objectId]?.value.rect;
    if (window.splitViewPartnerObjectId != null &&
        own != null &&
        !own.contains(position) &&
        _cardAt(window, position) == null) {
      widget.onUnpair?.call(window);
    }
  }

  void _indexWindows() {
    _windows = {for (final window in widget.windows) window.objectId: window};
    final byApp = <String, List<int>>{};
    final appWindows = <int, List<int>>{};
    for (final window in widget.windows) {
      final over = widget.windowsOver[window.objectId] ?? const [];
      final app = over.any((other) => other.inSplitView)
          ? ''
          : launcherAppIdentity(window.appId);
      if (app.isEmpty) {
        appWindows[window.objectId] = [window.objectId];
        continue;
      }
      final windows = byApp[app] ??= <int>[];
      windows.add(window.objectId);
      appWindows[window.objectId] = windows;
    }
    _appWindows = appWindows;
    _closing = {
      for (final id in _closing)
        if (_windows.containsKey(id)) id,
    };
    _poses.removeWhere((id, pose) {
      if (_windows.containsKey(id)) return false;
      WidgetsBinding.instance.addPostFrameCallback((_) => pose.dispose());
      return true;
    });
  }

  bool _computeRecentsFullyOpen() {
    final deck = widget.deck;
    return widget.recents &&
        !deck.geometry.isEmpty &&
        !deck.open.moving &&
        !deck.open.held &&
        !deck.homeward.moving &&
        !deck.homeward.held &&
        deck.shown >= 0.999;
  }

  /// Poses every app from the deck's values, and draws those on screen
  /// newer in front of older, in the same order however the row moves.
  void _update() {
    if (!mounted) return;
    final deck = widget.deck;
    final shown = deck.shown;
    _open.value = shown;
    widget.onProgressChanged?.call(shown);
    final presenting = deck.presenting.value;
    final fullyOpen = _computeRecentsFullyOpen();
    final geometry = deck.geometry;
    final ids = <int>[];
    if (presenting && !geometry.isEmpty) {
      final screen = geometry.screen;
      // A card thrown away is drawn over the row that closes under it.
      for (final id in [...deck.order, ...deck.leaving]) {
        if (id == deck.hidden || !_windows.containsKey(id)) continue;
        final pose = deck.poseOf(id);
        (_poses[id] ??= ValueNotifier(pose)).value = pose;
        if (pose.rect.overlaps(screen)) ids.add(id);
      }
    }
    if (presenting != _presenting) {
      widget.onPresentationChanged(presenting);
    }
    if (presenting != _presenting ||
        fullyOpen != _recentsFullyOpen ||
        !listEquals(ids, _drawn)) {
      setState(() {
        _presenting = presenting;
        _recentsFullyOpen = fullyOpen;
        _drawn = ids;
        if (!presenting) _closingAll = false;
      });
    }
  }

  /// «Close all»: every card in recents leaves as a flung card does, each
  /// app closing as its card goes, just as a swipe closes it. Recents goes
  /// home at once: the cards have left the row where they were drawn, so
  /// they fly straight out over home as it comes.
  void _closeAll() {
    final deck = widget.deck;
    if (_closingAll || !widget.recents || deck.length == 0) return;
    _sendAway(deck.order);
    setState(() => _closingAll = true);
    widget.onCloseRecents();
  }

  /// The close-all of [window]'s card: every card of its app leaves, as a
  /// flung card does.
  void _closeApp(DenialWindow window) =>
      _sendAway(_appWindows[window.objectId] ?? [window.objectId]);

  /// The cards of [ids] leave the row now, each where it is drawn, and fly
  /// out as flung cards; cards off screen have nothing to show and are gone
  /// at once.
  void _sendAway(Iterable<int> ids) {
    final drawn = _drawn.toSet();
    final cards = [
      for (final id in [...ids]) ?_windows[id],
    ];
    for (final card in cards) {
      widget.onLeaveWindow(card);
    }
    final animated = <int>{};
    for (final card in cards) {
      if (drawn.contains(card.objectId)) {
        animated.add(card.objectId);
      } else {
        widget.onDismissWindow(card);
      }
    }
    if (animated.isNotEmpty) {
      setState(() => _closing = {..._closing, ...animated});
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_presenting) return const SizedBox.shrink();
    final deck = widget.deck;
    final geometry = deck.geometry;
    final interactive = widget.recents;
    return Positioned.fill(
      child: IgnorePointer(
        ignoring: !interactive,
        child: ValueListenableBuilder<FrostedBackdrop?>(
          valueListenable:
              widget.backdrop ??
              const AlwaysStoppedAnimation<FrostedBackdrop?>(null),
          builder: (context, backdrop, stack) => WindowBackdropCache(
            backdrop: backdrop,
            motion: deck,
            overlayColor: OverviewScrim.colorOf(context),
            overlayOpacity: _open,
            child: stack!,
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              OverviewScrim(
                opacity: _openAnimation,
                onTap: widget.onCloseRecents,
              ),
              // Not while the last cards leave: recents goes home then.
              if (deck.length == 0 &&
                  deck.leaving.isEmpty &&
                  widget.recents &&
                  !_closingAll)
                EmptyOverviewState(progress: _openAnimation),
              if (widget.showSystemStats && !geometry.isEmpty)
                _RecentsStatsDockSlot(
                  geometry: geometry,
                  fullyOpen: _recentsFullyOpen,
                  occluded: widget.statsOccluded,
                  hasCloseAll: deck.length > 0 || _closingAll,
                ),
              if ((deck.length > 0 || _closingAll) && !geometry.isEmpty)
                Positioned(
                  left: 0,
                  right: 0,
                  top: recentsCloseAllTop(geometry),
                  height: RecentsCloseAllButton.height,
                  child: IgnorePointer(
                    ignoring: _closingAll,
                    child: Center(
                      child: RecentsCloseAllButton(
                        opacity: _labelOpacity,
                        onTap: _closeAll,
                      ),
                    ),
                  ),
                ),
              for (final id in [
                for (final id in _drawn)
                  if (id != _lifted) id,
                if (_drawn.contains(_lifted)) ?_lifted,
              ])
                if ((_windows[id], _poses[id]) case (
                  final window?,
                  final pose?,
                ))
                  _DeckCard(
                    key: ValueKey<int>(id),
                    window: window,
                    over: widget.windowsOver[id] ?? const <DenialWindow>[],
                    pose: pose,
                    labelWidth: geometry.cardSize(deck.length).width,
                    labelOpacity: _labelOpacity,
                    appWindowCount: _appWindows[id]?.length ?? 1,
                    closing: _closing.contains(id),
                    onLiftMove: widget.onPair == null ? null : _liftMoved,
                    onLiftDrop: _liftDropped,
                    onOpen: widget.onOpenWindow,
                    onLeaving: widget.onLeaveWindow,
                    onDismissed: widget.onDismissWindow,
                    onCloseApp: _closeApp,
                    onUnpair: widget.onUnpair,
                    onMoveToDesk: widget.onMoveWindowToDesk,
                  ),
              // Over the cards, the lifted one too: where it would land.
              Positioned.fill(
                child: IgnorePointer(
                  child: ValueListenableBuilder(
                    valueListenable: _pairTarget,
                    builder: (context, target, _) => target == null
                        ? const SizedBox.shrink()
                        : _PairTarget(
                            target: target.window,
                            rect: target.rect,
                            onLeft: target.onLeft,
                            radius: geometry.windowRadius,
                          ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One app as the deck poses it. In recents it is a card: a tap opens it,
/// and a swipe up throws it away.
class _DeckCard extends StatefulWidget {
  const _DeckCard({
    super.key,
    required this.window,
    required this.over,
    required this.pose,
    required this.labelWidth,
    required this.labelOpacity,
    this.appWindowCount = 1,
    this.closing = false,
    this.onLiftMove,
    this.onLiftDrop,
    required this.onOpen,
    required this.onLeaving,
    required this.onDismissed,
    this.onCloseApp,
    this.onUnpair,
    this.onMoveToDesk,
  });

  final DenialWindow window;

  /// Windows opened over the app, such as its dialog, drawn over it.
  final List<DenialWindow> over;
  final ValueListenable<WindowPose> pose;
  final double labelWidth;

  /// The app's icon and name above the card; none without it.
  final Animation<double>? labelOpacity;

  /// How many windows of the card's app Recents shows. With more than one,
  /// the label names the window and offers to close them all.
  final int appWindowCount;

  /// A close-all of the app sends the card away.
  final bool closing;

  /// A long press lifts the card (`started`), and it follows the finger,
  /// which this hears of (null once it is let go elsewhere); none when
  /// cards cannot pair.
  final void Function(DenialWindow window, Offset? global, {bool started})?
  onLiftMove;

  /// The lifted card was let go at this global position.
  final void Function(DenialWindow window, Offset global)? onLiftDrop;
  final ValueChanged<DenialWindow> onOpen;

  /// The card was thrown away: the row may close over it at once.
  final ValueChanged<DenialWindow> onLeaving;

  /// The thrown card has left the screen: its app closes.
  final ValueChanged<DenialWindow> onDismissed;

  /// Closes every window of the card's app.
  final ValueChanged<DenialWindow>? onCloseApp;

  /// Separates the two apps of a pair card.
  final ValueChanged<DenialWindow>? onUnpair;
  final ValueChanged<DenialWindow>? onMoveToDesk;

  @override
  State<_DeckCard> createState() => _DeckCardState();
}

class _DeckCardState extends State<_DeckCard>
    with SingleTickerProviderStateMixin {
  // Android 16 TaskViewDismissTouchController: half the off-screen travel,
  // 25dp undershoot, and BaseSwipeDetector's 1dp/ms release threshold.
  static const double _downwardRubberBandLimit = 25.0;
  static const double _dismissDistanceRatio = 0.5;
  static const double _dismissFlingVelocity = 1000.0;
  static const double _offscreenMargin = 16.0;

  /// How fast a close-all sends a card up, in logical pixels per second.
  static const double _closeAllVelocity = 2400.0;

  /// A card swiped away shrinks as it leaves.
  static const double _dismissShrink = 0.1;

  /// How far the card is thrown up, in logical pixels, negative upward.
  late final motor.SingleMotionController _throw;
  late final _CardPose _pose;
  double _drag = 0;

  /// The card lifted by a long press, and where its finger went.
  bool _lifted = false;
  double _exit = -double.maxFinite;
  bool _leaving = false;
  bool _dismissed = false;

  @override
  void initState() {
    super.initState();
    _throw = motor.SingleMotionController(
      motion: ShellSprings.cardReturn,
      vsync: this,
      initialValue: 0,
    )..addListener(_checkGone);
    _pose = _CardPose(widget.pose, _throw);
  }

  void _liftStart(LongPressStartDetails details) {
    final move = widget.onLiftMove;
    if (_leaving || move == null) return;
    _lifted = true;
    _pose.lift(Offset.zero);
    move(widget.window, details.globalPosition, started: true);
  }

  void _liftMove(LongPressMoveUpdateDetails details) {
    if (!_lifted) return;
    _pose.lift(details.offsetFromOrigin);
    widget.onLiftMove?.call(widget.window, details.globalPosition);
  }

  void _liftEnd(LongPressEndDetails details) {
    if (!_lifted) return;
    _lifted = false;
    _pose.lift(null);
    widget.onLiftDrop?.call(widget.window, details.globalPosition);
  }

  void _liftCancel() {
    if (!_lifted) return;
    _lifted = false;
    _pose.lift(null);
    widget.onLiftMove?.call(widget.window, null);
  }

  @override
  void didUpdateWidget(covariant _DeckCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pose != oldWidget.pose) _pose.base = widget.pose;
    if (widget.closing && !oldWidget.closing) {
      _pose.length = math.max(
        1.0,
        _pose.base.value.rect.bottom + _offscreenMargin,
      );
      // The layer took the card out of the row as it sent it away.
      _leave(-_closeAllVelocity, rowClosed: true);
    }
  }

  @override
  void dispose() {
    if (_leaving && !_dismissed) {
      // Taken off screen before it got out: the row has closed over it, so
      // its app still closes.
      final (close, window) = (widget.onDismissed, widget.window);
      WidgetsBinding.instance.addPostFrameCallback((_) => close(window));
    }
    _pose.dispose();
    _throw.dispose();
    super.dispose();
  }

  void _startDrag(DragStartDetails details) {
    if (_leaving) return;
    _throw.stop(canceled: true);
    _pose.length = math.max(
      1.0,
      _pose.base.value.rect.bottom + _offscreenMargin,
    );
    final value = _throw.value;
    final length = _pose.length;
    // Continue from where the card is, also inside its downward stretch.
    _drag = value <= 0
        ? value
        : length *
              (1 -
                  math.sqrt(
                    1 - (value / _downwardRubberBandLimit).clamp(0.0, 1.0),
                  ));
  }

  void _moveDrag(DragUpdateDetails details) {
    if (_leaving) return;
    _drag += details.delta.dy;
    final length = _pose.length;
    if (_drag <= 0) {
      _throw.value = _drag.clamp(-length, 0.0);
    } else {
      // Resistance unwinds smoothly when the finger reverses.
      final fraction = (_drag / length).clamp(0.0, 1.0);
      _throw.value =
          _downwardRubberBandLimit * Curves.decelerate.transform(fraction);
    }
  }

  void _endDrag(DragEndDetails details) {
    if (_leaving) return;
    final velocity = details.velocity.pixelsPerSecond.dy.clamp(-8000.0, 8000.0);
    final passed = _throw.value < -_pose.length * _dismissDistanceRatio;
    final flingUp = velocity < -_dismissFlingVelocity;
    final flingDown = velocity > _dismissFlingVelocity;
    // The release's direction comes before distance: thrown back down, a
    // card returns even past the threshold.
    if (flingUp || (passed && !flingDown)) {
      _leave(velocity);
    } else {
      _settleBack(velocity);
    }
  }

  /// The card leaves upward at [velocity], and its window closes once it
  /// is gone. The row closes over it at once, unless [rowClosed] already.
  void _leave(double velocity, {bool rowClosed = false}) {
    if (_leaving) return;
    _leaving = true;
    _exit = -_pose.length;
    _throw
      ..motion = ShellSprings.cardDismiss
      ..animateTo(_exit, withVelocity: velocity);
    if (!rowClosed) widget.onLeaving(widget.window);
  }

  void _settleBack([double velocity = 0]) {
    if (_leaving) return;
    _throw
      ..motion = ShellSprings.cardReturn
      ..animateTo(0, withVelocity: velocity);
  }

  /// The app closes as soon as its card has left the screen; the spring's
  /// tail past that would only delay it.
  void _checkGone() {
    if (!_leaving || _dismissed || _throw.value > _exit + _offscreenMargin) {
      return;
    }
    _dismissed = true;
    final window = widget.window;
    // Present this last frame before releasing the app's surface.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _throw.stop(canceled: true);
      widget.onDismissed(window);
    });
  }

  /// The Split View partner riding on this card, if any.
  DenialWindow? get _splitPartner {
    final partner = widget.window.splitViewPartnerObjectId;
    if (partner == null) return null;
    for (final window in widget.over) {
      if (window.objectId == partner) return window;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final labelOpacity = widget.labelOpacity;
    final onMoveToDesk = widget.onMoveToDesk;
    final onCloseApp = widget.appWindowCount > 1 ? widget.onCloseApp : null;
    final onUnpair = _splitPartner == null ? null : widget.onUnpair;
    final buttons = [
      if (labelOpacity != null) ...[
        if (onUnpair != null)
          _RoundButton(
            opacity: labelOpacity,
            icon: Icons.link_off_rounded,
            label: context.l10n.recentsUnpair,
            onTap: () {
              if (!_leaving) onUnpair(widget.window);
            },
          ),
        if (onCloseApp != null)
          _CloseAppButton(
            opacity: labelOpacity,
            window: widget.window,
            count: widget.appWindowCount,
            onTap: () {
              if (!_leaving) onCloseApp(widget.window);
            },
          ),
        if (onMoveToDesk != null)
          _RoundButton(
            opacity: labelOpacity,
            icon: Icons.desktop_windows_rounded,
            label: context.l10n.moveToMonitor,
            onTap: () {
              if (!_leaving) onMoveToDesk(widget.window);
            },
          ),
      ],
    ];
    final buttonsWidth =
        (onUnpair == null ? 0.0 : _RoundButton.size) +
        (onCloseApp == null ? 0.0 : _CloseAppButton.width) +
        (onMoveToDesk == null ? 0.0 : _RoundButton.size) +
        (buttons.length - 1) * OverviewCardLabel.gap;
    return Stack(
      fit: StackFit.expand,
      children: [
        IgnorePointer(
          child: WindowBackdropMotion(
            motion: _pose,
            child: PosedWindow(
              pose: _pose,
              child: widget.over.isEmpty
                  ? WindowSurface(
                      window: widget.window,
                      contentPadding: const EdgeInsets.only(
                        top: ReferenceShellMetrics.statusBarHeight,
                      ),
                    )
                  : CardWindows(windows: [widget.window, ...widget.over]),
            ),
          ),
        ),
        if (labelOpacity != null)
          Positioned(
            left: 0,
            top: 0,
            width: widget.labelWidth,
            height: OverviewCardLabel.height,
            child: IgnorePointer(
              child: CompositedTranslation(
                translation: _pose.label,
                devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
                child: OverviewCardLabel(
                  window: widget.window,
                  partner: _splitPartner,
                  showsTitle: widget.appWindowCount > 1,
                  trailingSpace: buttons.isEmpty
                      ? 0
                      : buttonsWidth + OverviewCardLabel.gap,
                  opacity: labelOpacity,
                ),
              ),
            ),
          ),
        _PoseHitRegion(
          pose: _pose,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              if (!_leaving) widget.onOpen(widget.window);
            },
            onVerticalDragStart: _startDrag,
            onVerticalDragUpdate: _moveDrag,
            onVerticalDragEnd: _endDrag,
            onVerticalDragCancel: _settleBack,
            onLongPressStart: widget.onLiftMove == null ? null : _liftStart,
            onLongPressMoveUpdate: widget.onLiftMove == null ? null : _liftMove,
            onLongPressEnd: widget.onLiftMove == null ? null : _liftEnd,
            onLongPressCancel: widget.onLiftMove == null ? null : _liftCancel,
          ),
        ),
        if (buttons.isNotEmpty)
          // The translation spans the deck, so a tap on a button is tested
          // where the label is drawn, not at the label's untranslated slot.
          Positioned.fill(
            child: CompositedTranslation(
              translation: _pose.label,
              devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
              child: Stack(
                children: [
                  Positioned(
                    left: 0,
                    top: 0,
                    width: widget.labelWidth,
                    height: OverviewCardLabel.height,
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final (index, button) in buttons.indexed) ...[
                            if (index > 0)
                              const SizedBox(width: OverviewCardLabel.gap),
                            button,
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// The deck's pose of a card, thrown up and shrinking as it leaves.
class _CardPose extends ChangeNotifier implements ValueListenable<WindowPose> {
  _CardPose(this._base, this._throw) {
    _base.addListener(_changed);
    _throw.addListener(_changed);
    _changed();
  }

  ValueListenable<WindowPose> _base;
  final Animation<double> _throw;

  /// How far the card travels to leave the screen.
  double length = 1;

  /// Where a card lifted by a long press was moved; null when it rests.
  Offset? _lift;

  /// A lifted card shrinks this much.
  static const double _liftScale = 0.9;

  void lift(Offset? offset) {
    if (offset == _lift) return;
    _lift = offset;
    _changed();
  }

  /// Where the card's label goes: above its top edge.
  final label = ValueNotifier(Offset.zero);

  ValueListenable<WindowPose> get base => _base;
  set base(ValueListenable<WindowPose> value) {
    if (identical(value, _base)) return;
    _base.removeListener(_changed);
    _base = value..addListener(_changed);
    _changed();
  }

  @override
  WindowPose get value {
    final lifted = _liftedPose;
    if (lifted != null) return lifted;
    final pose = _base.value;
    final dy = _throw.value;
    if (dy == 0) return pose;
    final shrink =
        1 - _DeckCardState._dismissShrink * (-dy / length).clamp(0.0, 1.0);
    final rect = pose.rect;
    return WindowPose(
      Rect.fromCenter(
        center: rect.center.translate(0, dy),
        width: rect.width * shrink,
        height: rect.height * shrink,
      ),
      pose.radius * shrink,
      opacity: pose.opacity,
    );
  }

  WindowPose? get _liftedPose {
    final lift = _lift;
    if (lift == null) return null;
    final pose = _base.value;
    final rect = pose.rect;
    return WindowPose(
      Rect.fromCenter(
        center: rect.center + lift,
        width: rect.width * _liftScale,
        height: rect.height * _liftScale,
      ),
      pose.radius * _liftScale,
      opacity: pose.opacity,
    );
  }

  void _changed() {
    final rect = value.rect;
    label.value = Offset(
      rect.left,
      rect.top - OverviewCardLabel.gap - OverviewCardLabel.height,
    );
    notifyListeners();
  }

  @override
  void dispose() {
    _base.removeListener(_changed);
    _throw.removeListener(_changed);
    label.dispose();
    super.dispose();
  }
}

/// Takes touches only inside its [pose], in the screen's coordinates.
class _PoseHitRegion extends SingleChildRenderObjectWidget {
  const _PoseHitRegion({required this.pose, super.child});

  final ValueListenable<WindowPose> pose;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderPoseHitRegion(pose);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderPoseHitRegion).pose = pose;
  }
}

class _RenderPoseHitRegion extends RenderProxyBox {
  _RenderPoseHitRegion(this.pose);

  ValueListenable<WindowPose> pose;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final current = pose.value;
    if (current.opacity <= 0 ||
        !RRect.fromRectAndRadius(
          current.rect,
          Radius.circular(current.radius),
        ).contains(position)) {
      return false;
    }
    return super.hitTest(result, position: position);
  }
}

/// Where a lifted card would land on [target]'s card at [rect]: the half it
/// would take lights up, and the card says whom it would share the screen
/// with. Drawn over the cards, the lifted one too.
class _PairTarget extends ConsumerWidget {
  const _PairTarget({
    required this.target,
    required this.rect,
    required this.onLeft,
    required this.radius,
  });

  final DenialWindow target;
  final Rect rect;
  final bool onLeft;
  final double radius;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final application = ref.watch(windowApplicationProvider(target.appId));
    final name = application.name ?? localizedWindowTitle(context, target);
    final half = Rect.fromLTWH(
      onLeft ? rect.left : rect.center.dx,
      rect.top,
      rect.width / 2,
      rect.height,
    );
    return Stack(
      children: [
        Positioned.fromRect(
          rect: rect,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(radius),
              border: Border.all(color: const Color(0xccffffff), width: 3),
            ),
          ),
        ),
        Positioned.fromRect(
          rect: half,
          child: Container(
            decoration: BoxDecoration(
              color: const Color(0x59ffffff),
              borderRadius: BorderRadius.horizontal(
                left: onLeft ? Radius.circular(radius) : Radius.zero,
                right: onLeft ? Radius.zero : Radius.circular(radius),
              ),
            ),
            alignment: Alignment.center,
            padding: const EdgeInsets.all(12),
            child: Text(
              context.l10n.recentsSplitWith(name),
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Color(0xfff7f7f8),
                fontSize: 17,
                fontWeight: FontWeight.w600,
                letterSpacing: 0,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Closes every window of a card's app: a × and how many.
class _CloseAppButton extends ConsumerWidget {
  const _CloseAppButton({
    required this.opacity,
    required this.window,
    required this.count,
    required this.onTap,
  });

  static const double width = 72;
  static const double height = 44;

  final Animation<double> opacity;
  final DenialWindow window;
  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final application = ref.watch(windowApplicationProvider(window.appId));
    final app = application.name ?? localizedWindowTitle(context, window);
    return _LabelButton(
      opacity: opacity,
      size: const Size(width, height),
      label: context.l10n.recentsCloseAppWindows(app, count),
      onTap: onTap,
      builder: (ink) => Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.close_rounded, size: 20, color: ink),
          const SizedBox(width: 4),
          Text(
            '$count',
            style: TextStyle(
              color: ink,
              fontSize: 15,
              fontWeight: FontWeight.w600,
              letterSpacing: 0,
              decoration: TextDecoration.none,
            ),
          ),
        ],
      ),
    );
  }
}

/// Where «Close all» sits in recents, its top edge in the layer's
/// coordinates: in the middle of the free band under the cards, and always
/// clear of the bottom gesture's area, so a tap on it is never taken for
/// the home swipe and a swipe never lands on it.
@visibleForTesting
double recentsCloseAllTop(DeckGeometry geometry) {
  const height = RecentsCloseAllButton.height;
  const clearance = RecentsCloseAllButton.gestureClearance;
  final gesture = ReferenceShellMetrics.gestureRect(geometry.size).top;
  final lowest = gesture - clearance - height;
  final centred = (geometry.grid.bottom + gesture - clearance - height) / 2;
  return math.max(0.0, math.min(centred, lowest));
}

/// «Close all» at the bottom of recents: closes every app in it, as the
/// app switchers of Android and iPadOS offer. A pill sized for a finger,
/// dimmed while pressed.
@visibleForTesting
class RecentsCloseAllButton extends StatefulWidget {
  const RecentsCloseAllButton({
    super.key,
    required this.opacity,
    required this.onTap,
  });

  /// 48 logical pixels, about 10 mm on the tablet's panel at the shell's
  /// scale of 2.5: Material's touch target, above Apple's 44 points.
  static const double height = 48;
  static const double minWidth = 136;

  /// The least gap between the button and the bottom gesture's area.
  static const double gestureClearance = 16;

  /// Fades the colours and the glass themselves, so recents opens without an
  /// opacity layer over the pill.
  final Animation<double> opacity;
  final VoidCallback onTap;

  @override
  State<RecentsCloseAllButton> createState() => _RecentsCloseAllButtonState();
}

class _RecentsCloseAllButtonState extends State<RecentsCloseAllButton> {
  bool _pressed = false;

  void _press(bool pressed) {
    if (_pressed != pressed) setState(() => _pressed = pressed);
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShellTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final ink = dark ? const Color(0xFFF5F5F7) : const Color(0xFF1C1C1E);
    final label = context.l10n.recentsCloseAll;
    const radius = BorderRadius.all(
      Radius.circular(RecentsCloseAllButton.height / 2),
    );
    // Glass, as the shell's other panels over the wallpaper: a slice of the
    // shared frost under a lighter tint, no blur pass of its own.
    final glass = theme.effectivePanelOpacity < 1.0
        ? WindowBackdropCache.maybeOf(context)
        : null;
    final tint = switch ((dark, glass != null)) {
      (true, true) => const Color(0x40000000),
      (true, false) => const Color(0x73000000),
      (false, true) => const Color(0x59FFFFFF),
      (false, false) => const Color(0x8CFFFFFF),
    };
    final pill = AnimatedBuilder(
      animation: widget.opacity,
      builder: (context, _) {
        Color faded(Color color) =>
            color.withValues(alpha: color.a * widget.opacity.value);
        return Container(
          height: RecentsCloseAllButton.height,
          constraints: const BoxConstraints(
            minWidth: RecentsCloseAllButton.minWidth,
          ),
          padding: const EdgeInsets.symmetric(horizontal: 28),
          // Sized by its label: an alignment here would stretch the pill across
          // the free width the layer gives it.
          decoration: BoxDecoration(
            borderRadius: radius,
            color: faded(tint),
            border: Border.all(
              color: faded(
                dark ? const Color(0x24FFFFFF) : const Color(0x1F000000),
              ),
            ),
          ),
          child: Center(
            widthFactor: 1,
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                color: faded(ink),
                fontSize: 17,
                fontWeight: FontWeight.w600,
                letterSpacing: 0,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        );
      },
    );
    return RepaintBoundary(
      child: Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => _press(true),
          onTapCancel: () => _press(false),
          onTapUp: (_) => _press(false),
          onTap: widget.onTap,
          child: AnimatedOpacity(
            opacity: _pressed ? 0.6 : 1,
            duration: const Duration(milliseconds: 90),
            child: glass == null
                ? pill
                : Stack(
                    children: [
                      Positioned.fill(
                        child: WindowBackdropSlice(
                          cache: glass,
                          borderRadius: radius,
                          glass: theme.windowGlassShading,
                          opacity: widget.opacity,
                          fadeOverlay: true,
                        ),
                      ),
                      pill,
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

/// Places [RecentsStatsPanel] in the open band below the recents preview card,
/// or in the top margin above the grid when «Close all» occupies the bottom band.
class _RecentsStatsDockSlot extends StatelessWidget {
  const _RecentsStatsDockSlot({
    required this.geometry,
    required this.fullyOpen,
    required this.occluded,
    this.hasCloseAll = false,
  });

  final DeckGeometry geometry;
  final bool fullyOpen;
  final ValueListenable<bool>? occluded;
  final bool hasCloseAll;

  @override
  Widget build(BuildContext context) {
    final landscape = geometry.size.width > geometry.size.height;
    final double top;
    final double? bottom;
    final double availableHeight;
    if (hasCloseAll) {
      top = geometry.padding.top + 4.0;
      availableHeight = math.max(0.0, geometry.grid.top - top - 4.0);
      bottom = null;
    } else {
      top = geometry.grid.bottom + (landscape ? 6.0 : 8.0);
      final bottomInset = math.max(
        geometry.padding.bottom,
        landscape ? 18.0 : 24.0,
      );
      availableHeight = math.max(0.0, geometry.size.height - top - bottomInset);
      bottom = bottomInset;
    }
    return Positioned(
      left: 0,
      right: 0,
      top: top,
      bottom: bottom,
      height: bottom == null ? availableHeight : null,
      child: ValueListenableBuilder<bool>(
        valueListenable: occluded ?? const AlwaysStoppedAnimation<bool>(false),
        builder: (context, hiddenByShade, _) => RecentsStatsPanel(
          active: fullyOpen && !hiddenByShade,
          availableWidth: geometry.size.width,
          availableHeight: availableHeight,
        ),
      ),
    );
  }
}

/// A round button beside a card's label: [icon], named [label] for
/// assistive technology.
class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.opacity,
    required this.icon,
    required this.label,
    required this.onTap,
  });

  static const double size = 40;

  final Animation<double> opacity;
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => _LabelButton(
    opacity: opacity,
    size: const Size.square(size),
    label: label,
    onTap: onTap,
    builder: (ink) => Icon(icon, size: 20, color: ink),
  );
}

/// The pill under a button beside a card's label. Its colors carry
/// [opacity], so recents fades it without a layer; clear, it takes no tap.
class _LabelButton extends StatelessWidget {
  const _LabelButton({
    required this.opacity,
    required this.size,
    required this.label,
    required this.onTap,
    required this.builder,
  });

  final Animation<double> opacity;
  final Size size;
  final String label;
  final VoidCallback onTap;

  /// The button's content, painted with `ink`.
  final Widget Function(Color ink) builder;

  @override
  Widget build(BuildContext context) {
    final dark = ShellTheme.of(context).brightness == Brightness.dark;
    final ink = dark ? const Color(0xFFF5F5F7) : const Color(0xFF1C1C1E);
    final fill = dark ? const Color(0x73000000) : const Color(0x8CFFFFFF);
    final border = dark ? const Color(0x24FFFFFF) : const Color(0x1F000000);
    return AnimatedBuilder(
      animation: opacity,
      builder: (context, _) {
        final alpha = opacity.value.clamp(0.0, 1.0);
        if (alpha <= 0.0) {
          return IgnorePointer(child: SizedBox.fromSize(size: size));
        }
        return Semantics(
          button: true,
          label: label,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Container(
              width: size.width,
              height: size.height,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(size.height / 2),
                color: fill.withValues(alpha: fill.a * alpha),
                border: Border.all(
                  color: border.withValues(alpha: border.a * alpha),
                ),
              ),
              child: builder(ink.withValues(alpha: ink.a * alpha)),
            ),
          ),
        );
      },
    );
  }
}
