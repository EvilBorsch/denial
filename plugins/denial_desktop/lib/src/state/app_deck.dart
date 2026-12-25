import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/foundation.dart';
import 'package:flutter/physics.dart' show Simulation;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart'
    show BoxConstraints, EdgeInsets, Offset, Rect, Size;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:motor/motor.dart' as motor;

import 'package:denial_flutter_sdk/rendering.dart' show WindowPose;

import '../launcher/home_grid_geometry.dart' show HomeTileMetrics;
import '../widgets/overview/overview_geometry.dart';
import '../widgets/overview/overview_card_label.dart' show OverviewCardLabel;
import 'app_presence_motion.dart';
import 'reference_shell_metrics.dart';

final appDeckProvider = Provider<AppDeck>((ref) {
  final deck = AppDeck();
  ref.onDispose(deck.dispose);
  return deck;
});

/// An app leaving the deck for its home icon: where it is drawn, how fast
/// that rectangle moves, as centre x and y, width and height per second,
/// and whether the app closes once it has landed.
typedef DeckFlight = ({
  int objectId,
  Rect rect,
  List<double> velocity,
  bool closes,
});

/// The open apps on screen, side by side in one row, from the moment the
/// bottom gesture or recents moves them until they rest again. Launcher3
/// calls this the recents animation: switching apps, lifting one into
/// recents, scrolling recents and opening a card are all this one motion.
///
/// Four values place every app, each on a spring that keeps its velocity:
///  * [open]: 0 the apps fill the screen, 1 they are recents cards;
///  * [row]: where the screen is along the row, in apps, 0 the oldest. One
///    past the newest app is home, when the motion began on home;
///  * [homeward]: how far recents has slid out sideways, toward home or in
///    from it, in screen widths. Its cards keep their size as they slide;
///  * [attached]: the other apps beside the one in the middle. An app lifted
///    toward home goes alone, and the others join it once recents arms, as
///    Launcher3 attaches recents to the app window.
///
/// [DeckGeometry.pose] turns them into each app's rectangle, and nothing else
/// moves an app while the deck presents. A finger holds a value where it is
/// and a release sends it on at the finger's speed, so any gesture takes
/// over from any other in mid-motion. The row keeps its order while the deck
/// presents: apps that close leave a gap the others close, apps that open
/// join at the end.
class AppDeck extends ChangeNotifier {
  AppDeck() {
    _ticker = Ticker(_tick, debugLabel: 'app deck');
  }

  late final Ticker _ticker;
  late final open = DeckAxis._(this, 0);
  late final row = DeckAxis._(this, 0);
  late final homeward = DeckAxis._(this, 0);
  late final attached = DeckAxis._(this, 1);

  /// How many apps the recents grid is laid out for: the number in the row,
  /// moving to it as apps leave or join, so the grid re-forms in motion
  /// rather than at once.
  late final gridCount = DeckAxis._(this, 0);

  List<DeckAxis> get _axes => [
    open,
    row,
    homeward,
    attached,
    gridCount,
    ..._slots.values,
  ];

  List<int> _order = const <int>[];
  final _slots = <int, DeckAxis>{};

  /// Where the apps are drawn, published by the layer that draws them.
  DeckGeometry geometry = DeckGeometry.empty;

  /// The deck is on screen: something moves or is held, or recents is open.
  /// At rest with an app filling the screen, the app's own stage shows it.
  ValueListenable<bool> get presenting => _presenting;
  final _presenting = ValueNotifier(false);

  /// Home is on screen beside the apps: the row is moving between home and
  /// the newest app.
  ValueListenable<bool> get showsHome => _showsHome;
  final _showsHome = ValueNotifier(false);

  /// Home is in the row, one past the newest app: the motion began on home.
  bool homeInRow = false;

  /// The app flying home, until its flight lands or is recalled. The
  /// flight can outlast the deck's own motion.
  int? get flying => _flying;
  int? _flying;

  /// The app the deck does not draw: it flew home. The deck draws it again
  /// once it rests, or when the flight is recalled.
  int? get hidden => _hidden;
  int? _hidden;
  ({int objectId, double openRate, bool closes})? _pendingFlight;

