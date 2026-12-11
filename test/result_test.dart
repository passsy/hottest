import 'package:hottest/src/run/result.dart';
import 'package:test/test.dart';

void main() {
  test('names a setting an earlier test left behind', () {
    final lines = differingSettings(
      alone: const {},
      inOrder: const {
        'view.devicePixelRatio': ['3.0', '1.0'],
      },
    );
    expect(lines, ['view.devicePixelRatio: 3.0 alone, 1.0 after the tests before it']);
  });

  test('leaves out a setting both runs started with', () {
    final lines = differingSettings(
      alone: const {
        'timeDilation': ['1.0', '2.0'],
      },
      inOrder: const {
        'timeDilation': ['1.0', '2.0'],
        'view.devicePixelRatio': ['3.0', '1.0'],
      },
    );
    expect(lines, ['view.devicePixelRatio: 3.0 alone, 1.0 after the tests before it']);
  });

  test('says not set for a setting only one run had', () {
    final lines = differingSettings(
      alone: const {},
      inOrder: const {
        'surface size': [null, 'BoxConstraints(w=100.0, h=100.0)'],
      },
    );
    expect(lines, ['surface size: not set alone, BoxConstraints(w=100.0, h=100.0) after the tests before it']);
  });

  test('compares a setting a run put back to not set', () {
    final lines = differingSettings(
      alone: const {
        'surface size': [null, 'BoxConstraints(w=100.0, h=100.0)'],
      },
      inOrder: const {
        'surface size': ['BoxConstraints(w=100.0, h=100.0)', null],
      },
    );
    expect(lines, ['surface size: BoxConstraints(w=100.0, h=100.0) alone, not set after the tests before it']);
  });

  test('is empty when nothing differs', () {
    expect(differingSettings(alone: const {}, inOrder: const {}), isEmpty);
  });
}
