import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef ProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments,
);

const _recognizerPath = '/usr/bin/sber-whisper-asr';

/// Стоит ли пакет sber-whisper-asr. Без него голосового ввода нет.
final speechRecognizerInstalledProvider = Provider<bool>(
  (ref) => File(_recognizerPath).existsSync(),
);

final speechRecognizerProvider = Provider<SpeechRecognizer>((ref) {
  final recognizer = SpeechRecognizer();
  ref.onDispose(recognizer.dispose);
  return recognizer;
});

/// Процесс sber-whisper-asr: слушает микрофон и превращает речь в текст на
/// GigaAM v4.
///
/// Он один на всю оболочку. Запускается с первой диктовкой и живёт, пока держит
/// в памяти модель: через пять минут без диктовок он выгружает её сам.
class SpeechRecognizer {
  SpeechRecognizer({this.startProcess = Process.start});

  /// Уровень громкости приходит 30 раз в секунду, а столбики волны сдвигаются
  /// на каждый: показываем пять.
  static const _levelsPerShown = 6;

  final ProcessStarter startProcess;
  Future<Process>? _process;

  /// Держит экран включённым: говорят, не касаясь его.
  Future<Process>? _wakeLock;
  SpeechSession? _session;
  int _sessions = 0;
  int _levels = 0;

  /// Начинает слушать. Микрофон один: прежняя диктовка прерывается, а если её
  /// запись уже распознаётся, то новая не начинается.
  SpeechSession listen({
    required void Function(String heard) onHeard,
    required void Function(double level) onLevel,
    required void Function(String message) onError,
  }) {
    final session = SpeechSession._(
      this,
      ++_sessions,
      onHeard,
      onLevel,
      onError,
    );
    final previous = _session;
    if (previous?._text != null) {
      session._started.completeError(StateError('Распознаю предыдущую запись'));
      return session;
    }
    previous?._fail('Микрофон занят другой диктовкой');
    _session = session;
    unawaited(_begin(session));
    return session;
  }

  void dispose() {
    _session?.cancel();
    _quit();
  }

  Future<void> _begin(SpeechSession session) async {
    try {
      await (_process ??= _launch());
    } on ProcessException {
      _process = null;
      session._fail('Распознаватель речи не запустился');
      return;
    }
    if (session != _session) return;
    _send({'command': 'start_recording', 'session_id': session._id});
  }

  /// Процесс живёт в app.slice: защита памяти сеанса deniald не для него.
  Future<Process> _launch() async {
    final process = await startProcess('/usr/bin/systemd-run', const [
      '--user',
      '--scope',
      '--quiet',
      '--slice=app.slice',
      '--property=CollectMode=inactive-or-failed',
      '--',
      _recognizerPath,
    ]);
    process.stdin.done.ignore();
    unawaited(process.stderr.drain<void>());
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) => _handle(jsonDecode(line) as Map<String, dynamic>),
          onDone: () => _process?.then((current) {
            if (current != process) return;
            _process = null;
            _session?._fail('Распознаватель речи остановился');
          }).ignore(),
        );
    for (final command in const [
      {
        'command': 'set_config',
        'config': {'live_transcript': true},
      },
      {'command': 'init'},
    ]) {
      process.stdin.writeln(jsonEncode(command));
    }
    return process;
  }

  void _send(Map<String, Object> command) => _process
      ?.then((process) => process.stdin.writeln(jsonEncode(command)))
      .ignore();

  /// Процесс завершается сам, когда ему больше неоткуда ждать команд.
  void _quit() {
    _process?.then((process) => process.stdin.close()).ignore();
    _process = null;
  }

  void _handle(Map<String, dynamic> event) {
    final session = _session;
    switch (event['event']) {
      case 'model_unloaded' when session == null:
        _quit();
      case 'model_load_failed':
        session?._fail('GigaAM не загрузилась');
        _quit();
      case _ when session == null || event['session_id'] != session._id:
        break;
      case 'recording_started':
        _wakeLock = startProcess('systemd-inhibit', const [
          '--what=idle',
          '--who=Denial',
          '--why=Голосовой ввод',
          'cat',
        ])..ignore();
        session._started.complete();
      case 'audio_level':
        if (_levels++ % _levelsPerShown == 0) {
          session._onLevel((event['level'] as num).toDouble());
        }
      case 'partial_transcript':
        session._hear(event['text'] as String);
      case 'final_transcript':
        session._complete(event['text'] as String);
      case 'error':
        session._fail(switch (event['code']) {
          'microphone' => 'Микрофон не включился',
          'no_audio' => 'Микрофон молчит',
          'model' => 'GigaAM не загрузилась',
          _ => 'Речь не распозналась',
        });
    }
  }

  void _releaseWakeLock() {
    _wakeLock?.then((lock) => lock.stdin.close()).ignore();
    _wakeLock = null;
  }
}

/// Одна диктовка.
class SpeechSession {
  SpeechSession._(
    this._recognizer,
    this._id,
    this._onHeard,
    this._onLevel,
    this._onError,
  );

  final SpeechRecognizer _recognizer;
  final int _id;
  final void Function(String heard) _onHeard;
  final void Function(double level) _onLevel;
  final void Function(String message) _onError;
  final _started = Completer<void>();
  Completer<String>? _text;
  String _heard = '';

  /// Микрофон включён, можно говорить. Иначе [StateError] с объяснением.
  Future<void> get started => _started.future;

  /// Перестаёт слушать и отдаёт весь текст. Если распознать запись целиком не
  /// вышло, то услышанное по ходу речи, а если не было и его, то пустой.
  Future<String> finish() {
    _recognizer
      .._send({'command': 'stop_and_transcribe', 'session_id': _id})
      .._releaseWakeLock();
    return (_text = Completer<String>()).future;
  }

  void cancel() {
    if (_recognizer._session != this) return;
    _recognizer._send({'command': 'cancel_current', 'session_id': _id});
    _end();
  }

  void _hear(String heard) {
    if (_text == null) _onHeard(_heard = heard);
  }

  void _complete(String text) {
    _end();
    _text!.complete(text.isEmpty ? _heard : text);
  }

  void _fail(String message) {
    _end();
    final text = _text;
    if (text != null) {
      text.complete(_heard);
    } else if (_started.isCompleted) {
      _onError(message);
    } else {
      _started.completeError(StateError(message));
    }
  }

  void _end() {
    _recognizer
      .._session = null
      .._releaseWakeLock();
  }
}