  /// Tells the flight of [recalled] to end where it is: a gesture took the
  /// deck back from home before the app reached its icon.
  Listenable get recall => _recall;
  final _recall = _Recall();
  int? get recalled => _recall.objectId;

  /// Recents sliding out to home when something else took the deck: its cards
  /// are gone, and its slide runs out for [leavingPresence] alone.
  late final _leftHomeward = DeckAxis._(this, 1);
  double _leftOpen = 0;

  double? _lastTick;
  double _frameInterval = 1 / 120;

  /// Apps from oldest to newest, left to right.
  List<int> get order => _order;
  int get length => _order.length;
  int? indexOf(int? objectId) {
    if (objectId == null) return null;
    final index = _order.indexOf(objectId);
    return index < 0 ? null : index;
  }

  /// The apps thrown out of recents whose cards are still on their way
  /// out, each where it was drawn when it left. The row has closed over
  /// them; the deck draws them there whatever the row and recents do
  /// meanwhile, so a card goes straight out even as recents leaves for home
  /// behind it, and it presents until they are gone.
  Iterable<int> get leaving => _leaving.keys;
  final Map<int, WindowPose> _leaving = {};

  /// Where [objectId] sits along the row. It differs from its index only
  /// while the row closes a gap.
  double slotOf(int objectId) =>
      _slots[objectId]?.value ?? (indexOf(objectId) ?? 0).toDouble();

  bool get _moving => _axes.any((axis) => axis.moving);

  bool get _held => open.held || row.held;

  /// Lays the apps out at rest: [order] from oldest to newest, the screen at
  /// [rowAt], nothing open. Nothing moves on screen; the deck presents
  /// nothing at rest.
  void arrange(List<int> order, {required double rowAt}) {
    if (_moving || _held || open.value != 0 || _leaving.isNotEmpty) return;
    if (_flying case final id? when !order.contains(id)) _flying = null;
    _hidden = null;
    final same =
        listEquals(order, _order) &&
        row.value == rowAt &&
        homeward.value == 0 &&
        attached.value == 1 &&
        gridCount.value == order.length &&
        homeInRow == (rowAt >= order.length);
    if (same) return;
    if (!listEquals(order, _order)) {
      _order = List.unmodifiable(order);
      for (final slot in _slots.values) {
        slot._stop();
      }
      _slots
        ..clear()
        ..addEntries([
          for (final (index, id) in order.indexed)
            MapEntry(id, DeckAxis._(this, index.toDouble())),
        ]);
    }
    row._set(rowAt);
    homeward._set(0);
    attached._set(1);
    gridCount._set(order.length.toDouble());
    homeInRow = rowAt >= order.length;
    _changed();
  }

  /// Changes the row while the deck presents, without moving anything on
  /// screen: the app nearest the screen's centre keeps its place, and the
  /// others close any gap toward it. New apps join at the end.
  void reorder(List<int> order, motor.Motion motion) {
    if (listEquals(order, _order)) return;
    final previous = _order;
    _order = List.unmodifiable(order);
    final kept = [
      for (final id in order)
        if (previous.contains(id)) id,
    ];
    var shift = 0.0;
    if (kept.isNotEmpty) {
      final anchor = kept.reduce(
        (a, b) => (slotOf(a) - row.value).abs() <= (slotOf(b) - row.value).abs()
            ? a
            : b,
      );
      shift = order.indexOf(anchor) - (_slots[anchor]?.target ?? 0);
    }
    row.shift(shift);
    final removed = previous.where((id) => !order.contains(id));
    for (final id in removed) {
      _slots.remove(id)?._stop();
      if (_flying == id) _flying = null;
      if (_hidden == id) _hidden = null;
    }
    for (final (index, id) in order.indexed) {
      final slot = _slots[id];
      if (slot == null) {
        _slots[id] = DeckAxis._(this, index.toDouble());
        continue;
      }
      slot.shift(shift);
      if (slot.target != index) slot.settle(index.toDouble(), motion);
    }
    gridCount.settle(order.length.toDouble(), motion);
    // The row comes to rest on an app, never on the gap a closed one left
    // at either end; home past the newest app counts only outside recents.
    final home = homeInRow && open.target == 0;
    final last = math.max(0, home ? order.length : order.length - 1);
    final onApp = row.target.clamp(0, last).toDouble();
    if (onApp != row.target && !row.held) row.settle(onApp, motion);
    _changed();
  }

