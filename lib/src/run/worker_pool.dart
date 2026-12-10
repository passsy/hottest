import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/coverage.dart';
import 'package:hottest/src/file_scheduler.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/run/history.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/run_limited.dart';
import 'package:hottest/src/run/shared_set_ups.dart';
import 'package:hottest/src/run/timeouts.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/static_state.dart';
import 'package:hottest/src/test_report.dart';
import 'package:vm_service/vm_service.dart' as vm;

/// Warm workers that pull tests from a shared queue.
///
/// Each worker declares a share of the test files when it starts and any
/// other file when it gets its first test of it. By default each file runs
/// in a fresh engine or isolate of its own in the worker, see `_isolation`
/// in worker.dart, so files with different test bindings share workers.
class WorkerPool {
  WorkerPool(this._sdk, this._dill, this._options, List<String> testFiles)
    : allFiles = [for (final file in testFiles) file.substring('test/'.length)];

  /// Every test file of the program, relative to `test/`, in the order the
  /// entry declares them.
  final List<String> allFiles;

  /// The files each worker declared when it started, by its slot. A worker
  /// declares any other file when it gets its first test of it.
  final List<Set<String>> _shards = [];

  static const _id = PoolId(0);

  final Sdk _sdk;
  final File _dill;
  final Options _options;
  final History _history = History();
  final List<Worker> _workers = [];
  int _nextId = 0;

  /// The test files, like `test/a_test.dart`, whose main threw also alone in
  /// a fresh engine or isolate, with the error. Like `flutter test`, each
  /// counts as a failed test.
  final Map<String, String> undeclarable = {};

  /// The workers that ran tests at the same time, fewer than --workers when
  /// the ramp up was faster than the suite.
  int get workersUsed => min(_options.workers, _workers.length);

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
        undeclarable['test/$file'] = error;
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
    final msOf = <String, int>{};
    for (final MapEntry(key: name, value: ms) in _history.timings.entries) {
      msOf.update(splitTestName(name).$1, (sum) => sum + ms, ifAbsent: () => ms);
    }
    // Declaring a file takes time too, also when its tests are quick.
    int weight(String file) => (msOf[file] ?? 0) + 100;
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

  void _indexFiles() {
    _firstOfFile.clear();
    for (final (i, declaration) in declarations.indexed) {
      _firstOfFile.putIfAbsent(splitTestName(declaration.name).$1, () => i);
    }
  }

