import 'package:denial_desktop/src/state/left_app.dart';
import 'package:flutter_test/flutter_test.dart';

/// Matches [LeftApps] by content: records compare their lists and sets by
/// identity.
Matcher leaves({List<int> minimize = const [], Set<int> held = const {}}) =>
    isA<LeftApps>()
        .having((left) => left.minimize, 'minimize', minimize)
        .having((left) => left.held, 'held', held);

void main() {
  // Window 2 is a dialog of app 1, 3 a dialog of that dialog; 4 is another app.
  int? parentOf(int window) => switch (window) {
    2 => 1,
    3 => 2,
    _ => null,
  };

  LeftApps leave(int? previous, int? front, [Set<int> held = const {}]) =>
      leaveApps(
        previous: previous,
        front: front,
        held: held,
        parentOf: parentOf,
      );

  test('an app left for another app is minimized', () {
    expect(leave(1, 4), leaves(minimize: [1]));
  });

  test('an app left for home is minimized', () {
    expect(leave(4, null), leaves(minimize: [4]));
  });

  test('an app runs on behind its dialog', () {
    expect(leave(1, 2), leaves(held: {1}));
  });

  test('a dialog of a dialog holds both', () {
    expect(leave(2, 3, {1}), leaves(held: {1, 2}));
  });

  test('the dialog closing brings its app back without minimizing it', () {
    expect(leave(2, 1, {1}), leaves(minimize: [2]));
  });

  test('leaving the dialog for another app minimizes both', () {
    expect(leave(2, 4, {1}), leaves(minimize: [1, 2]));
  });

  test('a dialog that loses its parent leaves its app minimized', () {
    final left = leaveApps(
      previous: 2,
      front: 2,
      held: {1},
      parentOf: (_) => null,
    );
    expect(left, leaves(minimize: [1]));
  });

  test('nothing changes while the same window stays in front', () {
    expect(leave(4, 4), leaves());
    expect(leave(2, 2, {1}), leaves(held: {1}));
  });
}
