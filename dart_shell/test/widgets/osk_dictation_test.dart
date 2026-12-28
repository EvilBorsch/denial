import 'dart:async';
import 'dart:convert';

import 'package:denial_desktop/src/speech/speech_recognizer.dart';
import 'package:denial_desktop/src/widgets/osk/shell_osk_host.dart';
import 'package:denial_flutter_sdk/environment.dart';
import 'package:denial_flutter_sdk/glass_configuration.dart';
import 'package:denial_flutter_sdk/localization.dart';
import 'package:denial_flutter_sdk/models.dart';
import 'package:denial_flutter_sdk/platform.dart';
import 'package:denial_flutter_sdk/service_backends.dart'
    show AuthenticationPacket, AuthenticationPacketKind;
import 'package:denial_flutter_sdk/shell_theme.dart';
import 'package:denial_flutter_sdk/state.dart';
import 'package:denial_flutter_sdk/system_services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Icons;

import '../support/fake_speech_recognizer.dart';

/// Поле ввода приложения: что в нём напечатано и как оно себя назвало.
class _Editor extends DenialBridge {
  final _states = StreamController<DenialTextInputState>.broadcast(sync: true);
  final typed = <String>[];
  int _activation = 0;

  @override
  Stream<DenialTextInputState> get textInputStates => _states.stream;

  @override
  void sendKeyboardText(String text) => typed.add(text);

  @override
  Future<DenialKeyboardConfiguration> readKeyboardConfiguration() async =>
      const DenialKeyboardConfiguration.defaults();

  @override
  Future<DenialInputDeviceCapabilities> readInputDeviceCapabilities() async =>
      const DenialInputDeviceCapabilities.none();

  void focus({int purpose = 0}) => _states.add(
    DenialTextInputState(
      active: true,
      inputPanelVisible: true,
      legacy: false,
      contentHint: 0,
      contentPurpose: purpose,
      activationSerial: ++_activation,
    ),
  );
}

/// deniald сообщает оболочке, что сеанс заблокирован.
class _Authentication implements AuthenticationService {
  final _events = StreamController<AuthenticationPacket>.broadcast(sync: true);

  @override
  Stream<AuthenticationPacket> get events => _events.stream;

