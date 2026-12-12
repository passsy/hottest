import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:hottest/src/analysis.dart';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/coverage.dart';
import 'package:hottest/src/file_scheduler.dart';
import 'package:hottest/src/perfetto_trace.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/run/history.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/run_limited.dart';
import 'package:hottest/src/run/shared_set_ups.dart';
import 'package:hottest/src/run/timeouts.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';
import 'package:hottest/src/test_scheduler.dart';
import 'package:hottest/src/worker_scaler.dart';
import 'package:vm_service/vm_service.dart' as vm;

/// Warm workers that pull tests from a shared queue.
///
/// Each worker declares a share of the test files when it starts and any
/// other file when it gets its first test of it. By default each file runs
/// in a fresh engine or isolate of its own in the worker, see `_isolation`
/// in worker.dart, so files with different test bindings share workers.
class WorkerPool {
  WorkerPool(this._sdk, this._dill, this._options, List<String> testFiles, {this.timelineClock})
    : allFiles = [...testFiles];

  /// Every test file of the program, relative to the project, in the order the
  /// entry declares them.
  final List<String> allFiles;

  final Stopwatch? timelineClock;

  /// Execution spans of tests run in this pool when a [timelineClock] was
  /// provided (for `HOTTEST_RESOURCES` / `HOTTEST_PROFILE`).
  final List<TestTimelineEntry> timeline = [];

  /// Live worker process IDs, for periodic CPU and RAM sampling.
  Iterable<({int workerId, int pid})> get liveWorkerPids => [
    for (final worker in _allWorkers)
      if (!worker.hasExited) (workerId: worker.id.value, pid: worker.pid),
  ];

  /// The files each worker declared when it started, by its slot. A worker
  /// declares any other file when it gets its first test of it.
  final List<Set<String>> _shards = [];

  static const _id = PoolId(0);

  final Sdk _sdk;
  final File _dill;
  final Options _options;
  final History _history = History();
  final List<Worker> _workers = [];
  final List<Worker> _allWorkers = [];
  int _nextId = 0;

  /// Perfetto CPU samples and timeline slices collected across every worker
  /// started by this pool (available after [exit]).
  List<PerfettoWorkerTrace> get perfettoTraces => [
    for (final worker in _allWorkers)
      if (worker.perfettoTrace case final trace?) trace,
  ];

  /// The test files, like `test/a_test.dart`, whose main threw also alone in
  /// a fresh engine or isolate, with the error. Like `flutter test`, each
  /// counts as a failed test.
  final Map<String, String> undeclarable = {};

  /// The workers that ran tests at the same time, fewer than [slots] when
  /// the ramp up was faster than the suite.
  int get workersUsed => min(slots, _workers.length);

  /// The tests of the program, in declaration order.
  List<Declaration> declarations = const [];

  List<String> get _names => [for (final it in declarations) it.name];

  /// The tests by name with where they are declared, see [_locate].
  Future<Map<String, Declaration>>? _located;

  /// [declarations] with where each test is declared, when a file report
  /// asked for it.
  Future<List<Declaration>> get locatedDeclarations async {
    final located = await _located?.catchError((Object _) => <String, Declaration>{});
    if (located == null) {
      return declarations;
    }
    return [for (final declaration in declarations) located[declaration.name] ?? declaration];
  }

  /// Starts a worker per slot, each declares a share of the files, as
  /// declaring runs every file's main and flutter_test_config, which can
  /// take a while, like Flutter's own that asks Skia Gold. Returns the names
  /// of the tests.
  Future<List<String>> start() async {
    final shards = _shard(allFiles, max(1, min(_options.workers, allFiles.length)));
    final workers = await Future.wait([for (final shard in shards) _spawn(shard: shard)]);
    _workers.addAll(workers);
    _shards.addAll(shards);
    final declared = await Future.wait(workers.map((it) => it.ready));
    for (final it in declared) {
      for (final MapEntry(key: file, value: error) in it.undeclarable.entries) {
        undeclarable[file] = error;
      }
    }
    declarations = _merge(declared);
    _indexFiles();
    if (_options.fileReporters.isNotEmpty) {
      _located = _locate();
    }
    await grow(_options.workers);
    return _names;
  }

  /// [files] in [count] shards that take about as long to declare and run,
  /// by the time their tests took last time, the longest first.
  List<Set<String>> _shard(List<String> files, int count) {
    // Declaring a file takes time too, also when its tests are quick.
    int weight(String file) => _history.fileDurationMs(file) + 100;
    final shards = List.generate(count, (_) => <String>{});
    final sizes = List.filled(count, 0);
    for (final file in [...files]..sort((a, b) => weight(b).compareTo(weight(a)))) {
      final smallest = sizes.indexOf(sizes.reduce(min));
      shards[smallest].add(file);
      sizes[smallest] += weight(file);
    }
    return shards;
  }

  /// The tests of [declared], file by file in the order of the entry, so the
  /// tests of a file follow each other. A file several workers declared
  /// counts once.
  List<Declaration> _merge(List<Declared> declared) {
    final byFile = <String, List<Declaration>>{};
    for (final it in declared) {
      final ofWorker = <String, List<Declaration>>{};
      for (final declaration in it.tests) {
        (ofWorker[splitTestName(declaration.name).$1] ??= []).add(declaration);
      }
      for (final MapEntry(:key, :value) in ofWorker.entries) {
        byFile.putIfAbsent(key, () => value);
      }
    }
    return [
      for (final file in allFiles) ...?byFile.remove(file),
      // Files the entry does not know, which can't happen.
      for (final tests in byFile.values) ...tests,
    ];
  }

  /// The index of each file's first test in [declarations].
  final Map<String, int> _firstOfFile = {};

  /// How many tests each file declared in [declarations].
  final Map<String, int> _countOfFile = {};

  void _indexFiles() {
    _firstOfFile.clear();
    _countOfFile.clear();
    for (final (i, declaration) in declarations.indexed) {
      final file = splitTestName(declaration.name).$1;
      _firstOfFile.putIfAbsent(file, () => i);
      _countOfFile.update(file, (count) => count + 1, ifAbsent: () => 1);
    }
  }

