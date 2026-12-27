import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// The user's choices the keyboard's size follows. [split]: a keyboard wide
/// enough for it splits (`osk.split`). [height]: its keys' height against the
/// tuned one (`osk.height`).
typedef OskShape = ({bool split, double height});

class ReferenceShellMetrics {
  const ReferenceShellMetrics._();

  static const double gestureHitWidth = 200.0;
  static const double gestureHitHeight = 60.0;

  /// Hit height of the home pill while the software keyboard is open, stopping
  /// at the bottom edge of the bottom row of keys so touches on the space bar
  /// reach the keyboard.
  static const double gestureKeyboardHitHeight = 30.0;
  static const double gestureBottomInset = -8.0;

  /// Upward drag over which the home pill rises to its full lift.
  static const double gesturePillLiftTravel = 280.0;

  /// The bottom edge over an app: a swipe up from anywhere along it is the
  /// home pill's, or brings back the pills that stepped aside for a
  /// full-screen app. A scroll that starts any higher stays with the app.
  static const double bottomEdgeHeight = 24.0;

  /// How much farther in than the compositor's edge regions the shell takes
  /// the start of a swipe. The compositor hands a swipe over 12 pixels in, and
  /// Flutter's resampler puts its start where the finger is at the next frame:
  /// a fast flick is this far by then.
  static const double claimedSwipeTravel = 48.0;
  static const double edgePanelGestureWidth = 220.0;

  /// The keyboard's pill, and the area a swipe on it may start in: the
  /// pill's own, whose touches are all the shell's, and a thumb's size over
  /// the phone's apps, which keep the taps around the pill.
  static const double edgePanelPillWidth = 48.0;
  static const Size edgePanelGestureSize = Size(48.0, 28.0);
  static const Size edgePanelAppGestureSize = Size(96.0, 52.0);

  /// From the view's bottom edge to the middle of the home pill, whose line
  /// the keyboard's pill shares.
  static const double gesturePillCentre = 12.0;

  /// The keyboard's handle, its top edge: dragging it (or the suggestion strip
  /// directly under it) down closes the keyboard. Keys never move the sheet.
  static const double oskHandleHeight = 24.0;

  /// The keyboard's suggestion strip, under the handle, on top of the keys.
  static const double oskSuggestionStripHeight = 52.0;
  static const double edgePanelKeysMaxHeight = 338.0;

  /// The row of shortcut keys a portrait keyboard can show above its keys,
  /// with the gap under it.
  static const double oskShortcutRowExtent = 52.0;
  static const double edgePanelMaxHeight =
      edgePanelKeysMaxHeight + oskHandleHeight + oskSuggestionStripHeight;
  static const double edgePanelOpenDistance = 86.0;
  static const double edgePanelDragDistance = edgePanelMaxHeight;
  static const double edgePanelScrollStripWidth = 32.0;
  static const double edgePanelScrollMultiplier = 1.15;

  /// Visual gutter between the outgoing and incoming windows during a
  /// horizontal app switch. The switch animation must travel `width + this`
  /// so the incoming window lands exactly centred.
  static const double appSwitchGap = 18.0;
  static const double statusBarHeight = 48.0;

  static const double statusDragHeight = statusBarHeight;
  static const double quickSettingsPanelHeight = 488.0;
  static const double quickSettingsDragDistance = quickSettingsPanelHeight;

  /// How far the finger pulls the shade down before letting go opens it:
  /// with the touch slop before it about 20 mm on the tablet.
  static const double quickSettingsOpenTravel = 108.0;

  /// ColorOS-style split shades occupy the complete output while their
  /// internal controls and notification list keep their own safe-area insets.
  static double quickSettingsPanelExtent(Size viewSize) =>
      viewSize.height.clamp(1.0, double.infinity).toDouble();

  static double quickSettingsDragScale(Size viewSize) =>
      quickSettingsDragDistance / quickSettingsPanelExtent(viewSize);

  static Rect gestureRect(Size viewSize) {
    final width = gestureHitWidth.clamp(0.0, viewSize.width);
    final left = (viewSize.width - width) / 2.0;
    final top = viewSize.height - gestureHitHeight - gestureBottomInset;
    return Rect.fromLTWH(left, top, width, gestureHitHeight);
  }

