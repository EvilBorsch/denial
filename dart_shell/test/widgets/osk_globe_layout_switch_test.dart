import 'dart:async';

import 'package:denial_desktop/src/state/reference_shell_controller.dart';
import 'package:denial_desktop/src/widgets/edge_panel_layer.dart';
import 'package:denial_desktop/src/widgets/osk/shell_osk_panel.dart';
import 'package:denial_flutter_sdk/environment.dart';
import 'package:denial_flutter_sdk/glass_configuration.dart';
import 'package:denial_flutter_sdk/localization.dart';
import 'package:denial_flutter_sdk/models.dart';
import 'package:denial_flutter_sdk/platform.dart';
import 'package:denial_flutter_sdk/settings.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';
import 'package:denial_flutter_sdk/state.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Icons;

class _TestSettingsController extends ShellSettingsController {
  _TestSettingsController(this._initial);

  final ShellSettings _initial;

  @override
  ShellSettings build() => _initial;

  @override
  void cycleOskPredictionLanguage() {
    state = state.copyWith(osk: state.osk.cyclePredictionLanguage());
  }

  void hideNumberPad() {
    state = state.copyWith(osk: state.osk.copyWith(numberPad: false));
  }
}

/// Буфер обмена, в котором только что скопирован адрес.
class _CopiedAddress extends ClipboardHistoryController {
  @override
  ClipboardHistoryViewState build() => ClipboardHistoryViewState(
    loading: false,
    snapshot: ClipboardHistorySnapshot(
      revision: 7,
      totalBytes: 33,
      activeId: 1,
      paused: false,
      locked: false,
      entries: [
        ClipboardHistoryEntry(
          id: 1,
          capturedAt: DateTime(2026, 12, 26, 12),
          byteLength: 33,
          width: 0,
          height: 0,
          origin: ClipboardHistoryOrigin.wayland,
          kind: ClipboardHistoryContentKind.text,
          pinned: false,
          active: true,
          preview: 'ул. Садовая, дом 12',
          sourceAppId: 'app.zen_browser.zen',
          sourceTitle: 'Zen Browser',
          mimeTypes: const ['text/plain;charset=utf-8'],
        ),
      ],
    ),
  );
}

class _FakeOskBridge extends DenialBridge {
  _FakeOskBridge(this._keyboard);

  DenialKeyboardConfiguration _keyboard;
  final _keyboards = StreamController<DenialKeyboardConfiguration>.broadcast(
    sync: true,
  );
  final _editors = StreamController<DenialTextInputState>.broadcast(sync: true);
  final _predictions = StreamController<DenialTextPrediction>.broadcast(
    sync: true,
  );
  int nextKeyboardLayoutCalls = 0;
  int swipePredictions = 0;

  /// Языки, слова которых есть у deniald. Пока сеанс заблокирован, на запросы
  /// он не отвечает.
  List<String>? predictionLanguages;

  @override
  void requestTextPrediction({
    required int serial,
    required String word,
    required List<double> touchX,
    required List<double> touchY,
    bool manualCapital = false,
  }) {
    final languages = predictionLanguages;
    if (languages == null) return;
    scheduleMicrotask(
      () => _predictions.add(
        DenialTextPrediction(
          serial: serial,
          word: word,
          correction: null,
          suggestions: const [],
          languages: languages,
        ),
      ),
    );
  }

  final typed = <String>[];

  @override
  void sendKeyboardText(String text) => typed.add(text);

  @override
  void requestSwipePrediction({
    required int serial,
    required List<double> x,
    required List<double> y,
    required List<int> milliseconds,
  }) => swipePredictions += 1;

  @override
  Stream<DenialKeyboardConfiguration> get keyboardConfigurations =>
      _keyboards.stream;

  @override
  Future<DenialKeyboardConfiguration> readKeyboardConfiguration() async =>
      _keyboard;