  /// How a worker finds the test at [index]: by its file and its position
  /// there, so a worker that has not declared the file yet can.
  String _address(int index) {
    final name = declarations[index].name;
    final file = splitTestName(name).$1;
    return '$index ${index - _firstOfFile[file]!} $file\t${jsonEncode(name)}';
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

  /// Starts more workers until there are [count]. With isolated files, a
  /// worker starts per file instead.
  Future<void> grow(int count) async {
    slots = count;
    // More workers declared a share of the files than this pool gets.
    if (_workers.length > max(1, count)) {
      final extra = _workers.sublist(max(1, count));
      _workers.removeRange(max(1, count), _workers.length);
      _shards.removeRange(max(1, count), _shards.length);
      await Future.wait(extra.map((it) => it.exit()));
    }
    // Without the static state check, runAll ramps the workers up one by one.
    if (_options.checkStaticState) {
      final added = await Future.wait([for (var i = _workers.length; i < count; i++) _spawn()]);
      _workers.addAll(added);
      _shards.addAll([for (final _ in added) const <String>{}]);
      await Future.wait(added.map((w) => w.ready));
      final index = await _staticFields(_workers.first);
      final snapshots = await Future.wait(_workers.map((w) => w.captureStaticState(index)));
      _baselines.addAll({for (var i = 0; i < _workers.length; i++) _workers[i]: snapshots[i]});
    }
  }

  /// A worker starts with [shard] declared, by default with none, and
  /// declares a file when it gets its first test of it.
  Future<Worker> _spawn({Set<String> shard = const {}}) {
    return Worker.start(WorkerId(_nextId++), _sdk, _dill, _options, shard);
  }

  /// A fresh worker that declares only [file], like the isolate `dart test`
  /// runs it in, as declaring other files can change state too, and runs
  /// tests by their index in [names].
  Future<({Worker worker, Future<TestResult> Function(int index) run})> _spawnFor(
    String file,
    List<String> names,
  ) async {
    final worker = await Worker.start(WorkerId(_nextId++), _sdk, _dill, _options, {file});
    await worker.ready;
    // By position in the file, as a file can declare two tests of one name.
    Future<TestResult> run(int index) {
      final running = worker.runBatch([_address(index)]).single;
      return untilHung(
        running,
        declarations[index].timeoutMs,
        (limit) => TestResult(limit.inMilliseconds, [hungMessage(limit)], worker.log),
        maxLimit: rerunLimit(_history.timings[names[index]]),
      );
    }

    return (worker: worker, run: run);
  }

  Future<Map<int, TestResult>> runAll(List<String> names, String? filter) async {
    final seed = _options.seed;
    if (seed != null) {
      stdout.writeln('Shuffling test order with --test-randomize-ordering-seed=$seed');
    }
    final progress = createProgress(workers: slots);
    // Reports that would break the live view wait until it ends.
    final reports = <void Function()>[];
    final Map<int, TestResult> results;
    try {
      results = await _runAll(names, filter, progress, reports);
    } finally {
      progress.done();
    }
    for (final report in reports) {
      report();
    }
    _history.save();
    return results;
  }

  Future<Map<int, TestResult>> _runAll(
    List<String> names,
    String? filter,
    Progress progress,
    List<void Function()> reports,
  ) async {
    final selected = [
      for (var i = 0; i < names.length; i++)
        if (filter == null || names[i].contains(filter)) i,
    ];
    final queue = [for (var i = _options.shardIndex; i < selected.length; i += _options.totalShards) selected[i]];
    final seed = _options.seed;
    // Files run in a worker of their own, in the order of their tests, like
    // dart test, so setUpAll runs once and tests that build on each other
    // pass. Files with tests that failed last time first, so a red result
    // shows up fast, then the longest, so the workers finish together.
    final byFile = <String, List<int>>{};
    for (final index in [...queue]..sort()) {
      (byFile[splitTestName(names[index]).$1] ??= []).add(index);
    }
    // A test costs about a millisecond more than it runs, sending it to a
    // worker and its result back.
    int? expectedMs(int index) => switch (_history.timings[names[index]]) {
      final ms? => ms + 1,
      null => null,
    };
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
    Duration expected(int index) => Duration(milliseconds: _history.timings[names[index]] ?? 0);
    progress.queued(_id, queue.length, queue.fold(Duration.zero, (sum, index) => sum + expected(index)), slots);
    final results = <int, TestResult>{};
    // What ran in each worker so far, and in the worker of each test before
    // it, to name what a test failed after.
    final ranIn = <WorkerId, _RanBefore>{};
    final ranAfter = <int, _RanBefore>{};
    // Files a worker reported to take down after their last test, in this
    // run or the one before.
    final tearingDown = {
      for (final file in _history.tearingDown)
        if (byFile.containsKey(file)) file,
    };
    final ranWithoutTearDown = <String>{};
    final isolation = _options.isolation;

    progress.waiting('analyzing the test files');
    final sharedSetUps = await sharedSetUpsFor(_sdk).of([
      for (final file in files)
        if (byFile[file]!.length > 1) file,
    ], report: progress.message);
    progress.waiting(null);
    final scheduler = FileScheduler(
      {for (final file in files) file: byFile[file]!},
      expectedMs: expectedMs,
      ordered: {
        ..._history.ordered.keys,
        ...tearingDown,
        for (final setUp in sharedSetUps) setUp.path.substring('test/'.length),
      },
      workers: slots,
      setUpMs: _history.setUpMs,
      declared: {for (final (slot, shard) in _shards.indexed) slot: shard},
    );
    // Only where it cost time: a worker had nothing to do while the file
    // still had tests.
    reports.add(() {
      final heldBack = [
        for (final setUp in [...sharedSetUps, ...tearingDown.map(tearDownOf)])
          if (scheduler.heldBack.contains(setUp.path.substring('test/'.length))) setUp,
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

    // Watch mode and the static state check keep their workers.
    final keepsWorkers = _options.watch || _options.checkStaticState;

    // Warm workers kept alive after their drive ends so file isolation can
    // run failure checks in 2ms engines/isolates instead of booting fresh
    // processes.
    final retryWorkers = <Worker>[];
    // Last test index run on each slot's main worker, to attach a tearDownAll
    // timeout failure if CLOSE_ENGINE hangs at the end of a drive.
    final lastIndexOnSlot = <int, int>{};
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
      final closed = await _workers[slot].closeEngine();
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
        final worker = _workers[slot];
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
          final roundTrip = Stopwatch()..start();
          final result = await untilHung(pending[i], declarations[index].timeoutMs, (limit) {
            hung = true;
            return TestResult(limit.inMilliseconds, [hungMessage(limit)], worker.log, infraFailure: true);
          }, maxLimit: sharedLimit(_history.timings[names[index]]));
          results[index] = result;
          lastIndexOnSlot[slot] = index;
          final before = ranIn[worker.id] ?? const _RanBefore();
          ranAfter[index] = before;
          if (!result.skipped) {
            ranIn[worker.id] = _RanBefore(last: index, count: before.count + 1);
          }
          // The round trip, as thousands of tiny tests take mostly that.
          // Known with the first test of the file, before it is shared.
          if (result.tearsDown) {
            tearingDown.add(file);
            scheduler.keepTogether(file);
          } else {
            ranWithoutTearDown.add(file);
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
        if (hung || worker.hasExited) {
          // Hung or crashed: replace the worker. The test already failed.
          // An idle one exits, so its tearDownAll cleans up.
          await (worker.isIdle ? worker.exit() : worker.kill());
          final replacement = _workers[slot] = await _spawn(shard: _shards[slot]);
          await replacement.ready;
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
    // Ramping up adds drives while they run.
    for (var i = 0; i < drives.length; i++) {
      await drives[i];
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
    // With --isolate-tests: every test already ran alone in its own fresh
    // engine or isolate, so failures are final with no replay.
    //
    // With shared isolates (--check-static-state), a failed test replays in
    // a fresh worker, see below.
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
          final borrowed = pool.isNotEmpty ? pool.removeLast() : null;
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

        Future<TestResult> runOneOn(Worker worker, int index) {
          final running = worker.runBatch([_address(index)]).single;
          return untilHung(
            running,
            declarations[index].timeoutMs,
            (limit) => TestResult(limit.inMilliseconds, [hungMessage(limit)], worker.log, infraFailure: true),
            maxLimit: rerunLimit(_history.timings[names[index]]),
          );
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
                  reports.add(() => reportOrdered(file, name, null, isNew: true));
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
    } else if (isolation == Isolation.shared) {
      final failed = [
        for (final e in results.entries)
          if (e.value.needsReplay) e.key,
      ];
      final failedByFile = <String, Set<int>>{};
      for (final index in failed) {
        (failedByFile[splitTestName(names[index]).$1] ??= {}).add(index);
      }
      // Every file replays, at most as many at once as there are workers: a
      // broken build then costs what flutter test takes for those files.
      if (failedByFile.isNotEmpty) {
        // Runs [tests] in a fresh worker and marks the failed ones that pass
        // in it. Returns the failed ones that did not pass.
        // Files whose replay hung, so they replay no more.
        final hung = <String>{};
        Future<Set<int>> replay(
          String file,
          Iterable<int> tests,
          Set<int> failedInFile,
          String label, {
          bool inOrder = false,
        }) async {
          final (worker: fresh, :run) = await _spawnFor(file, names);
          progress.busy(fresh.id, file, label);
          final stillFailing = {...failedInFile};
          for (final i in tests) {
            final retry = await run(i);
            if (!fresh.isIdle) {
              // It hung, and would hang again in the replay in order.
              hung.add(file);
              break;
            }
            if (!failedInFile.contains(i)) {
              continue;
            }
            // It fails here too. The tests after it would replay after a
            // failure, not in a cleaner state than before.
            if (!retry.passed || retry.skipped) {
              break;
            }
            stillFailing.remove(i);
            final shared = results[i]!;
            if (inOrder) {
              results[i] = TestResult(
                shared.ms,
                const [],
                shared.output,
                reliesOnEarlierTests: true,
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
                after: ranAfter[i]?.last,
                ranAfter: ranAfter[i]?.count ?? 0,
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
          progress.stopped(fresh.id);
          if (stillFailing.length < failedInFile.length) {
            await _retire(fresh);
          } else {
            await (fresh.isIdle ? fresh.exit() : fresh.kill());
          }
          return stillFailing;
        }

        // At most as many fresh workers at once as the run may use.
        await runLimited(_options.workers, [
          for (final MapEntry(key: file, value: failedInFile) in failedByFile.entries)
            () async {
              // Most tests that fail after other files pass on their own, which
              // is quick to check, also in long files.
              final ordered = failedInFile.toList()..sort();
              final stillFailing = await replay(file, ordered, failedInFile, 'replay alone in a fresh worker');
              if (stillFailing.isEmpty || hung.contains(file)) {
                return;
              }
              // Like flutter test: a fresh isolate that runs the file's tests in
              // declaration order, up to its last failed one.
              final last = stillFailing.reduce(max);
              final upToLast = [
                for (var i = 0; i <= last; i++)
                  if (splitTestName(names[i]).$1 == file) i,
              ];
              final failingInOrder = await replay(
                file,
                upToLast,
                stillFailing,
                'replay in a fresh worker',
                inOrder: true,
              );
              final reliant = stillFailing.difference(failingInOrder).toList()..sort();
              if (reliant.isEmpty) {
                return;
              }
              // dart test runs the file in order, so it passes there too. The
              // file stays on one worker from now on.
              final name = splitTestName(names[reliant.first]).$2;
              _history.markOrdered(file, test: name, reliesOn: null);
              reports.add(() => reportOrdered(file, name, null, isNew: true));
            },
        ]);
      }
    }
    _history.setUpMs = scheduler.setUpMs;
    // A file whose tests all ran without a tear down has none any more.
    final reported = {
      for (final index in results.keys)
        if (results[index]!.tearsDown) splitTestName(names[index]).$1,
    };
    _history.tearingDown = {..._history.tearingDown.difference(ranWithoutTearDown), ...reported};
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
    _finishedCoverage.add(await worker.coverage(packageName()));
  }

  /// Exits [worker] after its coverage was collected.
  Future<void> _retire(Worker worker) async {
    if (!_retired.add(worker)) {
      return;
    }
    if (!worker.isIdle) {
      await worker.kill();
      return;
    }
    // Run any open file engine's tearDownAll before snapshotting coverage so
    // lines executed in tearDownAll are not missed. With shared isolates, the
    // files that run in an engine have one too.
    await worker.closeEngine();
    if (worker.isIdle && !worker.hasExited) {
      await _collectCoverage(worker);
      await worker.exit();
    }
  }

  void _remember(List<String> names, Map<int, TestResult> results) {
    // Without setUpAll, which runs once per file and worker, so the rest of
    // a file with an expensive setUpAll does not look worth sharing.
    _history.timings = {
      ..._history.timings,
      for (final e in results.entries) names[e.key]: e.value.ms - e.value.setUpAllMs,
    };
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
  /// shortcut: misses tests that ran in workers replaced after a crash or
  /// hang, upgrade by collecting before killing a worker.
  Future<List<vm.SourceReport>> coverage(String package) async {
    final ran = _workers.where(
      (w) => w.isReady && !w.hasExited && !_retired.contains(w) && !_coverageCollected.contains(w),
    );
    return [..._finishedCoverage, ...await Future.wait(ran.map((w) => w.coverage(package)))];
  }

  final LibraryScope _scope = LibraryScope.project();
  Future<StaticFieldIndex>? _staticFieldIndex;
  final Map<Worker, StaticStateSnapshot> _baselines = {};

  /// Built once from any worker, because field ids only depend on the program.
  Future<StaticFieldIndex> _staticFields(Worker worker) {
    return _staticFieldIndex ??= worker.indexStaticFields(_scope);
  }

  /// Static fields that changed in any worker since it became ready.
  ///
  /// Workers that replaced a crashed one have no baseline and are skipped.
  Future<List<StaticChange>> staticStateChanges() async {
    final byField = <StaticField, StaticChange>{};
    for (final worker in _workers) {
      final baseline = _baselines[worker];
      if (baseline == null) {
        continue;
      }
      final now = await worker.captureStaticState(await _staticFields(worker));
      for (final change in now.diff(baseline)) {
        byField.putIfAbsent(change.field, () => change);
      }
    }
    return byField.values.toList()..sort((a, b) => a.field.qualifiedName.compareTo(b.field.qualifiedName));
  }

  /// Kills the workers that never got ready, they ran nothing.
  Future<void> exit() => Future.wait(_workers.map((w) => w.isReady ? w.exit() : w.kill()));
}

/// The tests that ran in a worker before one, see [TestResult.after].
class _RanBefore {
  const _RanBefore({this.last, this.count = 0});

  /// The index of the test that ran last, null when none ran.
  final int? last;
  final int count;
}

/// Identifies a [WorkerPool] in [Progress]: the id of its first worker, from
/// which the ids of its workers count up.
extension type const PoolId(int value) {}
