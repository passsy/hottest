import 'package:hottest/src/cli/options.dart';
import 'package:test/test.dart';

void main() {
  test('timeline output is opt-in and accepts a custom path', () {
    expect(Options.parse([]).timelinePath, isNull);
    expect(Options.parse(['--timeline']).timelinePath, 'build/hottest/timeline.html');
    expect(Options.parse(['--timeline', '--no-timeline']).timelinePath, isNull);
    expect(Options.parse(['--timeline-path=report.html']).timelinePath, 'report.html');
  });

  test('--isolation is file by default, test on request, and rejects anything else', () {
    expect(Options.parse([]).isolation, Isolation.file);
    expect(Options.parse(['--isolation=file']).isolation, Isolation.file);
    expect(Options.parse(['--isolation=test']).isolation, Isolation.test);
    expect(() => Options.parse(['--isolation=none']), throwsA(isA<UsageException>()));
  });

  test('--isolate-fonts is off by default and can be toggled', () {
    expect(Options.parse([]).isolateFonts, isFalse);
    expect(Options.parse(['--isolate-fonts']).isolateFonts, isTrue);
    expect(Options.parse(['--isolate-fonts', '--no-isolate-fonts']).isolateFonts, isFalse);
  });
}
