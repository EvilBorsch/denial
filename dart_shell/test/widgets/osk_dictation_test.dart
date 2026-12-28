import 'dart:async';
import 'dart:convert';

import 'package:denial_desktop/src/t3_code/osk_dictation_controller.dart';
import 'package:denial_desktop/src/t3_code/t3_code_client.dart';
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

/// Сервер T3 Code с GigaAM: ответы как у `/ws/voice`.
class _VoiceServer {
  bool running = true;
  int launches = 0;
  String result = 'Привет, буду через десять минут.';

  /// Пока GigaAM загружается, запись не начинается.
  Completer<void>? warmup;

  /// Диктовки по порядку, последняя — нынешняя.
  final dictations = <_Dictation>[];
  bool get recording => dictations.any((dictation) => dictation.recording);
}

class _Dictation extends T3CodeClient {
  _Dictation(this.server) {
    server.dictations.add(this);
  }

  final _VoiceServer server;
  bool recording = false;
  late void Function(String committed, String tentative) hear;
  late void Function(String message) fail;

  @override
  Future<String?> discoverRunningOrigin(T3InstallPaths paths) async =>
      server.running ? 'http://127.0.0.1:3773' : null;

  @override
  Future<bool> launchT3Code(T3InstallPaths paths, {bool window = true}) async {
    expect(window, isFalse, reason: 'окно забрало бы фокус у поля');
    server.launches += 1;
    return false;
  }

  @override
  Future<void> startVoiceStream(
    T3InstallPaths paths, {
    required String voiceModelId,
    required void Function(String committed, String tentative) onTranscript,
    required void Function(double level) onLevel,
    required void Function(String message) onError,
  }) async {
    hear = onTranscript;
    fail = onError;
    recording = true;
    await server.warmup?.future;
  }

  @override
  Future<String> finishVoiceStream(T3InstallPaths paths) async {
    recording = false;
    return server.result;
  }

  @override
  Future<void> dispose() async => recording = false;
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

  Future<(_Editor, _VoiceServer, ProviderContainer)> open(
    WidgetTester tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1696, 1200)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final editor = _Editor();
    final server = _VoiceServer();
    final container = ProviderContainer(
      overrides: [
        denialBridgeProvider.overrideWithValue(editor),
        authenticationServiceProvider.overrideWithValue(authentication),
        startupEnvironmentProvider.overrideWithValue(
          StartupEnvironment(const {'DENIAL_SHELL_PROFILE': 'mobile'}),
        ),
        oskDictationInstallProvider.overrideWithValue(
          const T3InstallPaths(
            installDir: '/home/dmitry/.t3code',
            stateDir: '/home/dmitry/.t3',
            serverBinPath: '/opt/T3 Code (Beta)/resources/app.asar',
            launchPath: '/home/dmitry/.t3code/launch',
            nodeRuntimePath: '/opt/T3 Code (Beta)/t3code',
            nodeIsElectron: true,
          ),
        ),
        oskDictationClientProvider.overrideWithValue(() => _Dictation(server)),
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
    return (editor, server, container);
  }

  Future<void> close(WidgetTester tester, ProviderContainer container) async {
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
    await tester.pump(const Duration(seconds: 5));
  }

  testWidgets('надиктованное печатается в поле, вторая фраза — через пробел', (
    tester,
  ) async {
    final (editor, server, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    expect(server.recording, isTrue);
    server.dictations.last.hear('Привет, буду', 'через');
    await tester.pump();
    expect(find.text('Привет, буду через'), findsOneWidget);

    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(server.recording, isFalse);
    expect(editor.typed, ['Привет, буду через десять минут.']);
    expect(microphone, findsOneWidget);

    server.result = 'Не жди';
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(editor.typed.last, ' Не жди');
    await close(tester, container);
  });

  testWidgets('отменённая диктовка ничего не печатает', (tester) async {
    final (editor, server, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pumpAndSettle();
    expect(server.recording, isFalse);
    expect(editor.typed, isEmpty);
    await close(tester, container);
  });

  testWidgets('отменили, пока GigaAM загружалась, и начали снова: первая '
      'диктовка второй не мешает', (tester) async {
    final (editor, server, container) = await open(tester);
    final warmup = server.warmup = Completer<void>();
    await tester.tap(microphone);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pump();
    server.warmup = null;
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    warmup.complete();
    await tester.pumpAndSettle();
    expect(server.dictations.map((dictation) => dictation.recording), [
      false,
      true,
    ]);
    server.dictations.first.hear('чужое', '');
    await tester.pump();
    expect(find.text('Говорите'), findsOneWidget);
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(editor.typed, [server.result]);
    await close(tester, container);
  });

  testWidgets('долгая диктовка печатается целиком, кусками, которые принимает '
      'deniald', (tester) async {
    final (editor, server, container) = await open(tester);
    server.result = List.filled(700, 'слово').join(' ');
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(editor.typed.join(), server.result);
    for (final part in editor.typed) {
      expect(utf8.encode(part).length, lessThanOrEqualTo(4096));
    }
    await close(tester, container);
  });

  testWidgets('замолчали и забыли: клавиатура сама заканчивает и печатает '
      'сказанное', (tester) async {
    final (editor, server, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 25));
    server.dictations.last.hear('Привет, буду', 'через');
    await tester.pump(const Duration(seconds: 25));
    expect(server.recording, isTrue);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(server.recording, isFalse);
    expect(editor.typed, [server.result]);
    await close(tester, container);
  });

  testWidgets('сервер прервал диктовку: запись останавливается, полоса '
      'говорит почему', (tester) async {
    final (editor, server, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    server.dictations.last.fail('Модель не загрузилась');
    await tester.pump();
    expect(find.text('Модель не загрузилась'), findsOneWidget);
    expect(server.recording, isFalse);
    expect(editor.typed, isEmpty);
    await close(tester, container);
  });

  testWidgets('в поле пароля и на экране блокировки микрофона нет, а начатая '
      'диктовка там прекращается', (tester) async {
    final (editor, server, container) = await open(tester);
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    editor.focus(purpose: 8);
    await tester.pumpAndSettle();
    expect(server.recording, isFalse);
    expect(microphone, findsNothing);
    expect(stop, findsNothing);

    editor.focus();
    await tester.pumpAndSettle();
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    authentication.lock();
    await tester.pumpAndSettle();
    expect(server.recording, isFalse);
    expect(microphone, findsNothing);
    expect(editor.typed, isEmpty);
    await close(tester, container);
  });

  testWidgets('без сервера и без речи полоса говорит, что случилось', (
    tester,
  ) async {
    final (editor, server, container) = await open(tester);
    server.running = false;
    await tester.tap(microphone);
    await tester.pump();
    await tester.pump();
    expect(server.launches, 1);
    expect(find.text('Сервер T3 Code не запустился'), findsOneWidget);

    server
      ..running = true
      ..result = '';
    await tester.tap(microphone);
    await tester.pumpAndSettle();
    await tester.tap(stop);
    await tester.pump();
    await tester.pump();
    expect(find.text('Речь не распознана'), findsOneWidget);
    expect(editor.typed, isEmpty);
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('Речь не распознана'), findsNothing);
    await close(tester, container);
  });
}
