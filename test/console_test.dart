import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/run/hook_result.dart';
import 'package:hottest/src/run/result.dart';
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

  test('slowFileWarning warns when a single file dominates a multi-file run while workers sit idle', () {
    final declarations = [
      _declaration('test/big_test.dart', 't1'),
      _declaration('test/big_test.dart', 't2'),
      _declaration('test/big_test.dart', 't3'),
      _declaration('test/small_test.dart', 's1'),
      _declaration('test/small_test.dart', 's2'),
    ];
    final results = {
      0: TestResult(6000, const [], null),
      1: TestResult(7000, const [], null),
      2: TestResult(6000, const [], null),
      3: TestResult(500, const [], null),
      4: TestResult(500, const [], null),
    };
    final warning = slowFileWarning(declarations: declarations, results: results, testsPhaseMs: 20000, workers: 4);
    expect(warning, isNotNull);
    expect(warning, contains('test/big_test.dart (3 tests)'));
    expect(warning, contains('19.0s'));
    expect(warning, contains('20.0s'));
    expect(warning, contains('1 of 4 workers'));
    expect(warning, contains('add `// hottest: parallel` at the top of the file'));
    expect(warning, contains('split it into smaller test files'));
    expect(
      slowFileWarning(
        declarations: declarations,
        results: results,
        testsPhaseMs: 20000,
        workers: 4,
        parallel: {'test/big_test.dart'},
      ),
      isNull,
    );
  });

  test('slowFileWarning lists multiple bottleneck files when more than one dominates on many workers', () {
    final declarations = [
      _declaration('test/big_a_test.dart', 'a1'),
      _declaration('test/big_a_test.dart', 'a2'),
      _declaration('test/big_b_test.dart', 'b1'),
      _declaration('test/big_b_test.dart', 'b2'),
      _declaration('test/tiny_test.dart', 't1'),
    ];
    final results = {
      0: TestResult(9000, const [], null),
      1: TestResult(9000, const [], null),
      2: TestResult(8000, const [], null),
      3: TestResult(8000, const [], null),
      4: TestResult(100, const [], null),
    };
    final warning = slowFileWarning(declarations: declarations, results: results, testsPhaseMs: 19000, workers: 8);
    expect(warning, isNotNull);
    expect(warning, contains('2 files took most of the 19.0s test run on 8 workers'));
    expect(warning, contains('test/big_a_test.dart (2 tests, 18.0s)'));
    expect(warning, contains('test/big_b_test.dart (2 tests, 16.0s)'));
  });

  test('slowFileWarning keeps files apart whose paths are equal up to a space', () {
    final declarations = [
      _declaration('test/my dir/big_test.dart', 'b1'),
      _declaration('test/my dir/big_test.dart', 'b2'),
      _declaration('test/my dir/small_test.dart', 's1'),
      _declaration('test/other_test.dart', 'o1'),
    ];
    final results = {
      0: TestResult(9000, const [], null),
      1: TestResult(9000, const [], null),
      2: TestResult(500, const [], null),
      3: TestResult(500, const [], null),
    };
    final warning = slowFileWarning(declarations: declarations, results: results, testsPhaseMs: 20000, workers: 4);
    expect(warning, contains('⚠ test/my dir/big_test.dart (2 tests) took 18.0s of the 20.0s'));
  });

  test('slowFileWarning stays silent when single worker, single file, fast run, single test, or balanced', () {
    final declarations = [
      _declaration('test/a_test.dart', 'a1'),
      _declaration('test/a_test.dart', 'a2'),
      _declaration('test/b_test.dart', 'b1'),
      _declaration('test/b_test.dart', 'b2'),
    ];
    final results = {
      0: TestResult(5000, const [], null),
      1: TestResult(5000, const [], null),
      2: TestResult(5000, const [], null),
      3: TestResult(5000, const [], null),
    };
    // Balanced on 2 workers: each worker was busy for the entire 10s (evenShare = 10s).
    expect(slowFileWarning(declarations: declarations, results: results, testsPhaseMs: 10000, workers: 2), isNull);
    // Single worker.
    expect(slowFileWarning(declarations: declarations, results: results, testsPhaseMs: 20000, workers: 1), isNull);
    // Short run (<5s).
    expect(
      slowFileWarning(
        declarations: declarations,
        results: {
          0: TestResult(1500, const [], null),
          1: TestResult(1500, const [], null),
          2: TestResult(100, const [], null),
          3: TestResult(100, const [], null),
        },
        testsPhaseMs: 3200,
        workers: 4,
      ),
      isNull,
    );
    // Single file run.
    expect(
      slowFileWarning(
        declarations: [_declaration('test/only_test.dart', 't1'), _declaration('test/only_test.dart', 't2')],
        results: {0: TestResult(5000, const [], null), 1: TestResult(5000, const [], null)},
        testsPhaseMs: 10000,
        workers: 4,
      ),
      isNull,
    );
    // Slowest file has only 1 test (cannot be split).
    expect(
      slowFileWarning(
        declarations: [_declaration('test/one_slow_test.dart', 't1'), _declaration('test/fast_test.dart', 't2')],
        results: {0: TestResult(10000, const [], null), 1: TestResult(100, const [], null)},
        testsPhaseMs: 10000,
        workers: 4,
      ),
      isNull,
    );
  });

  test('pinnedFileHint names what kept a slow file on one worker and how to share it', () {
    final declarations = [
      _declaration('test/server_test.dart', 'a'),
      _declaration('test/server_test.dart', 'b'),
      _declaration('test/fast_test.dart', 'c'),
    ];
    String? hint({
      Map<String, String> pinned = const {'test/server_test.dart': 'tearDownAll'},
      int setUpSeconds = 8,
      int workers = 4,
    }) => pinnedFileHint(
      pinned: pinned,
      declarations: declarations,
      results: {for (int i = 0; i < 3; i++) i: TestResult(500, const [], null)},
      hooks: [
        HookResult('test/server_test.dart', '(setUpAll)', setup: true)..duration = Duration(seconds: setUpSeconds),
      ],
      testsPhaseMs: 10000,
      workers: workers,
    );

    expect(hint(), contains('test/server_test.dart (2 tests) ran on one worker for 9.0s because of its tearDownAll.'));
    expect(hint(), contains('`// hottest: parallel`'));
    expect(hint(pinned: const {}), isNull);
    expect(hint(setUpSeconds: 2), isNull, reason: 'did not hold up the run');
    expect(hint(workers: 1), isNull);
  });
}

Declaration _declaration(String file, String test) {
  return (file: file, name: '$file $test', url: null, line: null, column: null, timeoutMs: null);
}
