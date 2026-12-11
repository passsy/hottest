import 'package:hottest/src/test_scheduler.dart';
import 'package:test/test.dart';

void main() {
  test('workers claim files for JIT locality, preferring their declared shard', () {
    final scheduler = TestScheduler(
      {
        'a_test.dart': [0, 1],
        'b_test.dart': [2, 3],
      },
      expectedMs: (_) => 100,
      workers: 2,
      declared: {
        1: {'b_test.dart'},
        2: {'a_test.dart'},
      },
    );
    expect(scheduler.nextBatch(1), [2]);
    expect(scheduler.nextBatch(2), [0]);
    expect(scheduler.nextBatch(1), [3]);
    expect(scheduler.nextBatch(2), [1]);
    expect(scheduler.isDrained, isTrue);
  });

  test('steals freely from the longest remaining file without waiting on the first test', () {
    final scheduler = TestScheduler(
      {
        'a_test.dart': [0, 1, 2],
      },
      expectedMs: (_) => 100,
      workers: 2,
    );
    expect(scheduler.nextBatch(1), [0]);
    // Worker 2 steals immediately without waiting for test 0 to finish.
    expect(scheduler.nextBatch(2), [1]);
    expect(scheduler.nextBatch(1), [2]);
    expect(scheduler.isDrained, isTrue);
  });

  test('helps a file longer than an even share before claiming shorter files', () {
    final scheduler = TestScheduler(
      {
        'long_test.dart': [0, 1, 2, 3],
        'short_test.dart': [4],
      },
      expectedMs: (i) => i < 4 ? 1000 : 100,
      workers: 2,
    );
    expect(scheduler.nextBatch(1), [0]);
    // 3000ms left in long_test.dart > even share (3100 ~/ 2 = 1550ms).
    expect(scheduler.nextBatch(2), [1]);
    expect(scheduler.nextBatch(1), [2]);
    expect(scheduler.nextBatch(2), [4]);
    expect(scheduler.nextBatch(1), [3]);
    expect(scheduler.isDrained, isTrue);
  });

  test('batches tiny known tests on owned files while keeping long and stolen tests single', () {
    final times = {0: 200, 1: 10, 2: 15, 3: 20, 4: 10, 5: 10, 6: 10, 7: 10};
    final scheduler = TestScheduler(
      {
        'a_test.dart': [0, 1, 2, 3, 4, 5, 6, 7],
      },
      expectedMs: (i) => times[i],
      workers: 2,
    );
    expect(scheduler.nextBatch(1), [0]);
    // Stolen tests go out one at a time.
    expect(scheduler.nextBatch(2), [1]);
    // Owned file batches up to budgetMs (15 + 20 + 10 = 45 <= 50) and
    // remaining/workers limit ((5 + 1) ~/ 2 = 3).
    expect(scheduler.nextBatch(1), [2, 3, 4]);
    expect(scheduler.nextBatch(2), [5]);
    expect(scheduler.nextBatch(1), [6]);
    expect(scheduler.nextBatch(2), [7]);
    expect(scheduler.isDrained, isTrue);
  });

  test('never batches tests with unknown timings on a cold run', () {
    final scheduler = TestScheduler(
      {
        'a_test.dart': [0, 1, 2, 3],
      },
      expectedMs: (_) => null,
      workers: 2,
    );
    expect(scheduler.nextBatch(1), [0]);
    scheduler.finished(0, ms: 2);
    expect(scheduler.nextBatch(2), [1]);
    expect(scheduler.remainingMs, 4);
  });

  test('giveBack puts unrun tests back at the front and restores remainingMs', () {
    final scheduler = TestScheduler({
      'a_test.dart': [0, 1, 2, 3],
    }, expectedMs: (_) => 10);
    expect(scheduler.nextBatch(1, budgetMs: 25), [0, 1]);
    expect(scheduler.remainingMs, 20);
    scheduler.giveBack([1]);
    expect(scheduler.remainingMs, 30);
    expect(scheduler.nextBatch(1, budgetMs: 25), [1, 2]);
    expect(scheduler.nextBatch(1, budgetMs: 25), [3]);
    expect(scheduler.isDrained, isTrue);
  });

  test('drained completes when the last test is taken', () async {
    final scheduler = TestScheduler({
      'a_test.dart': [0],
    }, expectedMs: (_) => 10);
    var done = false;
    final wait = scheduler.drained.then((_) => done = true);
    expect(done, isFalse);
    expect(scheduler.nextBatch(1), [0]);
    await wait;
    expect(done, isTrue);
  });
}
