import 'dart:async';
import 'dart:math';
import 'package:hottest/src/test_scheduler.dart';

/// Cuts the [tests] of a parallel file into parts that follow each other.
///
/// Only the number of tests decides, not the workers or earlier timings. So a
/// test that relies on an earlier one passes or fails the same way on each
/// machine. 32 parts keep the workers busy until the end of the file, and
/// thousands of tiny tests don't pay for an engine each.
List<List<int>> partsOf(List<int> tests) {
  final count = min(32, tests.length);
  return [
    for (int part = 0; part < count; part++)
      tests.sublist(part * tests.length ~/ count, (part + 1) * tests.length ~/ count),
  ];
}

/// Hands out tests file by file, like `dart test` / `flutter test` runs every
/// file in one isolate or engine: a worker claims a file and runs all of its
/// tests strictly in order, so `setUpAll`, `tearDownAll`, and intra-file state
/// match upstream semantics.
///
/// A part of a file that declares `// hottest: parallel` counts as a file of its
/// own, see [partsOf].
class FileScheduler implements Scheduler {
  /// [testsByFile] in the order to claim the files, each in the order to
  /// run its tests. [expectedMs] is how long a test took last time, null for
  /// a new one, which counts as long as the file's tests took so far.
  ///
  /// [declared] are the files the worker of each slot declared already. A
  /// worker claims those first, as declaring a file again can take long.
  FileScheduler(
    Map<String, List<int>> testsByFile, {
    required this._expectedMs,
    this.workers = 1,
    this.onPick,
    Map<int, Set<String>> declared = const {},
  }) : _declared = {...declared},
       _files = {
         for (final MapEntry(:key, :value) in testsByFile.entries) key: _FileTests([...value]),
       },
       _unclaimed = [
         for (final entry in testsByFile.entries)
           if (entry.value.isNotEmpty) entry.key,
       ],
       _left = testsByFile.values.fold(0, (sum, tests) => sum + tests.length) {
    for (final MapEntry(key: file, value: tests) in testsByFile.entries) {
      for (final index in tests) {
        _count(file, index, 1);
      }
    }
  }

  final OnPick? onPick;
  final Map<String, _FileTests> _files;
  final List<String> _unclaimed;
  final int? Function(int index) _expectedMs;
  final Map<int, Set<String>> _declared;

  /// How many workers share the tests, more when another pool hands its
  /// slots over.
  @override
  int workers;
  int _left;

  /// Adds ([sign] 1) or removes (-1) a test of [file] from
  /// [_FileTests.left].
  void _count(String file, int index, int sign) {
    final tests = _files[file]!;
    final left = tests.left;
    final expected = _expectedMs(index);
    if (expected == null) {
      tests.left = (ms: left.ms, unknown: left.unknown + sign);
      return;
    }
    tests.left = (ms: left.ms + sign * expected, unknown: left.unknown);
  }

  /// The file owned by each worker slot.
  final Map<int, String?> _owned = {};

  /// Tests that were the first of their file in their worker.
  final Set<int> _firsts = {};

  /// Every test that finished in this run, of any file, for the files that
  /// have no time yet, see [remainingMs].
  var _finished = (ms: 0, count: 0);

  /// The file of every test handed out.
  final Map<int, String> _fileOf = {};

  var _changed = Completer<void>();
  var _drained = Completer<void>();

  /// Whether every test was handed out.
  @override
  bool get isDrained => _left == 0;

  @override
  int get claimableWork => _unclaimed.length;

  @override
  bool tryReleaseSlot(int slot) {
    final owned = _owned[slot];
    if (owned != null && _files[owned]!.remaining.isNotEmpty) {
      return false;
    }
    _owned.remove(slot);
    return true;
  }

  @override
  void notifyChanged() => _notify();

  /// Completes when a test finished or the last one was handed out, when a
  /// worker without a test may find one.
  ///
  /// Workers are slots: a replacement worker continues the file of the
  /// worker it replaced.
  @override
  Future<void> get changed => _changed.future;

  /// Completes once every test was handed out.
  @override
  Future<void> get drained {
    if (isDrained && !_drained.isCompleted) {
      _drained.complete();
    }
    return _drained.future;
  }

