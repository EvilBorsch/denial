import 'package:denial_desktop/src/features/mobile/mobile_window_layers.dart';
import 'package:denial_desktop/src/widgets/overview/app_deck_layer.dart';
import 'package:denial_desktop/src/widgets/overview/recents_stats_panel.dart';
import 'package:denial_desktop/src/widgets/overview/recents_system_stats.dart';
import 'package:denial_flutter_sdk/glass_configuration.dart';
import 'package:denial_flutter_sdk/localization.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/mobile_shell_harness.dart';

void main() {
  testWidgets(
    'RecentsStatsPanel does not overlap RecentsCloseAllButton when apps are open',
    (tester) async {
      tester.view
        ..physicalSize = tabletView
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = MobileShellHarness();
      addTearDown(shell.dispose);

      final app1 = phoneWindow(1, 'org.gnome.Console', texture: false);
      final app2 = phoneWindow(2, 'firefox', title: 'Browser', texture: false);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: shell.container,
          child: DenialLocalizationScope(
            locale: const Locale('en'),
            child: MediaQuery(
              data: const MediaQueryData(size: tabletView),
              child: ShellTheme(
                data: const ShellThemeData(
                  transparencyMode: ShellTransparencyMode.off,
                ),
                child: Directionality(
                  textDirection: TextDirection.ltr,
                  child: Stack(
                    children: [
                      MobileAppDeckLayer(onPresentationChanged: (_) {}),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await shell.publish(tester, [app1, app2]);
      shell.controller.focusWindow(app1);
      await tester.pump();
      shell.controller.focusWindow(app2);
      await tester.pump();
      await shell.settle(tester);

      shell.controller.openOverview();
      for (var i = 0; i < 90; i++) {
        await tester.pump(const Duration(milliseconds: 8));
      }

      final closeFinder = find.byType(RecentsCloseAllButton);
      final statsFinder = find.byType(RecentsStatsPanel);
      expect(closeFinder, findsOneWidget);
      expect(statsFinder, findsOneWidget);

      final closeRect = tester.getRect(closeFinder);
      final statsRect = tester.getRect(statsFinder);
      expect(
        statsRect.overlaps(closeRect),
        isFalse,
        reason:
            'RecentsStatsPanel ($statsRect) must not overlap RecentsCloseAllButton ($closeRect)',
      );
      expect(
        statsRect.bottom,
        lessThanOrEqualTo(closeRect.top),
        reason:
            'When Close all is shown in the bottom band, RecentsStatsPanel should sit above the grid',
      );

      await shell.finish(tester);
    },
  );

  testWidgets(
    'RecentsStatsPanel updates in a single frame without running a repeating blend ticker',
    (tester) async {
      void Function(RecentsSystemStats)? emitStats;
      var pollCount = 0;

      await tester.pumpWidget(
        DenialLocalizationScope(
          locale: const Locale('en'),
          child: MediaQuery(
            data: const MediaQueryData(size: tabletView),
            child: ShellTheme(
              data: const ShellThemeData(
                transparencyMode: ShellTransparencyMode.off,
              ),
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: Center(
                  child: SizedBox(
                    width: 640,
                    height: 64,
                    child: RecentsStatsPanel(
                      active: true,
                      availableWidth: 640,
                      availableHeight: 64,
                      sessionBuilder: (onStats) {
                        emitStats = onStats;
                        return RecentsStatsSession(
                          onStats: onStats,
                          pollInterval: const Duration(hours: 1),
                          warmUpDelay: const Duration(hours: 1),
                          sampleOverride: () async {
                            pollCount += 1;
                            return const RecentsStatsSample(
                              ramUsedBytes: 4 * 1024 * 1024 * 1024,
                              ramTotalBytes: 12 * 1024 * 1024 * 1024,
                              cpuTotalUsage: 0.15,
                              cpuPerCoreUsage: <double>[0.1, 0.2],
                              cpuCoreCount: 2,
                              gpuUsage: 0.05,
                              gpuFreqHz: 160000000,
                              gpuMaxFreqHz: 1150000000,
                            );
                          },
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      // Let the one-time entrance fade settle.
      await tester.pumpAndSettle();
      expect(emitStats, isNotNull);
      expect(pollCount, greaterThanOrEqualTo(1));

      // Push 3 telemetry updates as would arrive every 1 s while idle in Recents.
      // Each update must repaint in at most 1 frame without scheduling a 320 ms
      // animation ticker (~20 frames at 60 Hz / ~38 frames at 120 Hz).
      for (final sample in const [
        RecentsSystemStats(
          hasSample: true,
          ramUsedBytes: 5 * 1024 * 1024 * 1024,
          ramTotalBytes: 12 * 1024 * 1024 * 1024,
          cpuTotalUsage: 0.25,
          cpuPerCoreUsage: <double>[0.2, 0.3],
          cpuCoreCount: 2,
          gpuUsage: 0.12,
          gpuFreqHz: 259000000,
          gpuMaxFreqHz: 1150000000,
        ),
        RecentsSystemStats(
          hasSample: true,
          ramUsedBytes: 6 * 1024 * 1024 * 1024,
          ramTotalBytes: 12 * 1024 * 1024 * 1024,
          cpuTotalUsage: 0.40,
          cpuPerCoreUsage: <double>[0.35, 0.45],
          cpuCoreCount: 2,
          gpuUsage: 0.20,
          gpuFreqHz: 400000000,
          gpuMaxFreqHz: 1150000000,
        ),
        RecentsSystemStats(
          hasSample: true,
          ramUsedBytes: 5 * 1024 * 1024 * 1024,
          ramTotalBytes: 12 * 1024 * 1024 * 1024,
          cpuTotalUsage: 0.10,
          cpuPerCoreUsage: <double>[0.1, 0.1],
          cpuCoreCount: 2,
          gpuUsage: 0.02,
          gpuFreqHz: 160000000,
          gpuMaxFreqHz: 1150000000,
        ),
      ]) {
        emitStats!(sample);
        final frames = await tester.pumpAndSettle(
          const Duration(milliseconds: 16),
        );
        expect(
          frames,
          lessThanOrEqualTo(2),
          reason:
              'Telemetry update must not drive a multi-frame blend ticker (rendered $frames frames)',
        );
      }

      // Cleanly unmount so session timers are cancelled before test teardown.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}
