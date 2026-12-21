import 'package:denial_desktop/src/state/mobile_quick_tile_layout.dart';
import 'package:denial_desktop/src/widgets/shade/quick_settings_tiles.dart';
import 'package:denial_flutter_sdk/localization.dart';
import 'package:material_ui/material_ui.dart' show Icons;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

QuickSettingsGridItem _tile(
  String id, {
  QuickTileSpan span = QuickTileSpan.square,
}) => QuickSettingsGridItem(
  id: id,
  span: span,
  child: QuickTile(
    key: ValueKey(id),
    icon: Icons.circle,
    title: id,
    active: false,
    wide: span == QuickTileSpan.wide,
    onTap: () {},
  ),
);

void main() {
  test('custom power and charging quick tiles are registered in MobileQuickTileIds', () {
    expect(
      MobileQuickTileIds.all,
      containsAll(<String>[
        MobileQuickTileIds.stayAwake,
        MobileQuickTileIds.bypassCharging,
        MobileQuickTileIds.screenOff,
        MobileQuickTileIds.sleep,
      ]),
    );
    for (final id in <String>[
      MobileQuickTileIds.stayAwake,
      MobileQuickTileIds.bypassCharging,
      MobileQuickTileIds.screenOff,
      MobileQuickTileIds.sleep,
    ]) {
      expect(MobileQuickTileIds.defaultHidden, isNot(contains(id)));
    }
  });

  testWidgets('quick settings grid lays out custom tiles and wraps wide tiles', (
    tester,
  ) async {
    const width = 554.0;
    final visibleTiles = <QuickSettingsGridItem>[
      _tile(MobileQuickTileIds.stayAwake),
      _tile(MobileQuickTileIds.bypassCharging),
      _tile(MobileQuickTileIds.screenOff),
      _tile(MobileQuickTileIds.desktopMode, span: QuickTileSpan.wide),
      _tile(MobileQuickTileIds.sleep),
    ];
    await tester.pumpWidget(
      ProviderScope(
        child: DenialLocalizationScope(
          locale: const Locale('en'),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: QuickSettingsTiles(
                  heightFactor: 1.5,
                  visibleTiles: visibleTiles,
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final stayAwake = tester.getRect(
      find.byKey(const ValueKey(MobileQuickTileIds.stayAwake)),
    );
    final bypass = tester.getRect(
      find.byKey(const ValueKey(MobileQuickTileIds.bypassCharging)),
    );
    final screenOff = tester.getRect(
      find.byKey(const ValueKey(MobileQuickTileIds.screenOff)),
    );
    final desktop = tester.getRect(
      find.byKey(const ValueKey(MobileQuickTileIds.desktopMode)),
    );
    final sleep = tester.getRect(
      find.byKey(const ValueKey(MobileQuickTileIds.sleep)),
    );

    expect(stayAwake.top, closeTo(bypass.top, 0.01));
    expect(bypass.top, closeTo(screenOff.top, 0.01));
    // Desktop mode (2 columns) does not fit in the remaining 1 column of row 0,
    // so it wraps to row 1 while Sleep fills the remaining cell or follows.
    expect(desktop.top, greaterThan(stayAwake.bottom));
    expect(sleep.width, closeTo(stayAwake.width, 0.01));
  });
}