  /// The next test for the worker in [slot], or null when none is free for
  /// it right now.
  int? next(int slot) {
    final owned = _owned[slot];
    if (owned != null && _files[owned]!.remaining.isNotEmpty) {
      onPick?.call(PickReason.continued, const {});
      return _take(owned, _files[owned]!.remaining.removeAt(0), firstOfFile: false);
    }
    if (_unclaimed.isEmpty) {
      return null;
    }
    final declared = _declared[slot] ?? const {};
    final ownAt = _unclaimed.indexWhere(declared.contains);
    final file = _unclaimed.removeAt(max(0, ownAt));
    onPick?.call(ownAt >= 0 ? PickReason.declared : PickReason.queued, const {});
    _owned[slot] = file;
    return _take(file, _files[file]!.remaining.removeAt(0), firstOfFile: true);
  }

  /// [next], followed by more tests of the same file while they are
  /// expected to take [budgetMs] together, so tiny tests go out in one
  /// message instead of a round trip each. Empty when none is free.
  @override
  List<int> nextBatch(int slot, {int budgetMs = 50, int maxCount = 100}) {
    final first = next(slot);
    if (first == null) {
      return const [];
    }
    final file = _fileOf[first]!;
    final batch = [first];
    final remaining = _files[file]!.remaining;
    var budget = budgetMs - (_estimateMs(file, first) ?? budgetMs);
    while (remaining.isNotEmpty && batch.length < maxCount) {
      final estimate = _estimateMs(file, remaining.first);
      if (estimate == null || estimate > budget) {
        break;
      }
      budget -= estimate;
      batch.add(_take(file, remaining.removeAt(0), firstOfFile: false));
    }
    return batch;
  }

  /// Puts back [indices] that were handed out to a worker that stopped
  /// before it ran them, to run first.
  @override
  void giveBack(List<int> indices) {
    for (final index in indices.reversed) {
      final file = _fileOf.remove(index);
      if (file == null) {
        continue;
      }
      _files[file]!.remaining.insert(0, index);
      _count(file, index, 1);
      _firsts.remove(index);
      _left++;
    }
    if (_left > 0 && _drained.isCompleted) {
      _drained = Completer<void>();
    }
    _notify();
  }

  @override
  void finished(int index, {required int ms}) {
    final file = _fileOf[index];
    if (file == null) {
      return _notify();
    }
    _finished = (ms: _finished.ms + ms, count: _finished.count + 1);
    final tests = _files[file]!;
    if (_firsts.contains(index)) {
      final before = tests.first;
      if (before == null || ms > before) {
        tests.first = ms;
      }
    } else {
      final ran = tests.ran ?? (ms: 0, count: 0);
      tests.ran = (ms: ran.ms + ms, count: ran.count + 1);
    }
    _notify();
  }

  int _take(String file, int index, {required bool firstOfFile}) {
    _left--;
    _count(file, index, -1);
    _fileOf[index] = file;
    if (firstOfFile) {
      _firsts.add(index);
    }
    if (isDrained) {
      _notify();
      drained;
    } else if (firstOfFile && _unclaimed.isEmpty) {
      // Wake parked slots now, even when the last file starts a long test.
      _notify();
    }
    return index;
  }

  /// The time the tests no worker took yet take, as far as known.
  ///
  /// A test without a time counts as the usual one of its file, or before
  /// any of its file finished, as the average test of this run.
  @override
  int get remainingMs {
    final averageMs = _finished.count == 0 ? 0 : _finished.ms ~/ _finished.count;
    var sum = 0;
    for (final MapEntry(key: file, value: tests) in _files.entries) {
      sum += tests.left.ms + tests.left.unknown * (_usualMs(file) ?? averageMs);
    }
    return sum;
  }

  /// How long a test of [file] takes, null when nothing says so yet.
  int? _estimateMs(String file, int index) {
    return _expectedMs(index) ?? _usualMs(file);
  }

  /// What a test of [file] without a time of its own takes, from the tests
  /// of the file that ran, null before any did.
  int? _usualMs(String file) {
    final _FileTests(:ran, :first) = _files[file]!;
    return (ran != null ? ran.ms ~/ ran.count : null) ?? (first == null ? null : max(1, first));
  }

  void _notify() {
    final changed = _changed;
    _changed = Completer<void>();
    changed.complete();
  }
}

/// A test file of a [FileScheduler]: its tests left, and what those that
/// ran took.
class _FileTests {
  _FileTests(this.remaining);

  /// Indices of the tests no worker took yet.
  final List<int> remaining;

  /// Sum of the known times of [remaining], and how many of [remaining]
  /// have none, updated as tests go in and out.
  ({int ms, int unknown}) left = (ms: 0, unknown: 0);

  /// Duration of the first test of this file on its worker.
  int? first;

  /// Sum and count of the tests after the first.
  ({int ms, int count})? ran;
}