  /// The card of [objectId] was thrown out of recents: the row closes its
  /// gap now, while the card, drawn where it was, goes on leaving. [left]
  /// ends it.
  void leave(int objectId, motor.Motion motion) {
    if (!_order.contains(objectId)) return;
    _leaving[objectId] = poseOf(objectId);
    reorder([
      for (final id in _order)
        if (id != objectId) id,
    ], motion);
  }

  /// The card of [objectId] is gone: the deck stops drawing it.
  void left(int objectId) {
    if (_leaving.remove(objectId) != null) _changed();
  }

  /// The app in front leaves for its home icon. [openRate] is how fast
  /// recents was opening as it left, in progress per second: the finger's
  /// speed when a swipe sends it. An app that [closes] does so once its
  /// flight has landed, not when a gesture takes it back.
  void sendHome(int objectId, {double openRate = 0, bool closes = false}) {
    if (indexOf(objectId) == null) return;
    _pendingFlight = (objectId: objectId, openRate: openRate, closes: closes);
  }

  /// The app [sendHome] named, as it is now, for the flight that takes it.
  /// The deck stops drawing it.
  DeckFlight? takeFlight() {
    final pending = _pendingFlight;
    _pendingFlight = null;
    if (pending == null || geometry.isEmpty) return null;
    final id = pending.objectId;
    final slot = slotOf(id);
    final openRate = pending.openRate.clamp(-5.0, 5.0);
    const step = 1 / 240;
    final now = poseOf(id).rect;
    final next = geometry
        .pose(
          slot,
          count: gridCount.value + gridCount.velocity * step,
          open: open.value + openRate * step,
          row: row.value + row.velocity * step,
          homeward: homeward.value + homeward.velocity * step,
          attached: attached.value + attached.velocity * step,
        )
        .rect;
    _flying = _hidden = id;
    _changed();
    return (
      objectId: id,
      rect: now,
      velocity: [
        (next.center.dx - now.center.dx) / step,
        (next.center.dy - now.center.dy) / step,
        (next.width - now.width) / step,
        (next.height - now.height) / step,
      ],
      closes: pending.closes,
    );
  }

  /// Where the deck draws [objectId] now.
  WindowPose poseOf(int objectId) =>
      _leaving[objectId] ??
      geometry.pose(
        slotOf(objectId),
        count: gridCount.value,
        open: open.value,
        row: row.value,
        homeward: homeward.value,
        attached: attached.value,
      );

  /// The flight home of [objectId] has reached its icon.
  void flightLanded(int objectId) {
    if (_flying != objectId) return;
    _flying = null;
    _changed();
  }

  /// Ends the flight home at once and draws its app again. The caller puts
  /// the deck where the app may show.
  void recallFlight() {
    final id = _flying;
    _flying = _hidden = null;
    if (id != null) _recall.call(id);
    _changed();
  }

  /// The motion is within a hair of rest with nothing open: nothing held
  /// and every value nearer its target than a pixel or two.
  bool get nearRest {
    if (_held || open.target != 0) return false;
    for (final axis in _axes) {
      if ((axis.value - axis.target).abs() > 0.005) return false;
    }
    return true;
  }

  /// Puts every value at its target at once, where it was about to rest.
  void finish() {
    if (homeward.moving && homeward.target == 1) {
      _leftHomeward._continue(homeward);
      _leftOpen = open.value;
    }
    for (final axis in _axes) {
      axis._set(axis.target);
    }
    _changed();
  }

  /// Stops everything where it is, as the lock screen does.
  void halt() {
    for (final axis in _axes) {
      axis._stop();
      axis.held = false;
    }
    open._set(0);
    homeward._set(0);
    _leftHomeward._set(1);
    _changed();
  }

