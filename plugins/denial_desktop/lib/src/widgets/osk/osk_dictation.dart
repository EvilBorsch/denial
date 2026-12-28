import 'package:flutter/foundation.dart';

enum OskDictationPhase { idle, starting, listening, finishing }

/// Диктовка, как её показывает полоса подсказок клавиатуры.
@immutable
class OskDictation {
  const OskDictation({
    this.phase = OskDictationPhase.idle,
    this.heard = '',
    this.level = 0,
    this.notice,
  });

  final OskDictationPhase phase;

  /// Что распознано к этому времени.
  final String heard;

  /// Громкость голоса, от 0 до 1.
  final double level;

  /// Почему диктовка не удалась.
  final String? notice;

  bool get active => phase != OskDictationPhase.idle;
}
