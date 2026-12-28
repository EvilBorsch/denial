import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Icons;

import '../support/osk_typing.dart';

/// Сколько касаний печатают не то, что задумано. Настоящая клавиатура, а
/// палец — модель: он целится в середину клавиши и промахивается по
/// нормальному закону. Запуск — см. README.md рядом.
void main() {
  final table = Platform.environment['OSK_NEXT_LETTERS'];
  final corpus = Platform.environment['OSK_TEXT'];

  testWidgets(
    'промахи при наборе сообщений',
    (tester) async {
      final next = <String, Map<String, double>>{
        for (final line in File(table!).readAsLinesSync())
          if (line.split('\t') case [final word, ...final letters])
            word: {
              for (final letter in letters)
                if (letter.isNotEmpty)
                  letter[0]: double.parse(letter.substring(1)),
            },
      };
      final text = File(corpus!)
          .readAsStringSync()
          .toLowerCase()
          .replaceAll('ё', 'е')
          .replaceAll('ъ', 'ь')
          .replaceAll(RegExp('[^а-я,. ]+'), ' ')
          .replaceAll(RegExp(' +'), ' ')
          .trim();
      final typing = OskTyping(tester, nextLetters: (word) => next[word]);
      await typing.open();
      final backspace = tester.getCenter(find.byIcon(Icons.backspace_rounded));

      // Разброс пальца и привычный промах вниз, в клавишах.
      for (final (spread, low) in [(0.15, 0.05), (0.2, 0.1), (0.25, 0.15)]) {
        final random = math.Random(7);
        double gaussian() =>
            math.sqrt(-2 * math.log(1 - random.nextDouble())) *
            math.cos(2 * math.pi * random.nextDouble());
        var misses = 0;
        final wrong = <String, int>{};
        await typing.focus();
        for (final key in text.split('')) {
          final before = typing.text;
          final touch = typing.near(
            key,
            x: gaussian() * spread,
            y: low + gaussian() * spread,
          );
          await typing.tap(touch);
          if (typing.text.toLowerCase() == before.toLowerCase() + key) continue;
          misses += 1;
          final printed = typing.text.length > before.length
              ? typing.text.substring(before.length)
              : 'ничего';
          wrong.update(
            '$key→$printed',
            (count) => count + 1,
            ifAbsent: () => 1,
          );
          // Shift, Super или другой слой: второе нажатие возвращает всё назад.
          if (printed == 'ничего') {
            await typing.tap(touch, pause: const Duration(seconds: 1));
          }
          while (typing.text.length > before.length) {
            await typing.tap(backspace);
          }
          typing.text = before;
          await typing.tap(typing.keyCenter(key));
        }
        final share = (100 * misses / text.length).toStringAsFixed(2);
        final frequent = wrong.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));
        // ignore: avoid_print
        print(
          'ACCURACY разброс $spread, ниже на $low: $misses из ${text.length} '
          '($share %) ${frequent.take(6).map((e) => '${e.key}×${e.value}')}',
        );
      }
      await typing.close();
    },
    skip: table == null || corpus == null,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