  static Rect gestureKeyboardRect(Size viewSize) {
    final width = gestureHitWidth.clamp(0.0, viewSize.width);
    final left = (viewSize.width - width) / 2.0;
    final top = viewSize.height - gestureKeyboardHitHeight - gestureBottomInset;
    return Rect.fromLTWH(left, top, width, gestureKeyboardHitHeight);
  }

  /// Where the keyboard's swipe starts: around its pill, [area] large. The
  /// pill sits in the middle of the bottom edge's right part, never over the
  /// home swipe's area: on a narrow view (a phone at a large scale) the two
  /// would overlap, and a swipe meant for the app switcher would open the
  /// keyboard.
  static Rect edgePanelGestureRect(
    Size viewSize, {
    Size area = edgePanelGestureSize,
  }) {
    final part = edgePanelGestureWidth.clamp(0.0, viewSize.width);
    final left = math.max(viewSize.width - part, gestureRect(viewSize).right);
    final width = math.min(area.width, viewSize.width - left);
    return Rect.fromLTWH(
      (left + viewSize.width - width) / 2,
      viewSize.height - area.height - gestureBottomInset,
      width,
      area.height,
    );
  }

  static Rect bottomEdgeRect(Size viewSize) => Rect.fromLTWH(
    0,
    viewSize.height - bottomEdgeHeight,
    viewSize.width,
    bottomEdgeHeight,
  );

  /// From here on the keyboard splits in two halves, unless the user keeps
  /// it whole (`osk.split`): two thumbs holding the view at its sides reach
  /// about a third of this each, never the middle of one full-width board.
  /// A function of the width alone, so a wide tablet in portrait splits too,
  /// and a narrow phone in landscape not.
  static const double oskSplitWidth = 720.0;

  /// The split keyboard's keys on a phone, at most: four rows of 48 lp with
  /// their gaps and padding. A phone tall enough for more gives the rest to
  /// the app.
  static const double oskSplitKeysMaxHeight = 250.0;

  /// The keyboard is at least this share of the view's shorter side tall.
  /// The caps above are a phone's: a tablet's keys grow with its screen,
  /// the same in both orientations.
  static const double oskShortestSideShare = 0.30;

  /// [split]: the user lets a keyboard wide enough for it split
  /// (`osk.split`). Without it every keyboard is one board.
  static bool oskSplit(Size viewSize, {required bool split}) =>
      split && viewSize.width >= oskSplitWidth;

  /// A landscape keyboard that does not split has its shortcut keys at its
  /// sides.
  static bool oskShortcutsAtSides(Size viewSize, {required bool split}) =>
      viewSize.width > viewSize.height && !oskSplit(viewSize, split: split);

  /// [shortcuts]: a portrait keyboard shows its row of shortcut keys. Only the
  /// keys follow the [shape]'s height; handle, strip and shortcut row stay.
  static double edgePanelHeight(
    Size viewSize, {
    required bool shortcuts,
    required OskShape shape,
  }) {
    if (viewSize.height <= 0.0) {
      return 0.0;
    }
    // The keys take 30% of the view, 40% of a landscape one; the shortcut
    // row, the suggestion strip and the handle add to that. A split
    // keyboard has its strip and shortcut keys between its halves, so the
    // strip's height goes to its keys.
    final landscape = viewSize.width > viewSize.height;
    final share = landscape ? 0.40 : 0.30;
    final keys = (viewSize.height * share).clamp(0.0, edgePanelKeysMaxHeight);
    final double body;
    if (oskSplit(viewSize, split: shape.split)) {
      body =
          math.min(keys + oskSuggestionStripHeight, oskSplitKeysMaxHeight) *
          shape.height;
    } else {
      final row = shortcuts && !landscape ? oskShortcutRowExtent : 0.0;
      body = keys * shape.height + row + oskSuggestionStripHeight;
    }
    return math
        .max(
          body + oskHandleHeight,
          viewSize.shortestSide * oskShortestSideShare * shape.height,
        )
        .clamp(0.0, viewSize.height)
        .toDouble();
  }

  static Rect edgePanelRect(
    Size viewSize,
    double progress, {
    required bool shortcuts,
    required OskShape shape,
  }) {
    final height =
        edgePanelHeight(viewSize, shortcuts: shortcuts, shape: shape) *
        progress.clamp(0.0, 1.0);
    return Rect.fromLTWH(0, viewSize.height - height, viewSize.width, height);
  }