  int? _historyTimingMs(List<String> names, int index) {
    final file = splitTestName(names[index]).$1;
    final first = _firstOfFile[file];
    if (first == null) {
      return null;
    }
    return _history.timingMs(file, index - first);
  }

  /// How a worker finds the test at [index]: by its file and its position
  /// there, so a worker that has not declared the file yet can.
  String _address(int index) {
    final name = declarations[index].name;
    final file = splitTestName(name).$1;
    return '$index ${index - _firstOfFile[file]!} ${_countOfFile[file]!} $file\t${jsonEncode(name)}';
  }

  /// Only file reports list where tests are. That takes a stack trace per
  /// test, slow for thousands, so workers of their own find out, split by
  /// file, while the tests run.
  Future<Map<String, Declaration>> _locate() async {
    final testsPerFile = <String, int>{};
    for (final declaration in declarations) {
      testsPerFile.update(splitTestName(declaration.name).$1, (count) => count + 1, ifAbsent: () => 1);
    }
    final chunks = List.generate(min(testsPerFile.length, max(1, availableProcessors() ~/ 2)), (_) => <String>{});
    final sizes = List.filled(chunks.length, 0);
    for (final MapEntry(key: file, value: count)
        in testsPerFile.entries.toList()..sort((a, b) => b.value.compareTo(a.value))) {
      final smallest = sizes.indexOf(sizes.reduce(min));
      chunks[smallest].add(file);
      sizes[smallest] += count;
    }
    final located = await Future.wait([
      for (final chunk in chunks)
        Worker.start(WorkerId(_nextId++), _sdk, _dill, _options, chunk, locate: true).then((locating) async {
          try {
            return (await locating.ready).tests;
          } finally {
            await locating.exit();
          }
        }),
    ]);
    return {
      for (final tests in located)
        for (final test in tests) test.name: test,
    };
  }

  /// How many tests or files run at the same time.
  int slots = 1;

  /// Lets [count] tests or files run at the same time, see [slots].
  ///
  /// Starts no worker, `runAll` starts them as tests come. Exits the workers
  /// beyond [count] that declared a share of the files.
  Future<void> grow(int count) async {
    slots = count;
    // More workers declared a share of the files than this pool gets.
    if (_workers.length > max(1, count)) {
      final extra = _workers.sublist(max(1, count));
      _workers.removeRange(max(1, count), _workers.length);
      _shards.removeRange(max(1, count), _shards.length);
      await Future.wait(extra.map((it) => it.exit()));
    }
  }

  /// A worker starts with [shard] declared, by default with none, and
  /// declares a file when it gets its first test of it.
  Future<Worker> _spawn({Set<String> shard = const {}}) async {
    final worker = await Worker.start(WorkerId(_nextId++), _sdk, _dill, _options, shard);
    _allWorkers.add(worker);
    return worker;
  }

  Future<Map<int, TestResult>> runAll(List<String> names, String? filter, {ResourceMonitor? resourceMonitor}) async {
    final seed = _options.seed;
    if (seed != null) {
      stdout.writeln('Shuffling test order with --test-randomize-ordering-seed=$seed');
    }
    final progress = createProgress(workers: slots);
    // Reports that would break the live view wait until it ends.
    final reports = <void Function()>[];
    final Map<int, TestResult> results;
    try {
      // With one slot, one worker at a time runs a file's tests. With
      // --isolation=test every test sets up main() in an engine of its own.
      results = await _runAll(
        names,
        filter,
        progress,
        reports,
        splitsFiles: slots > 1 && !_options.isolatePerTest,
        resourceMonitor: resourceMonitor,
      );
    } finally {
      progress.done();
    }
    for (final report in reports) {
      report();
    }
    _history.save(isolatePerTest: _options.isolatePerTest);
    return results;
  }

