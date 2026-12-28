import 'dart:async';

import 'package:denial_flutter_sdk/settings.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../widgets/osk/osk_dictation.dart';
import 't3_code_client.dart';
import 't3_code_controller.dart';
import 't3_code_models.dart';

/// Установленный T3 Code: его сервер распознаёт речь. Null, если его нет или
/// он выключен в «Настройках».
final oskDictationInstallProvider = Provider<T3InstallPaths?>((ref) {
  final settings = ref.watch(
    shellSettingsProvider.select((settings) => settings.t3Code),
  );
  if (!settings.enabled) return null;
  ref.watch(t3CodeControllerProvider.select((state) => state.installed));
  return T3CodeClient.discoverInstall(settings);
});

/// У каждой диктовки свой клиент: запрос к T3 Code голосом и отменённая
/// диктовка ей не мешают.
final oskDictationClientProvider = Provider<T3CodeClient Function()>(
  (ref) => T3CodeClient.new,
);

final oskDictationProvider =
    NotifierProvider<OskDictationController, OskDictation>(
      OskDictationController.new,
    );

/// Диктовка с экранной клавиатуры: GigaAM на сервере T3 Code превращает речь в
/// текст, который клавиатура печатает туда, где стоит курсор.
class OskDictationController extends Notifier<OskDictation> {
  static const _noticeTime = Duration(seconds: 4);

  /// Столько клавиатура ждёт новых слов, прежде чем закончить самой: пока она
  /// слушает, экран не гаснет.
  static const _silenceTime = Duration(seconds: 30);

  /// Клиент идущей диктовки. Ответы прежних уже никому не нужны.
  T3CodeClient? _client;
  Timer? _noticeTimer;
  Timer? _silenceTimer;

  @override
  OskDictation build() {
    ref.onDispose(() {
      _noticeTimer?.cancel();
      _release();
    });
    return const OskDictation();
  }

  /// Начинает слушать, а если уже слушает — заканчивает. Нажатие во время
  /// подготовки отменяет её. Распознанное получает [onText].
  Future<void> toggle(ValueChanged<String> onText) async {
    switch (state.phase) {
      case OskDictationPhase.idle:
        await _start(onText);
      case OskDictationPhase.listening:
        await _finish(onText);
      case OskDictationPhase.starting:
        cancel();
      case OskDictationPhase.finishing:
        break;
    }
  }

  Future<void> _start(ValueChanged<String> onText) async {
    final paths = ref.read(oskDictationInstallProvider)!;
    final client = _client = ref.read(oskDictationClientProvider)();
    void waitForWords() {
      _silenceTimer?.cancel();
      _silenceTimer = Timer(_silenceTime, () => unawaited(_finish(onText)));
    }

    bool listens() =>
        client == _client && state.phase == OskDictationPhase.listening;
    _noticeTimer?.cancel();
    state = const OskDictation(phase: OskDictationPhase.starting);
    try {
      if (await client.discoverRunningOrigin(paths) == null &&
          !await client.launchT3Code(paths, window: false)) {
        throw StateError('Сервер T3 Code не запустился');
      }
      if (client != _client) return;
      await client.startVoiceStream(
        paths,
        voiceModelId: ref.read(shellSettingsProvider).t3Code.voiceModelId,
        onTranscript: (committed, tentative) {
          if (!listens()) return;
          final heard = '$committed $tentative'.trim();
          if (heard != state.heard) waitForWords();
          state = OskDictation(
            phase: state.phase,
            heard: heard,
            level: state.level,
          );
        },
        onLevel: (level) {
          if (!listens()) return;
          state = OskDictation(
            phase: state.phase,
            heard: state.heard,
            level: level,
          );
        },
        // Когда диктовка уже заканчивается, клиент распознаёт запись заново.
        onError: (message) {
          if (listens()) _fail(message);
        },
      );
      if (client != _client) return;
      state = const OskDictation(phase: OskDictationPhase.listening);
      waitForWords();
    } catch (error) {
      debugPrint('OSK dictation failed to start: $error');
      if (client != _client) return;
      _fail(error is StateError ? error.message : 'Микрофон не включился');
    }
  }

  Future<void> _finish(ValueChanged<String> onText) async {
    final client = _client!;
    final heard = state.heard;
    _silenceTimer?.cancel();
    state = OskDictation(phase: OskDictationPhase.finishing, heard: heard);
    final text = await client.finishVoiceStream(
      ref.read(oskDictationInstallProvider)!,
    );
    if (client != _client) return;
    final typed = text.isEmpty ? heard : text;
    if (typed.isEmpty) {
      _fail('Речь не распознана');
      return;
    }
    _release();
    state = const OskDictation();
    onText(typed);
  }

  void cancel() {
    if (!state.active) return;
    _release();
    // Панель отменяет диктовку и посреди сборки кадра, а менять состояние
    // тогда нельзя.
    scheduleMicrotask(() {
      if (ref.mounted && _client == null) state = const OskDictation();
    });
  }

  void _fail(String notice) {
    _release();
    state = OskDictation(notice: notice);
    _noticeTimer = Timer(_noticeTime, () => state = const OskDictation());
  }

  void _release() {
    _silenceTimer?.cancel();
    unawaited(_client?.dispose());
    _client = null;
  }
}