  /// Recents waits beside home to slide in, its newest card nearest, held
  /// there until a finger or a spring moves it.
  void enterFromHome() {
    open._set(1);
    homeward._set(1);
    homeward.held = true;
    attached._set(1);
    row._set(math.max(0, length - 1).toDouble());
    _changed();
  }

  /// How much of recents shows, 0 to 1, for what fades in with it.
  double get shown =>
      open.value.clamp(0.0, 1.0) * (1 - homeward.value.clamp(0.0, 1.0));

  /// How present the app in the middle is over home, 0 to 1.
  double get presence {
    var homeShare = 0.0;
    if (homeInRow) {
      // Home is a place in the row only outside recents.
      homeShare =
          (row.value - (length - 1)).clamp(0.0, 1.0) *
          (1 - open.value.clamp(0.0, 1.0));
    }
    if (_hidden case final id?) {
      homeShare = math.max(homeShare, 1 - (row.value - slotOf(id)).abs());
    }
    return deckPresence(
      open: open.value,
      card: geometry.cardGrown,
      homeward: homeward.value,
      homeShare: homeShare,
    );
  }

  /// [presence] of recents sliding out to home under whatever took the deck.
  double get leavingPresence => deckPresence(
    open: _leftOpen,
    card: geometry.cardGrown,
    homeward: _leftHomeward.value,
    homeShare: 0,
  );

  void _start() {
    if (!_ticker.isActive) _ticker.start();
    _changed();
  }

  void _tick(Duration elapsed) {
    final now = elapsed.inMicroseconds / Duration.microsecondsPerSecond;
    final last = _lastTick;
    // A spring that starts between frames moves on the next one already.
    final dt = last == null ? _frameInterval : now - last;
    if (last != null && dt > 0) {
      _frameInterval = dt.clamp(1 / 240, 1 / 30);
    }
    _lastTick = now;
    var moving = false;
    for (final axis in _axes) {
      if (axis._step(dt)) moving = true;
    }
    if (_leftHomeward._step(dt)) moving = true;
    if (!moving) {
      _ticker.stop();
      _lastTick = null;
    }
    _changed();
  }

  void _changed() {
    // Recents slid all the way out is home: nothing is open.
    if (homeward.value >= 1 && !homeward.moving && !homeward.held) {
      homeward._set(0);
      open._set(0);
    }
    // A card still on its way out keeps the deck on screen until it is gone.
    final presenting =
        _moving || _held || open.value > 0 || _leaving.isNotEmpty;
    if (!presenting) _hidden = null;
    // Whoever draws the apps at rest hears of it in the same frame as the
    // deck's own listeners.
    _presenting.value = presenting;
    _showsHome.value =
        presenting &&
        homeInRow &&
        open.value < 1 &&
        row.value > length - 1 + 1e-6;
    notifyListeners();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _recall.dispose();
    _presenting.dispose();
    _showsHome.dispose();
    super.dispose();
  }
}

class _Recall extends ChangeNotifier {
  int? objectId;

  void call(int id) {
    objectId = id;
    notifyListeners();
  }
}

/// One of the deck's values: held by a finger, or on a spring toward its
/// [target].
class DeckAxis {
  DeckAxis._(this._deck, double value) : _value = value, _target = value;

  final AppDeck _deck;
  double _value;
  double _target;
  double _velocity = 0;
  Simulation? _simulation;
  double _time = 0;
  double _offset = 0;

  /// A finger holds the value.
  bool held = false;
  double _grab = 0;

  /// Where the finger took the value.
  double get grabbedAt => _grab;

  double get value => _value;
  double get target => _target;

  /// Units per second.
  double get velocity => _simulation == null ? 0 : _velocity;
  bool get moving => _simulation != null;

  /// A finger takes the value where it is.
  void grab() {
    hold(_value);
    _grab = _value;
  }

  /// Holds the value at [value], from a finger.
  void hold(double value) {
    _simulation = null;
    held = true;
    _value = _target = value;
    _velocity = 0;
    _deck._changed();
  }

