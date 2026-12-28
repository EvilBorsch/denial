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

/// Свой клиент: запись запроса к T3 Code и диктовка не мешают друг другу.
final oskDictationClientProvider = Provider<T3CodeClient>((ref) {
  final client = T3CodeClient();
  ref.onDispose(client.dispose);
  return client;
});

final oskDictationProvider =
    NotifierProvider<OskDictationController, OskDictation>(
      OskDictationController.new,
    );

/// Диктовка с экранной клавиатуры: GigaAM на сервере T3 Code превращает речь в
/// текст, который клавиатура печатает туда, где стоит курсор.
class OskDictationController extends Notifier<OskDictation> {
  static const _noticeTime = Duration(seconds: 4);

  /// Номер диктовки: у отменённой ответы сервера уже никому не нужны.
  int _session = 0;
  Timer? _noticeTimer;

  @override
  OskDictation build() {
    ref.onDispose(() => _noticeTimer?.cancel());
    return const OskDictation();
  }

  /// Начинает слушать, а если уже слушает — заканчивает и возвращает
  /// распознанный текст. Нажатие во время подготовки отменяет её.
  Future<String> toggle() async {
    switch (state.phase) {
      case OskDictationPhase.idle:
        await _start();
      case OskDictationPhase.listening:
        return _finish();
      case OskDictationPhase.starting:
        await cancel();
      case OskDictationPhase.finishing:
        break;
    }
    return '';
  }

  Future<void> _start() async {
    final paths = ref.read(oskDictationInstallProvider);
    if (paths == null) return;
    final client = ref.read(oskDictationClientProvider);
    final session = ++_session;
    bool current() => ref.mounted && session == _session;
    _noticeTimer?.cancel();
    state = const OskDictation(phase: OskDictationPhase.starting);
    try {
      if (await client.discoverRunningOrigin(paths) == null &&
          !await client.launchT3Code(paths, window: false)) {
        if (current()) _fail('Сервер T3 Code не запустился');
        return;
      }
      if (!current()) return;
      await client.startVoiceStream(
        paths,
        voiceModelId: ref.read(shellSettingsProvider).t3Code.voiceModelId,
        onTranscript: (committed, tentative) {
          if (!current() || state.phase != OskDictationPhase.listening) return;
          state = OskDictation(
            phase: state.phase,
            heard: '$committed $tentative'.trim(),
            level: state.level,
          );
        },
        onLevel: (level) {
          if (!current() || state.phase != OskDictationPhase.listening) return;
          state = OskDictation(
            phase: state.phase,
            heard: state.heard,
            level: level,
          );
        },
        onError: (message) {
          if (!current()) return;
          unawaited(client.cancelVoiceStream());
          _fail(message);
        },
      );
      if (current()) {
        state = const OskDictation(phase: OskDictationPhase.listening);
      } else {
        await client.cancelVoiceStream();
      }
    } catch (error) {
      debugPrint('OSK dictation failed to start: $error');
      if (!current()) return;
      _fail(error is StateError ? error.message : 'Микрофон не включился');
    }
  }

  Future<String> _finish() async {
    final session = _session;
    final heard = state.heard;
    state = OskDictation(phase: OskDictationPhase.finishing, heard: heard);
    final text = await ref
        .read(oskDictationClientProvider)
        .finishVoiceStream(ref.read(oskDictationInstallProvider)!);
    if (!ref.mounted || session != _session) return '';
    final typed = text.isEmpty ? heard : text;
    if (typed.isEmpty) {
      _fail('Речь не распознана');
    } else {
      state = const OskDictation();
    }
    return typed;
  }

  Future<void> cancel() async {
    if (!state.active) return;
    _session += 1;
    await ref.read(oskDictationClientProvider).cancelVoiceStream();
    if (ref.mounted) state = const OskDictation();
  }

  void _fail(String notice) {
    _session += 1;
    state = OskDictation(notice: notice);
    _noticeTimer = Timer(_noticeTime, () => state = const OskDictation());
  }
}