  static Rect edgePanelScrollStripRect(
    Size viewSize, {
    required bool shortcuts,
    required OskShape shape,
  }) {
    final width = edgePanelScrollStripWidth.clamp(0.0, viewSize.width);
    final panelHeight = edgePanelHeight(
      viewSize,
      shortcuts: shortcuts,
      shape: shape,
    );
    return Rect.fromLTWH(
      viewSize.width - width,
      0,
      width,
      (viewSize.height - panelHeight).clamp(0.0, viewSize.height).toDouble(),
    );
  }

  static List<Rect> softwareKeyboardRegions(
    Size viewSize, {
    required double progress,
    required bool scrollStripVisible,
    required bool shortcuts,
    required OskShape shape,
  }) {
    final panel = edgePanelRect(
      viewSize,
      progress,
      shortcuts: shortcuts,
      shape: shape,
    );
    return <Rect>[
      // The opening swipe belongs to the keyboard too: keep the current
      // editor focused before any part of the keyboard is on screen.
      if (!scrollStripVisible)
        edgePanelGestureRect(viewSize).intersect(Offset.zero & viewSize),
      if (panel.height > 0.0) panel,
      if (scrollStripVisible)
        edgePanelScrollStripRect(viewSize, shortcuts: shortcuts, shape: shape),
    ];
  }

  /// Width of the strip inside each side edge where the Back swipe starts.
  static const double backGestureEdgeWidth = 32.0;

  /// The Back strips stop above the bottom gesture area, as on Android.
  static const double backGestureBottomExclusion =
      gestureHitHeight + gestureBottomInset;

  /// The left and right Back strips, between the status bar and [bottom]:
  /// the bottom gesture area, or the keyboard's top edge while it is open.
  static ({Rect left, Rect right}) backGestureRects(
    Size viewSize, {
    double? bottom,
  }) {
    final top = statusDragHeight.clamp(0.0, viewSize.height).toDouble();
    final limit = viewSize.height - backGestureBottomExclusion;
    final strip = Rect.fromLTRB(
      0,
      top,
      backGestureEdgeWidth.clamp(0.0, viewSize.width / 2).toDouble(),
      (bottom == null || bottom > limit ? limit : bottom)
          .clamp(top, viewSize.height)
          .toDouble(),
    );
    return (
      left: strip,
      right: strip.translate(viewSize.width - strip.width, 0),
    );
  }

  /// The strip a system overlay keeps empty at its bottom for the home
  /// gesture, as Denial's apps do (`mobile::GESTURE_INSET` in denial-look).
  static const double systemOverlayGestureStrip = 37.0;

  /// Where a system overlay of `surface`'s size sits on a phone: a sheet
  /// on the screen's bottom edge, or on the keyboard as far as it is open,
  /// centred across, never above the status bar. The strip it keeps empty
  /// for the home gesture goes under the keyboard, which is drawn over it.
  static Rect systemOverlayRect(
    Size viewSize,
    Size surface,
    double keyboardProgress, {
    required bool shortcuts,
    required OskShape shape,
  }) {
    final bottom = edgePanelRect(
      viewSize,
      keyboardProgress,
      shortcuts: shortcuts,
      shape: shape,
    ).top;
    final under = systemOverlayGestureStrip * keyboardProgress.clamp(0.0, 1.0);
    final top = statusBarHeight.clamp(0.0, bottom).toDouble();
    return Rect.fromLTWH(
      (viewSize.width - surface.width) / 2.0,
      (bottom + under - surface.height).clamp(top, double.infinity).toDouble(),
      surface.width,
      surface.height,
    );
  }

  /// The part of a system overlay at `rect` that takes touches: all of it
  /// but the home gesture's strip along the screen's bottom edge, which a
  /// sheet there runs on under and which stays the shell's, and what is
  /// under the keyboard, whose upper edge is at `keyboardTop`.
  static Rect systemOverlayInputRect(
    Size viewSize,
    Rect rect, {
    required double keyboardTop,
  }) {
    final home = math.min(gestureRect(viewSize).top, keyboardTop);
    return Rect.fromLTRB(
      rect.left,
      rect.top,
      rect.right,
      rect.bottom.clamp(rect.top, math.max(rect.top, home)).toDouble(),
    );
  }

  static Rect statusRect(Size viewSize) {
    return Rect.fromLTWH(
      0,
      0,
      viewSize.width,
      statusDragHeight.clamp(0.0, viewSize.height),
    );
  }
}
