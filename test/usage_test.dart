import 'package:hottest/src/cli/usage.dart';
import 'package:test/test.dart';

void main() {
  test('help wraps at 80 columns and bolds options only when asked', () {
    final plain = usage(bold: false);
    expect(plain.split('\n').where((line) => line.length > 80), isEmpty);
    expect(plain, isNot(contains('\x1B')));
    expect(plain, contains('\n  --watch\n    Keep running: hot reload saved files and rerun.\n'));
    expect(usage(bold: true), contains('\n  \x1B[1m--watch\x1B[0m\n'));
  });
}
