import 'dart:async';
import 'dart:math';

/// Declares in a test file that its tests and setup can run on several workers
/// at once, so `--isolation=test` shares the file although it tears down.
const parallelComment = '// hottest: parallel';

/// Schedules tests onto worker slots.
abstract interface class Scheduler {
  /// Whether every test was handed out.
  bool get isDrained;

  /// Completes when a test finished or the last one was handed out.
  Future<void> get changed;

  /// Completes once every test was handed out.
  Future<void> get drained;

  /// The estimated time left of all tests not yet handed out.
  int get remainingMs;

  /// Upper bound on additional workers that could claim work. Counts unclaimed
  /// files under file isolation and for known tear downs, otherwise remaining tests.
  int get claimableWork;

  /// How many workers share the tests.
  int get workers;
  set workers(int count);

  /// Wakes workers waiting on [changed] (e.g. after concurrency adjustments).
  void notifyChanged();

  /// Hands out one or more tests for [slot], empty when none is free right now.
  List<int> nextBatch(int slot, {int budgetMs = 50, int maxCount = 100});

  /// Releases [slot] if it holds no pinned unfinished work, returning true when
  /// [slot] is free to park or exit.
  bool tryReleaseSlot(int slot);

  /// Returns [indices] from a worker that stopped before running them.
  void giveBack(List<int> indices);

  /// Records that test [index] finished in [ms].
  void finished(int index, {required int ms});
}

/// Hands out tests for per-test isolation, where every test runs alone in its
/// own fresh engine or isolate.
///
/// Keeps a file's tests on one worker while other files remain, so each worker
/// process reuses its JIT-compiled code for that file's imports. A file stays
/// on one worker while it may hold a resource that two workers can't share:
/// always with a `tearDownAll` or an `addTearDown` in a `setUpAll`, otherwise
/// until each of its `setUpAll` ran once, which happens first. Other files
/// recruit only enough sticky helpers (`ceil(leftMs / evenShareMs)`) when they
/// exceed an even share across workers, and balance by per-worker share at the
/// tail.
class TestScheduler implements Scheduler {
  /// [testsByFile] in the order to claim files, each file's tests in the order
  /// to run them (longest first, or shuffled). [expectedMs] is how long a test
  /// took last time, null for a new one.
  ///
  /// [declared] are the files each slot declared at startup, which that worker
  /// already loaded and JIT-compiled. [keepTogether] are files known to tear
  /// down, kept on one worker from the start. [setUps] has the tests that run
  /// each `setUpAll` of a file. Only running it tells whether it tears down.
  TestScheduler(
    Map<String, List<int>> testsByFile, {
    required this._expectedMs,
    this.workers = 1,
    Map<int, Set<String>> declared = const {},
    this.onPick,
    Set<String> priority = const {},
    Set<String> keepTogether = const {},
    Map<String, List<Set<int>>> setUps = const {},
  }) : _declared = {...declared},
       _priority = {...priority},
       _keepTogether = {...keepTogether},
       _files = {
         for (final MapEntry(:key, :value) in testsByFile.entries)
           key: _FileQueue.setUpAllFirst(value, setUps[key] ?? const []),
       },
       _unclaimed = testsByFile.keys.toList(),
       _left = testsByFile.values.fold(0, (sum, tests) => sum + tests.length) {
    for (final MapEntry(key: file, value: tests) in testsByFile.entries) {
      for (final index in tests) {
        _count(file, index, 1);
      }
    }
  }

  /// Minimum per-worker share required before recruiting a cold worker into an
  /// already-claimed file while unclaimed files remain.
  static const _minHelperShareMs = 1000;

  final OnPick? onPick;
  final Map<String, _FileQueue> _files;
  final List<String> _unclaimed;
  final int? Function(int index) _expectedMs;
  final Map<int, Set<String>> _declared;
  final Set<String> _priority;
  final Set<String> _keepTogether;
  final Map<int, String?> _owned = {};
  final Map<int, Set<String>> _visited = {};
  final Map<int, String> _fileOf = {};

  /// How many workers share the tests.
  @override
  int workers;
  int _left;