  /// Sends the value to [target] on [motion], continuing at [velocity], or
  /// at the velocity it has.
  void settle(double target, motor.Motion motion, {double? velocity}) {
    final speed = velocity ?? this.velocity;
    if (_value == target && speed == 0) {
      held = false;
      _target = target;
      _simulation = null;
      _deck._changed();
      return;
    }
    _run(
      target,
      motion.createSimulation(start: _value, end: target, velocity: speed),
      speed,
    );
  }

  /// Coasts to [target] from [velocity], slowing down like a fling under
  /// friction, and stops there without overshooting. [target] must lie
  /// ahead in [velocity]'s direction.
  void glide(double target, double velocity) =>
      _run(target, _Glide(_value, target, velocity), velocity);

  /// How long [glide] takes from here to [target] at [velocity], in seconds.
  double glideTime(double target, double velocity) =>
      _Glide.durationFor(target - _value, velocity);

  void _run(double target, Simulation simulation, double speed) {
    held = false;
    _target = target;
    _simulation = simulation;
    _time = 0;
    _offset = 0;
    _velocity = speed;
    _deck._start();
  }

  /// Moves the value's coordinates by [by] without moving it on screen or
  /// restarting its spring.
  void shift(double by) {
    if (by == 0) return;
    _value += by;
    _target += by;
    _offset += by;
    _grab += by;
  }

  /// Puts the value at [value] at once, where no one sees it move.
  void jump(double value) {
    _set(value);
    _deck._changed();
  }

  void _set(double value) {
    _simulation = null;
    held = false;
    _value = _target = value;
    _velocity = 0;
  }

  void _stop() {
    _simulation = null;
    _velocity = 0;
  }

  /// Goes on with the motion [other] has.
  void _continue(DeckAxis other) {
    _value = other._value;
    _target = other._target;
    _velocity = other._velocity;
    _simulation = other._simulation;
    _time = other._time;
    _offset = other._offset;
  }

  bool _step(double dt) {
    final simulation = _simulation;
    if (simulation == null) return false;
    _time += dt;
    final x = simulation.x(_time) + _offset;
    final v = simulation.dx(_time);
    // Within a fraction of a pixel and barely moving is rest: a spring's
    // long tail would keep the apps from taking touches.
    final still = (x - _target).abs() < 1e-3 && v.abs() < 0.02;
    if (still || simulation.isDone(_time)) {
      _simulation = null;
      _value = _target;
      _velocity = 0;
      return false;
    }
    _value = x;
    _velocity = v;
    return true;
  }
}

/// A fling slowing to a stop at a chosen point: a cubic ease-out whose
/// starting speed is the fling's.
class _Glide extends Simulation {
  _Glide(this._start, this._end, double velocity)
    : _duration = durationFor(_end - _start, velocity);

  final double _start;
  final double _end;
  final double _duration;

  static double durationFor(double distance, double velocity) =>
      velocity == 0 || distance * velocity <= 0
      ? double.infinity
      : 3 * distance / velocity;

  double _u(double time) => (time / _duration).clamp(0.0, 1.0);

  @override
  double x(double time) {
    final rest = 1 - _u(time);
    return _end - (_end - _start) * rest * rest * rest;
  }

  @override
  double dx(double time) {
    final rest = 1 - _u(time);
    return 3 * (_end - _start) * rest * rest / _duration;
  }

  @override
  bool isDone(double time) => time >= _duration;
}

/// The recents grid for some number of apps: its columns and rows, each
/// cell with its label, and the card in it.
typedef _GridLayout = ({int columns, int rows, Size cell, Size card});

/// Where the deck draws each app, from the deck's four values: side by side
/// filling the screen at 0 open, in the recents grid at 1.
@immutable
class DeckGeometry {
  DeckGeometry({
    required this.size,
    required this.padding,
    required this.windowRadius,
    required this.switchRadius,
    required this.ltr,
    required this.homeIconSize,
  }) : _liftCard = centerPreviewRectFor(
         size,
         cardSizeFor(
           constraints: BoxConstraints.tight(size),
           padding: padding,
           aspect: viewAspectFor(size),
         ),
       );

