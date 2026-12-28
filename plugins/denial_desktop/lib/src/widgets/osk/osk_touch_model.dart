import 'dart:math' as math;
import 'dart:ui';

/// Решает, в какую клавишу целился палец. Учитывает место касания, привычный
/// промах руки и то, какая буква вероятнее следующей.
///
/// Расстояния измеряются в клавишах: единица — от центра буквы до центра
/// соседней.
class OskTouchModel {
  /// Ближе этого к середине клавиша всегда печатает себя, даже если такой
  /// буквы в слове не бывает.
  static const core = 0.3;

  /// Разброс касаний вокруг середины клавиши.
  static const _spread = 0.2;

  /// Доля слов, которых нет в словаре: в них любая буква возможна.
  static const _unknownWords = 0.1;

  static const _learningRate = 0.03;
  static const _maxDrift = 0.2;

  Offset _leftDrift = Offset.zero;
  Offset _rightDrift = Offset.zero;

  /// Насколько рука обычно промахивается мимо середины клавиши: у каждой
  /// половины клавиатуры свой палец.
  Offset drift({required bool left}) => left ? _leftDrift : _rightDrift;

  /// Запоминает, где палец коснулся напечатанной клавиши относительно её
  /// середины.
  void learn(Offset miss, {required bool left}) {
    double follow(double drift, double miss) =>
        (drift + (miss - drift) * _learningRate)
            .clamp(-_maxDrift, _maxDrift)
            .toDouble();
    final before = drift(left: left);
    final after = Offset(
      follow(before.dx, miss.dx),
      follow(before.dy, miss.dy),
    );
    if (left) {
      _leftDrift = after;
    } else {
      _rightDrift = after;
    }
  }

  /// Самая вероятная из [keys] для пальца, который коснулся [touched].
  /// [distance] — от касания до середины клавиши, [share] — доля случаев, в
  /// которых дальше нажимают её.
  K choose<K>(
    K touched,
    Iterable<K> keys, {
    required double Function(K key) distance,
    required double Function(K key) share,
  }) {
    if (distance(touched) < core) return touched;
    double score(K key) {
      final off = distance(key) / _spread;
      return math.log(share(key) * (1 - _unknownWords) + _unknownWords / 32) -
          off * off / 2;
    }

    var best = touched;
    var bestScore = score(touched);
    for (final key in keys) {
      if (distance(key) >= 1) continue;
      final keyScore = score(key);
      if (keyScore > bestScore) {
        best = key;
        bestScore = keyScore;
      }
    }
    return best;
  }
}
