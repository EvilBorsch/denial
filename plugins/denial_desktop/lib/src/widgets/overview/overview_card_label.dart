import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:denial_flutter_sdk/applications.dart';
import 'package:denial_flutter_sdk/localization.dart';
import 'package:denial_flutter_sdk/models.dart';
import 'package:denial_flutter_sdk/rendering.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';

import '../../launcher/home_icon_locator.dart' show launcherAppIdentity;
import '../../launcher/widgets/app_icon_slot.dart';

/// The application identity shown above a recents card.
typedef _CardApplication = ({String? name, String? iconPath, IconData? icon});

final _cardApplication = Provider.autoDispose.family<_CardApplication, String>((
  ref,
  appId,
) {
  final local = ref.watch(localFlutterApplicationRegistryProvider)[appId];
  if (local != null) {
    return (name: local.title, iconPath: null, icon: local.icon);
  }
  final id = launcherAppIdentity(appId);
  final launcher = ref.watch(appLauncherProvider);
  for (final item
      in ref.watch(homeGridControllerProvider).value?.catalog ??
          const <HomeGridItem>[]) {
    final app = item.app;
    if (app == null) continue;
    if (launcher
        .expectedWindowAppIds(app)
        .any((candidate) => launcherAppIdentity(candidate) == id)) {
      return (name: app.name, iconPath: app.iconPath, icon: null);
    }
  }
  return (name: null, iconPath: null, icon: null);
});

/// The app icon and name above a card, aligned to its start edge.
class OverviewCardLabel extends ConsumerWidget {
  const OverviewCardLabel({
    super.key,
    required this.window,
    this.trailingSpace = 0,
    this.opacity,
    this.opacityMultiplier = 1.0,
  });

  static const double height = iconSize;
  static const double iconSize = 48;
  static const double gap = 12;

  final DenialWindow window;

  /// Room kept free at the end of the row, for a button over it.
  final double trailingSpace;

  /// Optional animated fade applied per element so the icon and the name never
  /// trigger a `saveLayer-overlap` fallback.
  final Animation<double>? opacity;

  /// Extra static fade multiplier, for example while a card is dimmed.
  final double opacityMultiplier;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final baseColor = context.shellColors.textPrimary;
    // Resolve the Riverpod subscription in ConsumerWidget.build rather than
    // inside AnimatedBuilder.builder so animation ticks never re-subscribe.
    final application = ref.watch(_cardApplication(window.appId));
    final title = application.name ?? localizedWindowTitle(context, window);

    Widget buildLabel(double effectiveOpacity) {
      if (effectiveOpacity <= 0.0) {
        return const SizedBox(height: height);
      }
      final textColor = effectiveOpacity >= 1.0
          ? baseColor
          : baseColor.withValues(alpha: baseColor.a * effectiveOpacity);
      return SizedBox(
        height: height,
        child: Row(
          children: [
            SizedBox.square(
              dimension: iconSize,
              child: _icon(application, baseColor, effectiveOpacity),
            ),
            const SizedBox(width: 12),
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: textColor,
                  fontSize: 17,
                  fontWeight: FontWeight.w400,
                  height: 1,
                  decoration: TextDecoration.none,
                ),
              ),
            ),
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

  /// The fade goes around the slot, so a theme's icon fades like Denial's.
  Widget _icon(
    _CardApplication application,
    Color symbolColor,
    double effectiveOpacity,
  ) {
    final image = AppIconSlot(
      path: application.iconPath,
      symbol: application.icon,
      original: application.icon != null
          ? FittedBox(child: Icon(application.icon, color: symbolColor))
          : AppIconImage(iconPath: application.iconPath),
    );
    if (effectiveOpacity >= 1.0) {
      return image;
    }
    // The icon paints a single raster drawImageRect or glyph, so its Opacity
    // stays on Stagecraft direct-draw alpha pushdown.
    return Opacity(opacity: effectiveOpacity, child: image);
  }
}