  @override
  void lock() => _events.add(
    const AuthenticationPacket(
      kind: AuthenticationPacketKind.state,
      locked: true,
      available: true,
      busy: false,
      rateLimited: false,
      attemptId: 0,
      argument: 0,
      payload: '',
    ),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  final microphone = find.byIcon(Icons.mic_rounded);
  final stop = find.byIcon(Icons.stop_rounded);

  final authentication = _Authentication();

  Future<(_Editor, FakeSpeechRecognizer, ProviderContainer)> open(
    WidgetTester tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1696, 1200)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final editor = _Editor();
    final speech = FakeSpeechRecognizer();
    final container = ProviderContainer(
      overrides: [
        denialBridgeProvider.overrideWithValue(editor),
        authenticationServiceProvider.overrideWithValue(authentication),
        startupEnvironmentProvider.overrideWithValue(
          StartupEnvironment(const {'DENIAL_SHELL_PROFILE': 'mobile'}),
        ),
        speechRecognizerInstalledProvider.overrideWithValue(true),
        speechRecognizerProvider.overrideWithValue(speech.recognizer),
      ],
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const DenialLocalizationScope(
          locale: Locale('ru'),
          child: MediaQuery(
            data: MediaQueryData(size: Size(1696, 1200)),
            child: ShellTheme(
              data: ShellThemeData(transparencyMode: ShellTransparencyMode.off),
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: SizedBox(
                    width: 1696,
                    height: 336,
                    child: ShellOskHost(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    editor.focus();
    await tester.pumpAndSettle();
    return (editor, speech, container);
  }

  Future<void> close(WidgetTester tester, ProviderContainer container) async {
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
    await tester.pump(const Duration(seconds: 5));
  }

  testWidgets('надиктованное печатается в поле, вторая фраза — через пробел', (
    tester,
  ) async {
    final (editor, speech, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    expect(speech.recording, isTrue);
    speech.hear('Привет, буду через');
    await tester.pump();
    await tester.pump();
    expect(find.text('Привет, буду через'), findsOneWidget);

    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(speech.recording, isFalse);
    expect(editor.typed, ['Привет, буду через 10 минут.']);
    expect(microphone, findsOneWidget);

    speech.result = 'Не жди';
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(editor.typed.last, ' Не жди');
    await close(tester, container);
  });

  testWidgets('отменённая диктовка ничего не печатает', (tester) async {
    final (editor, speech, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pumpAndSettle();
    expect(speech.recording, isFalse);
    expect(editor.typed, isEmpty);
    await close(tester, container);
  });

  testWidgets('отменили, пока GigaAM загружалась, и начали снова: первая '
      'диктовка второй не мешает', (tester) async {
    final (editor, speech, container) = await open(tester);
    final warmup = speech.warmup = Completer<void>();
    await tester.tap(microphone);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pump();
    speech.warmup = null;
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    warmup.complete();
    await tester.pumpAndSettle();
    expect(speech.recording, isTrue);
    expect(speech.launches, 1);
    speech.hear('чужое', session: 1);
    await tester.pumpAndSettle();
    expect(find.text('Говорите'), findsOneWidget);
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(editor.typed, [speech.result]);
    await close(tester, container);
  });

  testWidgets('долгая диктовка печатается целиком, кусками, которые принимает '
      'deniald', (tester) async {
    final (editor, speech, container) = await open(tester);
    speech.result = List.filled(700, 'слово').join(' ');
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(editor.typed.join(), speech.result);
    for (final part in editor.typed) {
      expect(utf8.encode(part).length, lessThanOrEqualTo(4096));
    }
    await close(tester, container);
  });

  testWidgets('замолчали и забыли: клавиатура сама заканчивает и печатает '
      'сказанное', (tester) async {
    final (editor, speech, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 25));
    speech.hear('Привет, буду через');
    await tester.pump(const Duration(seconds: 25));
    expect(speech.recording, isTrue);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(speech.recording, isFalse);
    expect(editor.typed, [speech.result]);
    await close(tester, container);
  });

  testWidgets('распознаватель упал: услышанное печатается, полоса говорит, что '
      'случилось, следующая диктовка запускает его заново', (tester) async {
    final (editor, speech, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    speech.hear('Привет, буду');
    await tester.pumpAndSettle();
    speech.crash();
    await tester.pumpAndSettle();
    expect(find.text('Распознаватель речи остановился'), findsOneWidget);
    expect(speech.screenKeptOn, isFalse);
    expect(editor.typed, ['Привет, буду']);

    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(speech.launches, 2);
    expect(editor.typed.last, ' ${speech.result}');
    await close(tester, container);
  });

  testWidgets('экран не гаснет, только пока идёт запись, а без диктовок '
      'распознаватель выключается', (tester) async {
    final (editor, speech, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    expect(speech.screenKeptOn, isTrue);
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(speech.screenKeptOn, isFalse);
    expect(speech.running, isTrue);

    speech.unloadModel();
    await tester.pumpAndSettle();
    expect(speech.running, isFalse);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    expect(speech.recording, isTrue);
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(editor.typed, hasLength(2));
    await close(tester, container);
  });

  testWidgets('в поле пароля и на экране блокировки микрофона нет, а начатая '
      'диктовка там прекращается', (tester) async {
    final (editor, speech, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    editor.focus(purpose: 8);
    await tester.pumpAndSettle();
    expect(speech.recording, isFalse);
    expect(microphone, findsNothing);
    expect(stop, findsNothing);

    editor.focus();
    await tester.pumpAndSettle();
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    authentication.lock();
    await tester.pumpAndSettle();
    expect(speech.recording, isFalse);
    expect(microphone, findsNothing);
    expect(editor.typed, isEmpty);
    await close(tester, container);
  });

  testWidgets('распознаватель не запустился, микрофон не включился или речи '
      'не было: полоса говорит, что случилось', (tester) async {
    final (editor, speech, container) = await open(tester);
    speech.starts = false;
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    expect(find.text('Распознаватель речи не запустился'), findsOneWidget);

    speech
      ..starts = true
      ..microphoneWorks = false;
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    expect(find.text('Микрофон не включился'), findsOneWidget);

    speech
      ..microphoneWorks = true
      ..result = '';
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(find.text('Речь не распознана'), findsOneWidget);
    expect(editor.typed, isEmpty);
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('Речь не распознана'), findsNothing);
    await close(tester, container);
  });
}