  ({int ms, int count}) _finished = (ms: 0, count: 0);
  Completer<void> _changed = Completer<void>();
  Completer<void> _drained = Completer<void>();

  @override
  bool get isDrained => _left == 0;

  @override
  int get claimableWork {
    int total = 0;
    for (final MapEntry(key: file, value: tests) in _files.entries) {
      if (tests.remaining.isEmpty) {
        continue;
      }
      if (_keepTogether.contains(file)) {
        if (!tests.claimed) {
          total++;
        }
      } else {
        total += tests.remaining.length;
      }
    }
    return total;
  }

  /// Keeps the remaining tests of [file] on the worker of [slot], which reported
  /// the tear down: no helpers and no tail balancing. It finishes that tear down
  /// before it starts its next test, another worker would not wait for it.
  void keepTogether(String file, {required int slot}) {
    if (!_keepTogether.add(file)) {
      return;
    }
    for (final other in [...?_files[file]?.activeSlots]) {
      if (other != slot) {
        _release(other);
      }
    }
  }

  bool _canShare(String file, _FileQueue tests) => tests.setUps.isEmpty && !_keepTogether.contains(file);

  /// Makes unfinished work available even if the worker owned a pinned file.
  void releaseExitedSlot(int slot) {
    if (_owned.containsKey(slot)) {
      _release(slot);
      _notify();
    }
  }

  @override
  bool tryReleaseSlot(int slot) {
    final owned = _owned[slot];
    if (owned != null) {
      final tests = _files[owned]!;
      if (tests.remaining.isNotEmpty && !_canShare(owned, tests)) {
        return false;
      }
    }
    _release(slot);
    return true;
  }

  @override
  void notifyChanged() => _notify();

  @override
  Future<void> get changed => _changed.future;

  @override
  Future<void> get drained {
    if (isDrained && !_drained.isCompleted) {
      _drained.complete();
    }
    return _drained.future;
  }

  @override
  int get remainingMs {
    final averageMs = _finished.count == 0 ? 0 : _finished.ms ~/ _finished.count;
    var sum = 0;
    for (final tests in _files.values) {
      sum += tests.left.ms + tests.left.unknown * averageMs;
    }
    return sum;
  }

  /// The next test for [slot], or null when all tests were handed out.
  int? next(int slot) {
    final owned = _owned[slot];
    if (owned != null) {
      if (_files[owned]!.remaining.isNotEmpty) {
        onPick?.call(PickReason.continued, const {});
        return _take(owned, _files[owned]!.remaining.removeAt(0));
      }
      _release(slot);
    }
    if (_unclaimed.isNotEmpty) {
      final declared = _declared[slot] ?? const {};
      // Claim files that failed last time first (preferring one this slot
      // declared) so failures show up right away instead of sitting at the tail.
      if (_priority.isNotEmpty) {
        final ownPriority = _unclaimed.indexWhere(
          (file) => _priority.contains(file) && declared.contains(file) && _files[file]!.remaining.isNotEmpty,
        );
        final priorityAt = ownPriority >= 0
            ? ownPriority
            : _unclaimed.indexWhere((file) => _priority.contains(file) && _files[file]!.remaining.isNotEmpty);
        if (priorityAt >= 0) {
          final file = _unclaimed.removeAt(priorityAt);
          _priority.remove(file);
          _files[file]!.claimed = true;
          _assign(slot, file, PickReason.priority);
          return _take(file, _files[file]!.remaining.removeAt(0));
        }
        _priority.clear();
      }
      // Recruit a sticky helper only while a file's per-worker remaining work
      // still exceeds an even share across workers.
      final evenShareMs = remainingMs ~/ max(1, workers);
      final behind = _fileNeedingHelp(slot, evenShareMs: evenShareMs);
      if (behind != null) {
        _assign(slot, behind.file, PickReason.balance, balance: (shareMs: behind.shareMs, evenShareMs: evenShareMs));
        return _take(behind.file, _files[behind.file]!.remaining.removeAt(0));
      }
      final ownAt = _unclaimed.indexWhere((file) => declared.contains(file) && _files[file]!.remaining.isNotEmpty);
      if (ownAt >= 0) {
        final file = _unclaimed.removeAt(ownAt);
        _files[file]!.claimed = true;
        _assign(slot, file, PickReason.declared);
        return _take(file, _files[file]!.remaining.removeAt(0));
      }
      while (_unclaimed.isNotEmpty) {
        final file = _unclaimed.removeAt(0);
        if (_files[file]!.remaining.isEmpty) {
          continue;
        }
        _files[file]!.claimed = true;
        _assign(slot, file, PickReason.queued);
        return _take(file, _files[file]!.remaining.removeAt(0));
      }
    }
    final file = _tailFile(slot);
    if (file == null) {
      return null;
    }
    _assign(slot, file, _visited[slot]?.contains(file) == true ? PickReason.warmTail : PickReason.tail);
    return _take(file, _files[file]!.remaining.removeAt(0));
  }

