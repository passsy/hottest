import 'package:hottest/src/report/console.dart';
import 'package:test/test.dart';

void main() {
  test('isolateFilesHint suggests --isolation=file and notes the shared-state trade-off', () {
    final hint = isolateFilesHint(ranTests: 5882, fileCount: 31, testBodyMs: 360, testsPhaseMs: 2900, flutter: false);
    expect(hint, contains('--isolation=file'));
    expect(hint, contains('5882 small tests'));
    expect(hint, contains('<1ms'));
    expect(hint, contains('shared state'));
  });

  test('isolateFilesHint stays silent for fast small suites, slow tests, or 1-test-per-file suites', () {
    // Already fast (<2s).
    expect(isolateFilesHint(ranTests: 500, fileCount: 10, testBodyMs: 50, testsPhaseMs: 1200, flutter: false), isNull);
    // Medium and heavy tests, 44ms and 161ms on average.
    expect(
      isolateFilesHint(ranTests: 543, fileCount: 45, testBodyMs: 23700, testsPhaseMs: 7200, flutter: false),
      isNull,
    );
    expect(
      isolateFilesHint(ranTests: 3225, fileCount: 263, testBodyMs: 520000, testsPhaseMs: 38600, flutter: true),
      isNull,
    );
    // One test per file: --isolation=file would spawn the exact same number of isolates.
    expect(
      isolateFilesHint(ranTests: 300, fileCount: 300, testBodyMs: 100, testsPhaseMs: 3000, flutter: false),
      isNull,
    );
  });
}
