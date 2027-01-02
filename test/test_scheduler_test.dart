import 'package:hottest/src/test_scheduler.dart';
import 'package:test/test.dart';

void main() {
  test('records the pick once per batch and distinguishes steals from continued work', () {
    final shares = <BalanceShares?>[];
    final picks = <(PickReason, List<int>)>[];
    final scheduler = TestScheduler(
      {
        'long': [0, 1, 2, 3],
        'short': [4, 5],
      },
      expectedMs: (i) => i < 4 ? 1000 : 5,
      workers: 2,
      priority: {'long'},
      onPick: (reason, others, {balance}) {
        picks.add((reason, others.toList()));
        shares.add(balance);
      },
    );
    expect(scheduler.nextBatch(0), [0]);
    expect(scheduler.nextBatch(1), [1]);
    expect(scheduler.nextBatch(1), [2]);
    expect(scheduler.nextBatch(0), [3]);
    expect(scheduler.nextBatch(1, maxCount: 1), [4]);
    expect(scheduler.nextBatch(0), [5]);
    expect(shares, [null, (shareMs: 3000, evenShareMs: 1505), null, null, null, null]);
    expect(picks.map((pick) => pick.$1), [
      PickReason.priority,
      PickReason.balance,
      PickReason.continued,
      PickReason.continued,
      PickReason.queued,
      PickReason.tail,
    ]);
    expect(picks.map((pick) => pick.$2), [
      [],
      [0],
      [],
      [],
      [],
      [1],
    ]);
  });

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

  test('helps a file longer than an even share with sticky helpers', () {
    final scheduler = TestScheduler(
      {
        'long_test.dart': [0, 1, 2, 3],
        'short_test.dart': [4],
      },
      expectedMs: (i) => i < 4 ? 1000 : 100,
      workers: 2,
    );
    expect(scheduler.nextBatch(1), [0]);
    // 3000ms left in long_test.dart > even share (3100 ~/ 2 = 1550ms), so
    // worker 2 joins long_test.dart and stays pinned to it until it drains.
    expect(scheduler.nextBatch(2), [1]);
    expect(scheduler.nextBatch(1), [2]);
    expect(scheduler.nextBatch(2), [3]);
    expect(scheduler.nextBatch(1), [4]);
    expect(scheduler.isDrained, isTrue);
  });

  test('caps helpers to ceil(leftMs / evenShareMs) instead of fanning every worker into one file', () {
    // One 90s file (9 tests x 10s) and ten 20s files (2 tests x 10s each) on
    // 10 workers: total 290s, even share ~29s -> at most 3 workers should join
    // huge_test.dart, while the other 7 claim their own files.
    final files = <String, List<int>>{
      'huge_test.dart': [for (var i = 0; i < 9; i++) i],
      for (var f = 0; f < 10; f++) 'other_${f}_test.dart': [9 + f * 2, 10 + f * 2],
    };
    final scheduler = TestScheduler(files, expectedMs: (_) => 10000, workers: 10);
    final hugeWorkers = <int>{};
    for (var slot = 0; slot < 10; slot++) {
      final batch = scheduler.nextBatch(slot);
      expect(batch, hasLength(1));
      if (batch.first < 9) {
        hugeWorkers.add(slot);
      }
    }
    expect(hugeWorkers, {0, 1, 2});
  });

  test('does not recruit cold helpers for tiny remaining work while unclaimed files exist', () {
    // 10 workers, one claimed file with 1500ms left (2 x 750ms) and 9 tiny
    // unclaimed files (50ms each): even share is ~195ms, but splitting 1500ms
    // gives each worker only 750ms (< 1000ms floor), so worker 1 claims an
    // unclaimed file instead.
    final scheduler = TestScheduler(
      {
        'a_test.dart': [0, 1, 2],
        for (var i = 0; i < 9; i++) 'tiny_${i}_test.dart': [3 + i],
      },
      expectedMs: (i) => i < 3 ? 750 : 50,
      workers: 10,
    );
    expect(scheduler.nextBatch(0), [0]);
    expect(scheduler.nextBatch(1), [3]);
  });

  test('tail stealing spreads idle workers by per-worker remaining share', () {
    final scheduler = TestScheduler(
      {
        'a_test.dart': [0, 1, 2, 3],
        'b_test.dart': [4, 5, 6],
        'c_test.dart': [7],
      },
      expectedMs: (_) => 500,
      workers: 3,
    );
    // Initial claims (all below early-help floor): slot 0 -> a (1500ms left),
    // slot 1 -> b (1000ms left), slot 2 -> c (0ms left).
    expect(scheduler.nextBatch(0), [0]);
    expect(scheduler.nextBatch(1), [4]);
    expect(scheduler.nextBatch(2), [7]);
    // All files are claimed; slot 2 finishes c and helps a (1500/1 > 1000/1).
    expect(scheduler.nextBatch(2), [1]);
    // Now a has 1000ms across 2 workers (500ms/worker) while b has 1000ms on
    // 1 worker (1000ms/worker), so an idle worker picks b over a.
    expect(scheduler.nextBatch(3), [5]);
  });

  test('batches tiny known tests only while a single worker owns the file', () {
    final times = {0: 10, 1: 15, 2: 20, 3: 10, 4: 10, 5: 10, 6: 10, 7: 10};
    final scheduler = TestScheduler(
      {
        'a_test.dart': [0, 1, 2, 3, 4, 5, 6, 7],
      },
      expectedMs: (i) => times[i],
      workers: 2,
    );
    // Sole owner batches up to budgetMs (10 + 15 + 20 = 45 <= 50) and
    // remaining/workers limit ((8 + 1) ~/ 2 = 4 -> 3 fit in budget).
    expect(scheduler.nextBatch(1), [0, 1, 2]);
    // Once worker 2 joins, the file is shared so tests go out one at a time.
    expect(scheduler.nextBatch(2), [3]);
    expect(scheduler.nextBatch(1), [4]);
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

  test('drained completes when the last test is taken and resets after giveBack', () async {
    final scheduler = TestScheduler({
      'a_test.dart': [0],
    }, expectedMs: (_) => 10);
    var done = false;
    final wait = scheduler.drained.then((_) => done = true);
    expect(done, isFalse);
    expect(scheduler.nextBatch(1), [0]);
    await wait;
    expect(done, isTrue);

    scheduler.giveBack([0]);
    expect(scheduler.isDrained, isFalse);
    var redrained = false;
    final waitAgain = scheduler.drained.then((_) => redrained = true);
    await Future<void>.delayed(Duration.zero);
    expect(redrained, isFalse);
    expect(scheduler.nextBatch(1), [0]);
    await waitAgain;
    expect(redrained, isTrue);
  });

  test('claims priority files before passing declared files and early helpers', () {
    final scheduler = TestScheduler(
      {
        'failed_b_test.dart': [0],
        'failed_a_test.dart': [1],
        'huge_passing_test.dart': [2, 3, 4, 5],
      },
      expectedMs: (i) => i >= 2 ? 10000 : 100,
      workers: 3,
      declared: {
        0: {'huge_passing_test.dart'},
        1: {'failed_a_test.dart'},
        2: {'failed_b_test.dart'},
      },
      priority: {'failed_a_test.dart', 'failed_b_test.dart'},
    );
    // Slot 0 grabs a priority file even though it only declared huge_passing_test.dart.
    expect(scheduler.nextBatch(0), [0]);
    // Slot 1 prefers the priority file it declared.
    expect(scheduler.nextBatch(1), [1]);
    // Once all priority files are claimed, slot 2 claims the passing file.
    expect(scheduler.nextBatch(2), [2]);
  });

  test('tryReleaseSlot removes a paused slot from activeSlots so the remaining owner can batch again', () {
    final scheduler = TestScheduler(
      {
        'big_test.dart': [0, 1, 2, 3, 4, 5, 6, 7],
      },
      expectedMs: (_) => 10,
      workers: 2,
    );
    // Slot 0 owns big_test.dart and slot 1 helps steal from it (2 active slots).
    expect(scheduler.nextBatch(0), [0, 1, 2, 3]);
    expect(scheduler.nextBatch(1), [4]);
    // While slot 1 is still attached, slot 0 cannot batch (2 active slots).
    expect(scheduler.nextBatch(0), [5]);
    // Releasing slot 1 restores single-owner batching for slot 0.
    expect(scheduler.tryReleaseSlot(1), isTrue);
    scheduler.workers = 1;
    expect(scheduler.nextBatch(0), [6, 7]);
  });

  test('runs each setUpAll once on one worker before it shares the file', () {
    final scheduler = TestScheduler(
      {
        'groups_test.dart': [0, 1, 2, 3, 4, 5],
      },
      expectedMs: (_) => 1000,
      workers: 2,
      setUps: {
        // The one of 2 is nested in the one of 1. Test 9 is not selected.
        'groups_test.dart': [
          {1, 2, 3},
          {2, 3},
          {4, 5, 9},
          {9},
        ],
      },
    );
    for (final index in [1, 2, 4]) {
      expect(scheduler.nextBatch(0), [index]);
      expect(scheduler.nextBatch(1), isEmpty, reason: 'before test $index finished');
      scheduler.finished(index, ms: 1000);
    }
    expect(scheduler.nextBatch(1), [0]);
    expect(scheduler.nextBatch(0), [3]);
    expect(scheduler.nextBatch(1), [5]);
    expect(scheduler.isDrained, isTrue);
  });

  test('keepTogether prevents both helper recruitment and tail balancing', () {
    final scheduler = TestScheduler(
      {
        'server_test.dart': [0, 1, 2, 3],
        'other_test.dart': [4],
      },
      expectedMs: (i) => i < 4 ? 5000 : 100,
      workers: 2,
    );
    expect(scheduler.nextBatch(0), [0]);
    scheduler
      ..keepTogether('server_test.dart', slot: 0)
      ..finished(0, ms: 5000);
    // Even though server_test.dart dominates remainingMs, worker 1 does not
    // join as a helper and claims other_test.dart instead.
    expect(scheduler.nextBatch(1), [4]);
    // At the tail, worker 1 still cannot steal from server_test.dart.
    expect(scheduler.nextBatch(1), isEmpty);
    // Only slot 0 runs the rest of server_test.dart.
    expect(scheduler.nextBatch(0), [1]);
    expect(scheduler.nextBatch(0), [2]);
    expect(scheduler.nextBatch(0), [3]);
    expect(scheduler.isDrained, isTrue);
  });

  test('initial keepTogether keeps a file on one worker and bounds claimableWork', () {
    final scheduler = TestScheduler(
      {
        'server_test.dart': [0, 1, 2, 3],
        'other_test.dart': [4, 5],
      },
      expectedMs: (_) => 2000,
      workers: 3,
      keepTogether: {'server_test.dart'},
    );
    // Unclaimed server_test.dart counts as 1 claimable slot, other_test.dart as 2.
    expect(scheduler.claimableWork, 3);
    expect(scheduler.nextBatch(0), [0]);
    // Once claimed, server_test.dart offers 0 claimable work to additional workers.
    expect(scheduler.claimableWork, 2);
    scheduler.finished(0, ms: 2000);
    expect(scheduler.nextBatch(1), [4]);
    scheduler.finished(4, ms: 2000);
    expect(scheduler.nextBatch(2), [5]);
    // Workers 1 and 2 cannot tail-steal from server_test.dart.
    expect(scheduler.nextBatch(1), isEmpty);
    expect(scheduler.nextBatch(2), isEmpty);
    expect(scheduler.claimableWork, 0);
    expect(scheduler.nextBatch(0), [1]);
    expect(scheduler.nextBatch(0), [2]);
    expect(scheduler.nextBatch(0), [3]);
    expect(scheduler.isDrained, isTrue);
  });

  test('a crashed test does not tell what its setUpAll does, unless no other test runs it', () {
    final scheduler = TestScheduler(
      {
        'a_test.dart': [0, 1, 2, 3],
      },
      expectedMs: (_) => 500,
      workers: 2,
      setUps: {
        'a_test.dart': [
          {0, 1},
        ],
      },
    );
    expect(scheduler.nextBatch(0), [0]);
    scheduler.finished(0, ms: 0, reported: false);
    expect(scheduler.nextBatch(1), isEmpty);
    expect(scheduler.nextBatch(0), [1]);
    scheduler.finished(1, ms: 0, reported: false);
    expect(scheduler.nextBatch(1), [2]);
  });

  test('late keepTogether leaves the remaining tests to the worker that reported the tear down', () {
    final scheduler = TestScheduler(
      {
        'mixed_test.dart': [0, 1, 2, 3, 4],
      },
      expectedMs: (_) => 1000,
      workers: 2,
    );
    expect(scheduler.nextBatch(0), [0]);
    scheduler.finished(0, ms: 1000);
    expect(scheduler.nextBatch(1), [1]);
    expect(scheduler.nextBatch(0), [2]);
    // The setUpAll of test 1 calls addTearDown, which it did not before. Its worker
    // still tears down, so the first one must not go on with this file.
    scheduler.keepTogether('mixed_test.dart', slot: 1);
    expect(scheduler.nextBatch(0), isEmpty);
    expect(scheduler.nextBatch(1), [3]);
    expect(scheduler.nextBatch(1), [4]);
    expect(scheduler.isDrained, isTrue);
  });

  test('tryReleaseSlot refuses to unpin a file before its setUpAll ran or with keepTogether with remaining tests', () {
    final scheduler = TestScheduler(
      {
        'server_test.dart': [0, 1],
      },
      expectedMs: (_) => 1000,
      workers: 2,
      setUps: {
        'server_test.dart': [
          {0, 1},
        ],
      },
    );
    expect(scheduler.nextBatch(0), [0]);
    // setUpAll did not run yet: cannot release slot 0 while test 1 remains.
    expect(scheduler.tryReleaseSlot(0), isFalse);
    scheduler
      ..keepTogether('server_test.dart', slot: 0)
      ..finished(0, ms: 1000);
    // Pinned by keepTogether: still cannot release slot 0 while test 1 remains.
    expect(scheduler.tryReleaseSlot(0), isFalse);
    expect(scheduler.nextBatch(0), [1]);
    // Remaining is now empty: slot 0 can be released.
    expect(scheduler.tryReleaseSlot(0), isTrue);
  });
}