  static final empty = DeckGeometry(
    size: Size.zero,
    padding: EdgeInsets.zero,
    windowRadius: 0,
    switchRadius: 0,
    ltr: true,
    homeIconSize: HomeTileMetrics.icon,
  );

  /// Room around the recents grid and between its cells.
  static const double gridMargin = 48;
  static const double gridGap = 32;

  /// Above each card in the grid, its label: the app's icon and name.
  static const double labelBand =
      OverviewCardLabel.gap + OverviewCardLabel.height;

  /// Under the grid: «Close all» and its clearance from the home gesture.
  static const double closeAllBand = 96;

  final Size size;
  final EdgeInsets padding;

  /// The corners of a recents card.
  final double windowRadius;

  /// The corners of apps sliding side by side.
  final double switchRadius;
  final bool ltr;

  /// The size of the home icons the cards grow from.
  final double homeIconSize;

  /// Launcher3's centred recents card: the finger travel that opens recents
  /// keeps the feel it had before recents became a grid.
  final Rect _liftCard;

  /// How far a recents card has grown from a home icon to the screen.
  late final double cardGrown = cardGrowth(
    cardSize(1).width,
    from: homeIconSize,
    full: size.width,
  );

  bool get isEmpty => size.isEmpty;
  Rect get screen => Offset.zero & size;
  double get _sign => ltr ? 1 : -1;
  bool get _landscape => size.width > size.height;

  /// Where the recents cards and their labels go: between the status bar
  /// and «Close all».
  Rect get grid {
    final top = padding.top + gridMargin;
    final bottom = ReferenceShellMetrics.gestureRect(size).top - closeAllBand;
    return Rect.fromLTRB(
      padding.left + gridMargin,
      top,
      size.width - padding.right - gridMargin,
      math.max(top, bottom),
    );
  }

  /// The grid for each number of apps, worked out once.
  final _layouts = <int, _GridLayout>{};

  /// Columns and rows of the grid for [count] apps: three by two in
  /// landscape (two by three upright), and as many more as all apps need,
  /// each added where it keeps the cells nearest the screen's shape.
  ({int columns, int rows}) gridShape(int count) {
    final layout = _layout(count);
    return (columns: layout.columns, rows: layout.rows);
  }

  /// A recents card with [count] apps in the grid: the screen's shape, as
  /// large as its cell allows under its label.
  Size cardSize(int count) => _layout(count).card;

  _GridLayout _layout(int count) {
    final known = _layouts[count];
    if (known != null) return known;
    final area = grid;
    final aspect = viewAspectFor(size);
    var columns = _landscape ? 3 : 2;
    var rows = _landscape ? 2 : 3;
    while (columns * rows < count) {
      if ((area.width / columns) / (area.height / rows) > aspect) {
        columns++;
      } else {
        rows++;
      }
    }
    final cell = Size(
      math.max(0.0, (area.width - (columns - 1) * gridGap) / columns),
      math.max(0.0, (area.height - (rows - 1) * gridGap) / rows),
    );
    final width = math.min(
      cell.width,
      math.max(0.0, cell.height - labelBand) * aspect,
    );
    return _layouts[count] = (
      columns: columns,
      rows: rows,
      cell: cell,
      card: Size(width, width / aspect),
    );
  }

  /// The card of the app at [index] among [count], oldest first in reading
  /// order. The rows the apps fill sit in the middle of the grid, and the
  /// last one, if short, in the middle of its width.
  Rect _cell(int index, int count) {
    final (:columns, rows: _, :cell, :card) = _layout(count);
    final area = grid;
    final rows = (count / columns).ceil();
    final row = index ~/ columns;
    final column = index % columns;
    final inRow = row == rows - 1 ? count - row * columns : columns;
    final rowWidth = inRow * cell.width + (inRow - 1) * gridGap;
    final blockHeight = rows * cell.height + (rows - 1) * gridGap;
    var left =
        area.left +
        (area.width - rowWidth) / 2 +
        column * (cell.width + gridGap) +
        (cell.width - card.width) / 2;
    if (!ltr) left = area.left + area.right - left - card.width;
    final top =
        area.top +
        (area.height - blockHeight) / 2 +
        row * (cell.height + gridGap) +
        labelBand +
        (cell.height - labelBand - card.height) / 2;
    return Rect.fromLTWH(left, top, card.width, card.height);
  }