  @override
  List<int> nextBatch(int slot, {int budgetMs = 50, int maxCount = 100}) {
    final first = next(slot);
    if (first == null) {
      return const [];
    }
    final file = _fileOf[first]!;
    final batch = [first];
    // Batch tiny known tests only when this slot is the sole worker on the
    // file; shared files go out one test at a time so workers finish together.
    if (_files[file]!.activeSlots.length > 1) {
      return batch;
    }
    final firstEstimate = _expectedMs(first);
    if (firstEstimate == null || firstEstimate >= budgetMs) {
      return batch;
    }
    final remaining = _files[file]!.remaining;
    int limit = maxCount;
    if (!_keepTogether.contains(file)) {
      final share = max(1, (_left + 1) ~/ max(1, workers));
      limit = min(limit, share);
    }
    int budget = budgetMs - firstEstimate;
    while (remaining.isNotEmpty && batch.length < limit) {
      final estimate = _expectedMs(remaining.first);
      if (estimate == null || estimate > budget) {
        break;
      }
      budget -= estimate;
      batch.add(_take(file, remaining.removeAt(0)));
    }
    return batch;
  }

  @override
  void giveBack(List<int> indices) {
    for (final index in indices.reversed) {
      final file = _fileOf.remove(index);
      if (file == null) {
        continue;
      }
      final tests = _files[file]!;
      tests.remaining.insert(0, index);
      _count(file, index, 1);
      _left++;
      if (tests.activeSlots.isEmpty && tests.claimed) {
        tests.claimed = false;
        _unclaimed.insert(0, file);
      }
    }
    if (_left > 0 && _drained.isCompleted) {
      _drained = Completer<void>();
    }
    _notify();
  }

  /// Only a worker that reached the test or its hooks [reported] whether its
  /// setUpAll tears down, not one that crashed.
  @override
  void finished(int index, {required int ms, bool reported = true}) {
    _finished = (ms: _finished.ms + ms, count: _finished.count + 1);
    _files[_fileOf[index]]?.setUps.removeWhere((tests) => tests.remove(index) && (reported || tests.isEmpty));
    _notify();
  }

  void _assign(int slot, String file, PickReason reason, {BalanceShares? balance}) {
    final tests = _files[file]!;
    onPick?.call(reason, tests.activeSlots, balance: balance);
    _release(slot);
    _owned[slot] = file;
    tests.activeSlots.add(slot);
    (_visited[slot] ??= {}).add(file);
  }

  void _release(int slot) {
    final previous = _owned.remove(slot);
    if (previous != null) {
      final tests = _files[previous];
      if (tests != null) {
        tests.activeSlots.remove(slot);
        if (tests.activeSlots.isEmpty && tests.claimed && tests.remaining.isNotEmpty) {
          tests.claimed = false;
          _unclaimed.insert(0, previous);
        }
      }
    }
  }

  int _take(String file, int index) {
    _left--;
    _count(file, index, -1);
    _fileOf[index] = file;
    if (isDrained) {
      _notify();
      drained;
    }
    return index;
  }

  int _averageMs() => _finished.count == 0 ? 100 : max(1, _finished.ms ~/ _finished.count);

