import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:denial_flutter_sdk/localization.dart';
import 'package:denial_flutter_sdk/models.dart';
import 'package:denial_flutter_sdk/rendering.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';

import '../../launcher/widgets/app_icon_slot.dart';
import '../../launcher/window_application.dart';

/// The app icon and name above a card, aligned to its start edge. With
/// [showsTitle], for an app with several windows in Recents, the window's
/// title under the name tells its cards apart. A Split View pair's card
/// names both apps, left first.
class OverviewCardLabel extends ConsumerWidget {
  const OverviewCardLabel({
    super.key,
    required this.window,
    this.partner,
    this.trailingSpace = 0,
    this.showsTitle = false,
    this.opacity,
    this.opacityMultiplier = 1.0,
  });

  static const double height = iconSize;
  static const double iconSize = 48;
  static const double gap = 12;

  final DenialWindow window;

  /// The app [window] shares the screen with in Split View.
  final DenialWindow? partner;

  /// Room kept free at the end of the row, for a button over it.
  final double trailingSpace;

  /// The window's title goes under the app's name.
  final bool showsTitle;

  /// Optional animated fade applied per element so the icon and the name never
  /// trigger a `saveLayer-overlap` fallback.
  final Animation<double>? opacity;

  /// Extra static fade multiplier, for example while a card is dimmed.
  final double opacityMultiplier;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final partner = this.partner;
    final windows = partner == null
        ? [window]
        : window.geometryX <= partner.geometryX
        ? [window, partner]
        : [partner, window];
    // Resolve the Riverpod subscriptions in ConsumerWidget.build rather than
    // inside AnimatedBuilder.builder so animation ticks never re-subscribe.
    final apps = [
      for (final window in windows)
        (
          window: window,
          application: ref.watch(windowApplicationProvider(window.appId)),
        ),
    ];
    final divider = context.shellColors.textSecondary;

    Widget buildLabel(double effectiveOpacity) {
      if (effectiveOpacity <= 0.0) {
        return const SizedBox(height: height);
      }
      return SizedBox(
        height: height,
        child: Row(
          children: [
            for (final (index, app) in apps.indexed) ...[
              if (index > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: gap),
                  child: SizedBox(
                    width: 1.5,
                    height: 24,
                    child: ColoredBox(color: _faded(divider, effectiveOpacity)),
                  ),
                ),
              Flexible(
                child: _LabelledApp(
                  window: app.window,
                  application: app.application,
                  showsTitle: showsTitle && partner == null,
                  opacity: effectiveOpacity,
                ),
              ),
            ],
            if (trailingSpace > 0) SizedBox(width: trailingSpace),
          ],
        ),
      );
    }

    final animation = opacity;
    if (animation == null) {
      return buildLabel(opacityMultiplier.clamp(0.0, 1.0));
    }
    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) =>
          buildLabel((animation.value * opacityMultiplier).clamp(0.0, 1.0)),
    );
  }
}

Color _faded(Color color, double opacity) =>
    opacity >= 1.0 ? color : color.withValues(alpha: color.a * opacity);

/// One app of a card's label: its icon, its name and, with [showsTitle], its
/// window's title.
class _LabelledApp extends StatelessWidget {
  const _LabelledApp({
    required this.window,
    required this.application,
    required this.showsTitle,
    required this.opacity,
  });

  final DenialWindow window;
  final WindowApplication application;
  final bool showsTitle;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    final colors = context.shellColors;
    final app = application.name;
    final title = localizedWindowTitle(context, window);
    final titled =
        showsTitle && app != null && title.isNotEmpty && title != app;
    final name = Text(
      app ?? title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: _faded(colors.textPrimary, opacity),
        fontSize: 17,
        fontWeight: showsTitle ? FontWeight.w600 : FontWeight.w400,
        height: showsTitle ? 1.15 : 1,
        letterSpacing: 0,
        decoration: TextDecoration.none,
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox.square(
          dimension: OverviewCardLabel.iconSize,
          child: _icon(colors.textPrimary),
        ),
        const SizedBox(width: OverviewCardLabel.gap),
        Flexible(
          child: titled
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    name,
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: _faded(colors.textSecondary, opacity),
                        fontSize: 14,
                        height: 1.25,
                        letterSpacing: 0,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ],
                )
              : name,
        ),
      ],
    );
  }

  /// The fade goes around the slot, so a theme's icon fades like Denial's.
  Widget _icon(Color symbolColor) {
    final image = AppIconSlot(
      app: application.item?.app,
      path: application.iconPath,
      symbol: application.icon,
      original: application.icon != null
          ? FittedBox(child: Icon(application.icon, color: symbolColor))
          : AppIconImage(iconPath: application.iconPath),
    );
    if (opacity >= 1.0) return image;
    // The icon paints a single raster drawImageRect or glyph, so its Opacity
    // stays on Stagecraft direct-draw alpha pushdown.
    return Opacity(opacity: opacity, child: image);
  }
}
