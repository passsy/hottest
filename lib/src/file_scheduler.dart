import 'dart:async';
import 'dart:math';

/// Hands out tests file by file, like `dart test` runs every file in one
/// isolate: a worker claims a file and runs its tests in order, so the
/// file's `setUpAll` and lazily created state run once, and tests that rely
/// on the tests before them in their file see them.
///
/// An idle worker takes tests from the end of the file with the most time
/// left, unless setting the file up again costs more than half of that time,
/// once every file is claimed, or earlier when that file would still run
/// after the others finished: its time left beats an even share of all the
/// time left. Setting up is the file's setUpAll, and state
/// its tests create lazily: what its first test takes longer than the
/// others. A file is only shared after its first test reported that, which
/// also estimates its other tests when no run before timed them.
class FileScheduler {
  /// [testsByFile] in the order to claim the files, each in the order to
  /// run its tests. [expectedMs] is how long a test took last time, null for
  /// a new one, which counts as long as the file's tests took so far.
  ///
  /// [ordered] files stay on the worker that claimed them, as their tests
  /// rely on the tests before them. [workers] is how many share the tests.
  /// [setUpMs] is what sharing a file cost in earlier runs.
  ///
  /// [declared] are the files the worker of each slot declared already. A
  /// worker claims those first, as declaring a file again can take long.
  FileScheduler(
    Map<String, List<int>> testsByFile, {
    required this._expectedMs,
    Set<String> ordered = const {},
    this.workers = 1,
    Map<String, int> setUpMs = const {},
    Map<int, Set<String>> declared = const {},
  }) : setUpMs = {...setUpMs},
       _declared = {...declared},
       _ordered = {...ordered},
       _files = {
         for (final MapEntry(:key, :value) in testsByFile.entries) key: _FileTests([...value]),
       },
       _unclaimed = testsByFile.keys.toList(),
       _left = testsByFile.values.fold(0, (sum, tests) => sum + tests.length) {
    for (final MapEntry(key: file, value: tests) in testsByFile.entries) {
      for (final index in tests) {
        _count(file, index, 1);
      }
    }
  }

  final Map<String, _FileTests> _files;
  final List<String> _unclaimed;
  final int? Function(int index) _expectedMs;
  final Set<String> _ordered;
  final Map<int, Set<String>> _declared;

  /// How many workers share the tests, more when another pool hands its
  /// slots over.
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

  /// The worker in each slot, by the slot's index.
  final Map<int, _Slot> _slots = {};

  _Slot _slot(int slot) => _slots[slot] ??= _Slot();

  /// Tests that were the first of their file in their worker.
  final Set<int> _firsts = {};

  /// [_firsts] that a worker took from a file another worker claimed.
  final Set<int> _sharedFirsts = {};

  /// What a worker spends on a file before its first test there, measured
  /// when it shared the file: how much longer that test took than usual.
  /// From earlier runs, and updated in this one.
  final Map<String, int> setUpMs;

  /// Every test that finished in this run, of any file, for the files that
  /// have no time yet, see [remainingMs].
  var _finished = (ms: 0, count: 0);

  /// The file of every test handed out.
  final Map<int, String> _fileOf = {};

  /// The ordered files that still had tests to run when a worker ran out of
  /// work: where keeping a file in one worker made the run longer.
  final Set<String> heldBack = {};

  /// Keeps the tests left of [file] with the worker that claimed it, once a
  /// test of it showed that they share what only one worker should set up.
  void keepTogether(String file) => _ordered.add(file);

  var _changed = Completer<void>();
  final _drained = Completer<void>();

  /// Whether every test was handed out.
  bool get isDrained => _left == 0;

  /// Completes when a test finished or the last one was handed out, when a
  /// worker without a test may find one.
  ///
  /// Workers are slots: a replacement worker continues the file of the
  /// worker it replaced.
  Future<void> get changed => _changed.future;

  /// Completes once every test was handed out.
  Future<void> get drained {
    if (isDrained && !_drained.isCompleted) {
      _drained.complete();
    }
    return _drained.future;
  }