  Future<Map<int, TestResult>> _runAll(
    List<String> names,
    String? filter,
    Progress progress,
    List<void Function()> reports, {
    required bool splitsFiles,
    ResourceMonitor? resourceMonitor,
  }) async {
    final selected = [
      for (var i = 0; i < names.length; i++)
        if (filter == null || names[i].contains(filter)) i,
    ];
    final queue = [for (var i = _options.shardIndex; i < selected.length; i += _options.totalShards) selected[i]];
    final seed = _options.seed;
    final isolation = _options.isolation;
    // A test costs about a millisecond more than it runs, sending it to a
    // worker and its result back.
    int? expectedMs(int index) => switch (_historyTimingMs(names, index)) {
      final ms? => ms + 1,
      null => null,
    };
    final tearingDown = <String>{};
    final ranWithoutTearDown = <String>{};
    final Scheduler scheduler;
    FileScheduler? fileScheduler;
    if (isolation == Isolation.test) {
      final byFile = <String, List<int>>{};
      for (final index in [...queue]..sort()) {
        (byFile[splitTestName(names[index]).$1] ??= []).add(index);
      }
      final files = byFile.keys.toList();
      final failedFiles = <String>{};
      if (seed != null) {
        final random = Random(seed);
        files.shuffle(random);
        for (final tests in byFile.values) {
          tests.shuffle(random);
        }
      } else {
        bool failedLast(int index) {
          final file = splitTestName(names[index]).$1;
          final first = _firstOfFile[file];
          return first != null && _history.failedAt(file, index - first);
        }

        for (final MapEntry(key: file, value: tests) in byFile.entries) {
          if (tests.any(failedLast)) {
            failedFiles.add(file);
          }
          tests.sort((a, b) {
            final byFailure = (failedLast(a) ? 0 : 1).compareTo(failedLast(b) ? 0 : 1);
            if (byFailure != 0) {
              return byFailure;
            }
            final byTime = (expectedMs(b) ?? 100).compareTo(expectedMs(a) ?? 100);
            return byTime != 0 ? byTime : a.compareTo(b);
          });
        }
        int rank(String file) => failedFiles.contains(file) ? 0 : 1;
        int duration(String file) => byFile[file]!.fold(0, (sum, index) => sum + (expectedMs(index) ?? 100));
        files.sort((a, b) {
          final byFailure = rank(a).compareTo(rank(b));
          return byFailure != 0 ? byFailure : duration(b).compareTo(duration(a));
        });
      }
      queue
        ..clear()
        ..addAll(files.expand((file) => byFile[file]!));
      scheduler = TestScheduler(
        {for (final file in files) file: byFile[file]!},
        expectedMs: expectedMs,
        workers: slots,
        declared: {for (final (slot, shard) in _shards.indexed) slot: shard},
        priority: failedFiles,
      );
    } else {
      // Files run in a worker of their own, in the order of their tests, like
      // dart test, so setUpAll runs once and tests that build on each other
      // pass. Files with tests that failed last time first, so a red result
      // shows up fast, then the longest, so the workers finish together.
      final byFile = <String, List<int>>{};
      for (final index in [...queue]..sort()) {
        (byFile[splitTestName(names[index]).$1] ??= []).add(index);
      }
      final files = byFile.keys.toList();
      if (seed != null) {
        final random = Random(seed);
        files.shuffle(random);
        for (final tests in byFile.values) {
          tests.shuffle(random);
        }
      } else {
        int rank(String file) => byFile[file]!.any((index) => _history.failed.contains(names[index])) ? 0 : 1;
        int duration(String file) => byFile[file]!.fold(0, (sum, index) => sum + (expectedMs(index) ?? 100));
        files.sort((a, b) {
          final byFailure = rank(a).compareTo(rank(b));
          return byFailure != 0 ? byFailure : duration(b).compareTo(duration(a));
        });
      }
      queue
        ..clear()
        ..addAll(files.expand((file) => byFile[file]!));
      // Files a worker reported to take down after their last test, in this
      // run or the one before.
      tearingDown.addAll([
        for (final file in _history.tearingDown)
          if (byFile.containsKey(file)) file,
      ]);

      // Only a file that runs in two workers loses what main() set up once.
      var sharedSetUps = const <SharedSetUp>[];
      if (splitsFiles) {
        progress.waiting('analyzing the test files');
        sharedSetUps = await sharedSetUpsFor(_sdk).of([
          for (final file in files)
            if (byFile[file]!.length > 1) file,
        ], report: progress.message);
        progress.waiting(null);
      }
      fileScheduler = FileScheduler(
        {for (final file in files) file: byFile[file]!},
        expectedMs: expectedMs,
        ordered: {..._history.ordered.keys, ...tearingDown, for (final setUp in sharedSetUps) setUp.path},
        workers: slots,
        setUpMs: _history.setUpMs,
        declared: {for (final (slot, shard) in _shards.indexed) slot: shard},
      );
      scheduler = fileScheduler;
      // Only where it cost time: a worker had nothing to do while the file
      // still had tests.
      reports.add(() {
        final heldBack = [
          for (final setUp in [...sharedSetUps, ...tearingDown.map(tearDownOf)])
            if (fileScheduler!.heldBack.contains(setUp.path)) setUp,
        ];
        if (heldBack.isNotEmpty) {
          reportSharedSetUps(heldBack, verbose: _options.verbose);
        }
      });
      for (final MapEntry(key: file, value: entry) in _history.ordered.entries) {
        if (byFile.containsKey(file)) {
          reports.add(() => reportOrdered(file, entry.test, entry.reliesOn, isNew: false));
        }
      }
    }
    Duration expected(int index) => Duration(milliseconds: _historyTimingMs(names, index) ?? 0);
    progress.queued(_id, queue.length, queue.fold(Duration.zero, (sum, index) => sum + expected(index)), slots);
    final results = <int, TestResult>{};
    final drives = <Future<void>>[];
    late Future<void> Function(int slot) drive;
    late Future<void> Function(int slot) driveSlot;
    // Each worker starts one more worker on its first and second test, so
    // the workers grow 1, 3, 7, 15 while tests are left, and a small suite
    // never boots workers it has no tests for.
    // Counted when they start, so ramping up never passes the slots.
    var spawned = _workers.length;
    void rampUp() {
      if (spawned >= slots || scheduler.isDrained) {
        return;
      }
      spawned++;
      drives.add(
        _spawn().then((worker) {
          _workers.add(worker);
          _shards.add(const {});
          return drive(_workers.length - 1);
        }),
      );
    }

    // Watch mode keeps its workers.
    final keepsWorkers = _options.watch;

    // Warm workers kept alive after their drive ends so file isolation can
    // run failure checks in 2ms engines/isolates instead of booting fresh
    // processes.
    final retryWorkers = <Worker>[];
    // Last test index run on each slot's main worker, to attach a tearDownAll
    // timeout failure if CLOSE_ENGINE hangs at the end of a drive.
    final lastIndexOnSlot = <int, int>{};
    // Tests that crashed their worker once, see driveSlot.
    final crashRetried = <int>{};
    // Spawned Flutter engines run on each slot's current worker process, used
    // to recycle workers before flutter_tester's native Spawn() Shell leak
    // exhausts RAM (see flutterEnginesBeforeRecycle).
    final enginesOnSlot = <int, int>{};
    final totalMemoryBytes = _sdk.isFlutter && isolation == Isolation.test ? availableMemoryBytes() : null;
    drive = (int slot) async {
      await driveSlot(slot);
      if (!_workers[slot].isIdle) {
        return;
      }
      // Only file isolation retries failures in the warm workers.
      if (isolation != Isolation.file) {
        if (!keepsWorkers) {
          // Out of work, it would only hold memory.
          await _retire(_workers[slot]);
        }
        return;
      }
      // Close the file engine so its tearDownAll releases resources before
      // any retry spawns another engine of the same file.
      final worker = _workers[slot];
      final closed = await worker.closeEngine(beforeKill: () => _salvageCoverage(worker));
      if (worker.hasExited) {
        // Crashed in a tearDownAll: what ran before counts.
        await _salvageCoverage(worker);
      }
      if (!closed) {
        final lastIdx = lastIndexOnSlot[slot];
        if (lastIdx != null) {
          final prev = results[lastIdx];
          if (prev != null && prev.passed) {
            results[lastIdx] = TestResult(
              prev.ms,
              ['tearDownAll timed out while closing file engine'],
              _workers[slot].log,
              infraFailure: true,
              setUpAllMs: prev.setUpAllMs,
              tearsDown: prev.tearsDown,
              cpuMs: prev.cpuMs,
              processCpuMs: prev.processCpuMs,
              worker: prev.worker,
              at: prev.at,
              seq: prev.seq,
            );
          }
        }
        if (keepsWorkers) {
          final replacement = _workers[slot] = await _spawn(shard: _shards[slot]);
          await replacement.ready;
        }
        return;
      }
      if (_workers[slot].hasExited) {
        // Its tearDownAll crashed it, which the run reports at the end, see
        // tearDownCrashes. The results of its tests stand.
        if (keepsWorkers) {
          final replacement = _workers[slot] = await _spawn(shard: _shards[slot]);
          await replacement.ready;
        }
        return;
      }
      final hasFailure = results.values.any((r) => !r.passed && !r.skipped);
      if (!keepsWorkers && !hasFailure) {
        await _retire(_workers[slot]);
      } else if (_workers[slot].isIdle) {
        // Snapshot Run-1 coverage before any retry runs on this worker, so
        // diagnostic alone-rechecks of failing tests never pollute lcov.
        await _collectCoverage(_workers[slot]);
        retryWorkers.add(_workers[slot]);
      }
    };
    driveSlot = (int slot) async {
      final starting = _workers[slot];
      if (!starting.isReady) {
        try {
          await Future.any([starting.ready, scheduler.drained]);
        } on Object catch (error) {
          stderr.writeln('Worker ${starting.id} did not start, its tests run on the others: $error');
          return;
        }
      }
      var rampUps = 2;
      while (!scheduler.isDrained) {
        final batch = scheduler.nextBatch(slot);
        if (batch.isEmpty) {
          // Every file is claimed and none is worth sharing yet.
          await scheduler.changed;
          continue;
        }
        var worker = _workers[slot];
        final batchFile = splitTestName(names[batch.first]).$1;
        final fontsStale =
            _options.isolateFonts &&
            worker.loadedFontsFile != null &&
            (isolation == Isolation.test || worker.loadedFontsFile != batchFile);
        if (fontsStale) {
          // flutter_tester's native FontCollection is shared across Spawn()ed
          // engines in the same worker process and cannot be cleared
          // (flutter/flutter#78997, flutter/flutter#186925, passsy/hottest#39),
          // so --isolate-fonts recycles the worker before the next isolated
          // unit (next test under --isolation=test, next file under
          // --isolation=file).
          await _retire(worker);
          worker = _workers[slot] = await _spawn(shard: keepsWorkers ? _shards[slot] : const {});
          await worker.ready;
          enginesOnSlot[slot] = 0;
        }
        if (rampUps > 0) {
          rampUps--;
          rampUp();
        }
        final pending = worker.runBatch(batch.map(_address).toList());
        var hung = false;
        for (var i = 0; i < batch.length; i++) {
          final index = batch[i];
          final (file, name) = splitTestName(names[index]);
          progress.started(worker.id, file, name);
          final spanStartMs = timelineClock?.elapsedMilliseconds;
          final roundTrip = Stopwatch()..start();
          TestResult onHung(Duration limit) {
            hung = true;
            return TestResult(limit.inMilliseconds, [hungMessage(limit)], worker.log, infraFailure: true);
          }

          final maxLimit = isolation == Isolation.test ? null : sharedLimit(_historyTimingMs(names, index));
          final result = await untilHung(pending[i], declarations[index].timeoutMs, onHung, maxLimit: maxLimit);
          final spanEndMs = timelineClock?.elapsedMilliseconds;
          if (result.notRun) {
            // The tearDownAll of the file before crashed the worker, see
            // tearDownCrashes. This test and the rest of the batch run in
            // its replacement, as if nothing happened.
            progress.stopped(worker.id);
            scheduler.giveBack(batch.sublist(i));
            break;
          }
          // Its worker crashed under it, not after it passed.
          final crashed = !hung && worker.hasExited && result.infraFailure;
          // Every test already runs alone, so a test that crashed its worker
          // runs once more in the replacement; crashing again fails it.
          if (crashed && isolation == Isolation.test) {
            if (crashRetried.add(index)) {
              progress.stopped(worker.id);
              scheduler.giveBack(batch.sublist(i));
              break;
            }
          }
          if (spanStartMs != null && spanEndMs != null) {
            timeline.add(
              TestTimelineEntry(
                name: names[index],
                file: file,
                worker: worker.id.value,
                startMs: spanStartMs,
                endMs: spanEndMs,
                ms: result.ms,
                cpuMs: result.cpuMs,
                outcome: result.outcome.name,
              ),
            );
          }
          results[index] = result;
          lastIndexOnSlot[slot] = index;
          if (result.fontsLoaded) {
            worker.loadedFontsFile = file;
          }
          // The round trip, as thousands of tiny tests take mostly that.
          // Known with the first test of the file, before it is shared.
          if (fileScheduler != null) {
            if (result.tearsDown) {
              tearingDown.add(file);
              fileScheduler.keepTogether(file);
            } else {
              ranWithoutTearDown.add(file);
            }
          }
          scheduler.finished(index, ms: roundTrip.elapsedMilliseconds, setUpAllMs: result.setUpAllMs);
          progress.finished(
            worker.id,
            file,
            name,
            result.outcome,
            Duration(milliseconds: result.ms),
            pool: _id,
            expected: expected(index),
          );
          if (hung || worker.hasExited) {
            // The rest of the batch never ran in it.
            scheduler.giveBack(batch.sublist(i + 1));
            break;
          }
        }
        // Before recycling below, which also ends the worker.
        final crashed = hung || worker.hasExited;
        if (!crashed) {
          _snapshotCoverage(worker);
          // Recycle long-lived flutter_tester workers under per-test isolation
          // to reclaim native C++ Shell allocations leaked by Spawn() (~6-7 MB
          // per spawned engine, only freed when the worker process exits).
          if (_sdk.isFlutter && isolation == Isolation.test && !scheduler.isDrained) {
            final count = enginesOnSlot[slot] = (enginesOnSlot[slot] ?? 0) + batch.length;
            final limit = flutterEnginesBeforeRecycle(totalMemoryBytes: totalMemoryBytes, workers: max(1, spawned));
            final latest = resourceMonitor?.samples.lastOrNull;
            final outgrown = recyclesForMemory(
              engines: count,
              rssBytes: latest?.workers[worker.id.value]?.rssBytes,
              workers: max(1, spawned),
              totalMemoryBytes: totalMemoryBytes,
              freeMemoryPercent: latest?.freeMemoryPercent,
            );
            if (count >= limit || outgrown) {
              // Not worth a restart for the last seconds of the run.
              if (scheduler.remainingMs ~/ max(1, spawned) >= 2000) {
                await _retire(worker);
                final replacement = _workers[slot] = await _spawn(shard: keepsWorkers ? _shards[slot] : const {});
                await replacement.ready;
                enginesOnSlot[slot] = 0;
              }
            }
          }
        }
        if (crashed) {
          // Hung or crashed: replace the worker. The test already failed.
          // An idle one exits, so its tearDownAll cleans up. The tests that
          // passed in it before keep their coverage.
          await _salvageCoverage(worker);
          await (worker.isIdle ? worker.exit() : worker.kill());
          final replacement = _workers[slot] = await _spawn(shard: _shards[slot]);
          await replacement.ready;
          enginesOnSlot[slot] = 0;
        }
      }
    };

    drives.addAll([for (var slot = 0; slot < _workers.length; slot++) drive(slot)]);
    // Known times tell how many workers the tests keep busy, those start
    // right away instead of one test at a time.
    final busy = min(slots, scheduler.remainingMs ~/ 1500);
    while (spawned < busy) {
      rampUp();
    }
    Timer? scalerTimer;
    var drivesFinished = false;
    if (_options.autoScaleWorkers && resourceMonitor != null && !Platform.isWindows) {
      final scaler = AdaptiveWorkerScaler(
        processors: availableProcessors(),
        baseWorkers: slots,
        totalMemoryBytes: availableMemoryBytes(),
        isFlutter: _sdk.isFlutter,
      );
      final runClock = Stopwatch()..start();
      scalerTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (drivesFinished || scheduler.isDrained) {
          scalerTimer?.cancel();
          return;
        }
        final add = scaler.workersToAdd(
          elapsedMs: runClock.elapsedMilliseconds,
          currentWorkers: spawned,
          remainingWorkMs: scheduler.remainingMs,
          samples: resourceMonitor.samples,
        );
        if (add <= 0) {
          return;
        }
        slots += add;
        scheduler.workers = slots;
        for (var i = 0; i < add; i++) {
          rampUp();
        }
      });
    }
    try {
      // Ramping up adds drives while they run.
      for (var i = 0; i < drives.length; i++) {
        await drives[i];
      }
    } finally {
      drivesFinished = true;
      scalerTimer?.cancel();
    }
    if (_options.watch) {
      // Reloads and reruns go to every worker.
      await Future.wait(_workers.map((w) => w.ready));
    }

    // By default (Isolation.file): every file already started clean, so the
    // coordinator runs each failed test at most once more in a fresh engine
    // or isolate:
    // - If a file was split across workers (ranInOrder == false), replay
    //   0..lastFailed in order in one fresh engine to catch tests that rely
    //   on earlier tests of their file.
    // - Otherwise, run each failed test alone in a fresh engine (one engine
    //   of the file at a time so setUpAll/tearDownAll never overlap). Passing
    //   as the first test of its file proves a timing flake; passing after
    //   earlier tests stays failed (exit 1) with a diagnostic so deterministic
    //   intra-file state leaks never turn CI green.
    //
    // With --isolation=test: every test already ran alone in its own fresh
    // engine or isolate, so failures are final with no replay.
    if (isolation == Isolation.file) {
      final unit = _sdk.isFlutter ? 'engine' : 'isolate';
      final failed = [
        for (final e in results.entries)
          if (!e.value.passed && !e.value.skipped) e.key,
      ];
      final failedByFile = <String, List<int>>{};
      for (final index in failed) {
        (failedByFile[splitTestName(names[index]).$1] ??= []).add(index);
      }
      for (final indices in failedByFile.values) {
        indices.sort();
      }
      // Extra workers spawned on demand during retries (not in _workers),
      // which must always be retired even in --watch mode.
      final extraRetryWorkers = <Worker>{};
      // Workers dirtied by a failed Phase-1 retry when coverage is enabled;
      // reused only by Phase 2 (which never collects coverage) so a failed
      // retry's hits cannot hide hits from a later passing Phase-1 retry.
      final phase2Workers = <Worker>[];
      if (failedByFile.isNotEmpty) {
        Future<void> withRetryWorker(
          String file,
          Future<bool> Function(Worker worker) action, {
          required bool allowPhase2Pool,
          required bool taintOnFalse,
        }) async {
          final pool = allowPhase2Pool && phase2Workers.isNotEmpty ? phase2Workers : retryWorkers;
          final cleanIndex = _options.isolateFonts
              ? pool.lastIndexWhere((w) => w.loadedFontsFile == null || w.loadedFontsFile == file)
              : pool.length - 1;
          final borrowed = cleanIndex >= 0 ? pool.removeAt(cleanIndex) : null;
          final worker = borrowed ?? await _spawn();
          if (borrowed == null) {
            await worker.ready;
            extraRetryWorkers.add(worker);
            // Coverage for retries is collected explicitly via diffs for
            // passing retries only, never wholesale when retiring later.
            _coverageCollected.add(worker);
          }
          var cleanForCoverage = true;
          try {
            final passed = await action(worker);
            if (taintOnFalse && !passed) {
              cleanForCoverage = false;
            }
          } finally {
            if (worker.isIdle && !worker.hasExited) {
              (cleanForCoverage && !allowPhase2Pool ? retryWorkers : phase2Workers).add(worker);
            } else {
              await worker.kill();
              final slotIndex = _workers.indexOf(worker);
              if (keepsWorkers && slotIndex >= 0) {
                final replacement = _workers[slotIndex] = await _spawn(shard: _shards[slotIndex]);
                await replacement.ready;
              }
            }
          }
        }

        final canCheckOrder = filter == null && _options.totalShards == 1 && _options.seed == null;
        final collectCov = _options.coveragePath != null;

        Future<TestResult> runOneOn(Worker worker, int index) async {
          final running = worker.runBatch([_address(index)]).single;
          final result = await untilHung(
            running,
            declarations[index].timeoutMs,
            (limit) => TestResult(limit.inMilliseconds, [hungMessage(limit)], worker.log, infraFailure: true),
            maxLimit: rerunLimit(_historyTimingMs(names, index)),
          );
          if (result.fontsLoaded) {
            worker.loadedFontsFile = splitTestName(names[index]).$1;
          }
          return result;
        }

        // Phase 1: retries that can change a test to passing/flaky (split-file
        // in-order replays and test #0 / infraFailure reruns). These run BEFORE
        // Phase 2 so diagnostic alone-rechecks of failing tests cannot dirty
        // the isolate group's coverage counters before diffs are taken.
        final phase1 = <Future<void> Function()>[];
        // Phase 2: diagnostic alone-rechecks of in-order non-first failures
        // (always remain failed, so their coverage is never collected).
        final phase2 = <Future<void> Function()>[];

        for (final MapEntry(key: file, value: failedInFile) in failedByFile.entries) {
          final failedSet = failedInFile.toSet();
          final hasSplitFailure =
              canCheckOrder && failedInFile.any((i) => !results[i]!.ranInOrder && !results[i]!.infraFailure);
          if (hasSplitFailure) {
            phase1.add(
              () => withRetryWorker(file, allowPhase2Pool: false, taintOnFalse: collectCov, (worker) async {
                final last = failedInFile.last;
                final upToLast = [
                  for (var i = 0; i <= last; i++)
                    if (splitTestName(names[i]).$1 == file) i,
                ];
                progress.busy(worker.id, file, 'replay in a fresh $unit');
                final before = collectCov && worker.isIdle ? await worker.coverage(packageName()) : null;
                final reliant = <int>[];
                var anyPassed = false;
                if (!await worker.closeEngine()) {
                  progress.stopped(worker.id);
                  return false;
                }
                for (final i in upToLast) {
                  if (!worker.isIdle) {
                    break;
                  }
                  final retry = await runOneOn(worker, i);
                  if (!worker.isIdle) {
                    break;
                  }
                  if (!failedSet.contains(i) || !retry.passed || retry.skipped) {
                    continue;
                  }
                  anyPassed = true;
                  final shared = results[i]!;
                  if (!shared.ranInOrder && !shared.infraFailure) {
                    reliant.add(i);
                    results[i] = TestResult(
                      shared.ms,
                      const [],
                      shared.output,
                      reliesOnEarlierTests: true,
                      differingSettings: differingSettings(
                        alone: shared.flutterSettings,
                        inOrder: retry.flutterSettings,
                      ),
                      setUpAllMs: shared.setUpAllMs,
                      tearsDown: shared.tearsDown,
                      cpuMs: shared.cpuMs,
                      processCpuMs: shared.processCpuMs,
                      worker: shared.worker,
                      at: shared.at,
                      seq: shared.seq,
                    );
                  } else {
                    results[i] = TestResult(
                      shared.ms,
                      shared.errors,
                      shared.output,
                      isolationDependent: true,
                      ranAlone: shared.ranAlone,
                      ranInOrder: shared.ranInOrder,
                      infraFailure: shared.infraFailure,
                      setUpAllMs: shared.setUpAllMs,
                      tearsDown: shared.tearsDown,
                      cpuMs: shared.cpuMs,
                      processCpuMs: shared.processCpuMs,
                      worker: shared.worker,
                      at: shared.at,
                      seq: shared.seq,
                    );
                  }
                }
                if (worker.isIdle) {
                  await worker.closeEngine();
                }
                if (anyPassed && before != null && worker.isIdle) {
                  _finishedCoverage.add(coverageDiff(before, await worker.coverage(packageName())));
                }
                progress.stopped(worker.id);
                if (reliant.isNotEmpty) {
                  final name = splitTestName(names[reliant.first]).$2;
                  _history.markOrdered(file, test: name, reliesOn: null);
                  final settings = results[reliant.first]!.differingSettings;
                  reports.add(() => reportOrdered(file, name, null, isNew: true, settings: settings));
                }
                return anyPassed;
              }),
            );
            continue;
          }

          final flakyEligible = [
            for (final i in failedInFile)
              if (results[i]!.ranAlone || results[i]!.infraFailure) i,
          ];
          final afterOthers = [
            for (final i in failedInFile)
              if (!results[i]!.ranAlone && !results[i]!.infraFailure) i,
          ];
          if (flakyEligible.isNotEmpty) {
            phase1.add(
              () => withRetryWorker(file, allowPhase2Pool: false, taintOnFalse: collectCov, (worker) async {
                progress.busy(worker.id, file, 'recheck in a fresh $unit');
                var allPassed = true;
                for (final i in flakyEligible) {
                  if (!worker.isIdle) {
                    allPassed = false;
                    break;
                  }
                  final before = collectCov ? await worker.coverage(packageName()) : null;
                  if (!await worker.closeEngine() || !worker.isIdle) {
                    allPassed = false;
                    break;
                  }
                  final retry = await runOneOn(worker, i);
                  if (!worker.isIdle) {
                    allPassed = false;
                    break;
                  }
                  await worker.closeEngine();
                  if (!retry.passed || retry.skipped) {
                    allPassed = false;
                    continue;
                  }
                  if (before != null && worker.isIdle) {
                    _finishedCoverage.add(coverageDiff(before, await worker.coverage(packageName())));
                  }
                  final shared = results[i]!;
                  results[i] = TestResult(
                    shared.ms,
                    shared.errors,
                    shared.output,
                    // First test of its file or infra failure: no earlier test
                    // could have caused it, so passing on rerun proves flakiness.
                    isolationDependent: true,
                    ranAlone: shared.ranAlone,
                    ranInOrder: shared.ranInOrder,
                    infraFailure: shared.infraFailure,
                    setUpAllMs: shared.setUpAllMs,
                    tearsDown: shared.tearsDown,
                    cpuMs: shared.cpuMs,
                    processCpuMs: shared.processCpuMs,
                    worker: shared.worker,
                    at: shared.at,
                    seq: shared.seq,
                  );
                }
                progress.stopped(worker.id);
                return allPassed;
              }),
            );
          }
          if (afterOthers.isNotEmpty) {
            phase2.add(
              () => withRetryWorker(file, allowPhase2Pool: true, taintOnFalse: false, (worker) async {
                progress.busy(worker.id, file, 'recheck alone in a fresh $unit');
                for (final i in afterOthers) {
                  if (!worker.isIdle) {
                    break;
                  }
                  if (!await worker.closeEngine() || !worker.isIdle) {
                    break;
                  }
                  final retry = await runOneOn(worker, i);
                  if (!worker.isIdle) {
                    break;
                  }
                  await worker.closeEngine();
                  if (!retry.passed || retry.skipped) {
                    continue;
                  }
                  final shared = results[i]!;
                  results[i] = TestResult(
                    shared.ms,
                    shared.errors,
                    shared.output,
                    // Failed after earlier tests of its file: may be an
                    // intra-file leak (which flutter test fails too), so keep
                    // it failed with a diagnostic and do not add its coverage.
                    passedAlone: true,
                    differingSettings: differingSettings(alone: retry.flutterSettings, inOrder: shared.flutterSettings),
                    ranInOrder: shared.ranInOrder,
                    setUpAllMs: shared.setUpAllMs,
                    tearsDown: shared.tearsDown,
                    cpuMs: shared.cpuMs,
                    processCpuMs: shared.processCpuMs,
                    worker: shared.worker,
                    at: shared.at,
                    seq: shared.seq,
                  );
                }
                progress.stopped(worker.id);
                return false;
              }),
            );
          }
        }

        if (phase1.isNotEmpty) {
          await runLimited(_options.workers, phase1);
        }
        if (phase2.isNotEmpty) {
          await runLimited(_options.workers, phase2);
        }
      }
      final allRetryWorkers = {...retryWorkers, ...phase2Workers};
      final toRetire = [
        for (final worker in allRetryWorkers)
          if (!keepsWorkers || extraRetryWorkers.contains(worker)) worker,
      ];
      if (toRetire.isNotEmpty) {
        await Future.wait([for (final worker in toRetire) _retire(worker)]);
      }
    }
    if (fileScheduler != null) {
      _history.setUpMs = fileScheduler.setUpMs;
      // A file whose tests all ran without a tear down has none any more.
      final reported = {
        for (final index in results.keys)
          if (results[index]!.tearsDown) splitTestName(names[index]).$1,
      };
      _history.tearingDown = {..._history.tearingDown.difference(ranWithoutTearDown), ...reported};
    }
    _remember(names, results);
    return results;
  }

  /// Coverage of workers that already exited.
  final List<vm.SourceReport> _finishedCoverage = [];

  /// Workers whose full coverage has already been collected.
  final Set<Worker> _coverageCollected = {};

  /// Workers already retired (coverage collected if enabled, and exit sent).
  final Set<Worker> _retired = {};

  Future<void> _collectCoverage(Worker worker) async {
    if (_options.coveragePath == null || !worker.isIdle || worker.hasExited || !_coverageCollected.add(worker)) {
      return;
    }
    worker.coverageSnapshot = null;
    _finishedCoverage.add(await worker.coverage(packageName()));
  }

  /// Whether the first snapshot of this pool is underway, which tells what
  /// one costs.
  bool _measuringSnapshot = false;

  /// When each worker may take its next snapshot, on [_clock].
  final Map<Worker, Duration> _nextSnapshot = {};

  /// How long the last snapshot took, null before the first one.
  Duration? _snapshotCost;

  final Stopwatch _clock = Stopwatch()..start();

  /// Takes a coverage snapshot of [worker] in the background, so the tests
  /// that ran in it keep their coverage when its process crashes before its
  /// coverage is collected.
  ///
  /// A snapshot of a large package takes hundreds of milliseconds of the
  /// worker's time, too much for every file. A worker takes one at most every
  /// 50 times the last one took, about 2% of its time.
  void _snapshotCoverage(Worker worker) {
    if (_options.coveragePath == null) {
      return;
    }
    if (_coverageCollected.contains(worker) || worker.snapshotting != null) {
      return;
    }
    if (_measuringSnapshot) {
      return;
    }
    final cost = _snapshotCost;
    final now = _clock.elapsed;
    final due = _nextSnapshot.putIfAbsent(worker, () => now + (cost ?? Duration.zero) * 50);
    if (now < due) {
      return;
    }
    final took = Stopwatch()..start();
    final measuring = _measuringSnapshot = cost == null;
    worker.snapshotting = worker
        .coverage(packageName(), forceCompile: false)
        .then(
          (report) {
            _snapshotCost = took.elapsed;
            // Collected meanwhile, a later snapshot could have rechecks in it.
            if (!_coverageCollected.contains(worker)) {
              worker.coverageSnapshot = report;
            }
          },
          // The worker crashed meanwhile, the snapshot before stays.
          onError: (Object _) {},
        )
        .whenComplete(() {
          if (measuring) {
            _measuringSnapshot = false;
          }
          worker.snapshotting = null;
          _nextSnapshot[worker] = _clock.elapsed + (_snapshotCost ?? Duration.zero) * 50;
        });
  }

  /// Collects the coverage of [worker] before it is killed: from the worker
  /// while it still answers, as when a test hung, otherwise from its last
  /// snapshot, as when its process crashed.
  ///
  /// Only for workers whose coverage counts, like a worker of [_retire].
  Future<void> _salvageCoverage(Worker worker) async {
    if (_options.coveragePath == null || _coverageCollected.contains(worker)) {
      return;
    }
    if (worker.hasExited) {
      // One that crashed while its snapshot was underway may still deliver
      // it, otherwise its connection closed and it fails right away.
      await worker.snapshotting?.timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    if (!_coverageCollected.add(worker)) {
      return;
    }
    var report = worker.coverageSnapshot;
    worker.coverageSnapshot = null;
    if (!worker.hasExited) {
      try {
        report = await worker.coverage(packageName(), forceCompile: false).timeout(const Duration(seconds: 5));
      } on Object {
        // Stuck too deep to answer, or exited meanwhile. The kill that
        // follows disposes the connection, which ends the request.
      }
    }
    if (report != null) {
      _finishedCoverage.add(report);
    }
  }

  /// Exits [worker] after its coverage was collected.
  Future<void> _retire(Worker worker) async {
    if (!_retired.add(worker)) {
      return;
    }
    if (!worker.isIdle) {
      await _salvageCoverage(worker);
      await worker.kill();
      return;
    }
    // Run any open file engine's tearDownAll before snapshotting coverage so
    // lines executed in tearDownAll are not missed.
    await worker.closeEngine(beforeKill: () => _salvageCoverage(worker));
    if (worker.hasExited) {
      // Crashed in a tearDownAll: what ran before counts.
      await _salvageCoverage(worker);
      return;
    }
    if (worker.isIdle && !worker.hasExited) {
      await _collectCoverage(worker);
      await worker.exit();
    }
  }

  void _remember(List<String> names, Map<int, TestResult> results) {
    final passedMs = <String, Map<int, int>>{};
    final failedMs = <String, Map<int, int?>>{};
    final ranPositions = <String, Set<int>>{};
    for (final MapEntry(key: index, value: result) in results.entries) {
      final file = splitTestName(names[index]).$1;
      final first = _firstOfFile[file];
      if (first == null) {
        continue;
      }
      final position = index - first;
      (ranPositions[file] ??= {}).add(position);
      // Under per-test isolation every test pays its own setUpAll; under file
      // isolation setUpAll runs once per file and worker.
      final ms = _options.isolatePerTest ? result.ms : result.ms - result.setUpAllMs;
      if (result.outcome == TestOutcome.failed) {
        (failedMs[file] ??= {})[position] = result.infraFailure ? null : max(0, ms);
        continue;
      }
      if (result.outcome != TestOutcome.passed || result.skipped || result.infraFailure) {
        continue;
      }
      (passedMs[file] ??= {})[position] = max(0, ms);
    }
    _history.recordTimings(_countOfFile, passedMs, failedMs: failedMs, ranPositions: ranPositions);
    if (_options.isolatePerTest) {
      return;
    }
    // Not a test that only passed in a fresh worker: first in the queue, no
    // earlier test could leave state behind, and it would pass unnoticed.
    final failedNow = {
      for (final e in results.entries)
        if (e.value.outcome == TestOutcome.failed) names[e.key],
    };
    _history.failed = {
      ..._history.failed.difference({for (final index in results.keys) names[index]}),
      ...failedNow,
    };
  }

  /// Reloads [delta] into every worker. False when a worker rejected it.
  Future<bool> hotReload(String delta) async {
    final reports = await Future.wait(_workers.map((w) => w.reload(delta)));
    return reports.every((ok) => ok);
  }

  /// Declares the tests again and returns their names, or null when a file
  /// no longer declares and the workers need to start again to report it.
  Future<List<String>?> redeclare() async {
    final all = await Future.wait(_workers.map((w) => w.redeclare()));
    final known = {for (final declaration in declarations) splitTestName(declaration.name).$1};
    final declared = {
      for (final it in all)
        for (final declaration in it.tests) splitTestName(declaration.name).$1,
    };
    // Files only workers that are gone had declared.
    final missing = known.difference(declared);
    if (missing.isNotEmpty) {
      all.add(await _workers.first.declare(missing));
    }
    if (all.any((it) => it.undeclarable.isNotEmpty)) {
      return null;
    }
    declarations = _merge(all);
    _indexFiles();
    return _names;
  }

  /// Line coverage of the libraries of [package] in every worker.
  ///
  /// A worker that crashed counts with its last snapshot, so tests that ran
  /// in it after that snapshot miss, see [_snapshotCoverage].
  Future<List<vm.SourceReport>> coverage(String package) async {
    final ran = _workers.where(
      (w) => w.isReady && !w.hasExited && !_retired.contains(w) && !_coverageCollected.contains(w),
    );
    return [..._finishedCoverage, ...await Future.wait(ran.map((w) => w.coverage(package)))];
  }

  /// Kills the workers that never got ready, they ran nothing.
  Future<void> exit() => Future.wait(_workers.map((w) => w.isReady ? w.exit() : w.kill()));
}

/// Identifies a [WorkerPool] in [Progress]: the id of its first worker, from
/// which the ids of its workers count up.
extension type const PoolId(int value) {}

/// Whether the tests of a file may run in more than one worker, known before
/// the workers start: with more than one slot. With --isolation=test every
/// test sets up `main()` in an engine of its own, split or not.
bool mayShareFiles(Options options) => !options.isolatePerTest && options.workers > 1;
