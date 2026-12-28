import 'dart:async';
import 'dart:io';

import 'package:denial_desktop/src/speech/speech_recognizer.dart';
import 'package:denial_desktop/src/t3_code/t3_code_client.dart';
import 'package:denial_desktop/src/t3_code/t3_code_controller.dart';
import 'package:denial_desktop/src/t3_code/t3_code_models.dart';
import 'package:denial_flutter_sdk/platform.dart';
import 'package:denial_flutter_sdk/settings.dart' show shellSettingsProvider;
import 'package:denial_flutter_sdk/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_speech_recognizer.dart';

/// Сервер T3 Code: что ему отправили и работает ли он.
class _T3Server extends T3CodeClient {
  bool running = true;

  /// Окно T3 Code открывается, а его сервер поднимается не сразу.
  Completer<bool>? launch;
  final prompts = <(String thread, String prompt)>[];
  bool _connected = false;

  @override
  bool get rpcConnected => _connected;

  @override
  Future<String?> discoverRunningOrigin(T3InstallPaths paths) async =>
      running ? origin : null;

  @override
  Future<bool> launchT3Code(T3InstallPaths paths) async =>
      running = await launch!.future;

  @override
  Future<void> connectRpc(
    T3InstallPaths paths, {
    required T3ShellEventHandler onShellItem,
    required void Function() onDisconnect,
  }) async => _connected = true;

  @override
  Future<List<T3ProviderOption>> fetchProviders() async => const [
    T3ProviderOption(
      instanceId: 'claudeAgent',
      driver: 'claudeAgent',
      displayName: 'Claude',
      enabled: true,
      ready: true,
      models: [T3ModelOption(slug: 'claude-opus-5-6', name: 'Opus 5.6')],
      defaultModel: 'claude-opus-5-6',
    ),
  ];

  @override
  Future<String> ensureProjectForWorkspace(
    T3InstallPaths paths,
    String workspaceRoot,
    List<T3ProjectInfo> knownProjects,
  ) async => 'proj-home';

  @override
  Future<String> launchThread({
    required String projectId,
    required String prompt,
    required String providerDriver,
    required String providerInstanceId,
    required String model,
  }) async {
    prompts.add(('new', prompt));
    return 'thr-1';
  }

  @override
  Future<void> sendMessageToThread({
    required String threadId,
    required String prompt,
  }) async => prompts.add((threadId, prompt));

  @override
  void subscribeThread(String? threadId, T3ThreadEventHandler onEvent) {}

  @override
  Future<void> disconnectRpc() async => _connected = false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _T3Server server;
  late FakeSpeechRecognizer speech;
  late ProviderContainer container;

  setUp(() {
    final install = Directory.systemTemp.createTempSync('t3code');
    addTearDown(() => install.deleteSync(recursive: true));
    for (final file in const [
      'app/apps/server/dist/bin.mjs',
      'app/node_modules/electron/dist/electron',
    ]) {
      File('${install.path}/$file').createSync(recursive: true);
    }
    server = _T3Server();
    speech = FakeSpeechRecognizer();
    container = ProviderContainer(
      overrides: [
        denialBridgeProvider.overrideWithValue(DenialBridge()),
        t3CodeClientProvider.overrideWithValue(server),
        speechRecognizerInstalledProvider.overrideWithValue(true),
        speechRecognizerProvider.overrideWithValue(speech.recognizer),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(shellSettingsProvider.notifier)
        .updateT3Code((t3) => t3.copyWith(installDir: install.path));
  });

  T3CodeController controller() =>
      container.read(t3CodeControllerProvider.notifier);
  T3IslandState island() => container.read(t3CodeControllerProvider);

  Future<void> until(bool Function(T3IslandState state) reached) async {
    while (!reached(island())) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  test('двойное нажатие громкости, речь, ещё одно: запрос уходит в новый тред, '
      'слова видны, пока говорят', () async {
    await controller().toggleVoice();
    expect(island().voicePhase, T3VoicePhase.recording);
    for (var i = 0; i < 6; i++) {
      speech.voice(0.5);
    }
    speech.hear('Проверь батарею');
    await until((state) => state.voiceTranscript == 'Проверь батарею');
    expect(island().voiceWaveform, hasLength(12));
    expect(island().voiceWaveform.last, closeTo(0.57, 0.001));

    speech.result = 'Проверь батарею и температуру.';
    await controller().toggleVoice();
    expect(server.prompts, [('new', 'Проверь батарею и температуру.')]);
    expect(island().voicePhase, T3VoicePhase.idle);
    expect(island().voiceTranscript, isEmpty);
  });

  test('T3 Code закрыт: запись идёт, пока он запускается, и ничего не '
      'теряется', () async {
    server
      ..running = false
      ..launch = Completer<bool>();
    await controller().toggleVoice();
    expect(island().voicePhase, T3VoicePhase.recording);
    final sent = controller().toggleVoice();
    await until((state) => state.voicePhase == T3VoicePhase.sending);
    expect(server.prompts, isEmpty);
    server.launch!.complete(true);
    await sent;
    expect(server.prompts, [('new', speech.result)]);
  });

  test('T3 Code не запустился: сказанное остаётся в буфере обмена', () async {
    String? clipboard;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboard = (call.arguments as Map)['text'] as String;
          }
          return null;
        });
    server
      ..running = false
      ..launch = (Completer<bool>()..complete(false));
    await controller().toggleVoice();
    await controller().toggleVoice();
    expect(
      island().errorMessage,
      'T3 Code не отвечает. Сказанное — в буфере обмена',
    );
    expect(clipboard, speech.result);
    expect(island().voicePhase, T3VoicePhase.idle);
    expect(server.prompts, isEmpty);
  });

  test('запрос из поиска, пока человек диктует, записи не мешает', () async {
    await controller().toggleVoice();
    await controller().sendTextPrompt('Какая погода?');
    expect(island().voicePhase, T3VoicePhase.recording);
    expect(speech.recording, isTrue);
    await controller().toggleVoice();
    expect(server.prompts, [('new', 'Какая погода?'), ('new', speech.result)]);
  });

  test('пока распознаётся одна запись, вторая не начинается и первую не '
      'обрывает', () async {
    await controller().toggleVoice();
    speech.transcription = Completer<void>();
    final sent = controller().toggleVoice();
    await until((state) => state.voicePhase == T3VoicePhase.finishing);
    final dictation = speech.recognizer.listen(
      onHeard: (_) {},
      onLevel: (_) {},
      onError: fail,
    );
    await expectLater(dictation.started, throwsStateError);
    speech.transcription!.complete();
    await sent;
    expect(server.prompts, [('new', speech.result)]);
  });

  test('ответ голосом уходит в тот же тред, отменённый не уходит', () async {
    await controller().toggleVoice(replyToThreadId: 'thr-7');
    controller().cancelVoice();
    await until((_) => !speech.recording);
    expect(server.prompts, isEmpty);

    await controller().toggleVoice(replyToThreadId: 'thr-7');
    await controller().toggleVoice();
    expect(server.prompts, [('thr-7', speech.result)]);
  });

  test('клавиатура забрала микрофон: пузырёк отпускает его и говорит об '
      'этом', () async {
    await controller().toggleVoice();
    final dictation = speech.recognizer.listen(
      onHeard: (_) {},
      onLevel: (_) {},
      onError: fail,
    );
    await dictation.started;
    expect(island().errorMessage, 'Микрофон занят другой диктовкой');
    expect(island().voicePhase, T3VoicePhase.idle);
    expect(await dictation.finish(), speech.result);
    expect(server.prompts, isEmpty);
  });
}
