import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/cli/usage.dart';
import 'package:test/test.dart';

void main() {
  test('the README contains the plain help text', () {
    final readme = File('README.md').readAsStringSync().replaceAll('\r\n', '\n');
    expect(readme, contains('```text\n${usage(bold: false)}```'));
  });

  test('help lists all public options and aliases', () {
    final plain = usage(bold: false);
    final names = RegExp('--[a-z0-9-]+').allMatches(plain).map((match) => match[0]).toSet();
    final options = {...valueOptions, ...sdkFlags, ...argumentSpec.aliases.keys}..remove('fill-package-kernels-after');
    for (final option in options) {
      expect(names, contains('--$option'));
    }
    for (final flag in flagOptions) {
      expect(names, anyOf(contains('--$flag'), contains('--no-$flag')));
    }
    for (final letter in argumentSpec.abbreviations.keys) {
      expect(plain, contains('  -$letter, '));
    }
  });

  test('help wraps at 80 columns and bolds options only when asked', () {
    final plain = usage(bold: false);
    expect(plain.split('\n').where((line) => line.length > 80), isEmpty);
    expect(plain, isNot(contains('\x1B')));
    expect(plain, contains('\n  hottest --skip-unchanged --isolation=test [paths...]\n'));
    expect(plain, contains('\n  --watch\n    Keep running: hot reload saved files and rerun.\n'));
    expect(usage(bold: true), contains('\n  \x1B[1m--watch\x1B[0m\n'));
  });
}