  /// The next test for the worker in [slot], or null when none is free for
  /// it right now.
  int? next(int slot) {
    final owned = _slot(slot).owned;
    if (owned != null && _files[owned]!.remaining.isNotEmpty) {
      return _take(slot, owned, _files[owned]!.remaining.removeAt(0));
    }
    if (_unclaimed.isNotEmpty) {
      // A file far longer than its share finishes last when it only gets
      // help after every other file is claimed.
      final behind = _fileToShare(slot, minGainMs: _evenShareMs());
      if (behind != null) {
        return _take(slot, behind, _files[behind]!.remaining.removeLast());
      }
    }
    final declared = _declared[slot] ?? const {};
    final ownAt = _unclaimed.indexWhere((file) => declared.contains(file) && _files[file]!.remaining.isNotEmpty);
    if (ownAt >= 0) {
      final file = _unclaimed.removeAt(ownAt);
      _slot(slot).owned = file;
      return _take(slot, file, _files[file]!.remaining.removeAt(0));
    }
    while (_unclaimed.isNotEmpty) {
      final file = _unclaimed.removeAt(0);
      if (_files[file]!.remaining.isEmpty) {
        continue;
      }
      _slot(slot).owned = file;
      return _take(slot, file, _files[file]!.remaining.removeAt(0));
    }
    final file = _fileToShare(slot);
    if (file == null) {
      return null;
    }
    return _take(slot, file, _files[file]!.remaining.removeLast());
  }

  /// [next], followed by more tests of the same file while they are
  /// expected to take [budgetMs] together, so tiny tests go out in one
  /// message instead of a round trip each. Empty when none is free.
  List<int> nextBatch(int slot, {int budgetMs = 50, int maxCount = 100}) {
    final first = next(slot);
    if (first == null) {
      return const [];
    }
    final file = _fileOf[first]!;
    final batch = [first];
    // A shared file goes out a test at a time, from its end.
    if (_slot(slot).owned != file) {
      return batch;
    }
    final remaining = _files[file]!.remaining;
    var budget = budgetMs - (_estimateMs(file, first) ?? budgetMs);
    while (remaining.isNotEmpty && batch.length < maxCount) {
      final estimate = _estimateMs(file, remaining.first);
      if (estimate == null || estimate > budget) {
        break;
      }
      budget -= estimate;
      batch.add(_take(slot, file, remaining.removeAt(0)));
    }
    return batch;
  }

  /// The file the worker in [slot] claimed, while it has tests left.
  String? claimedBy(int slot) {
    final file = _slots[slot]?.owned;
    return file != null && _files[file]!.remaining.isNotEmpty ? file : null;
  }

  /// The worker in [slot] takes no more tests. The tests left of the file it
  /// claimed go to the next worker that claims a file, in their order.
  void leave(int slot) {
    final file = _slots[slot]?.owned;
    _slots[slot]?.owned = null;
    if (file != null && _files[file]!.remaining.isNotEmpty && !_unclaimed.contains(file)) {
      _unclaimed.insert(0, file);
    }
    _notify();
  }

  /// Puts back [indices] that were handed out to a worker that stopped
  /// before it ran them, to run first.
  void giveBack(List<int> indices) {
    for (final index in indices.reversed) {
      final file = _fileOf.remove(index);
      if (file == null) {
        continue;
      }
      _files[file]!.remaining.insert(0, index);
      _count(file, index, 1);
      _firsts.remove(index);
      _sharedFirsts.remove(index);
      _left++;
    }
    _notify();
  }

  /// Records that a test finished after [ms], of which its file's setUpAll
  /// took [setUpAllMs].
  void finished(int index, {required int ms, int setUpAllMs = 0}) {
    final file = _fileOf[index];
    if (file == null) {
      return _notify();
    }
    _finished = (ms: _finished.ms + ms, count: _finished.count + 1);
    if (_sharedFirsts.contains(index)) {
      final usual = _expectedMs(index);
      if (usual != null) {
        setUpMs[file] = max(0, ms - usual);
      }
    }
    final tests = _files[file]!;
    if (_firsts.contains(index)) {
      final before = tests.first;
      if (before == null || ms > before.ms) {
        tests.first = (index: index, ms: ms, setUpAllMs: setUpAllMs);
      }
    } else {
      final ran = tests.ran ?? (ms: 0, count: 0);
      tests.ran = (ms: ran.ms + ms, count: ran.count + 1);
    }
    _notify();
  }