  /// The grid card at [slot] among [count] apps. A slot between two, as
  /// the row closes a gap, lies between their cards; a count between two,
  /// as apps leave or join, between the grids for both.
  Rect cardRect(double slot, double count) {
    Rect inGridOf(int apps) => Rect.lerp(
      _cell(slot.floor().clamp(0, apps - 1), apps),
      _cell(slot.ceil().clamp(0, apps - 1), apps),
      slot - slot.floorToDouble(),
    )!;
    final fewer = math.max(1, count.floor());
    final more = math.max(1, count.ceil());
    final rect = inGridOf(fewer);
    return more == fewer
        ? rect
        : Rect.lerp(rect, inGridOf(more), count - fewer)!;
  }

  /// One app's width plus the gap to the next, in logical pixels, with
  /// recents [open] that far: the row's stride, shrinking to a grid card's.
  double strideAt(double open) => lerpDouble(
    size.width + ReferenceShellMetrics.appSwitchGap,
    cardSize(1).width + gridGap,
    open.clamp(0.0, 1.0),
  )!;

  /// Finger travel that lifts an app from the screen into recents. From
  /// home, a fixed share of the screen opens recents.
  double liftTravel({required bool fromApp}) => fromApp
      ? math.max(1.0, size.height - _liftCard.bottom)
      : math.max(1.0, size.height * 0.45);

  /// A horizontal finger travel [dx] as a change of the row, in apps.
  double rowDelta(double dx, double open) => -dx * _sign / strideAt(open);

  /// A row change in apps as finger travel, in logical pixels.
  double rowTravel(double apps, double open) => -apps * _sign * strideAt(open);

  /// The app at [slot] of [count], with recents [open] that far, the screen
  /// at [row] along the row, recents [homeward] that far and the other apps
  /// [attached] that far.
  ///
  /// At 0 open the apps lie side by side, a gap apart, filling the screen;
  /// at 1 each is its card in the recents grid, and in between it travels
  /// from one to the other. Homeward, they slide a screen sideways, as they
  /// are, out to home or in from it: the middle one and the older ones
  /// toward the older side, the newer ones the other way, so none is left
  /// on screen. Detached, the apps beside the middle one wait a screen
  /// further out.
  WindowPose pose(
    double slot, {
    required double count,
    required double open,
    required double row,
    required double homeward,
    required double attached,
  }) {
    final p = open.clamp(0.0, 1.0);
    final h = homeward.clamp(0.0, 1.0);
    final along = slot - row;
    final leave = along.clamp(0.0, 1.0) * 2 - 1;
    final away = leave * h * size.width * _sign;
    final aside =
        (1 - attached.clamp(0.0, 1.0)) *
        along.clamp(-1.0, 1.0) *
        size.width *
        _sign;
    final inRow = screen.shift(Offset(along * _sign * strideAt(0), 0));
    // Closed, as the apps switch side by side, the grid plays no part.
    final app = p == 0 ? inRow : Rect.lerp(inRow, cardRect(slot, count), p)!;
    // Sliding apps round their corners as soon as they leave the screen's
    // edges, and square them again as they come to rest.
    final apart = ((row - row.roundToDouble()).abs() * 8).clamp(0.0, 1.0);
    final appRadius = math.max(
      lerpDouble(0, windowRadius, p)!,
      switchRadius * apart,
    );
    return WindowPose(app.shift(Offset(away + aside, 0)), appRadius);
  }

  @override
  bool operator ==(Object other) =>
      other is DeckGeometry &&
      other.size == size &&
      other.padding == padding &&
      other.windowRadius == windowRadius &&
      other.switchRadius == switchRadius &&
      other.ltr == ltr &&
      other.homeIconSize == homeIconSize;

  @override
  int get hashCode =>
      Object.hash(size, padding, windowRadius, switchRadius, ltr, homeIconSize);
}
