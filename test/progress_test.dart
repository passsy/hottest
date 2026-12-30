import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/watch.dart';
import 'package:hottest/src/live_timeline.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';
import 'package:test/test.dart';

String _plain(String text) => text.replaceAll(RegExp(r'\x1B\[[0-9;]*[A-Za-z]'), '');

void main() {
  final now = DateTime(2026, 11, 23, 12);

  LiveState state() {
    final pool = PoolLoad(count: 1066, expected: const Duration(seconds: 240), workers: 4);
    final state = LiveState()
      ..total = 1066
      ..pools[const PoolId(0)] = pool;
    for (var i = 0; i < 600; i++) {
      state.finish(TestOutcome.passed);
      pool.finish(took: const Duration(milliseconds: 200), expected: const Duration(milliseconds: 200));
    }
    state
      ..finish(TestOutcome.failed)
      ..finish(TestOutcome.skipped)
      ..running[3] = RunningTest(
        file: 'widgets/checkout_page_test.dart',
        name: 'Checkout Page total shows the discounted price, differs from the cart badge after removing an item',
        since: now.subtract(const Duration(seconds: 12)),
      )
      ..running[7] = RunningTest(
        file: 'scenarios/navigation_test.dart',
        name: 'Navigation settings shell behavior toggle preserves shell header',
        since: now.subtract(const Duration(milliseconds: 400)),
      );
    return state;
  }

  test('a header with counts and a line per running test, longest first', () {
    final lines = renderLiveView(
      state(),
      width: 100,
      maxWorkerLines: 10,
      elapsed: const Duration(seconds: 18),
      now: now,
    ).map(_plain).toList();
    expect(lines, hasLength(3));
    expect(lines[0], contains('602/1066'));
    expect(lines[0], contains('✓ 600'));
    expect(lines[0], contains('✗ 1'));
    expect(lines[0], contains('○ 1'));
    expect(lines[0], contains('left'));
    expect(lines[1], contains('checkout_page_test.dart'));
    expect(lines[1], endsWith('12.0s'));
    expect(lines[2], endsWith('400ms'));
    for (final line in lines) {
      expect(line.runes.length, lessThanOrEqualTo(100), reason: line);
    }
  });

  test('more running tests than lines are counted', () {
    final lines = renderLiveView(state(), width: 80, maxWorkerLines: 1, elapsed: const Duration(seconds: 1), now: now);
    expect(_plain(lines.last), contains('and 1 more'));
  });

  test('truncate keeps escapes and counts only visible characters', () {
    final cut = truncate('\x1B[2mabcdef\x1B[0m', 4);
    expect(_plain(cut), 'abc…');
    expect(cut, startsWith('\x1B[2m'));
    expect(visibleLength(cut), 4);
  });

  test('the time left is the slowest pool, its work shared by its workers', () {
    final fast = PoolLoad(count: 10, expected: const Duration(seconds: 10), workers: 10);
    final slow = PoolLoad(count: 10, expected: const Duration(seconds: 40), workers: 2)
      ..finish(took: const Duration(seconds: 4), expected: const Duration(seconds: 4));
    expect(fast.left, const Duration(seconds: 1));
    expect(slow.left, const Duration(seconds: 18));
  });

  test('the time left follows the pace of this run', () {
    final pool = PoolLoad(count: 10, expected: const Duration(seconds: 10), workers: 1)
      ..finish(took: const Duration(seconds: 2), expected: const Duration(seconds: 1));
    expect(pool.left, const Duration(seconds: 18));
  });

  test('without earlier timings the finished tests set the pace', () {
    final pool = PoolLoad(count: 4, expected: Duration.zero, workers: 1);
    expect(pool.left, isNull);
    pool.finish(took: const Duration(seconds: 2), expected: Duration.zero);
    expect(pool.left, const Duration(seconds: 6));
  });

  test('the summary leads with failures', () {
    final line = summaryLine(
      passed: 3,
      failed: 1,
      skipped: 2,
      took: const Duration(seconds: 4),
      workers: 2,
      color: false,
    );
    expect(line, '✗ 1 failed  ✓ 3 passed  ○ 2 skipped  in 4.0s on 2 workers');
  });

  test('durations read short', () {
    expect(formatDuration(const Duration(milliseconds: 850)), '850ms');
    expect(formatDuration(const Duration(milliseconds: 12300)), '12.3s');
    expect(formatDuration(const Duration(seconds: 125)), '2m05s');
  });

  group('LogProgress', () {
    late List<String> lines;
    late DateTime clock;
    late IOSink sink;
    late Future<void> written;
    late LogProgress progress;

    setUp(() {
      lines = [];
      clock = DateTime(2026);
      final controller = StreamController<List<int>>();
      written = controller.stream.transform(utf8.decoder).forEach(lines.add);
      sink = IOSink(controller.sink);
      progress = LogProgress(sink, now: () => clock);
    });

    Future<List<String>> output() async {
      progress.done();
      await sink.close();
      await written;
      return lines.join().trim().split('\n');
    }

    void finish(String name, TestOutcome outcome, {List<String> errors = const []}) {
      progress.finished(
        const WorkerId(3),
        'a_test.dart',
        name,
        outcome,
        const Duration(milliseconds: 1200),
        pool: const PoolId(0),
        expected: Duration.zero,
        errors: errors,
      );
    }

    test('names a test that runs longer than 20 seconds, again every 10 seconds', () async {
      progress.started(const WorkerId(3), 'a_test.dart', 'hangs');
      clock = clock.add(const Duration(seconds: 19));
      progress.reportSlow();
      clock = clock.add(const Duration(seconds: 2));
      progress
        ..reportSlow()
        ..reportSlow();
      clock = clock.add(const Duration(seconds: 10));
      progress.reportSlow();
      finish('hangs', TestOutcome.passed);
      clock = clock.add(const Duration(minutes: 5));
      progress.reportSlow();
      expect(await output(), [
        '⏳ still running after 21.0s: a_test.dart "hangs" (worker 3)',
        '⏳ still running after 31.0s: a_test.dart "hangs" (worker 3)',
      ]);
    });

    test('counts finished, failed and running tests, a line only when they change', () async {
      progress
        ..queued(const PoolId(0), 3, Duration.zero, 2)
        ..started(const WorkerId(3), 'a_test.dart', 'first');
      clock = clock.add(const Duration(seconds: 1));
      progress.reportCounts();
      clock = clock.add(const Duration(seconds: 1));
      progress.reportCounts();
      finish('first', TestOutcome.passed);
      clock = clock.add(const Duration(seconds: 1));
      progress.reportCounts();
      expect(await output(), [
        '0/3 done, 0 failed, 1 running  (1.0s)',
        '1/3 done, 0 failed, 0 running  ~1.2s left  (3.0s)',
      ]);
    });

    test('adds the time left, the workers, CPU and memory, which alone make no line', () async {
      var cores = 11.0;
      progress.cpuCapacity = 18;
      progress.resources = () => ResourceSample(
        tMs: 0,
        cpuCores: cores,
        rssBytes: 9200000000,
        workerOwnRssBytes: 9200000000,
        coordinatorCpuCores: 0.2,
        coordinatorRssBytes: 200000000,
        workers: const {},
        availableMemoryBytes: 3100000000,
        recentSystemCpuCores: 14.1,
      );
      progress.workers = () => (live: 8, parked: 2);
      progress
        ..queued(const PoolId(0), 4, const Duration(seconds: 8), 2)
        ..started(const WorkerId(3), 'a_test.dart', 'first');
      finish('first', TestOutcome.passed);
      clock = clock.add(const Duration(seconds: 1));
      progress.reportCounts();
      cores = 3;
      progress.reportCounts();
      expect(await output(), [
        '1/4 done, 0 failed, 0 running  8 workers (2 parked)  ~4.0s left  11.2/18 cores (machine 78%)  9.40 GB  3.10 GB free  (1.0s)',
      ]);
    });

    test('prints a failure with its errors as it happens', () async {
      finish('breaks', TestOutcome.failed, errors: ['Expected: 1\n  Actual: 2', '#0 main (a_test.dart:3)']);
      expect(await output(), [
        '✗ a_test.dart "breaks" (1.2s)',
        '  Expected: 1',
        '    Actual: 2',
        '  #0 main (a_test.dart:3)',
      ]);
    });

    test('in a pipe, it is short', () async {
      final watch = ShortLogProgress(sink, now: () => clock)
        ..queued(const PoolId(0), 2, Duration.zero, 1)
        ..scaled(4, 6, 'the CPU has room')
        ..started(const WorkerId(3), 'test/a_test.dart', 'breaks');
      clock = clock.add(const Duration(seconds: 10));
      watch
        ..tick()
        ..finished(
          const WorkerId(3),
          'test/a_test.dart',
          'breaks',
          TestOutcome.failed,
          const Duration(milliseconds: 1200),
          pool: const PoolId(0),
          expected: Duration.zero,
          errors: [
            'Expected: 1\n  Actual: 2\n\n#0 fail (package:matcher/a.dart:1:2)\n#1 main (file:///p/test/a_test.dart:7:3)',
          ],
          failureLog: 'build/a.log',
        )
        ..tick()
        ..finished(
          const WorkerId(3),
          'test/a_test.dart',
          'passes',
          TestOutcome.passed,
          Duration.zero,
          pool: const PoolId(0),
          expected: Duration.zero,
        )
        // All are done, only the failed one runs again.
        ..busy(const WorkerId(3), 'test/a_test.dart', 'recheck')
        ..tick()
        ..done();
      expect(await output(), [
        '0/2 done, 0 failed, 1 running  (10.0s)',
        '✗ test/a_test.dart:7 "breaks" (1.2s)',
        '  build/a.log',
        '1/2 done, 1 failed, 0 running  ~1.2s left  (10.0s)',
      ]);
    });

    void reportRechecks(Progress view) {
      for (final status in ['failed again', 'flaky', 'passed alone', 'skipped on recheck']) {
        view.rechecked('a_test.dart', 'one', status: status, took: Duration.zero, flaky: status == 'flaky');
      }
      view
        ..rechecked('a_test.dart', 'one', status: 'tearDownAll timed out', flaky: false)
        ..done();
    }

    test('the short log marks only flaky tests with a warning', () async {
      reportRechecks(ShortLogProgress(sink, now: () => clock));
      expect(await output(), [
        '✗ a_test.dart "one" failed again (0ms)',
        '⚠ a_test.dart "one" flaky (0ms)',
        '✗ a_test.dart "one" passed alone (0ms)',
        '✗ a_test.dart "one" skipped on recheck (0ms)',
        '✗ a_test.dart "one" tearDownAll timed out',
      ]);
    });

    test('the live view marks only flaky tests with a warning', () async {
      reportRechecks(LiveProgress(sink, workers: 1));
      final text = _plain((await output()).join('\n'));
      expect(text, contains('✗ a_test.dart "one" (failed again, 0ms)'));
      expect(text, contains('⚠ flaky a_test.dart "one" (0ms)'));
      expect(text, contains('✗ a_test.dart "one" (passed alone, 0ms)'));
      expect(text, contains('✗ a_test.dart "one" (skipped on recheck, 0ms)'));
      expect(text, contains('✗ a_test.dart "one" (tearDownAll timed out)'));
    });

    test('--watch with the long log prints rerun errors even with a log file', () async {
      ShortLogProgress(sink, printsErrors: true)
        ..rechecked(
          'a_test.dart',
          'one',
          status: 'failed again',
          took: Duration.zero,
          flaky: false,
          errors: ['second error'],
          failureLog: 'build/a.recheck.log',
        )
        ..done();
      expect(await output(), ['✗ a_test.dart "one" failed again (0ms)', '  second error', '  build/a.recheck.log']);
    });

    test('the live view prints the errors below a failure without a log file', () async {
      LiveProgress(sink, workers: 1)
        ..finished(
          const WorkerId(0),
          'a_test.dart',
          'breaks',
          TestOutcome.failed,
          const Duration(seconds: 1),
          pool: const PoolId(0),
          expected: Duration.zero,
          errors: ['Expected: 1\n  Actual: 2\n'],
        )
        ..done();
      expect(
        _plain((await output()).join('\n')),
        contains('✗ a_test.dart "breaks" (1.0s)\n  Expected: 1\n    Actual: 2'),
      );
    });

    test('in a pipe, it prints the errors of a failure without a log file', () async {
      ShortLogProgress(sink, now: () => clock)
        ..reportFailure('a_test.dart', 'breaks', const Duration(seconds: 1), ['Expected: 1\n  Actual: 2\n'], null)
        ..done();
      expect(await output(), ['✗ a_test.dart "breaks" (1.0s)', '  Expected: 1', '    Actual: 2']);
    });

    test('in a pipe, it names only a test that runs longer than usual', () async {
      final log = ShortLogProgress(sink, now: () => clock)
        ..started(const WorkerId(3), 'a_test.dart', 'slow', expected: const Duration(seconds: 50))
        ..started(const WorkerId(4), 'a_test.dart', 'hangs');
      for (var i = 0; i < 4; i++) {
        clock = clock.add(const Duration(seconds: 30));
        log.reportSlow();
      }
      log.done();
      expect(await output(), [
        for (final it in ['30.0s', '1m00s', '1m30s']) '⏳ still running after $it: a_test.dart "hangs" (worker 4)',
        '⏳ still running after 2m00s: a_test.dart "slow" (worker 3)',
        '⏳ still running after 2m00s: a_test.dart "hangs" (worker 4)',
      ]);
    });

    test('in a pipe, it says what is fixed as soon as it is, also after an interrupted run', () async {
      final known = KnownFailures();
      Future<void> run(Map<String, TestOutcome> outcomes) async {
        final watch = ShortLogProgress(sink, now: () => clock, known: known);
        for (final MapEntry(key: name, value: outcome) in outcomes.entries) {
          watch.finished(
            const WorkerId(3),
            'a_test.dart',
            name,
            outcome,
            Duration.zero,
            pool: const PoolId(0),
            expected: Duration.zero,
          );
        }
        watch.done();
      }

      await run({'one': TestOutcome.passed, 'two': TestOutcome.passed, 'three': TestOutcome.failed});
      // Interrupted before the third.
      await run({'one': TestOutcome.failed, 'two': TestOutcome.failed});
      await run({
        'one': TestOutcome.passed,
        'three': TestOutcome.passed,
        'two': TestOutcome.failed,
        'four': TestOutcome.passed,
      });
      await run({'two': TestOutcome.passed, 'five': TestOutcome.failed});
      expect(await output(), [
        '✗ a_test.dart "three" (0ms)',
        '✗ a_test.dart "one" (0ms)',
        '✗ a_test.dart "two" (0ms)',
        'new failures: 2 in a_test.dart',
        '✗ a_test.dart "two" (0ms)',
        'fixed: 2 in a_test.dart',
        'still failing: 1 in a_test.dart',
        'fixed: 1 in a_test.dart',
        '✗ a_test.dart "five" (0ms)',
        'new failures: 1 in a_test.dart',
      ]);
    });

    test('of --watch, skipped, flaky and gone tests are neither fixed nor failing', () async {
      final known = KnownFailures()
        ..hasRun = true
        ..byFile['a_test.dart'] = {'skipped', 'flaky', 'gone', 'passes'}
        ..byFile['b_test.dart'] = {'unloaded'}
        ..retainTests(
          [
            for (final name in ['skipped', 'flaky', 'passes']) _declaration(name),
          ],
          unloaded: {'b_test.dart'},
        );
      expect(known.byFile, {
        'a_test.dart': {'skipped', 'flaky', 'passes'},
        'b_test.dart': {'unloaded'},
      });
      final watch = ShortLogProgress(sink, now: () => clock, known: known);
      void finish(String name, TestOutcome outcome) => watch.finished(
        const WorkerId(3),
        'a_test.dart',
        name,
        outcome,
        Duration.zero,
        pool: const PoolId(0),
        expected: Duration.zero,
      );
      finish('skipped', TestOutcome.skipped);
      for (final name in ['flaky', 'new flaky']) {
        finish(name, TestOutcome.failed);
        watch.rechecked('a_test.dart', name, status: 'flaky', took: Duration.zero, flaky: true);
      }
      finish('passes', TestOutcome.passed);
      watch.done();
      expect(await output(), [
        '✗ a_test.dart "flaky" (0ms)',
        '⚠ a_test.dart "flaky" flaky (0ms)',
        '✗ a_test.dart "new flaky" (0ms)',
        '⚠ a_test.dart "new flaky" flaky (0ms)',
        'fixed: 1 in a_test.dart',
      ]);
      expect(known.byFile.keys, ['b_test.dart']);
    });

    test('in a pipe, tests with the same name count each', () async {
      final known = KnownFailures();
      Future<void> run(TestOutcome first, TestOutcome second) async {
        final watch = ShortLogProgress(sink, now: () => clock, known: known);
        for (final (occurrence, outcome) in [first, second].indexed) {
          watch.finished(
            const WorkerId(3),
            'a_test.dart',
            'same',
            outcome,
            Duration.zero,
            pool: const PoolId(0),
            expected: Duration.zero,
            occurrence: occurrence,
          );
        }
        watch.done();
      }

      await run(TestOutcome.failed, TestOutcome.failed);
      known.retainTests([_declaration('same'), _declaration('same')]);
      await run(TestOutcome.passed, TestOutcome.failed);
      expect(await output(), [
        for (var i = 0; i < 3; i++) '✗ a_test.dart "same" (0ms)',
        'fixed: 1 in a_test.dart',
        'still failing: 1 in a_test.dart',
      ]);
      known.retainTests([_declaration('same')]);
      expect(known.byFile, isEmpty);
    });

    test('says when the workers scale and why', () async {
      progress.scaled(4, 6, 'the CPU has room');
      expect(await output(), ['workers 4 → 6, the CPU has room']);
    });
  });

  test('the result before reruns counts skipped tests and says how many run again', () {
    expect(
      resultBeforeReruns(passed: 3, failed: 2, skipped: 1, took: const Duration(seconds: 2), color: false),
      'Result: ✗ 2 failed  ✓ 3 passed  ○ 1 skipped  in 2.0s, '
      'now running the 2 failed tests alone to find flaky ones (--isolation=test skips this)',
    );
  });

  test('finds the line of the test file in a stack trace', () {
    expect(lineInFile('a_test.dart', ['#0 x (file:///p/extra_test.dart:1:2)\n#1 y (file:///p/a_test.dart:7:3)']), '7');
    expect(lineInFile('data_test.dart', ['#0 x (file:///p/bdata_test.dart:1:2)']), isNull);
    expect(lineInFile(r'test\a_test.dart', [r'test\a_test.dart 7:3  main']), '7');
  });

  test('the state of all tests in the log of --watch', () {
    String state(
      Map<String, TestOutcome> outcomes, {
      List<String>? names,
      String? filter,
      bool selectsTags = false,
      Set<String> failedTearDowns = const {},
      int unloadedFiles = 0,
    }) {
      final tests = [
        for (final name in names ?? outcomes.keys)
          (file: name.split(' ').first, name: name, url: null, line: null, column: null, timeoutMs: null),
      ];
      final keys = testIds(tests);
      return formatWatchOverallState(
        tests: tests,
        filter: filter,
        selectsTags: selectsTags,
        outcomes: {for (final (i, outcome) in outcomes.values.indexed) keys[i]: outcome},
        failedHooks: {for (final file in failedTearDowns) (file: file, name: '(tearDownAll)', setup: false)},
        unloadedFiles: unloadedFiles,
      );
    }

    const passed = {'a_test.dart 1': TestOutcome.passed, 'a_test.dart 2': TestOutcome.passed};
    const one = {'a_test.dart 1': TestOutcome.failed};
    expect(state(passed), '  => all 2 tests pass');
    expect(state(passed, filter: '1'), '  => 1 test passes');
    expect(state(passed, filter: 'x'), '  => no matching tests');
    expect(state({...passed, ...one}), '  => 1 of 2 tests fail');
    expect(state(one, failedTearDowns: {'a_test.dart', 'b_test.dart'}), '  => 1 test fails, 1 tearDownAll failed');
    expect(state(passed, unloadedFiles: 1), '  => all 2 tests pass, 1 test file does not load');
    expect(state({}), '  => no tests');
    expect(state({}, selectsTags: true), '  => no matching tests');
    expect(state({}, unloadedFiles: 2), '  => 2 test files do not load');
    expect(state(passed, names: [...passed.keys, 'b_test.dart 1']), isEmpty);
    // The position of the second one is 1, which is not in its name.
    const same = ['a_test.dart same', 'a_test.dart same'];
    final outcomes = {same.first: TestOutcome.passed, 'second': TestOutcome.failed};
    expect(state(outcomes, names: same), '  => 1 of 2 tests fail');
    expect(state(outcomes, names: same, filter: '1'), '  => no matching tests');
    expect(
      state({...passed, 'b_test.dart 1': TestOutcome.skipped, 'b_test.dart 2': TestOutcome.flaky}),
      '  => 2 passed, 1 skipped, 1 flaky',
    );
  });

  test('while no test runs the live view says what it waits for', () {
    final waiting = LiveState()..waiting = 'analyzing the test files';
    final lines = renderLiveView(waiting, width: 80, maxWorkerLines: 4, elapsed: const Duration(seconds: 3), now: now);
    expect(_plain(lines.last), contains('analyzing the test files'));

    waiting.running[1] = RunningTest(file: 'a_test.dart', name: '"runs"', since: now);
    final running = renderLiveView(
      waiting,
      width: 80,
      maxWorkerLines: 4,
      elapsed: const Duration(seconds: 3),
      now: now,
    );
    expect(running.map(_plain).join('\n'), isNot(contains('analyzing')));
  });

  group('live worker table', () {
    late LiveState live;
    setUp(() {
      live = state()
        ..snapshot = () => [
          const WorkerRow(7, 'idle'),
          const WorkerRow(3, 'idle'),
          const WorkerRow(12, 'parked'),
          const WorkerRow(14, 'off'),
          const WorkerRow(15, 'idle'),
        ];
      live.cpuCapacity = 32;
      live.resources = () => const ResourceSample(
        tMs: 200,
        cpuCores: 1.5,
        rssBytes: 300 * 1024 * 1024,
        workerOwnRssBytes: 300 * 1024 * 1024,
        coordinatorCpuCores: 0.1,
        coordinatorRssBytes: 50 * 1024 * 1024,
        workers: {
          7: (cpuCores: 1.4, rssBytes: 200 * 1024 * 1024),
          3: (cpuCores: 0.1, rssBytes: 80 * 1024 * 1024),
          12: (cpuCores: 0.0, rssBytes: 20 * 1024 * 1024),
        },
      );
      for (final test in live.running.values) {
        live.fileTotals[test.file] = 18;
        live.fileDone[test.file] = 7;
      }
    });

    List<String> render({int width = 79, int height = 23}) => renderLiveView(
      live,
      width: width,
      height: height,
      maxWorkerLines: 13,
      elapsed: const Duration(seconds: 18),
      now: now,
    ).map(_plain).toList();

    test('CPU uses available cores and RAM stays in GB even below one GB', () {
      expect(formatCpu(16.39, 32), '16.4/32');
      expect(formatRamGb(56000000), '0.06');
      expect(formatRamGb(1250000000), '1.25');
      live.cpuCapacity = 2.5;
      final lines = render();
      expect(lines[1], contains('CPU 1.6/2.5'));
      expect(lines[3], contains('1.4/2.5'));
      expect(lines.join(), isNot(contains('MiB')));
    });

    test('shows how busy the machine is and why the workers changed', () {
      live
        ..lastScaling = (text: 'workers 10 → 7, the CPU is saturated (machine 92%, target 80%)', at: now)
        ..resources = () => const ResourceSample(
          tMs: 200,
          cpuCores: 1.5,
          rssBytes: 300 * 1024 * 1024,
          workerOwnRssBytes: 300 * 1024 * 1024,
          coordinatorCpuCores: 0.1,
          coordinatorRssBytes: 50 * 1024 * 1024,
          workers: {},
          recentSystemCpuCores: 29.44,
        );
      final total = render(width: 160)[1];
      expect(total, contains('Total CPU 1.6/32 (machine 92%)  RSS 0.37 GB'));
      expect(total, endsWith('workers 10 → 7, the CPU is saturated (machine 92%, target 80%)'));
      final narrow = render(width: 80);
      expect(narrow[1], allOf(contains('(machine 92%)'), isNot(contains('workers'))));
      expect(narrow[2].trim(), 'workers 10 → 7, the CPU is saturated (machine 92%, target 80%)');
      // The states of the workers matter more than the machine.
      expect(render(width: 50)[1], allOf(isNot(contains('machine')), contains('busy')));
      live.lastScaling = (text: live.lastScaling!.text, at: now.subtract(const Duration(seconds: 10)));
      expect(render(width: 160).join(), isNot(contains('10 → 7')));
    });

    test('slot order, file assignments, process samples and coordinator-inclusive totals', () {
      final lines = render();
      expect(lines.first, contains('✗ 1'));
      expect(lines[1], contains('Total CPU 1.6/32  RSS 0.37 GB'));
      expect(lines[3], matches('w01 navigation_test.dart.*7/18 +11 +1[.]4/32 +0[.]21 +400ms'));
      expect(lines[4], matches(r'w02 checkout_page \(slow\).*7/18 +11 +0[.]1/32 +0[.]08 +12.0s'));
      expect(lines[5], matches('w03 parked +0 +0[.]0/32 +0[.]02'));
      expect(lines[1], contains('1 off'));
      expect(lines.join(), isNot(contains('w04')));
      expect(lines[6], matches('w05 idle +0 +— +—'));
      expect(lines.last, allOf(contains('› w02  12.0s  Checkout Page'), endsWith(' (slow)')));
    });

    test('exited rows free space without renumbering the remaining timeline', () {
      live.running.remove(7);
      live.snapshot = () => [const WorkerRow(7, 'off'), const WorkerRow(3, 'idle'), const WorkerRow(12, 'parked')];
      live.timeline = LiveTimeline(now: () => 0)..start(1);
      final lines = render(height: 5);
      expect(lines[3], contains('w02'));
      expect(lines[3], contains('╴'));
      expect(lines[3].indexOf('━'), lines[2].indexOf('DONE'));
      expect(lines[4], contains('w03'));
      expect(lines[4], contains('parked'));
      expect(lines.join(), isNot(contains('more')));
    });

    test('only a test over 5 seconds has a color and a note', () {
      List<String> colored(int width) => renderLiveView(
        live..timeline = LiveTimeline(),
        width: width,
        height: 23,
        maxWorkerLines: 13,
        elapsed: const Duration(seconds: 18),
        now: now,
      );
      final lines = colored(160);
      expect(lines[3], contains(' navigation_test.dart '));
      expect(lines[4], contains('\x1B[33mcheckout_page_test.dart\x1B[2m (slow)'));
      expect(_plain(colored(100)[4]), contains('checkout_page (slow)'));
      expect(colored(60)[4], allOf(contains('\x1B[33mcheckout'), isNot(contains('slow'))));
      // Truncated footer keeps the slow note in dim yellow.
      expect(colored(60).last, contains('\x1B[33m\x1B[2m (slow)\x1B[0m'));

      // Exactly 5 seconds is not slow; 5.001 seconds is.
      live.running[7] = RunningTest(
        file: 'scenarios/navigation_test.dart',
        name: 'at threshold',
        since: now.subtract(const Duration(seconds: 5)),
      );
      live.running[3] = RunningTest(
        file: 'widgets/checkout_page_test.dart',
        name: 'just over threshold',
        since: now.subtract(const Duration(milliseconds: 5001)),
      );
      final boundary = colored(160);
      expect(
        boundary[3],
        allOf(contains(' navigation_test.dart '), isNot(contains('\x1B[33m')), isNot(contains('slow'))),
      );
      expect(boundary[4], contains('\x1B[33mcheckout_page_test.dart\x1B[2m (slow)'));
    });

    test('a file named _test.dart is not shortened to empty', () {
      live.running[3] = RunningTest(
        file: 'dir/_test.dart',
        name: 'slow test',
        since: now.subtract(const Duration(seconds: 12)),
      );
      live.fileTotals['dir/_test.dart'] = 2;
      // At width 55, fileWidth is 14: '_test.dart (slow)' (17) does not fit,
      // while ' (slow)' (7) would fit if stripping '_test.dart' produced ''.
      final line = render(width: 55)[4];
      expect(line, contains('_test.dart'));
      expect(line, isNot(contains('(slow)')));
    });

    test('compact view keeps slow styling, normalizes line breaks and never slices (slow)', () {
      final compact = state();
      compact.running[3] = RunningTest(
        file: 'widgets/checkout_page_test.dart',
        name: 'Checkout Page\nmultiline name that overflows',
        since: now.subtract(const Duration(seconds: 12)),
      );
      for (var width = 24; width <= 45; width++) {
        final lines = renderLiveView(
          compact,
          width: width,
          maxWorkerLines: 10,
          elapsed: const Duration(seconds: 18),
          now: now,
        );
        final slowLine = lines[1];
        final plain = _plain(slowLine);
        expect(plain, isNot(contains('\n')));
        expect(plain, isNot(contains('……')), reason: 'width=$width: $plain');
        expect(plain.runes.length, lessThanOrEqualTo(width), reason: 'width=$width: $plain');
        if (plain.contains('(')) {
          expect(plain, contains(' (slow)'), reason: 'width=$width: $plain');
          expect(slowLine, contains('\x1B[33m\x1B[2m (slow)\x1B[0m'), reason: 'width=$width');
        }
      }
      final wide = renderLiveView(
        compact,
        width: 45,
        maxWorkerLines: 10,
        elapsed: const Duration(seconds: 18),
        now: now,
      );
      expect(wide[1], contains('\x1B[33m\x1B[2m (slow)\x1B[0m'));
    });

    test('wide characters in file and test names wrap no row', () {
      final test = live.running[3]!;
      for (final name in ['abcdefghijklmn中文', '日本語' * 8, '👨‍👩‍👧‍👦' * 12]) {
        live.running[3] = RunningTest(file: 'test/${name}_test.dart', name: name * 5, since: test.since);
        for (final timeline in [null, LiveTimeline(now: () => 0)]) {
          live.timeline = timeline;
          for (var width = 40; width <= 150; width++) {
            for (final line in render(width: width)) {
              expect(terminalRows(line.replaceAll(RegExp(r'\x1B\[[0-9;]*m'), ''), width), 1, reason: line);
            }
          }
        }
      }
    });

    test('after the final exit only the summary remains', () {
      live.running.clear();
      live.snapshot = () => [const WorkerRow(7, 'off')];
      expect(render(), hasLength(2));
      expect(render().last, contains('1 off'));
    });

    test('workers that share a file split its tests across stable slots', () {
      final file = live.running[3]!.file;
      live.running[7] = live.running[3]!;
      live.fileDone[file] = 0;
      live.timeline = LiveTimeline(now: () => 0);
      for (var i = 0; i < 5; i++) {
        live.timeline!.start(0);
        live.finishTest(0, file, TestOutcome.passed, ms: 0);
      }
      for (var i = 0; i < 2; i++) {
        live.timeline!.start(1);
        live.finishTest(1, file, TestOutcome.passed, ms: 0);
      }
      final lines = render();
      // 7 of 18 are done.
      expect(lines[3], matches('5/11 +6 +5 +1[.]4/32'));
      expect(lines[4], matches('2/7 +5 +2 +0[.]1/32'));

      // Replacing the process in slot 0 keeps its completed count and timeline marks
      // while dropping stale per-process CPU/RSS.
      live.running
        ..remove(7)
        ..[99] = live.running[3]!;
      live.snapshot = () => [
        const WorkerRow(99, 'idle'),
        const WorkerRow(3, 'idle'),
        const WorkerRow(12, 'parked'),
        const WorkerRow(14, 'off'),
        const WorkerRow(15, 'idle'),
      ];
      final recycled = render();
      expect(recycled[3], matches('w01 ╴╴╴╴╴.*5/11 +6 +5 +— +—'));
      expect(recycled[4], matches('w02 ╴╴.*2/7 +5 +2 +0[.]1/32'));

      // Three workers share 11 left as 4, 4, 3; an exited ('off') worker is excluded
      // while a height-hidden active worker still gets its share.
      live.running[12] = live.running[3]!;
      live.running[14] = live.running[3]!;
      final three = render();
      expect(three[3], matches('5/9 +4'));
      expect(three[4], matches('2/6 +4'));
      expect(three[5], matches('0/3 +3'));
      final short = render(height: 6);
      expect(short[3], matches('5/9 +4'));
      expect(short[4], matches('2/6 +4'));

      // A recheck takes none of them, and who is left has the whole file.
      live.running
        ..remove(12)
        ..remove(14)
        ..[3] = RunningTest(file: file, name: 'recheck', since: now, recheck: true);
      expect(render()[3], matches('7/18 +11'));
    });

    test('replacing a process keeps the slot and drops stale per-process usage', () {
      live.running.clear();
      live.snapshot = () => [const WorkerRow(30, 'starting')];
      expect(render()[3], matches('w01 starting +0 +— +—'));
    });

    test('extra rechecks do not count as more file work', () {
      live.running[42] = RunningTest(file: 'a.dart', name: 'recheck', since: now, recheck: true);
      expect(render()[7], matches('w06 a.dart.*recheck +0 +—'));
    });

    test('timeline preserves DONE and keeps the resources aligned at different widths', () {
      live.timeline = LiveTimeline(now: () => 0)..start(0);
      for (var width = 54; width <= 150; width++) {
        final lines = render(width: width);
        expect(lines[2], contains('LATEST'));
        expect(lines[2], contains('T/s'));
        expect(lines[3], contains('╴'));
        expect(lines[3].indexOf('━'), lines[2].indexOf('DONE'));
        expect(lines[3].indexOf('0.21') + 2, lines[2].indexOf('GB'));
        expect(lines[3].length, width);
      }
      expect(render()[3], contains('━━━━────────'));
      expect(render(width: 55)[3], contains('━━────'));
      expect(render(width: 53)[2], contains('DONE'));
    });

    test('short terminals prioritize active slots and narrow ones never wrap', () {
      live.snapshot = () => [for (var i = 0; i < 13; i++) WorkerRow(i, 'idle')];
      expect(render(height: 5)[3], contains('w04'));
      for (final width in [24, 47, 48, 55, 63, 64, 79, 99, 130]) {
        for (final height in [2, 4, 5, 9, 17, 24]) {
          final lines = render(width: width, height: height);
          expect(lines.length, lessThanOrEqualTo(height));
          for (final line in lines) {
            expect(line.runes.length, lessThanOrEqualTo(width), reason: line);
          }
        }
      }
    });
  });

  test('truncate and visibleLength count the cells that a terminal fills', () {
    expect(visibleLength('\x1B[31m日本\x1B[0m👨‍👩‍👧‍👦e\u0301'), 7);
    for (final wide in [
      '✅',
      '⚡',
      '⌚',
      '❌',
      '⭐',
      '🚀',
      '⚠️',
      '❤️',
      '1️⃣',
      '🇩🇪',
      '👍🏽',
      '👩‍⚕️',
      '👩‍✈️',
      '❤️‍🔥',
      '🏳️‍🌈',
    ]) {
      expect(visibleLength(wide), 2, reason: wide);
    }
    for (final narrow in ['✓', '✗', '→', '…', '─', '╴', '█', '⚠']) {
      expect(visibleLength(narrow), 1, reason: narrow);
    }
    expect(truncate('日本語', 6), '日本語');
    expect(truncate('日本語', 5), '日本…\x1B[0m');
    // Half of a wide character does not fit.
    expect(truncate('日本語', 4), '日…\x1B[0m');
  });

  test('terminalRows counts the cells that a terminal fills', () {
    expect(terminalRows('', 10), 1);
    expect(terminalRows('a' * 10, 10), 1);
    expect(terminalRows('a' * 11, 10), 2);
    expect(terminalRows('日本語日本', 10), 1);
    expect(terminalRows('日本語日本語', 10), 2);
    // A wide character does not split.
    expect(terminalRows('日本語日本', 9), 2);
    expect(terminalRows('e\u0301' * 10, 10), 1);
    expect(terminalRows('👨‍👩‍👧‍👦' * 5, 10), 1);
    expect(terminalRows('\t\ta', 10), 1);
    expect(terminalRows('日', 1), 1);
    expect(terminalRows('a' * 11, 0), 1);
  });

  group('WatchPrompt', () {
    Future<String> output(void Function(WatchPrompt prompt) use, {required bool live, int Function()? columns}) async {
      final controller = StreamController<List<int>>();
      final text = controller.stream.transform(utf8.decoder).join();
      final sink = IOSink(controller.sink);
      final prompt = WatchPrompt(sink, live: live, columns: columns ?? () => 10);
      use(prompt);
      prompt.hide();
      await sink.close();
      return text;
    }

    test('in a terminal, it disappears with all its rows and what was typed below', () async {
      final text = await output((prompt) {
        prompt
          ..typed('typed before, elsewhere')
          ..show('a prompt of 3 rows here')
          ..typed('')
          ..typed('two rows, eh')
          ..hide()
          ..log('a run');
      }, live: true);
      expect(text, '\r\x1B[2Ka prompt of 3 rows here\n\r\x1B[6A\x1B[Ja run\n');
    });

    test('in a terminal, a line in between goes above it', () async {
      final text = await output((prompt) {
        prompt
          ..show('prompt')
          ..log('hint');
      }, live: true);
      expect(text, '\r\x1B[2Kprompt\n\r\x1B[1A\x1B[Jhint\n\r\x1B[2Kprompt\n\r\x1B[1A\x1B[J');
    });

    test('without a known width, it erases no more than the lines it wrote', () async {
      for (final columns in [() => 0, () => throw const StdoutException('no terminal')]) {
        final text = await output(
          (prompt) {
            prompt
              ..show('a prompt of 3 rows here')
              ..typed('');
          },
          live: true,
          columns: columns,
        );
        expect(text, '\r\x1B[2Ka prompt of 3 rows here\n\r\x1B[2A\x1B[J');
      }
    });

    test('while tests run, a line goes above the live view', () async {
      final text = await output((prompt) {
        final controller = StreamController<List<int>>();
        final view = controller.stream.transform(utf8.decoder).join();
        final sink = IOSink(controller.sink);
        final live = LiveProgress(sink, workers: 1);
        prompt.log('hint');
        live.done();
        expect(sink.close().then((_) => view), completion(contains('hint\n')));
      }, live: true);
      expect(text, isEmpty);
    });

    test('in a log, it is there once', () async {
      final text = await output((prompt) {
        prompt
          ..show('prompt')
          ..hide()
          ..log('a run')
          ..show('prompt');
      }, live: false);
      expect(text, 'prompt\na run\n');
    });
  });

  group('StatusLine', () {
    Future<String> output(void Function(StatusLine status) use, {required bool live}) async {
      final controller = StreamController<List<int>>();
      final text = controller.stream.transform(utf8.decoder).join();
      final sink = IOSink(controller.sink);
      final status = StatusLine(sink, live: live, quietFor: Duration.zero);
      use(status);
      status.clear();
      await sink.close();
      return text;
    }

    test('in a log, a step gets a line once it takes a while, and one with what it took', () async {
      final text = await output((status) {
        status
          ..show('compiling 3 test files')
          ..tick()
          ..describe('compiling 3 test files, from ~/.cache')
          ..note('a note')
          ..show('starting workers');
      }, live: false);
      expect(
        text.replaceAll(RegExp(r'\d+ms'), '0ms'),
        'compiling 3 test files…\na note\ncompiling 3 test files, from ~/.cache: 0ms\nstarting workers…\nstarting workers: 0ms\n',
      );
    });

    test('in the short log, only a slow step gets a line, also one that blocks the timer', () async {
      final controller = StreamController<List<int>>();
      final text = controller.stream.transform(utf8.decoder).join();
      final sink = IOSink(controller.sink);
      final status = StatusLine(sink, live: false, onlySlow: true, quietFor: const Duration(milliseconds: 200))
        ..show('finding the test files');
      sleep(const Duration(milliseconds: 250));
      status
        ..note('a note')
        ..show('starting workers')
        ..clear();
      await sink.close();
      expect(await text, matches(r'^finding the test files: \d+ms\n$'));
    });

    test('in a terminal, the line redraws in place and disappears', () async {
      final text = await output((status) => status.show('compiling 3 test files'), live: true);
      expect(_plain(text), contains('compiling 3 test files'));
      expect(text, endsWith('\r\x1B[2K'));
      expect(text, isNot(contains('\n')));
    });
  });
}

Declaration _declaration(String name) =>
    (file: 'a_test.dart', name: 'a_test.dart $name', url: null, line: null, column: null, timeoutMs: null);