  int _take(int slot, String file, int index) {
    _left--;
    _count(file, index, -1);
    _fileOf[index] = file;
    final taker = _slot(slot);
    if (taker.setUp.add(file)) {
      _firsts.add(index);
      if (taker.owned != file) {
        _sharedFirsts.add(index);
      }
    }
    if (isDrained) {
      _notify();
      drained;
    }
    return index;
  }

  String? _fileToShare(int slot, {int minGainMs = 0}) {
    final waiting = <String>[];
    String? best;
    var bestGain = minGainMs;
    for (final MapEntry(key: file, value: tests) in _files.entries) {
      if (tests.remaining.length < 2) {
        continue;
      }
      if (_ordered.contains(file)) {
        waiting.add(file);
        continue;
      }
      final setUpMs = _setUpMsOf(file);
      // Its first test is still running, sharing it might repeat an
      // expensive set up. And only that test tells whether the file takes
      // down what it set up, which keeps it together.
      if (setUpMs == null || tests.first == null) {
        continue;
      }
      final leftMs = _leftMs(file);
      if (leftMs == null) {
        continue;
      }
      final costMs = (_slots[slot]?.setUp.contains(file) ?? false) ? 0 : setUpMs;
      final gain = leftMs - 2 * costMs;
      if (gain > bestGain) {
        best = file;
        bestGain = gain;
      }
    }
    // The worker has nothing to do now, while those files have tests left.
    if (best == null && minGainMs == 0) {
      heldBack.addAll(waiting);
    }
    return best;
  }

  /// The time left of all tests, known so far, split evenly on the workers.
  int _evenShareMs() => remainingMs ~/ workers;

  /// The time the tests no worker took yet take, as far as known.
  ///
  /// A test without a time counts as the usual one of its file, or before
  /// any of its file finished, as the average test of this run. Without a
  /// history, in a first run, most files have no time, and a pool would
  /// think it had nearly nothing left and take no free slot.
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
    return (ran != null ? ran.ms ~/ ran.count : null) ?? (first == null ? null : max(1, first.ms - first.setUpAllMs));
  }

  /// What a worker spends on [file] before its first test there: its
  /// setUpAll, and what its first test took longer than the others, null
  /// before its first test finished.
  int? _setUpMsOf(String file) {
    final _FileTests(:ran, :first) = _files[file]!;
    final measured = setUpMs[file];
    if (measured != null) {
      return max(first?.setUpAllMs ?? 0, measured);
    }
    if (first == null) {
      return null;
    }
    // What the first test takes on its own, from the other tests that ran,
    // or the run before. Without either, only setUpAll is known.
    final alone = ran != null ? ran.ms ~/ ran.count : _expectedMs(first.index);
    if (alone == null) {
      return first.setUpAllMs;
    }
    return max(first.setUpAllMs, first.ms - alone);
  }

  /// How long the tests left of [file] take, null when nothing says so yet.
  int? _leftMs(String file) {
    final left = _files[file]!.left;
    if (left.unknown == 0) {
      return left.ms;
    }
    final usual = _usualMs(file);
    return usual == null ? null : left.ms + left.unknown * usual;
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

  /// The tests no worker took yet, in the order to run them.
  final List<int> remaining;

  /// Of [remaining]: what those with a known time take together, and how
  /// many have none. Kept up to date, as a suite of thousands of tiny tests
  /// asks for the time left once per test.
  ({int ms, int unknown}) left = (ms: 0, unknown: 0);

  /// The slowest first test of the file in a worker, and its setUpAll.
  ({int index, int ms, int setUpAllMs})? first;

  /// How long the tests took that were not the first in their worker, as
  /// their sum and count.
  ({int ms, int count})? ran;
}

/// A place for a worker in a [FileScheduler]. A replacement worker takes the
/// slot of the one it replaced.
class _Slot {
  /// The file its worker claimed.
  String? owned;

  /// The files its worker ran a test of, so their setUpAll already ran.
  final Set<String> setUp = {};
}
