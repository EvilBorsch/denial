import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../speech/speech_recognizer.dart';
import 'osk_dictation.dart';

final oskDictationProvider =
    NotifierProvider<OskDictationController, OskDictation>(
      OskDictationController.new,
    );

/// Диктовка с экранной клавиатуры: GigaAM превращает речь в текст, который
/// клавиатура печатает туда, где стоит курсор.
class OskDictationController extends Notifier<OskDictation> {
  static const _noticeTime = Duration(seconds: 4);

  /// Столько клавиатура ждёт новых слов, прежде чем закончить самой: пока она
  /// слушает, экран не гаснет.
  static const _silenceTime = Duration(seconds: 30);

  /// Идущая диктовка.
  SpeechSession? _session;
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
    void waitForWords() {
      _silenceTimer?.cancel();
      _silenceTimer = Timer(_silenceTime, () => unawaited(_finish(onText)));
    }

    _noticeTimer?.cancel();
    state = const OskDictation(phase: OskDictationPhase.starting);
    final session = _session = ref
        .read(speechRecognizerProvider)
        .listen(
          onHeard: (heard) {
            waitForWords();
            state = OskDictation(
              phase: state.phase,
              heard: heard,
              level: state.level,
            );
          },
          onLevel: (level) => state = OskDictation(
            phase: state.phase,
            heard: state.heard,
            level: level,
          ),
          onError: (message) {
            final heard = state.heard;
            _fail(message);
            if (heard.isNotEmpty) onText(heard);
          },
        );
    try {
      await session.started;
    } on StateError catch (error) {
      if (session == _session) _fail(error.message);
      return;
    }
    if (session != _session) return;
    state = const OskDictation(phase: OskDictationPhase.listening);
    waitForWords();
  }

  Future<void> _finish(ValueChanged<String> onText) async {
    final session = _session!;
    _silenceTimer?.cancel();
    state = OskDictation(
      phase: OskDictationPhase.finishing,
      heard: state.heard,
    );
    final text = await session.finish();
    if (session != _session) return;
    if (text.isEmpty) {
      _fail('Речь не распознана');
      return;
    }
    _release();
    state = const OskDictation();
    onText(text);
  }

  void cancel() {
    if (!state.active) return;
    _release();
    // Панель отменяет диктовку и посреди сборки кадра, а менять состояние
    // тогда нельзя.
    scheduleMicrotask(() {
      if (ref.mounted && _session == null) state = const OskDictation();
    });
  }

  void _fail(String notice) {
    _release();
    state = OskDictation(notice: notice);
    _noticeTimer = Timer(_noticeTime, () => state = const OskDictation());
  }

  void _release() {
    _silenceTimer?.cancel();
    _session?.cancel();
    _session = null;
  }
}
