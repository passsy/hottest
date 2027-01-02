import 'package:hottest/src/file_scheduler.dart';
import 'package:test/test.dart';

void main() {
  test('partsOf cuts a parallel file by its number of tests alone', () {
    expect(partsOf([7]), [
      [7],
    ]);
    expect(partsOf([1, 2, 3]), [
      [1],
      [2],
      [3],
    ]);
    final parts = partsOf(List.generate(1000, (i) => i));
    expect(parts, hasLength(32));
    expect(parts.expand((it) => it), List.generate(1000, (i) => i));
    expect(parts.map((it) => it.length).toSet(), {31, 32});
  });

  test('every worker claims a file and runs its tests in order', () {
    final scheduler = FileScheduler({
      'a_test.dart': [0, 1],
      'b_test.dart': [2, 3],
    }, expectedMs: (_) => 100);
    expect(scheduler.next(1), 0);
    expect(scheduler.next(2), 2);
    expect(scheduler.next(1), 1);
    expect(scheduler.next(2), 3);
    expect(scheduler.next(1), isNull);
    expect(scheduler.isDrained, isTrue);
  });

  test('workers prefer files they already declared', () {
    final scheduler = FileScheduler(
      {
        'a_test.dart': [0],
        'b_test.dart': [1],
      },
      expectedMs: (_) => 100,
      workers: 2,
      declared: {
        1: {'b_test.dart'},
        2: {'a_test.dart'},
      },
    );
    expect(scheduler.next(1), 1);
    expect(scheduler.next(2), 0);
    expect(scheduler.isDrained, isTrue);
  });

  test('never splits a claimed file across workers even when other workers are idle', () {
    final scheduler = FileScheduler(
      {
        'long_test.dart': [0, 1, 2, 3],
        'short_test.dart': [4],
      },
      expectedMs: (i) => i == 4 ? 10 : 1000,
      workers: 2,
    );
    expect(scheduler.next(1), 0);
    scheduler.finished(0, ms: 1000);
    expect(scheduler.next(2), 4);
    scheduler.finished(4, ms: 10);
    // Worker 2 has no unclaimed files left and must not steal from long_test.dart.
    expect(scheduler.next(2), isNull);
    expect(scheduler.next(1), 1);
    expect(scheduler.next(1), 2);
    expect(scheduler.next(1), 3);
    expect(scheduler.isDrained, isTrue);
  });

  test('wakes parked slots when the last file is claimed before its tests drain', () async {
    final scheduler = FileScheduler({
      'long_test.dart': [0, 1],
    }, expectedMs: (_) => null);
    final changed = scheduler.changed;
    expect(scheduler.next(0), 0);
    await changed.timeout(const Duration(seconds: 1));
    expect(scheduler.isDrained, isFalse);
    expect(scheduler.claimableWork, 0);
    expect(scheduler.tryReleaseSlot(0), isFalse);
    expect(scheduler.tryReleaseSlot(1), isTrue);
  });

  test('drained completes when the last test is taken', () async {
    final scheduler = FileScheduler({
      'a_test.dart': [0, 1],
    }, expectedMs: (_) => 100);
    var done = false;
    final wait = scheduler.drained.then((_) => done = true);
    expect(scheduler.next(1), 0);
    await Future<void>.delayed(Duration.zero);
    expect(done, isFalse);
    expect(scheduler.next(1), 1);
    await wait;
    expect(done, isTrue);
  });

  test('sends tiny tests of its own file in one batch', () {
    final scheduler = FileScheduler({
      'a_test.dart': [0, 1, 2, 3],
    }, expectedMs: (_) => 20);
    expect(scheduler.nextBatch(1), [0, 1]);
    expect(scheduler.nextBatch(1), [2, 3]);
    expect(scheduler.nextBatch(1), isEmpty);
  });

  test('sends tests one at a time while their duration is unknown', () {
    final scheduler = FileScheduler({
      'a_test.dart': [0, 1, 2],
    }, expectedMs: (_) => null);
    expect(scheduler.nextBatch(1), [0]);
  });

  test('gives back tests a worker did not run, to run first', () async {
    final scheduler = FileScheduler({
      'a_test.dart': [0, 1, 2],
    }, expectedMs: (_) => 10);
    expect(scheduler.nextBatch(1), [0, 1, 2]);
    expect(scheduler.isDrained, isTrue);
    scheduler.giveBack([1, 2]);
    expect(scheduler.isDrained, isFalse);
    var redrained = false;
    final wait = scheduler.drained.then((_) => redrained = true);
    await Future<void>.delayed(Duration.zero);
    expect(redrained, isFalse);
    expect(scheduler.nextBatch(1), [1, 2]);
    await wait;
    expect(redrained, isTrue);
  });

  test('reports changes', () async {
    final scheduler = FileScheduler({
      'a_test.dart': [0],
    }, expectedMs: (_) => 100);
    final changed = scheduler.changed;
    expect(scheduler.next(1), 0);
    await changed;
    expect(scheduler.isDrained, isTrue);
  });

  test('without times, files no test of which ran count as the average test of the run', () {
    final scheduler = FileScheduler({
      'a_test.dart': [0, 1],
      'b_test.dart': [2, 3, 4],
    }, expectedMs: (_) => null);
    expect(scheduler.remainingMs, 0);
    expect(scheduler.next(1), 0);
    scheduler.finished(0, ms: 400);
    expect(scheduler.next(1), 1);
    scheduler.finished(1, ms: 200);
    // b has no time and none of its tests ran: 3 tests of the average 300 ms.
    expect(scheduler.remainingMs, 900);
  });
}
