import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:denial_desktop/src/speech/speech_recognizer.dart';

/// sber-whisper-asr на GigaAM v4 с его протоколом: команды и события — JSON по
/// строкам. События сняты с настоящего процесса на планшете.
class FakeSpeechRecognizer {
  late final recognizer = SpeechRecognizer(startProcess: _start);

  /// Пакет стоит, и systemd-run может его запустить.
  bool starts = true;
  bool microphoneWorks = true;
  String result = 'Привет, буду через 10 минут.';

  /// Пока GigaAM загружается, запись не начинается.
  Completer<void>? warmup;

  /// Запись остановлена, но ещё распознаётся.
  Completer<void>? transcription;

  int launches = 0;
  int? _recording;
  _FakeProcess? _process;
  int _wakeLocks = 0;

  bool get running => _process != null;
  bool get recording => _recording != null;
  bool get screenKeptOn => _wakeLocks > 0;

  void hear(String text, {int? session}) => _emit({
    'event': 'partial_transcript',
    'session_id': session ?? _recording,
    'text': text,
  });

  /// 33 мс голоса.
  void voice(double level) => _emit({
    'event': 'audio_level',
    'session_id': _recording,
    'level': level,
    'bands': [level, level, level, level, level],
  });

  /// Пять минут без диктовок.
  void unloadModel() => _emit({'event': 'model_unloaded'});

  void crash() => _process!.exit();

  void _emit(Map<String, Object?> event) => _process?.emit(event);

  Future<Process> _start(String executable, List<String> arguments) async {
    if (executable == 'systemd-inhibit') {
      _wakeLocks += 1;
      return _FakeProcess(onExit: () => _wakeLocks -= 1);
    }
    if (!starts) {
      throw ProcessException(executable, arguments, 'No such file', 2);
    }
    launches += 1;
    late final _FakeProcess process;
    return process = _process = _FakeProcess(
      onLine: _handle,
      onExit: () {
        if (_process == process) _process = null;
        _recording = null;
      },
    );
  }

  Future<void> _handle(String line) async {
    final command = jsonDecode(line) as Map<String, dynamic>;
    final session = command['session_id'] as int?;
    switch (command['command']) {
      case 'init':
        _emit({'event': 'ready', 'model': 'gigaam-v4-e2e-rnnt'});
        _emit({
          'event': 'model_loading',
          'model': 'gigaam-v4-e2e-rnnt',
          'stage': 'loading',
        });
      case 'start_recording':
        if (!microphoneWorks) {
          _emit({
            'event': 'error',
            'session_id': session,
            'code': 'microphone',
            'message': 'Microphone error: Error querying device -1',
          });
          return;
        }
        _recording = session;
        await warmup?.future;
        if (_recording == session) {
          _emit({'event': 'recording_started', 'session_id': session});
        }
      case 'stop_and_transcribe':
        _recording = null;
        _emit({'event': 'recording_stopped', 'session_id': session});
        await transcription?.future;
        _emit({
          'event': 'final_transcript',
          'session_id': session,
          'text': result,
        });
      case 'cancel_current':
        if (_recording == session) _recording = null;
        _emit({'event': 'job_cancelled', 'session_id': session});
    }
  }
}

class _FakeProcess implements Process {
  _FakeProcess({required this.onExit, void Function(String line)? onLine}) {
    _input.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(onLine, onDone: exit);
  }

  final void Function() onExit;
  final _input = StreamController<List<int>>(sync: true);
  final _output = StreamController<List<int>>();

  @override
  late final IOSink stdin = IOSink(_input);

  @override
  Stream<List<int>> get stdout => _output.stream;

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  void emit(Map<String, Object?> event) =>
      _output.add(utf8.encode('${jsonEncode(event)}\n'));

  void exit() {
    if (_output.isClosed) return;
    unawaited(_output.close());
    onExit();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
