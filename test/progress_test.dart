import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/analysis.dart';
import 'package:hottest/src/progress.dart';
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

  test('the shared set up warning lines up the files and counts the hidden ones', () {
    final warning = sharedSetUpWarning(
      [
        const SharedSetUp(path: 'test/api_test.dart', line: 12, description: 'setUpAll'),
        const SharedSetUp(
          path: 'test/a_test.dart',
          line: 8,
          description: 'cart is created once and changed by the tests',
        ),
      ],
      more: 3,
      color: false,
    );
    expect(warning.split('\n'), [
      '⚠ 5 files could not run in parallel',
      '  Their tests share what is set up once, so each file ran in one worker',
      '  while other workers had nothing to do.',
      '',
      '  test/api_test.dart:12  setUpAll',
      '  test/a_test.dart:8     cart is created once and changed by the tests',
      '  and 3 more, --verbose lists them',
      '',
      '  ✓ Fine for a resource the tests share on purpose, like a database.',
      '  → Otherwise set up in each test, and the file runs in parallel again.',
    ]);
  });

  test('names a test that runs longer than 30 seconds, again every 30 seconds', () async {
    final lines = <String>[];
    final controller = StreamController<List<int>>();
    final done = () async {
      await for (final text in controller.stream.transform(utf8.decoder)) {
        lines.add(text);
      }
    }();
    var now = DateTime(2026);
    final sink = IOSink(controller.sink);
    final progress = DotProgress(sink, now: () => now)..started(const WorkerId(3), 'a_test.dart', 'hangs');

    now = now.add(const Duration(seconds: 29));
    progress.reportSlow();
    now = now.add(const Duration(seconds: 2));
    progress.reportSlow();
    progress.reportSlow();
    now = now.add(const Duration(seconds: 30));
    progress.reportSlow();
    progress.finished(
      const WorkerId(3),
      'a_test.dart',
      'hangs',
      TestOutcome.passed,
      Duration.zero,
      pool: const PoolId(0),
      expected: Duration.zero,
    );
    now = now.add(const Duration(minutes: 5));
    progress
      ..reportSlow()
      ..done();
    await sink.close();
    await done;

    expect(lines.join().trim().split('\n'), [
      '⏳ still running after 31.0s: a_test.dart "hangs" (worker 3)',
      '⏳ still running after 1m01s: a_test.dart "hangs" (worker 3)',
      '.',
    ]);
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

    test('in a log, a step gets a line once it takes a while, and only one', () async {
      final text = await output((status) {
        status
          ..show('compiling 3 test files')
          ..tick()
          ..show('starting workers');
      }, live: false);
      expect(text, 'compiling 3 test files…\nstarting workers…\n');
    });

    test('in a terminal, the line redraws in place and disappears', () async {
      final text = await output((status) => status.show('compiling 3 test files'), live: true);
      expect(_plain(text), contains('compiling 3 test files'));
      expect(text, endsWith('\r\x1B[2K'));
      expect(text, isNot(contains('\n')));
    });
  });
}