  int _leftMs(_FileQueue tests, int averageMs) => tests.left.ms + tests.left.unknown * averageMs;

  ({String file, int shareMs})? _fileNeedingHelp(int slot, {required int evenShareMs}) {
    final averageMs = _averageMs();
    final visited = _visited[slot] ?? const {};
    String? best;
    var bestShare = evenShareMs;
    for (final MapEntry(key: file, value: tests) in _files.entries) {
      if (!tests.claimed || !_canShare(file, tests) || tests.remaining.length < 2) {
        continue;
      }
      final active = max(1, tests.activeSlots.length);
      final leftMs = _leftMs(tests, averageMs);
      final sharePerActive = leftMs ~/ active;
      if (sharePerActive <= bestShare) {
        continue;
      }
      // Don't recruit a cold worker unless splitting still gives each worker
      // enough work to amortize loading and JIT-compiling the file.
      if (!visited.contains(file) && leftMs ~/ (active + 1) < _minHelperShareMs) {
        continue;
      }
      best = file;
      bestShare = sharePerActive;
    }
    if (best == null) {
      return null;
    }
    return (file: best, shareMs: bestShare);
  }

  String? _tailFile(int slot) {
    final averageMs = _averageMs();
    final warm = _visited[slot];
    if (warm != null && warm.isNotEmpty) {
      final revisited = _longestPerWorker(averageMs, only: warm);
      if (revisited != null) {
        return revisited;
      }
    }
    return _longestPerWorker(averageMs);
  }

  String? _longestPerWorker(int averageMs, {Set<String>? only}) {
    String? best;
    var bestShare = -1;
    for (final MapEntry(key: file, value: tests) in _files.entries) {
      if (tests.remaining.isEmpty || !_canShare(file, tests)) {
        continue;
      }
      if (only != null && !only.contains(file)) {
        continue;
      }
      final active = max(1, tests.activeSlots.length);
      final share = _leftMs(tests, averageMs) ~/ active;
      if (share > bestShare) {
        best = file;
        bestShare = share;
      }
    }
    return best;
  }

  void _count(String file, int index, int sign) {
    final tests = _files[file]!;
    final expected = _expectedMs(index);
    if (expected == null) {
      tests.left = (ms: tests.left.ms, unknown: tests.left.unknown + sign);
      return;
    }
    tests.left = (ms: tests.left.ms + sign * expected, unknown: tests.left.unknown);
  }

  void _notify() {
    final changed = _changed;
    _changed = Completer<void>();
    changed.complete();
  }
}

class _FileQueue {
  _FileQueue(this.remaining, this.setUps);

  /// [tests] with one test of each of the [setUps] first. Those without a
  /// selected test never run.
  factory _FileQueue.setUpAllFirst(List<int> tests, List<Set<int>> setUps) {
    if (setUps.isEmpty) {
      return _FileQueue([...tests], []);
    }
    final selected = tests.toSet();
    final pending = setUps.map((it) => it.intersection(selected)).where((it) => it.isNotEmpty).toList();
    final notCovered = [...pending];
    final first = <int>{};
    for (final index in tests) {
      if (notCovered.isEmpty) {
        break;
      }
      if (notCovered.any((it) => it.contains(index))) {
        first.add(index);
        notCovered.removeWhere((it) => it.contains(index));
      }
    }
    return _FileQueue([...first, ...tests.where((it) => !first.contains(it))], pending);
  }

  final List<int> remaining;

  /// The tests of each `setUpAll` that did not run yet.
  final List<Set<int>> setUps;
  bool claimed = false;
  final Set<int> activeSlots = {};
  ({int ms, int unknown}) left = (ms: 0, unknown: 0);
}

/// Called synchronously once per batch, before the new slot joins the file.
/// The other slots still own the queue, only unassigned work can be stolen.
typedef OnPick = void Function(PickReason reason, Set<int> otherSlots, {BalanceShares? balance});

/// Estimated milliseconds per worker before the helper joined.
typedef BalanceShares = ({int shareMs, int evenShareMs});

enum PickReason { priority, declared, queued, continued, balance, warmTail, tail }