  @override
  Future<void> nextKeyboardLayout() async {
    nextKeyboardLayoutCalls += 1;
    if (_keyboard.layouts.length > 1) {
      final next = (_keyboard.activeLayout + 1) % _keyboard.layouts.length;
      _keyboard = DenialKeyboardConfiguration(
        revision: _keyboard.revision + 1,
        layouts: _keyboard.layouts,
        options: _keyboard.options,
        repeatDelayMs: _keyboard.repeatDelayMs,
        repeatRateHz: _keyboard.repeatRateHz,
        activeLayout: next,
      );
      _keyboards.add(_keyboard);
    }
  }

  @override
  Stream<DenialTextInputState> get textInputStates => _editors.stream;

  @override
  Stream<DenialTextPrediction> get textPredictions => _predictions.stream;

  @override
  Future<DenialInputDeviceCapabilities> readInputDeviceCapabilities() async =>
      const DenialInputDeviceCapabilities.none();

  Future<void> close() async {
    await _keyboards.close();
    await _editors.close();
    await _predictions.close();
  }
}

void main() {
  Future<ProviderContainer> mountOsk(
    WidgetTester tester,
    _FakeOskBridge bridge, {
    ShellSettings? initialSettings,
    Size view = const Size(1280, 800),
  }) async {
    tester.view
      ..physicalSize = view
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final container = ProviderContainer(
      overrides: [
        denialBridgeProvider.overrideWithValue(bridge),
        clipboardHistoryProvider.overrideWith(_CopiedAddress.new),
        startupEnvironmentProvider.overrideWithValue(
          StartupEnvironment(const {'DENIAL_SHELL_PROFILE': 'mobile'}),
        ),
        if (initialSettings != null)
          shellSettingsProvider.overrideWith(
            () => _TestSettingsController(initialSettings),
          ),
      ],
    );
    container.listen(referenceShellProvider, (_, _) {});
    container.listen(keyboardConfigurationProvider, (_, _) {});

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: DenialLocalizationScope(
          locale: const Locale('en'),
          child: MediaQuery(
            data: MediaQueryData(size: view),
            child: ShellTheme(
              data: const ShellThemeData(
                transparencyMode: ShellTransparencyMode.off,
              ),
              child: const Directionality(
                textDirection: TextDirection.ltr,
                child: Stack(children: [EdgePanelLayer()]),
              ),
            ),
          ),
        ),
      ),
    );
    container.read(referenceShellProvider.notifier).openEdgePanel();
    await tester.pumpAndSettle();
    return container;
  }

  Future<void> glide(WidgetTester tester, String from, String to) async {
    final start = tester.getCenter(find.text(from));
    final path = tester.getCenter(find.text(to)) - start;
    final finger = await tester.startGesture(start);
    for (var step = 0; step < 10; step += 1) {
      await finger.moveBy(path / 10);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await finger.up();
    await tester.pumpAndSettle();
  }

  testWidgets(
    'multi-layout OSK globe key calls nextKeyboardLayout and switches to Russian',
    (tester) async {
      final bridge = _FakeOskBridge(
        const DenialKeyboardConfiguration(
          revision: 1,
          layouts: [
            DenialKeyboardLayout(layout: 'us', displayName: 'English (US)'),
            DenialKeyboardLayout(layout: 'ru', displayName: 'Russian'),
          ],
          options: [],
          repeatDelayMs: 600,
          repeatRateHz: 25,
          activeLayout: 0,
        ),
      );
      addTearDown(bridge.close);

      final container = await mountOsk(tester, bridge);

      final panel = tester.widget<ShellOskPanel>(find.byType(ShellOskPanel));
      expect(panel.layoutName, 'English (US)');
      expect(
        panel.onNextLayout,
        isNotNull,
        reason: 'Globe key must be enabled when multiple XKB layouts exist',
      );

      // Trigger the globe key callback and verify XKB layout switches to Russian.
      panel.onNextLayout!();
      await tester.pumpAndSettle();

      expect(bridge.nextKeyboardLayoutCalls, 1);
      final updated = tester.widget<ShellOskPanel>(find.byType(ShellOskPanel));
      expect(updated.layoutName, 'Russian');
      expect(find.text('й'), findsOneWidget);
      expect(find.text('ц'), findsOneWidget);
      expect(find.text('у'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'with several layouts and languages a tap on the language key switches '
    'the layout and holding it cycles the language',
    (tester) async {
      final bridge = _FakeOskBridge(
        const DenialKeyboardConfiguration(
          revision: 1,
          layouts: [
            DenialKeyboardLayout(layout: 'us', displayName: 'English (US)'),
            DenialKeyboardLayout(layout: 'ru', displayName: 'Russian'),
          ],
          options: [],
          repeatDelayMs: 600,
          repeatRateHz: 25,
          activeLayout: 0,
        ),
      );
      addTearDown(bridge.close);
      final container = await mountOsk(
        tester,
        bridge,
        initialSettings: const ShellSettings(
          osk: ShellOskSettings(predictionLanguages: ['en', 'ru']),
        ),
      );
      String? language() =>
          container.read(shellSettingsProvider).osk.activePredictionLanguage;
      final before = language();

      await tester.tap(find.byIcon(Icons.language_rounded));
      await tester.pumpAndSettle();
      expect(bridge.nextKeyboardLayoutCalls, 1);
      expect(find.text('й'), findsOneWidget);
      expect(find.text('q'), findsNothing);
      expect(language(), before);

      await tester.longPress(find.byIcon(Icons.language_rounded));
      await tester.pumpAndSettle();
      expect(bridge.nextKeyboardLayoutCalls, 1);
      expect(find.text('й'), findsOneWidget);
      expect(language(), isNot(before));

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'a finger travelling over the letters writes a word in Latin, and in '
    'Russian from the first showing after the session is unlocked',
    (tester) async {
      final bridge = _FakeOskBridge(
        const DenialKeyboardConfiguration(
          revision: 1,
          layouts: [
            DenialKeyboardLayout(layout: 'us', displayName: 'English (US)'),
            DenialKeyboardLayout(layout: 'ru', displayName: 'Russian'),
          ],
          options: [],
          repeatDelayMs: 600,
          repeatRateHz: 25,
          activeLayout: 0,
        ),
      );
      addTearDown(bridge.close);
      final container = await mountOsk(tester, bridge);

      await glide(tester, 'q', 'p');
      expect(bridge.swipePredictions, 1);

      bridge.nextKeyboardLayout();
      await tester.pumpAndSettle();
      await glide(tester, 'й', 'з');
      expect(bridge.swipePredictions, 1);

      final panel = container.read(referenceShellProvider.notifier);
      panel.closeEdgePanel();
      await tester.pumpAndSettle();
      bridge.predictionLanguages = ['en', 'ru'];
      panel.openEdgePanel();
      await tester.pumpAndSettle();
      await glide(tester, 'й', 'з');
      expect(bridge.swipePredictions, 2);

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'the copied text and glide typing are offered over a text field and never '
    'over a password',
    (tester) async {
      final bridge = _FakeOskBridge(
        const DenialKeyboardConfiguration.defaults(),
      );
      addTearDown(bridge.close);
      final container = await mountOsk(
        tester,
        bridge,
        initialSettings: const ShellSettings(
          osk: ShellOskSettings(split: false),
        ),
      );
      var serial = 0;
      Future<void> focus({required int hint, required int purpose}) async {
        bridge._editors.add(
          DenialTextInputState(
            active: true,
            inputPanelVisible: true,
            legacy: false,
            contentHint: hint,
            contentPurpose: purpose,
            activationSerial: ++serial,
          ),
        );
        await tester.pumpAndSettle();
      }

      await focus(hint: 0, purpose: 0);
      expect(find.text('ул. Садовая, дом 12'), findsOneWidget);
      // hidden_text | sensitive_data и purpose password, как у поля пароля в
      // браузере (text-input-v3).
      await focus(hint: 0x40 | 0x80, purpose: 8);
      expect(find.text('ул. Садовая, дом 12'), findsNothing);
      // Одно назначение password или pin, без признаков.
      for (final purpose in [8, 9]) {
        await focus(hint: 0, purpose: purpose);
        expect(find.text('ул. Садовая, дом 12'), findsNothing);
      }
      await focus(hint: 0, purpose: 8);
      await glide(tester, 'q', 'p');
      expect(bridge.swipePredictions, 0);
      await focus(hint: 0, purpose: 0);
      expect(find.text('ул. Садовая, дом 12'), findsOneWidget);
      await glide(tester, 'Q', 'P');
      expect(bridge.swipePredictions, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'single-layout OSK falls back to prediction language cycling instead of XKB',
    (tester) async {
      final bridge = _FakeOskBridge(
        const DenialKeyboardConfiguration.defaults(),
      );
      addTearDown(bridge.close);

      final container = await mountOsk(
        tester,
        bridge,
        initialSettings: const ShellSettings(
          osk: ShellOskSettings(predictionLanguages: ['en', 'de']),
        ),
      );

      final multiPredPanel = tester.widget<ShellOskPanel>(
        find.byType(ShellOskPanel),
      );
      expect(multiPredPanel.layoutName, 'EN + DE');
      expect(multiPredPanel.onNextLayout, isNotNull);

      multiPredPanel.onNextLayout!();
      await tester.pumpAndSettle();

      expect(bridge.nextKeyboardLayoutCalls, 0);
      expect(
        container.read(shellSettingsProvider).osk.activePredictionLanguage,
        'en',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 5));
    },
  );

  group('цифровой блок раздельной клавиатуры на планшете', () {
    const russian = DenialKeyboardConfiguration(
      revision: 1,
      layouts: [DenialKeyboardLayout(layout: 'ru', displayName: 'Russian')],
      options: [],
      repeatDelayMs: 600,
      repeatRateHz: 25,
      activeLayout: 0,
    );

    Future<void> finish(
      WidgetTester tester,
      ProviderContainer container,
    ) async {
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 5));
    }

    testWidgets('стоит отдельно от букв, а касание между ними достаётся '
        'ближайшей клавише', (tester) async {
      final bridge = _FakeOskBridge(russian);
      addTearDown(bridge.close);
      final container = await mountOsk(
        tester,
        bridge,
        view: const Size(1696, 1200),
      );
      final letter = tester.getCenter(find.text('н'));
      final digit = tester.getCenter(find.text('7'));
      final pitch = letter.dx - tester.getCenter(find.text('е')).dx;
      expect(digit.dx - letter.dx, greaterThan(pitch * 1.8));

      final between = (digit.dx - letter.dx) / 2;
      await tester.tapAt(letter.translate(between - 6, 0));
      await tester.pumpAndSettle();
      expect(bridge.typed, ['н']);
      await tester.tapAt(letter.translate(between + 6, 0));
      await tester.pumpAndSettle();
      expect(bridge.typed, ['н', '7']);
      // Нижний ряд букв кончается раньше: до «0» от пробела дальше.
      await tester.tapAt(tester.getCenter(find.text('0')).translate(-45, 0));
      await tester.pumpAndSettle();
      expect(bridge.typed, ['н', '7', '0']);
      await finish(tester, container);
    });

    testWidgets('убирается настройкой, буквы остаются на месте', (
      tester,
    ) async {
      final bridge = _FakeOskBridge(russian);
      addTearDown(bridge.close);
      final container = await mountOsk(
        tester,
        bridge,
        initialSettings: const ShellSettings(),
        view: const Size(1696, 1200),
      );
      final letters = [
        for (final key in ['й', 'н', 'г', 'х'])
          tester.getCenter(find.text(key)),
      ];
      (container.read(
        shellSettingsProvider.notifier,
      ) as _TestSettingsController).hideNumberPad();
      await tester.pumpAndSettle();
      expect(find.text('7'), findsNothing);
      expect([
        for (final key in ['й', 'н', 'г', 'х'])
          tester.getCenter(find.text(key)),
      ], letters);
      // Посередине теперь пусто: в стороне от букв нажатие ничего не печатает.
      await tester.tapAt(tester.getCenter(find.text('п')).translate(308, 0));
      await tester.pumpAndSettle();
      expect(bridge.typed, isEmpty);
      await finish(tester, container);
    });
  });
}
