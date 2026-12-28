import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Icons;

import '../support/osk_typing.dart';

/// Доли букв после начал слов из словарей en и ru, округлённо
/// (`denial-predict --lang en,ru next`).
const _nextLetters = {
  '': {'п': 0.066, 'с': 0.05, 'о': 0.035, 'в': 0.033, 'н': 0.029, 'и': 0.021},
  'п': {'о': 0.42, 'р': 0.34, 'е': 0.08, 'а': 0.06, 'и': 0.03, 'у': 0.02},
  'пр': {'о': 0.51, 'и': 0.27, 'е': 0.15, 'а': 0.04, 'я': 0.01},
  'при': {' ': 0.15, 'н': 0.15, 'в': 0.09, 'м': 0.08, 'с': 0.08, 'е': 0.02},
  'прив': {'е': 0.42, 'ы': 0.21, 'я': 0.1, 'о': 0.09, 'л': 0.05},
  'приве': {'л': 0.35, 'т': 0.22, 'д': 0.21, 'з': 0.08, 'с': 0.08},
  'привет': {' ': 0.46, 'с': 0.3, 'и': 0.1, 'о': 0.05},
};

void main() {
  Future<OskTyping> open(WidgetTester tester) async {
    final typing = OskTyping(tester, nextLetters: (word) => _nextLetters[word]);
    await typing.open();
    return typing;
  }

  testWidgets('касание между клавишами печатает букву, которая продолжает '
      'слово, а середина клавиши — всегда её саму', (tester) async {
    final typing = await open(tester);
    // Чуть правее границы «т» и «ь».
    final edge = typing.near('т', x: 0.56);

    await typing.type('приве');
    await typing.tap(edge);
    expect(typing.text, 'привет');

    await typing.focus();
    await typing.type('приве');
    await typing.tap(typing.keyCenter('ь'));
    expect(typing.text, 'привеь');

    // Слов на «ззз» нет: подсказать нечего.
    await typing.focus();
    await typing.type('ззз');
    await typing.tap(edge);
    expect(typing.text, 'зззь');

    // Поле пароля и терминал получают ровно то, чего коснулись.
    for (final purpose in [8, 13]) {
      await typing.focus(purpose: purpose);
      await typing.type('приве');
      await typing.tap(edge);
      expect(typing.text, 'привеь');
    }
    await typing.close();
  });

  testWidgets('палец, который опустился раньше ответа о слове, получает свою '
      'букву, когда ответ приходит', (tester) async {
    final typing = await open(tester);
    await typing.type('прив');
    typing.answersAtOnce = false;
    final first = await typing.press(typing.keyCenter('е'));
    typing.clock += const Duration(milliseconds: 90);
    final second = await typing.press(typing.near('т', x: 0.56));
    expect(typing.text, 'приве');
    typing.answer();
    await typing.lift(first);
    await typing.lift(second);
    expect(typing.text, 'привет');
    await typing.close();
  });

  testWidgets('словари загрузились после первых слов: начало следующего слова '
      'уже угадывается', (tester) async {
    final typing = OskTyping(
      tester,
      nextLetters: (word) => word.isEmpty ? const {'п': 0.9, 'а': 0.02} : null,
    );
    typing.answersAtOnce = false;
    await typing.open();
    typing.forgetQuestions();
    await typing.type('да');
    typing.forgetQuestions();
    typing.answersAtOnce = true;
    await typing.type(' ');
    await tester.pump();
    await typing.tap(typing.near('а', x: 0.52));
    expect(typing.text, 'да п');
    await typing.close();
  });

  testWidgets('край Backspace и пробела не съедает букву, которая продолжает '
      'слово', (tester) async {
    final typing = await open(tester);
    await typing.type('приве');
    await typing.tap(typing.near('т', y: 0.56));
    expect(typing.text, 'привет');
    await typing.tap(typing.keyCenter('т').translate(0, typing.rowPitch));
    expect(typing.text, 'привет ');
    await typing.tap(tester.getCenter(find.byIcon(Icons.backspace_rounded)));
    expect(typing.text, 'привет');
    await typing.close();
  });

  testWidgets('смазанное короткое касание печатает клавишу, на которую палец '
      'опустился, а долгое — ту, на которую он перешёл', (tester) async {
    final typing = await open(tester);
    final from = typing.keyCenter('ы');
    final to = typing.near('ы', x: 0.9);
    await typing.drag(from, to, const Duration(milliseconds: 80));
    expect(typing.text, 'ы');
    await typing.drag(from, to, const Duration(milliseconds: 400));
    expect(typing.text, 'ыв');
    await typing.close();
  });

  testWidgets('посреди быстрого набора росчерк начинается дальше', (
    tester,
  ) async {
    final typing = await open(tester);
    final from = typing.keyCenter('ы');
    final to = typing.near('ы', x: 1.5);
    await typing.type('з');
    await typing.drag(from, to, const Duration(milliseconds: 80));
    expect(typing.swipes, 0);
    expect(typing.text, 'зы');

    typing.clock += const Duration(seconds: 1);
    await typing.drag(from, to, const Duration(milliseconds: 80));
    expect(typing.swipes, 1);
    await typing.close();
  });

  testWidgets('пробел есть под каждым большим пальцем', (tester) async {
    final typing = await open(tester);
    final spaces = find.text('Русская');
    expect(spaces, findsNWidgets(2));
    final left = tester.getCenter(spaces.first);
    final right = tester.getCenter(spaces.last);
    expect(left.dx, lessThan(OskTyping.size.width / 2));
    expect(right.dx, greaterThan(OskTyping.size.width / 2));
    await typing.tap(left);
    await typing.tap(right);
    expect(typing.text, '  ');
    await typing.close();
  });

  testWidgets('клавиатура привыкает к руке, которая попадает ниже клавиш', (
    tester,
  ) async {
    final typing = await open(tester);
    // Ниже границы рядов: под «г» и «ш» лежит «р».
    final low = typing.near('г', y: 0.54);
    await typing.type('ззз');
    await typing.tap(low);
    expect(typing.text, isNot('зззг'));

    await typing.focus();
    for (var count = 0; count < 60; count++) {
      await typing.tap(typing.near('х', y: 0.25));
    }
    await typing.focus();
    await typing.type('ззз');
    await typing.tap(low);
    expect(typing.text, 'зззг');
    await typing.close();
  });
}
