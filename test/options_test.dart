import 'package:hottest/src/cli/options.dart';
import 'package:test/test.dart';

void main() {
  test('--isolation is test by default, file on request, and rejects anything else', () {
    expect(Options.parse([]).isolation, Isolation.test);
    expect(Options.parse(['--isolation=test']).isolation, Isolation.test);
    expect(Options.parse(['--isolation=file']).isolation, Isolation.file);
    expect(() => Options.parse(['--isolation=none']), throwsA(isA<UsageException>()));
  });

  test('--isolate-fonts is off by default and can be toggled', () {
    expect(Options.parse([]).isolateFonts, isFalse);
    expect(Options.parse(['--isolate-fonts']).isolateFonts, isTrue);
    expect(Options.parse(['--isolate-fonts', '--no-isolate-fonts']).isolateFonts, isFalse);
  });
}
