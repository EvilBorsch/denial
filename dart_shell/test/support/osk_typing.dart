import 'dart:async';

import 'package:denial_desktop/src/widgets/osk/osk_layouts.dart';
import 'package:denial_desktop/src/widgets/osk/shell_osk_panel.dart';
import 'package:denial_flutter_sdk/glass_configuration.dart';
import 'package:denial_flutter_sdk/localization.dart';
import 'package:denial_flutter_sdk/platform.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Клавиатура планшета (1696×1200, раздельная, русская) над текстовым полем.
/// Поле хранит набранный текст, на вопросы о слове отвечает [nextLetters],
/// как deniald.
class OskTyping {
  OskTyping(this.tester, {required this.nextLetters});

  static const size = Size(1696, 336);

  final WidgetTester tester;

  /// Вероятности букв после начала слова; null — такого слова нет.
  final Map<String, double>? Function(String word) nextLetters;

  final _editors = StreamController<DenialTextInputState>.broadcast(sync: true);
  final _predictions = StreamController<DenialTextPrediction>.broadcast(
    sync: true,
  );
  final _asked = <ShellOskWordRequest>[];

  String text = '';
  int swipes = 0;

  /// deniald отвечает сразу; иначе — по [answer].
  bool answersAtOnce = true;

  /// Время касаний: у каждого события своё.
  Duration clock = Duration.zero;
  int _activation = 0;

  Future<void> open() async {
    tester.view
      ..physicalSize = const Size(1696, 1200)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Касания несут своё время, а не время кадров.
    final gestures = GestureBinding.instance;
    final resampling = gestures.resamplingEnabled;
    gestures.resamplingEnabled = false;
    addTearDown(() => gestures.resamplingEnabled = resampling);
    addTearDown(_editors.close);
    addTearDown(_predictions.close);
    await tester.pumpWidget(
      DenialLocalizationScope(
        locale: const Locale('ru'),
        child: MediaQuery(
          data: const MediaQueryData(size: Size(1696, 1200)),
          child: ShellTheme(
            data: const ShellThemeData(
              transparencyMode: ShellTransparencyMode.off,
            ),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox.fromSize(
                  size: size,
                  child: ShellOskPanel(
                    layout: oskLetterLayout('ru', ''),
                    layoutName: 'Русская',
                    onNextLayout: () {},
                    onKey: _apply,
                    textInputStates: _editors.stream,
                    predictions: _predictions.stream,
                    onPredict: (request) {
                      _asked.add(request);
                      if (answersAtOnce) scheduleMicrotask(answer);
                    },
                    onSwipe: (_) => swipes += 1,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    _centers = {
      for (final key in 'йцукенгшщзхфывапролджэячсмитьбю,.'.split(''))
        key: tester.getCenter(find.text(key).first),
      ' ': tester.getCenter(find.text('Русская').last),
    };
    await focus();
  }

  /// Ставит курсор в пустое поле с таким назначением (text-input-v3).
  Future<void> focus({int purpose = 0}) async {
    text = '';
    _editors.add(
      DenialTextInputState(
        active: true,
        inputPanelVisible: true,
        legacy: false,
        // Без автоматических заглавных.
        contentHint: 0x8,
        contentPurpose: purpose,
        activationSerial: ++_activation,
      ),
    );
    await tester.pump();
  }

  /// Отвечает на заданные вопросы о слове.
  void answer() {
    for (final request in _asked) {
      _predictions.add(
        DenialTextPrediction(
          serial: request.serial,
          word: request.word,
          correction: null,
          suggestions: const [],
          languages: const ['en', 'ru'],
          nextLetters: nextLetters(request.word) ?? const {},
        ),
      );
    }
    _asked.clear();
  }

  /// Словари ещё загружаются: заданные вопросы останутся без ответа.
  void forgetQuestions() => _asked.clear();

  void _apply(ShellOskKeyIntent intent) {
    switch (intent.action) {
      case ShellOskKeyAction.replace:
        text =
            text.substring(0, text.length - intent.replaced!.length) +
            intent.text!;
      case ShellOskKeyAction.backspace:
        if (text.isNotEmpty) text = text.substring(0, text.length - 1);
      case ShellOskKeyAction.enter:
        text += '\n';
      case ShellOskKeyAction.key:
        text += '<${intent.key}>';
      case ShellOskKeyAction.text || ShellOskKeyAction.space:
        text += intent.text!;
    }
  }

  /// Середины клавиш. Подсказки над клавиатурой показывают те же буквы,
  /// поэтому места запоминаются до набора. Вторая точка — на цифровом блоке.
  late final Map<String, Offset> _centers;

  Offset keyCenter(String key) => _centers[key]!;

  /// Расстояние между серединами соседних клавиш и рядов.
  late final pitch = keyCenter('у').dx - keyCenter('ц').dx;
  late final rowPitch = keyCenter('ы').dy - keyCenter('ц').dy;

  /// Место, отстоящее от середины клавиши на [x] и [y] клавиш.
  Offset near(String letter, {double x = 0, double y = 0}) =>
      keyCenter(letter).translate(x * pitch, y * rowPitch);

  Future<TestGesture> press(Offset at) async {
    final finger = await tester.createGesture(kind: PointerDeviceKind.touch);
    await finger.down(at, timeStamp: clock);
    await tester.pump();
    return finger;
  }

  Future<void> lift(TestGesture finger) async {
    await finger.up(timeStamp: clock);
    await tester.pump();
  }

  /// Короткое касание, через [pause] после предыдущего.
  Future<void> tap(
    Offset at, {
    Duration pause = const Duration(milliseconds: 200),
  }) async {
    clock += pause;
    final finger = await press(at);
    clock += const Duration(milliseconds: 60);
    await lift(finger);
  }

  Future<void> type(String word) async {
    for (final letter in word.split('')) {
      await tap(keyCenter(letter));
    }
  }

  /// Ведёт палец от [from] до [to] за [duration] и поднимает.
  Future<void> drag(Offset from, Offset to, Duration duration) async {
    clock += const Duration(milliseconds: 200);
    final finger = await press(from);
    for (var step = 1; step <= 8; step++) {
      clock += duration ~/ 8;
      await finger.moveTo(Offset.lerp(from, to, step / 8)!, timeStamp: clock);
      await tester.pump();
    }
    await lift(finger);
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  }
}
