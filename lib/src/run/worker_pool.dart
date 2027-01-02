import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/coverage.dart';
import 'package:hottest/src/file_scheduler.dart';
import 'package:hottest/src/perfetto_trace.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/report/failure_logs.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/run/history.dart';
import 'package:hottest/src/run/hook_result.dart';
import 'package:hottest/src/run/import_graph.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/run_limited.dart';
import 'package:hottest/src/run/timeouts.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';
import 'package:hottest/src/test_scheduler.dart';
import 'package:hottest/src/worker_scaler.dart';
import 'package:vm_service/vm_service.dart' as vm;

/// The indexes of the tests in [declarations] that this shard runs: those that contain
/// [filter], only those in [files] when given.
List<int> selectTests(
  List<Declaration> declarations,
  String? filter, {
  required Set<String>? files,
  required Options options,
}) {
  final selected = [
    for (final (i, test) in declarations.indexed)
      if (matchesName(test.name, filter) && (files == null || files.contains(test.file))) i,
  ];
  return [for (var i = options.shardIndex; i < selected.length; i += options.totalShards) selected[i]];
}

/// Warm workers that pull tests from a shared queue.
///
/// Each worker declares a share of the test files when it starts and any
/// other file when it gets its first test of it. By default each file runs
/// in a fresh engine or isolate of its own in the worker, see `_isolation`
/// in worker.dart, so files with different test bindings share workers.
class WorkerPool {
  WorkerPool(
    this._sdk,
    this._dill,
    this._options,
    List<String> testFiles, {
    this._isParallel = _never,
    this.timelineClock,
    this.scaleDecisions,
  }) : allFiles = [...testFiles];

  /// Every test file of the program, relative to the project, in the order the
  /// entry declares them.
  final List<String> allFiles;

  final Stopwatch? timelineClock;
  final Stream<ScaleDecision>? scaleDecisions;

  /// Execution spans of tests run in this pool when a [timelineClock] was
  /// provided (for `HOTTEST_RESOURCES` / `HOTTEST_PROFILE`).
  final List<TestTimelineEntry> timeline = [];

  /// Live worker process IDs, for periodic CPU and RAM sampling.
  Iterable<({int workerId, int pid})> get liveWorkerPids => [
    for (final worker in _allWorkers)
      if (worker.samplingPid case final processId?) (workerId: worker.id.value, pid: processId),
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

  /// The test files with a test that crashed its worker and ran once more
  /// under `--isolation=test`. The result of that test doesn't tell.
  final Set<String> crashRetriedFiles = {};

  int get workersUsed => _peakWorkers;
  int _peakWorkers = 0;
  WorkerConcurrency? _runningConcurrency;
  int get liveSlots => _runningConcurrency?.live ?? 0;

  /// The worker processes of the running tests, null between runs.
  ({int live, int parked})? get workerCounts => switch (_runningConcurrency) {
    final concurrency? => (live: concurrency.live, parked: concurrency.live - concurrency.active),
    null => null,
  };

  /// The tests of the program, in declaration order.
  List<Declaration> declarations = const [];

  List<String> get _names => [for (final it in declarations) it.name];

  final hooks = HookResults();
  final _setupRanges = SetupRanges();

  /// See [Declared].
  final _setUps = <String, List<Set<int>>>{};
  final _tearingDown = <String>{};

  /// Whether a file declares [FileComment.parallel], in the source that the
  /// workers run.
  final bool Function(String file) _isParallel;
  static bool _never(String file) => false;

  /// The files of the last run that stayed on one worker under
  /// `--isolation=test`, with what tears down in them.
  final pinnedFiles = <String, String>{};
  final HookLocations hookLocations = {};

  /// The tests by name with where they are declared, see [_locate].
  Future<Map<(String, String), Declaration>>? _located;

  /// [declarations] with where each test is declared, when a file report
  /// asked for it.
  Future<List<Declaration>> get locatedDeclarations async {
    final located = await _located?.catchError((Object _) => <(String, String), Declaration>{});
    if (located == null) {
      return declarations;
    }
    return [for (final declaration in declarations) located[(declaration.file, declaration.name)] ?? declaration];
  }

  /// Starts a worker per slot, each declares a share of the files, as
  /// declaring runs every file's main and flutter_test_config, which can
  /// take a while, like Flutter's own that asks Skia Gold. Returns the names
  /// of the tests.
  Future<List<String>> start() async {
    final pressure = _sdk.isFlutter && _options.memoryGuard ? currentMemoryPressure() : null;
    final affordable = startupWorkerCount(
      requestedWorkers: _options.workers,
      isFlutter: _sdk.isFlutter,
      memoryGuard: _options.memoryGuard,
      totalMemoryBytes: _sdk.isFlutter && _options.memoryGuard ? availableMemoryBytes() : null,
      availableBytes: _sdk.isFlutter && _options.memoryGuard ? unusedMemoryBytes(pressure: pressure) : null,
      pressure: pressure,
    );
    final shards = _shard(allFiles, max(1, min(affordable, allFiles.length)));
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
    await grow(affordable);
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
    _setupRanges.clear();
    _setUps.clear();
    _tearingDown.clear();
    final byFile = <String, List<Declaration>>{};
    for (final it in declared) {
      _setupRanges.addAll(it.setupRanges);
      _setUps.addAll(it.setUps);
      _tearingDown.addAll(it.tearingDown);
      final ofWorker = <String, List<Declaration>>{};
      for (final declaration in it.tests) {
        (ofWorker[declaration.file] ??= []).add(declaration);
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
      final file = declaration.file;
      _firstOfFile.putIfAbsent(file, () => i);
      _countOfFile.update(file, (count) => count + 1, ifAbsent: () => 1);
    }
  }

  int? _historyTimingMs(int index) {
    final file = declarations[index].file;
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
    final file = declarations[index].file;
    return '$index ${index - _firstOfFile[file]!} $file\t${jsonEncode(name)}';
  }

  /// Only file reports list where tests are. That takes a stack trace per
  /// test, slow for thousands, so workers of their own find out, split by
  /// file, while the tests run.
  Future<Map<(String, String), Declaration>> _locate() async {
    final testsPerFile = <String, int>{};
    for (final declaration in declarations) {
      testsPerFile.update(declaration.file, (count) => count + 1, ifAbsent: () => 1);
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
            final tests = (await locating.ready).tests;
            hookLocations.addAll(locating.hookLocations);
            return tests;
          } finally {
            await locating.exit();
          }
        }),
    ]);
    return {
      for (final tests in located)
        for (final test in tests) (test.file, test.name): test,
    };
  }

  /// How many tests or files run at the same time.
  int slots = 1;

  /// The [slots] that a run of `--watch` keeps at least for the next one, fewer
  /// once memory ran low.
  int _startSlots = 1;

  /// Lets [count] tests or files run at the same time, see [slots].
  ///
  /// Starts no worker, `runAll` starts them as tests come. Exits the workers
  /// beyond [count] that declared a share of the files.
  Future<void> grow(int count) async {
    slots = _startSlots = count;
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
    worker.hooks = hooks;
    final clock = timelineClock;
    if (clock != null) {
      worker.onHook = (hook, elapsed, failed) {
        final end = clock.elapsedMicroseconds;
        timeline.add(
          TestTimelineEntry(
            name: '${hook.file} ${hook.name}',
            file: hook.file,
            worker: worker.id.value,
            hook: true,
            startMs: max(0, end - elapsed.inMicroseconds) / 1000,
            endMs: end / 1000,
            ms: elapsed.inMilliseconds,
            cpuMs: null,
            outcome: failed ? 'failed' : 'passed',
          ),
        );
      };
    }
    _allWorkers.add(worker);
    return worker;
  }

  /// Forgets the workers that exited for memory, crashed or did not start. The
  /// others declare their files with the next reload, and the next run starts
  /// new ones when it needs them.
  Future<void> _removeGoneWorkers() async {
    for (var slot = _workers.length - 1; slot >= 0; slot--) {
      final worker = _workers[slot];
      if (worker.isKilled) {
        await worker.kill();
      }
      final didStart = await worker.ready.then((_) => true, onError: (Object _) => false);
      if (!didStart || worker.hasExited || _retired.contains(worker)) {
        _workers.removeAt(slot);
        _shards.removeAt(slot);
      }
    }
    if (_workers.isEmpty) {
      final worker = await _spawn();
      _workers.add(worker);
      _shards.add(const {});
      await worker.ready;
    }
  }

  final Map<String, String?> _configs = {};

  String? _configOf(String file) => _configs.putIfAbsent(file, () => configOf(file));

  /// Pure Dart has no fonts to isolate.
  bool get _isolateFonts => _sdk.isFlutter && _options.isolateFonts;

  /// Whether [worker] has fonts that a fresh process does not have when an
  /// engine of [file] starts, also those of an earlier engine of [file]. Fonts
  /// of the `flutter_test_config.dart` of [file] are the same in every process
  /// that runs the same code.
  bool _hasOtherFonts(Worker worker, String file) =>
      _isolateFonts && (worker.hasFontsOfOldCode || worker.fontSources.any((source) => source != _configOf(file)));

  /// The files the replacement of the worker in [slot] declares: none with
  /// `--isolate-fonts`, as declaring them can load the fonts it is replaced for.
  Set<String> _replacementShard(int slot) => _isolateFonts ? const {} : _shards[slot];

  /// Runs the tests of [names] that contain [filter], only those in [files]
  /// when given. The [clock] of the whole run tells how long it took until the
  /// failed tests run again.
  Future<Map<int, TestResult>> runAll(
    List<String> names,
    String? filter, {
    Set<String>? files,
    ResourceMonitor? resourceMonitor,
    RunCancellation? cancel,
    FileRunWindows? windows,
    FailureLogs? failureLogs,
    Stopwatch? clock,
  }) async {
    final total = clock ?? (Stopwatch()..start());
    final seed = _options.seed;
    if (seed != null) {
      stdout.writeln('Shuffling test order with --test-randomize-ordering-seed=$seed');
    }
    final progress = createProgress(workers: slots, timeline: _options.liveTimeline, watch: _options.watch);
    // Fixed worker counts and watch runs have no adaptive sampler.
    ResourceMonitor? displayMonitor;
    final Map<int, TestResult> results;
    var hasEnded = false;
    Timer? killing;
    if (cancel != null) {
      unawaited(
        cancel.future.then((_) {
          if (hasEnded) {
            return;
          }
          for (final worker in _allWorkers) {
            worker.cancelBatch();
          }
          killing = Timer(cancelGrace, () {
            _killBusy(cancel);
            // A worker can still be on its way to a tearDownAll.
            killing = Timer.periodic(const Duration(milliseconds: 100), (_) => _killBusy(cancel));
          });
        }),
      );
    }
    try {
      final monitor =
          resourceMonitor ??
          (displayMonitor = ResourceMonitor(
            clock: Stopwatch()..start(),
            liveWorkers: () => liveWorkerPids,
            interval: const Duration(milliseconds: 500),
            keepHistory: false,
          )..start());
      ResourceSample? latest() {
        final sample = monitor.samples.lastOrNull;
        if (sample == null || monitor.clock.elapsedMilliseconds - sample.tMs > 2000) return null;
        return sample;
      }

      switch (progress) {
        case LiveProgress(:final state):
          state
            ..cpuCapacity = monitor.cpuCapacity
            ..resources = latest;
        case LogProgress():
          progress
            ..cpuCapacity = monitor.cpuCapacity
            ..resources = latest
            ..workers = () => workerCounts;
      }
      results = await _runAll(
        names,
        filter,
        progress,
        onlyFiles: files,
        resourceMonitor: resourceMonitor,
        cancel: cancel,
        windows: windows,
        failureLogs: failureLogs,
        total: total,
      );
    } finally {
      hasEnded = true;
      killing?.cancel();
      await Future.wait([
        for (final worker in _allWorkers)
          if (worker.isKilled) worker.kill(),
      ]);
      progress.done();
      await displayMonitor?.stop();
    }
    _history.save();
    return results;
  }

  /// Kills the workers that still run a test or a tearDownAll of a cancelled
  /// run. Their tests count as not run.
  void _killBusy(RunCancellation cancel) {
    for (final worker in _allWorkers) {
      if (!worker.isReady || !worker.isBusy) {
        continue;
      }
      final tearingDown = worker.isRechecking
          ? null
          : worker.tearingDown ?? (worker.isClosingEngine ? worker.lastFile : null);
      if (tearingDown != null) {
        cancel.incompleteFiles.add(tearingDown);
      }
      cancel.killedFiles.addAll([?(tearingDown ?? worker.lastFile)]);
      unawaited(worker.kill(willRunAgain: true));
    }
  }

  Future<Map<int, TestResult>> _runAll(
    List<String> names,
    String? filter,
    Progress progress, {
    Set<String>? onlyFiles,
    ResourceMonitor? resourceMonitor,
    RunCancellation? cancel,
    FileRunWindows? windows,
    FailureLogs? failureLogs,
    required Stopwatch total,
  }) async {
    bool isCancelled() => cancel?.isCancelled ?? false;
    final occurrences = nameOccurrences(names);
    final queue = selectTests(declarations, filter, files: onlyFiles, options: _options);
    final seed = _options.seed;
    final isolation = _options.isolation;
    // A test costs about a millisecond more than it runs, sending it to a
    // worker and its result back.
    int? expectedMs(int index) => switch (_historyTimingMs(index)) {
      final ms? => ms + 1,
      null => null,
    };
    bool failedLast(int index) {
      final file = declarations[index].file;
      final first = _firstOfFile[file];
      return first != null && _history.failedAt(file, index - first);
    }

    // Snapshot slot IDs before recycling can replace a worker. Each drive
    // captures its pick synchronously, before yielding to another drive.
    Map<String, Object>? pick;
    final clock = _options.timelinePath == null ? null : timelineClock;
    void recordPick(PickReason reason, Set<int> others, {BalanceShares? balance}) {
      pick = {
        'atMs': clock!.elapsedMicroseconds / 1000,
        'reason': reason.name,
        if (balance != null) ...{'shareMs': balance.shareMs, 'evenShareMs': balance.evenShareMs},
        'sharedWith': [for (final slot in others) _workers[slot].id.value],
      };
    }

    final byFile = <String, List<int>>{};
    for (final index in [...queue]..sort()) {
      (byFile[declarations[index].file] ??= []).add(index);
    }
    final files = byFile.keys.toList();
    final live = progress is LiveProgress ? progress.state : null;
    if (live != null) {
      for (final entry in byFile.entries) {
        live.fileTotals[entry.key] = entry.value.length;
      }
    }
    pinnedFiles.clear();
    final parallel = files.where(_isParallel).toSet();
    // The tests that run in one engine or isolate, in order: those of a file,
    // or of one part of a parallel file with --isolation=file.
    final units = <String, List<int>>{};
    final unitOf = <int, String>{};
    final Scheduler scheduler;
    if (isolation == Isolation.test) {
      final failedFiles = <String>{};
      if (seed != null) {
        final random = Random(seed);
        files.shuffle(random);
        for (final tests in byFile.values) {
          tests.shuffle(random);
        }
      } else {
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
      for (final file in files) {
        if (_tearingDown.contains(file) && !parallel.contains(file)) {
          pinnedFiles[file] = 'tearDownAll';
        }
      }
      scheduler = TestScheduler(
        {for (final file in files) file: byFile[file]!},
        expectedMs: expectedMs,
        onPick: clock == null ? null : recordPick,
        workers: slots,
        declared: {for (final (slot, shard) in _shards.indexed) slot: shard},
        priority: failedFiles,
        keepTogether: _tearingDown.difference(parallel),
        setUps: {
          for (final file in files)
            if (!parallel.contains(file))
              file: [
                for (final positions in _setUps[file] ?? const <Set<int>>[])
                  {for (final position in positions) _firstOfFile[file]! + position},
              ],
        },
      );
    } else {
      // Files run in a worker of their own, in the order of their tests, like
      // dart test, so setUpAll runs once and tests that build on each other
      // pass. Files with tests that failed last time first, so a red result
      // shows up fast, then the longest, so the workers finish together.
      if (seed != null) {
        final random = Random(seed);
        files.shuffle(random);
        for (final tests in byFile.values) {
          tests.shuffle(random);
        }
      }
      final extraUnits = <String, List<String>>{};
      for (final file in files) {
        final tests = byFile[file]!;
        final parts = parallel.contains(file) ? partsOf(tests) : [tests];
        for (final (part, tests) in parts.indexed) {
          final unit = part == 0 ? file : '$file part ${part + 1}';
          if (part > 0) {
            (extraUnits[file] ??= []).add(unit);
          }
          units[unit] = tests;
          for (final index in tests) {
            unitOf[index] = unit;
          }
        }
      }
      final order = units.keys.toList();
      if (seed == null) {
        int rank(String unit) => units[unit]!.any(failedLast) ? 0 : 1;
        int duration(String unit) => units[unit]!.fold(0, (sum, index) => sum + (expectedMs(index) ?? 100));
        order.sort((a, b) {
          final byFailure = rank(a).compareTo(rank(b));
          return byFailure != 0 ? byFailure : duration(b).compareTo(duration(a));
        });
      }
      queue
        ..clear()
        ..addAll(order.expand((unit) => units[unit]!));
      scheduler = FileScheduler(
        {for (final unit in order) unit: units[unit]!},
        expectedMs: expectedMs,
        onPick: clock == null ? null : recordPick,
        workers: slots,
        declared: {
          for (final (slot, shard) in _shards.indexed)
            slot: extraUnits.isEmpty ? shard : {...shard, for (final file in shard) ...?extraUnits[file]},
        },
      );
    }
    Duration expected(int index) => Duration(milliseconds: _historyTimingMs(index) ?? 0);
    progress.queued(_id, queue.length, queue.fold(Duration.zero, (sum, index) => sum + expected(index)), slots);
    final results = <int, TestResult>{};
    final drives = <Future<void>>[];
    late Future<void> Function(int slot) drive;
    late Future<void> Function(int slot) driveSlot;
    // Each worker starts one more worker on its first and second test, so
    // the workers grow 1, 3, 7, 15 while tests are left, and a small suite
    // never boots workers it has no tests for.
    // Counted when they start, so ramping up never passes the slots.
    final concurrency = WorkerConcurrency(scheduler, live: _workers.length);
    _runningConcurrency = concurrency;
    if (cancel != null) {
      unawaited(cancel.future.then((_) => scheduler.notifyChanged()));
    }
    // Read the current process on each frame. A recycled worker keeps its
    // slot, but must never inherit CPU or RSS from the previous process.
    if (live != null) {
      live.snapshot = () => [
        for (final (slot, worker) in _workers.indexed)
          WorkerRow(worker.id.value, switch (worker) {
            _ when worker.hasExited => 'off',
            _ when _retired.contains(worker) => 'stopping',
            _ when !worker.isReady => 'starting',
            _ when concurrency.isParked(slot) => 'parked',
            _ => 'idle',
          }),
      ];
    }
    final readySlots = <int>{};
    final lastUnits = <int, String>{};

    // A file stays on its owning slot, even when a crash returns a batch.
    // Once the last file is claimed, no other slot can help with the tail.
    bool filesClaimed() => isolation == Isolation.file && scheduler.claimableWork == 0;

    void rampUp() {
      if (concurrency.live >= scheduler.workers || scheduler.isDrained || filesClaimed() || isCancelled()) {
        return;
      }
      concurrency.started();
      drives.add(
        _spawn().then((worker) {
          _workers.add(worker);
          _shards.add(const {});
          final slot = _workers.length - 1;
          return drive(slot);
        }),
      );
    }

    // Watch mode keeps its workers.
    final keepsWorkers = _options.watch;

    // Warm workers kept alive after their drive ends so file isolation can
    // run failure checks in 2ms engines/isolates instead of booting fresh
    // processes.
    final retryWorkers = <Worker>[];
    // Tests that crashed their worker once, see driveSlot.
    final crashRetried = <int>{};
    // By unit. Finish it (including unaffected siblings) before retrying only
    // the blocked tests together in a fresh engine. Never retry a hook alone.
    final blocked = <String, Map<int, String>>{};
    final retryingSetup = <String>{};
    final blockedAfterExit = <int, String>{};
    final totalMemoryBytes = _sdk.isFlutter ? availableMemoryBytes() : null;

    // Whether [worker] has to make room before it runs more engines, see
    // flutterEnginesBeforeRecycle.
    bool isOversized(Worker worker) {
      return isWorkerOversized(
        worker,
        concurrency: concurrency,
        isFlutter: _sdk.isFlutter,
        memoryGuard: _options.memoryGuard,
        totalMemoryBytes: totalMemoryBytes,
        sample: freshResourceSample(resourceMonitor),
      );
    }

    Future<bool> closeFileEngine(int slot) async {
      final worker = _workers[slot];
      final closingFile = worker.lastFile;
      if (closingFile != null) {
        windows?.startFile(closingFile);
      }
      final bool closed;
      try {
        closed = await worker.closeEngine(beforeKill: () => _salvageCoverage(worker));
      } finally {
        if (closingFile != null) {
          windows?.endFile(closingFile);
        }
      }
      if (worker.hasExited) {
        // Crashed in a tearDownAll: what ran before counts.
        await _salvageCoverage(worker);
      }
      return closed && !worker.hasExited && !worker.isKilled;
    }

    drive = (int slot) async {
      await driveSlot(slot);
      // A parked worker may have died while waiting for the queue to drain.
      if (_workers[slot].hasExited) {
        await _salvageCoverage(_workers[slot]);
        return;
      }
      // One that still starts has no engine to close.
      if (!_workers[slot].isReady || !_workers[slot].isIdle) {
        return;
      }
      if (isolation != Isolation.file && !keepsWorkers) {
        // Out of work, it would only hold memory.
        await _retire(_workers[slot]);
        return;
      }
      // Close the file engine so its tearDownAll releases resources before
      // any retry spawns another engine of the same file, and tells what it
      // read before the run ends.
      if (!await closeFileEngine(slot)) {
        // A tearDownAll timeout or crash is reported for its file.
        // After a cancelled run, the next one starts the workers it needs.
        if (keepsWorkers && !isCancelled()) {
          final replacement = _workers[slot] = await _spawn(shard: _replacementShard(slot));
          await replacement.ready;
        }
        return;
      }
      // Only file isolation retries failures in the warm workers.
      if (isolation != Isolation.file) {
        return;
      }
      final hasFailure = results.values.any((r) => !r.passed && !r.skipped);
      // Don't hold a process for retries while other files still have
      // queued tests. Rechecks can borrow a late finisher or start a worker.
      if (!keepsWorkers && (!scheduler.isDrained || !hasFailure)) {
        await _retire(_workers[slot]);
      } else if (_workers[slot].isIdle) {
        // Snapshot Run-1 coverage before any retry runs on this worker, so
        // diagnostic alone-rechecks of failing tests never pollute lcov.
        await _collectCoverage(_workers[slot]);
        retryWorkers.add(_workers[slot]);
      }
    };
    driveSlot = (int slot) async {
      try {
        final starting = _workers[slot];
        if (!starting.isReady) {
          try {
            await Future.any([starting.ready, scheduler.drained, ?cancel?.future]);
          } on Object catch (error) {
            stderr.writeln('Worker ${starting.id} did not start, its tests run on the others: $error');
            return;
          }
        }
        readySlots.add(slot);
        var rampUps = 2;
        while (!scheduler.isDrained && !isCancelled()) {
          if (!keepsWorkers && filesClaimed() && scheduler.tryReleaseSlot(slot)) {
            return;
          }
          if (concurrency.active > scheduler.workers &&
              readySlots.any((other) => other != slot && _workers[other].isReady && !_workers[other].hasExited) &&
              concurrency.tryPark(slot)) {
            readySlots.remove(slot);
            final parkedWorker = _workers[slot];
            if (parkedWorker.hasExited) {
              await _salvageCoverage(parkedWorker);
              progress.stopped(parkedWorker.id);
              return;
            }
            if (isolation == Isolation.file && parkedWorker.isIdle) {
              if (!await closeFileEngine(slot)) {
                progress.stopped(parkedWorker.id);
                return;
              }
            }
            progress.stopped(parkedWorker.id);
            while (!scheduler.isDrained && !isCancelled()) {
              if (!keepsWorkers && filesClaimed()) return;
              if (concurrency.tryResume(slot)) {
                readySlots.add(slot);
                break;
              }
              if (concurrency.retireParked) {
                await _retire(parkedWorker);
                return;
              }
              await scheduler.changed;
            }
            continue;
          }
          // Guard against a worker dying (e.g. OOM-killed) while parked before
          // claiming or dispatching the next batch.
          if (_workers[slot].hasExited) {
            await _salvageCoverage(_workers[slot]);
            try {
              final replacement = _workers[slot] = await _spawn(
                shard: keepsWorkers ? _replacementShard(slot) : const {},
              );
              await replacement.ready;
            } on Object catch (error) {
              if (!concurrency.tryReleaseExitedSlot(slot) || concurrency.live <= 1) {
                rethrow;
              }
              stderr.writeln('Worker ${_workers[slot].id} did not restart, its tests run on the others: $error');
              return;
            }
            continue;
          }
          // A font load can require a fresh process for the very next test.
          // Wait for that result before sending another RUN to this worker.
          final checkFontsPerTest = _isolateFonts && isolation == Isolation.test;
          final int maxBatch;
          if (checkFontsPerTest) {
            maxBatch = 1;
          } else if (_sdk.isFlutter && isolation == Isolation.test) {
            // History may come from file isolation, where a 1 ms test
            // reused its engine. In test isolation lotti can retain 230 MiB
            // per engine. Run one engine first to record a clean baseline,
            // then check again after at most four, even on a fast file.
            maxBatch = _workers[slot].enginesSpawned == 0
                ? 1
                : (maxEnginesBeforeRecycle - _workers[slot].enginesSpawned).clamp(1, 4);
          } else {
            maxBatch = 100;
          }
          final batch = scheduler.nextBatch(slot, maxCount: maxBatch);
          if (batch.isEmpty) {
            // Every file is claimed; wake on scheduler progress or concurrency changes.
            await scheduler.changed;
            continue;
          }
          if (isCancelled()) {
            scheduler.giveBack(batch);
            break;
          }
          var worker = _workers[slot];
          final decision = pick;
          final batchFile = declarations[batch.first].file;
          // A file's tests stay in one worker with --isolation=file.
          final unit = unitOf[batch.first];
          final startsPart = worker.lastFile == batchFile && lastUnits[slot] != unit;
          final startsUnit = isolation == Isolation.test || worker.lastFile != batchFile || startsPart;
          // The worker only starts a new engine for another file by itself.
          // With --isolate-fonts, its tearDownAll can load fonts too.
          if ((startsPart || _isolateFonts && startsUnit) && worker.lastFile != null && !worker.hasExited) {
            await closeFileEngine(slot);
          }
          if (startsUnit && (_hasOtherFonts(worker, batchFile) || isOversized(worker))) {
            // flutter_tester's native FontCollection is shared across Spawn()ed
            // engines in the same worker process and cannot be cleared
            // (flutter/flutter#78997, flutter/flutter#186925, passsy/hottest#39),
            // so --isolate-fonts recycles the worker before the next isolated
            // unit (next test under --isolation=test, next file under
            // --isolation=file).
            await _retire(worker);
            if (isCancelled()) {
              scheduler.giveBack(batch);
              continue;
            }
            worker = _workers[slot] = await _spawn(shard: keepsWorkers ? _replacementShard(slot) : const {});
            await worker.ready;
          }
          // Cancelled while the worker was replaced.
          if (worker.hasExited || isCancelled()) {
            scheduler.giveBack(batch);
            continue;
          }
          if (rampUps > 0) {
            rampUps--;
            rampUp();
          }
          worker.enginesSpawned += isolation == Isolation.test ? batch.length : (worker.lastFile == batchFile ? 0 : 1);
          final fileBefore = worker.lastFile;
          worker.lastFile = batchFile;
          if (unit != null) {
            lastUnits[slot] = unit;
          }
          worker.progress = progress;
          final running = worker.runBatch([
            for (final index in batch)
              if (!blockedAfterExit.containsKey(index)) _address(index),
          ]);
          var nextResult = 0;
          final pending = [
            for (final index in batch)
              if (blockedAfterExit.containsKey(index))
                Future.value(TestResult(0, const [], null, blockedBy: blockedAfterExit[index]))
              else
                running[nextResult++],
          ];
          var hung = false;
          // Tests to run again elsewhere, once this worker can't run anymore.
          final requeued = <int>[];
          // Its engine ended without telling which fonts it loaded, so the rest
          // of its file gets a new process, see isReplaced in worker.dart.
          var engineEnded = false;
          worker.windows = windows;
          windows?.startFile(batchFile);
          try {
            for (int i = 0; i < batch.length; i++) {
              final index = batch[i];
              final (file, name) = (declarations[index].file, declarations[index].testName);
              live?.timeline?.start(slot);
              final roundTrip = Stopwatch()..start();
              int? spanStartUs;
              void started() {
                // In file isolation a later group can have expensive setup
                // too. Estimate its other tests from the body alone.
                if (isolation == Isolation.file) {
                  roundTrip.reset();
                }
                spanStartUs = timelineClock?.elapsedMicroseconds;
                progress.started(worker.id, file, name, expected: expected(index));
              }

              var timedOutTearDown = false;
              TestResult onHung(Duration limit) {
                hung = true;
                // It can go on while its coverage is collected.
                worker.cancelBatch();
                final hook = worker.recordHookTimeout();
                if (hook != null) {
                  timedOutTearDown = !hook.setup;
                  return TestResult(0, const [], null, blockedBy: hook.setup ? hook.name : null);
                }
                return TestResult(limit.inMilliseconds, [hungMessage(limit)], worker.log, infraFailure: true);
              }

              final maxLimit = isolation == Isolation.test ? null : sharedLimit(_historyTimingMs(index));
              final result = await worker.waitForPhase(
                pending[i],
                hardLimit(declarations[index].timeoutMs, maxLimit: maxLimit),
                onHung,
                resume: started,
              );
              final spanEndUs = timelineClock?.elapsedMicroseconds;
              if (result.notRun || worker.isKilled || timedOutTearDown) {
                // An earlier tearDownAll can keep this test from starting.
                // Run these tests in a replacement worker, or in the next
                // run if this one was cancelled.
                live?.timeline?.cancel(slot);
                progress.stopped(worker.id);
                if (timedOutTearDown) {
                  requeued.addAll(batch.sublist(i));
                  break;
                }
                scheduler.giveBack(batch.sublist(i));
                if (!worker.hasExited && !worker.isKilled) {
                  // Skipped by the worker, as are the ones after it.
                  await Future.wait(pending.sublist(i));
                  if (i == 0) {
                    worker.lastFile = fileBefore;
                  }
                }
                break;
              }
              // Its worker crashed under it, not after it passed.
              final crashed = !hung && worker.hasExited && result.infraFailure && result.blockedBy == null;
              // A replacement worker must not attempt the same blocking setup
              // once per remaining test. Unrelated groups still run normally.
              final range = _setupRanges[(file, result.blockedBy)];
              if (range != null && (hung || worker.hasExited || result.infraFailure)) {
                final offset = _firstOfFile[file]!;
                for (var position = range.first; position < min(range.end, _countOfFile[file]!); position++) {
                  blockedAfterExit[offset + position] = result.blockedBy!;
                }
              }
              // Every test already runs alone, so a test that crashed its worker
              // runs once more in the replacement; crashing again fails it.
              if (crashed && isolation == Isolation.test) {
                if (crashRetried.add(index)) {
                  crashRetriedFiles.add(file);
                  live?.timeline?.cancel(slot);
                  progress.stopped(worker.id);
                  scheduler.giveBack(batch.sublist(i));
                  break;
                }
              }
              if (isolation == Isolation.file &&
                  !retryingSetup.contains(unit) &&
                  result.blockedBy != null &&
                  !blockedAfterExit.containsKey(index)) {
                (blocked[unit!] ??= {})[index] = result.blockedBy!;
                live?.timeline?.cancel(slot);
                progress.stopped(worker.id);
                continue;
              }
              final setup = blocked[unit]?[index];
              if (setup != null && result.blockedBy == null && !result.infraFailure) {
                hooks.get(file, setup, setup: true).recovered = true;
              }
              if (result.blockedBy case final hook?) {
                hooks.get(file, hook, setup: true).blocksTests = true;
              }
              final start = spanStartUs;
              if (start != null && spanEndUs != null) {
                Map<String, Object>? schedule;
                if (decision != null) {
                  final estimate = expectedMs(index);
                  schedule = {
                    ...decision,
                    'isolation': isolation.name,
                    if (seed != null) 'seed': seed,
                    if (failedLast(index)) 'failedLast': true,
                    if (estimate != null) 'estimateMs': estimate,
                    'position': i + 1,
                    'batchSize': batch.length,
                  };
                }
                timeline.add(
                  TestTimelineEntry(
                    name: names[index],
                    file: file,
                    worker: worker.id.value,
                    schedule: schedule,
                    startMs: start / 1000,
                    endMs: spanEndUs / 1000,
                    ms: result.ms,
                    cpuMs: result.cpuMs,
                    outcome: result.outcome.name,
                  ),
                );
              }
              results[index] = result;
              // The round trip, as thousands of tiny tests take mostly that.
              if (scheduler is TestScheduler) {
                if (result.tearsDown && !parallel.contains(file)) {
                  pinnedFiles.putIfAbsent(file, () => 'addTearDown in a setUpAll');
                  scheduler.keepTogether(file, slot: slot);
                }
                scheduler.finished(index, ms: roundTrip.elapsedMilliseconds, reported: result.reported);
              } else {
                scheduler.finished(index, ms: roundTrip.elapsedMilliseconds);
              }
              live?.finishTest(
                slot,
                file,
                result.outcome,
                // A worker that crashed or hung tells no time.
                ms: result.infraFailure ? roundTrip.elapsedMilliseconds : result.ms,
              );
              String? failureLog;
              if (result.outcome == TestOutcome.failed) {
                failureLog = failureLogs?.writeFailure(
                  test: declarations[index],
                  occurrence: occurrences[index],
                  result: result,
                  isolation: isolation,
                  flutter: _sdk.isFlutter,
                );
              } else if (result.blockedBy == null) {
                failureLogs?.clearTest(declarations[index], occurrence: occurrences[index]);
              }
              progress.finished(
                worker.id,
                file,
                name,
                result.outcome,
                Duration(milliseconds: result.ms),
                pool: _id,
                expected: expected(index),
                errors: result.errors,
                failureLog: failureLog,
                occurrence: occurrences[index],
              );
              engineEnded = _isolateFonts && result.infraFailure && !hung;
              if (hung || engineEnded || worker.hasExited) {
                // The rest of the batch never ran in it.
                requeued.addAll(batch.sublist(i + 1));
                break;
              }
            }
          } finally {
            windows?.endFile(batchFile);
          }
          final deferred = blocked[unit];
          final finishedUnit =
              batch.last == units[unit]?.last &&
              (deferred?.containsKey(batch.last) == true || results.containsKey(batch.last));
          if (deferred != null && finishedUnit && !retryingSetup.contains(unit)) {
            retryingSetup.add(unit!);
            requeued.addAll(deferred.keys);
            if (!hung && !worker.hasExited && !worker.isKilled) {
              await closeFileEngine(slot);
            }
          }
          final isGone = worker.hasExited || worker.isKilled;
          final needsReplacement = hung || engineEnded || isGone;
          if (!needsReplacement) {
            _snapshotCoverage(worker);
          } else {
            // Hung or crashed: replace the worker. The test already failed.
            // An idle one exits, so its tearDownAll cleans up. The tests that
            // passed in it before keep their coverage.
            await _salvageCoverage(worker, forceCompile: engineEnded);
            await (worker.isIdle ? worker.exit() : worker.kill());
          }
          if (requeued.isNotEmpty) {
            scheduler.giveBack(requeued);
          }
          if (needsReplacement) {
            if (isCancelled() || (!keepsWorkers && scheduler.isDrained)) {
              return;
            }
            final replacement = _workers[slot] = await _spawn(shard: _replacementShard(slot));
            await replacement.ready;
          }
        }
      } finally {
        readySlots.remove(slot);
        concurrency.finished(slot);
      }
    };

    drives.addAll([for (var slot = 0; slot < _workers.length; slot++) drive(slot)]);
    // Known times tell how many workers the tests keep busy, those start
    // right away instead of one test at a time.
    final busy = min(slots, scheduler.remainingMs ~/ 1500);
    while (concurrency.live < busy && !scheduler.isDrained && !filesClaimed() && !isCancelled()) {
      rampUp();
    }
    var decisions = scaleDecisions;
    final scaler = decisions == null
        ? createWorkerScaler(
            resourceMonitor: resourceMonitor,
            keepsWorkers: keepsWorkers,
            isFlutter: _sdk.isFlutter,
            options: _options,
            totalMemoryBytes: availableMemoryBytes(),
          )
        : null;
    if (scaler != null) {
      final monitor = resourceMonitor!;
      final runClock = Stopwatch()..start();
      decisions = Stream.periodic(
        const Duration(seconds: 1),
        (_) => scaler.decide(
          elapsedMs: runClock.elapsedMilliseconds,
          activeWorkers: concurrency.active,
          liveWorkerCount: concurrency.live,
          remainingWorkMs: scheduler.remainingMs,
          claimableWork: scheduler.claimableWork,
          samples: monitor.samples,
          sampleClockMs: monitor.nowMs,
        ),
      );
    }
    var ranLowOnMemory = false;
    final scaling = decisions?.listen((decision) {
      if (scheduler.isDrained) {
        return;
      }
      ranLowOnMemory |= decision.retireParked;
      final (active, live) = (concurrency.active, concurrency.live);
      if (decision.delta < 0 && active > scheduler.workers && active + decision.delta >= scheduler.workers) {
        // Already on the way there, workers only pause between files.
        if (decision.retireParked) {
          concurrency.apply((delta: 0, retireParked: true));
        }
        return;
      }
      final share = scaler?.machineCpuShare;
      final cpu = scaler == null || share == null
          ? ''
          : ' (machine ${formatShare(share)}, target ${formatShare(scaler.targetCpuShare)})';
      final extra = concurrency.apply(decision);
      switch (decision) {
        case (delta: 0, retireParked: true):
          progress.scaled(live, active, 'memory runs low, the paused workers stop');
        case (delta: > 0, retireParked: _):
          progress.scaled(active, scheduler.workers, 'the CPU has room$cpu');
        case (delta: < 0, retireParked: true):
          progress.scaled(active, scheduler.workers, 'memory runs low');
        case (delta: < 0, retireParked: false):
          progress.scaled(active, scheduler.workers, 'the CPU is saturated$cpu');
        default:
      }
      for (var index = 0; index < extra; index++) {
        rampUp();
      }
    });
    try {
      // Ramping up adds drives while they run.
      for (var i = 0; i < drives.length; i++) {
        await drives[i];
      }
      if (!scheduler.isDrained && !isCancelled()) {
        throw StateError('All workers stopped with tests still queued.');
      }
    } finally {
      _peakWorkers = concurrency.peakLive;
      _runningConcurrency = null;
      await scaling?.cancel();
      scheduler.notifyChanged();
    }
    if (keepsWorkers) {
      // Reloads and reruns go to every worker.
      await _removeGoneWorkers();
      if (_options.autoScaleWorkers) {
        // The next run starts with those the CPU had room for. Fewer than at
        // the start can be due to another app, and it can pause them again.
        slots = max(_startSlots, min(scheduler.workers, _workers.length));
      }
      // Not by the workers that a cancelled run lost.
      if (ranLowOnMemory && !isCancelled()) {
        slots = _startSlots = min(slots, _workers.length);
      }
    }

    // By default (Isolation.file): every file already ran strictly in order in
    // its own fresh engine or isolate, so the coordinator runs each failed test
    // at most once more alone in a fresh engine or isolate (one engine of the
    // file at a time so setUpAll/tearDownAll never overlap). Passing as the
    // first test of its file (or after an infra failure) proves flakiness;
    // passing after earlier tests stays failed (exit 1) with a diagnostic so
    // deterministic intra-file state leaks never turn CI green.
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
        (failedByFile[declarations[index].file] ??= []).add(index);
      }
      for (final indices in failedByFile.values) {
        indices.sort();
      }
      // Extra workers spawned on demand during retries (not in _workers),
      // which must always be retired even in --watch mode.
      final extraRetryWorkers = <Worker>{};
      final notRechecked = failed.toSet();
      // Workers dirtied by a failed Phase-1 retry when coverage is enabled;
      // reused only by Phase 2 (which never collects coverage) so a failed
      // retry's hits cannot hide hits from a later passing Phase-1 retry.
      final phase2Workers = <Worker>[];
      if (failedByFile.isNotEmpty && !isCancelled()) {
        final skipped = results.values.where((it) => it.skipped).length;
        progress.message(
          resultBeforeReruns(
            passed: results.length - failed.length - skipped,
            failed: failed.length,
            skipped: skipped,
            took: total.elapsed,
            color: isInteractiveTerminal(),
          ),
        );
        Future<void> withRetryWorker(
          String file,
          Future<bool> Function(Worker worker, int index) action,
          List<int> indices, {
          required bool allowPhase2Pool,
          required bool taintOnFalse,
        }) async {
          if (isCancelled()) {
            return;
          }
          final pool = allowPhase2Pool && phase2Workers.isNotEmpty ? phase2Workers : retryWorkers;
          final cleanIndex = pool.lastIndexWhere((w) => !_hasOtherFonts(w, file));
          // Reuse a slot even if its process must be replaced for fonts,
          // memory or coverage. Otherwise every dirty retry can add a process.
          Worker? borrowed;
          if (cleanIndex >= 0) {
            borrowed = pool.removeAt(cleanIndex);
          } else if (pool.isNotEmpty) {
            borrowed = pool.removeLast();
          } else if (phase2Workers.isNotEmpty) {
            borrowed = phase2Workers.removeLast();
          }
          Future<Worker> replace(Worker? old) async {
            final slot = keepsWorkers && old != null ? _workers.indexOf(old) : -1;
            if (old != null) await _retire(old);
            final fresh = await _spawn(shard: slot >= 0 ? _replacementShard(slot) : const {});
            if (slot >= 0) {
              _workers[slot] = fresh;
            } else {
              extraRetryWorkers.add(fresh);
            }
            await fresh.ready;
            // Only passing retries contribute coverage via explicit diffs.
            _coverageCollected.add(fresh);
            return fresh;
          }

          var worker = cleanIndex < 0 ? await replace(borrowed) : borrowed!;
          var cleanForCoverage = true;
          try {
            for (final index in indices) {
              if (!worker.isIdle || isCancelled()) break;
              // A failed retry can also mask a passing retry in this same
              // file: its hits would already be in the next diff's baseline.
              // Fonts of the file's earlier tests could make it pass too.
              if (!cleanForCoverage || isOversized(worker) || _hasOtherFonts(worker, file)) {
                worker = await replace(worker);
                cleanForCoverage = true;
              }
              // Also cancelled while the worker was replaced.
              if (isCancelled()) break;
              final passed = await action(worker, index);
              if (taintOnFalse && !passed) cleanForCoverage = false;
            }
          } finally {
            if (worker.isIdle && !worker.hasExited) {
              (cleanForCoverage && !allowPhase2Pool ? retryWorkers : phase2Workers).add(worker);
            } else {
              await worker.kill();
              final slotIndex = _workers.indexOf(worker);
              if (keepsWorkers && slotIndex >= 0 && !isCancelled()) {
                final replacement = _workers[slotIndex] = await _spawn(shard: _replacementShard(slotIndex));
                await replacement.ready;
              }
            }
          }
        }

        final collectCov = _options.coveragePath != null;

        Future<TestResult> runOneOn(Worker worker, int index) async {
          final file = declarations[index].file;
          worker.enginesSpawned++;
          worker.isRechecking = true;
          worker.windows = windows;
          windows?.startFile(file);
          try {
            final running = worker.runBatch([_address(index)]).single;
            return await worker.waitForPhase(
              running,
              hardLimit(declarations[index].timeoutMs, maxLimit: rerunLimit(_historyTimingMs(index))),
              (limit) {
                final hook = worker.recordHookTimeout();
                return TestResult(
                  limit.inMilliseconds,
                  hook == null ? [hungMessage(limit)] : hook.errors.toList(),
                  worker.log,
                  recheckSetup: hook?.setup == true,
                  infraFailure: true,
                );
              },
            );
          } finally {
            windows?.endFile(file);
          }
        }

        void reportRecheck(
          int index,
          TestResult retry, {
          required String status,
          bool becameFlaky = false,
          bool passedAlone = false,
          String? diagnosis,
          List<String> differingSettings = const [],
        }) {
          final failureLog = failureLogs?.writeRecheck(
            test: declarations[index],
            occurrence: occurrences[index],
            retry: retry,
            flutter: _sdk.isFlutter,
            becameFlaky: becameFlaky,
            passedAlone: passedAlone,
            diagnosis: diagnosis,
            differingSettings: differingSettings,
          );
          final (file, name) = (declarations[index].file, declarations[index].testName);
          if (retry.recheckSetup && failureLog == null) {
            progress.message(
              [
                '$file "$name" could not run again',
                ...retry.errors,
                if (retry.output?.isNotEmpty == true) retry.output!,
              ].join('\n'),
            );
            return;
          }
          progress.rechecked(
            file,
            name,
            status: status,
            took: Duration(milliseconds: retry.ms),
            flaky: becameFlaky,
            errors: retry.errors,
            failureLog: failureLog,
            occurrence: occurrences[index],
          );
        }

        // Phase 1: retries that can change a test to flaky (test #0 /
        // infraFailure reruns). These run BEFORE Phase 2 so diagnostic
        // alone-rechecks of failing tests cannot dirty the isolate group's
        // coverage counters before diffs are taken.
        final phase1 = <Future<void> Function()>[];
        // Phase 2: diagnostic alone-rechecks of non-first failures (always
        // remain failed, so their coverage is never collected).
        final phase2 = <Future<void> Function()>[];

        for (final MapEntry(key: file, value: failedInFile) in failedByFile.entries) {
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
              () => withRetryWorker(
                file,
                (worker, i) async {
                  progress.busy(worker.id, file, 'recheck in a fresh $unit');
                  try {
                    final before = collectCov ? await worker.coverage(packageName()) : null;
                    if (!await worker.closeEngine() || !worker.isIdle || isCancelled()) {
                      return false;
                    }
                    final retry = await runOneOn(worker, i);
                    if (worker.isKilled || retry.notRun) {
                      worker.isRechecking = false;
                      return false;
                    }
                    notRechecked.remove(i);
                    final workerOk = worker.isIdle;
                    if (workerOk) {
                      await worker.closeEngine();
                      worker.isRechecking = false;
                    }
                    if (!workerOk || !retry.passed || retry.skipped) {
                      reportRecheck(i, retry, status: retry.skipped ? 'skipped on recheck' : 'failed again');
                      return false;
                    }
                    if (before != null && worker.isIdle) {
                      _finishedCoverage.add(coverageDiff(before, await worker.coverage(packageName())));
                    }
                    final shared = results[i]!;
                    final updated = results[i] = TestResult(
                      shared.ms,
                      shared.errors,
                      shared.output,
                      // First test of its file or infra failure: no earlier test
                      // could have caused it, so passing on rerun proves flakiness.
                      isolationDependent: true,
                      ranAlone: shared.ranAlone,
                      infraFailure: shared.infraFailure,
                      setUpAllMs: shared.setUpAllMs,
                      reported: shared.reported,
                      tearsDown: shared.tearsDown,
                      cpuMs: shared.cpuMs,
                      processCpuMs: shared.processCpuMs,
                      worker: shared.worker,
                      at: shared.at,
                      seq: shared.seq,
                    );
                    reportRecheck(
                      i,
                      retry,
                      status: 'flaky',
                      becameFlaky: true,
                      diagnosis: flakyStatement(names, updated, flutter: _sdk.isFlutter),
                    );
                    return true;
                  } finally {
                    progress.stopped(worker.id);
                  }
                },
                flakyEligible,
                allowPhase2Pool: false,
                taintOnFalse: collectCov,
              ),
            );
          }
          if (afterOthers.isNotEmpty) {
            phase2.add(
              () => withRetryWorker(
                file,
                (worker, i) async {
                  progress.busy(worker.id, file, 'recheck alone in a fresh $unit');
                  try {
                    if (!await worker.closeEngine() || !worker.isIdle || isCancelled()) {
                      return false;
                    }
                    final retry = await runOneOn(worker, i);
                    if (worker.isKilled || retry.notRun) {
                      worker.isRechecking = false;
                      return false;
                    }
                    notRechecked.remove(i);
                    final workerOk = worker.isIdle;
                    if (workerOk) {
                      await worker.closeEngine();
                      worker.isRechecking = false;
                    }
                    if (!workerOk || !retry.passed || retry.skipped) {
                      reportRecheck(i, retry, status: retry.skipped ? 'skipped on recheck' : 'failed again');
                      return false;
                    }
                    final shared = results[i]!;
                    final differing = differingSettings(alone: retry.flutterSettings, inOrder: shared.flutterSettings);
                    results[i] = TestResult(
                      shared.ms,
                      shared.errors,
                      shared.output,
                      // Failed after earlier tests of its file: may be an
                      // intra-file leak (which flutter test fails too), so keep
                      // it failed with a diagnostic and do not add its coverage.
                      passedAlone: true,
                      differingSettings: differing,
                      setUpAllMs: shared.setUpAllMs,
                      reported: shared.reported,
                      tearsDown: shared.tearsDown,
                      cpuMs: shared.cpuMs,
                      processCpuMs: shared.processCpuMs,
                      worker: shared.worker,
                      at: shared.at,
                      seq: shared.seq,
                    );
                    reportRecheck(
                      i,
                      retry,
                      status: 'passed alone',
                      passedAlone: true,
                      diagnosis:
                          'It failed after earlier tests of its file, and passed alone in a fresh $unit.\n'
                          'It may depend on state an earlier test of its file left behind, or be flaky itself.',
                      differingSettings: differing,
                    );
                    return false;
                  } finally {
                    progress.stopped(worker.id);
                  }
                },
                afterOthers,
                allowPhase2Pool: true,
                taintOnFalse: false,
              ),
            );
          }
        }

        // A run may have started or finished with fewer workers than
        // requested. Never fan retries back out to the original count.
        final retryLimit = min(_options.workers, max(1, retryWorkers.length));
        if (phase1.isNotEmpty && !isCancelled()) {
          await runLimited(retryLimit, phase1);
        }
        if (phase2.isNotEmpty && !isCancelled()) {
          await runLimited(retryLimit, phase2);
        }
      }
      if (isCancelled()) {
        cancel!.skippedRechecks.addAll(notRechecked);
      } else if (notRechecked.isNotEmpty) {
        // A rerun that crashed, hung, or failed to close its engine stops the
        // retry loop for the rest of that file's failed tests in that phase.
        final count = notRechecked.length;
        progress.message('$count failed ${count == 1 ? 'test' : 'tests'} could not be rechecked');
      }
      final allRetryWorkers = {...retryWorkers, ...phase2Workers};
      final toRetire = [
        for (final worker in allRetryWorkers)
          if (!keepsWorkers || extraRetryWorkers.contains(worker)) worker,
      ];
      if (toRetire.isNotEmpty) {
        await Future.wait([for (final worker in toRetire) _retire(worker)]);
      }
      if (keepsWorkers && isCancelled()) {
        // Those killed in a recheck.
        await _removeGoneWorkers();
      }
    }
    _remember(results);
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
  ///
  /// [forceCompile] also reports code that never ran, which takes a worker
  /// that is not stuck.
  Future<void> _salvageCoverage(Worker worker, {bool forceCompile = false}) async {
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
        report = await worker.coverage(packageName(), forceCompile: forceCompile).timeout(const Duration(seconds: 5));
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

  void _remember(Map<int, TestResult> results) {
    final passedMs = <String, Map<int, int>>{};
    final failedMs = <String, Map<int, int?>>{};
    final ranPositions = <String, Set<int>>{};
    for (final MapEntry(key: index, value: result) in results.entries) {
      final file = declarations[index].file;
      final first = _firstOfFile[file];
      if (first == null) {
        continue;
      }
      final position = index - first;
      (ranPositions[file] ??= {}).add(position);
      // Under per-test isolation every test pays its own setUpAll; under file
      // isolation setUpAll runs once per file and worker.
      final ms = result.ms + (_options.isolatePerTest ? result.setUpAllMs : 0);
      if (result.blockedBy != null) {
        (failedMs[file] ??= {})[position] = null;
        continue;
      }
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
  }

  /// Reloads [delta] into every worker. False when a worker rejected it.
  ///
  /// Workers with fonts of a file that [isAffected] get replaced.
  Future<bool> hotReload(String delta, {required bool Function(String file) isAffected}) async {
    final reports = await Future.wait(_workers.map((w) => w.reload(delta)));
    for (final worker in _workers) {
      worker.hasFontsOfOldCode |= worker.fontSources.any(isAffected);
    }
    return reports.every((ok) => ok);
  }

  /// Updates [graph] from a worker, as they all run the same program.
  Future<void> updateGraph(ImportGraph graph, {required Set<String> changed, required PackageConfig packages}) =>
      _workers.firstWhere((it) => !it.hasExited).updateGraph(graph, changed: changed, packages: packages);

  /// Declares the tests again and returns their names, or null when a file
  /// no longer declares and the workers need to start again to report it.
  Future<List<String>?> redeclare() async {
    final all = await Future.wait(_workers.map((w) => w.redeclare()));
    final declared = {
      for (final it in all)
        for (final declaration in it.tests) declaration.file,
    };
    // Files only workers that are gone had declared, also without a test so far.
    final missing = allFiles.toSet().difference(declared);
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

  /// Workers with fonts of [sources] get replaced.
  void replaceFontsOf(Set<String> sources) {
    for (final worker in _workers) {
      worker.hasFontsOfOldCode |= worker.fontSources.any(sources.contains);
    }
  }

  /// Declares the tests again in new workers and returns their names.
  ///
  /// A [redeclare] keeps the variables of the test files, and with them what
  /// they read before, like `final cases = jsonDecode(...)`.
  Future<List<String>> renew() async {
    final old = [..._workers];
    _workers.clear();
    _shards.clear();
    undeclarable.clear();
    await Future.wait(old.map((w) => w.isReady ? _retire(w) : w.kill()));
    return start();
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

/// Tracks active drives, including pending starts. A slot can only park
/// between batches, after releasing any file it owns.
class WorkerConcurrency {
  WorkerConcurrency(this.scheduler, {required int live}) : _live = live, _peakLive = live;

  final Scheduler scheduler;
  final _parked = <int>{};
  int _live;
  int _peakLive;
  int get peakLive => _peakLive;
  int get live => _live;
  int get active => live - _parked.length;
  bool isParked(int slot) => _parked.contains(slot);

  /// Whether parked workers should exit to free memory instead of staying warm.
  bool retireParked = false;

  void started() {
    _live++;
    _peakLive = max(_peakLive, live);
  }

  /// A dead worker cannot keep a test file pinned. File isolation still
  /// requires a replacement in the same slot to continue an unfinished file.
  bool tryReleaseExitedSlot(int slot) {
    final current = scheduler;
    if (current is TestScheduler) {
      current.releaseExitedSlot(slot);
      return true;
    }
    return current.tryReleaseSlot(slot);
  }

  void finished(int slot) {
    tryReleaseExitedSlot(slot);
    _live--;
    _parked.remove(slot);
    if (!scheduler.isDrained && active < scheduler.workers && _parked.isNotEmpty) {
      scheduler.notifyChanged();
    }
  }

  bool tryPark(int slot) {
    if (active <= scheduler.workers || !scheduler.tryReleaseSlot(slot)) {
      return false;
    }
    return _parked.add(slot);
  }

  bool tryResume(int slot) => active < scheduler.workers && _parked.remove(slot);

  /// Whether a worker that ran [engines] engines should start over: it uses
  /// more than its share of [budgetBytes], or, while its [workerBytes] are not
  /// measured, it ran as many engines as usually fill that share.
  bool shouldRecycleFlutterWorker({
    required int engines,
    required int? totalMemoryBytes,
    int? workerBytes,
    int? baselineBytes,
    int? budgetBytes,
    int? workerCount,
  }) {
    final workers = max(1, max(live, workerCount ?? 0));
    final measured = workerBytes != null && budgetBytes != null;
    final baselineFloor = baselineBytes == null ? 0 : baselineBytes + minRecycleGrowthBytes;
    final floor = max(engines <= 1 ? minBytesBeforeRecycle : measuredWorkerFloor, baselineFloor);
    if (measured && workerBytes > max(floor, budgetBytes ~/ workers)) {
      return true;
    }
    return engines >=
        (measured
            ? maxEnginesBeforeRecycle
            : flutterEnginesBeforeRecycle(totalMemoryBytes: totalMemoryBytes, workers: workers));
  }

  /// Returns how many new processes are needed after reusing parked slots.
  int apply(ScaleDecision decision) {
    if (decision.delta == 0 && !decision.retireParked) {
      return 0;
    }
    retireParked = decision.retireParked;
    if (decision.delta > 0) {
      scheduler.workers = max(scheduler.workers, active + decision.delta);
    } else if (decision.delta < 0) {
      scheduler.workers = active + decision.delta;
    }
    scheduler.notifyChanged();
    return max(0, decision.delta - _parked.length);
  }
}

/// How many workers a pool starts with, applying [affordableWorkers] only for
/// Flutter runs with the memory guard enabled.
int startupWorkerCount({
  required int requestedWorkers,
  required bool isFlutter,
  required bool memoryGuard,
  required int? totalMemoryBytes,
  required int? availableBytes,
  MemoryPressure? pressure,
}) {
  if (!isFlutter || !memoryGuard) {
    return requestedWorkers;
  }
  return affordableWorkers(
    requestedWorkers,
    totalMemoryBytes: totalMemoryBytes,
    availableBytes: availableBytes,
    pressure: pressure,
  );
}

/// Returns the latest sample from [monitor] if it is within [maxAgeMs] of the
/// monitor's current clock, or null when missing or stale.
ResourceSample? freshResourceSample(ResourceMonitor? monitor, {int maxAgeMs = 5000}) {
  if (monitor == null) {
    return null;
  }
  final sample = monitor.samples.lastOrNull;
  if (sample == null || monitor.nowMs - sample.tMs > maxAgeMs) {
    return null;
  }
  return sample;
}

/// Captures a worker's baseline footprint once when none is recorded yet and
/// the worker either just ran its first engine or still sits below
/// [minBytesBeforeRecycle].
int? recordWorkerBaseline({
  required int? currentBaselineBytes,
  required int enginesSpawned,
  required int? workerBytes,
}) {
  if (currentBaselineBytes != null || workerBytes == null) {
    return currentBaselineBytes;
  }
  if (enginesSpawned == 1 || workerBytes <= minBytesBeforeRecycle) {
    return workerBytes;
  }
  return null;
}

/// Measures the worker before its next batch and records its initial footprint.
bool isWorkerOversized(
  Worker worker, {
  required WorkerConcurrency concurrency,
  required bool isFlutter,
  required bool memoryGuard,
  required int? totalMemoryBytes,
  required ResourceSample? sample,
  int? Function(int) readMemory = processMemoryBytes,
}) {
  int? bytes;
  if (isFlutter && worker.enginesSpawned > 0 && memoryGuard) {
    // A fast batch can spawn many engines before the next periodic sample,
    // and the sample includes subprocesses, which a new worker won't free.
    final pid = worker.samplingPid;
    bytes = pid == null ? null : readMemory(pid);
    worker.baselineBytes = recordWorkerBaseline(
      currentBaselineBytes: worker.baselineBytes,
      enginesSpawned: worker.enginesSpawned,
      workerBytes: bytes,
    );
  }
  return shouldRecycleWorker(
    concurrency: concurrency,
    isFlutter: isFlutter,
    memoryGuard: memoryGuard,
    enginesSpawned: worker.enginesSpawned,
    totalMemoryBytes: totalMemoryBytes,
    workerBytes: bytes,
    baselineBytes: worker.baselineBytes,
    sample: sample,
    fallbackAvailableBytes: unusedMemoryBytes,
    fallbackPressure: currentMemoryPressure,
  );
}

/// Whether a worker should be recycled before starting its next isolated unit.
bool shouldRecycleWorker({
  required WorkerConcurrency concurrency,
  required bool isFlutter,
  required bool memoryGuard,
  required int enginesSpawned,
  required int? totalMemoryBytes,
  required int? workerBytes,
  required int? baselineBytes,
  required ResourceSample? sample,
  required int? Function({MemoryPressure? pressure}) fallbackAvailableBytes,
  required MemoryPressure? Function() fallbackPressure,
}) {
  if (!isFlutter || enginesSpawned == 0) {
    return false;
  }
  if (!memoryGuard) {
    return enginesSpawned >= maxEnginesBeforeRecycle;
  }
  final pressure = sample?.memoryPressure ?? fallbackPressure();
  final available = sample?.availableMemoryBytes ?? fallbackAvailableBytes(pressure: pressure);
  return concurrency.shouldRecycleFlutterWorker(
    engines: enginesSpawned,
    totalMemoryBytes: totalMemoryBytes,
    workerBytes: workerBytes,
    baselineBytes: baselineBytes,
    budgetBytes: workerMemoryBudget(
      totalMemoryBytes: totalMemoryBytes,
      workerBytes: sample?.workerOwnRssBytes ?? workerBytes ?? 0,
      availableBytes: available,
      pressure: pressure,
    ),
    workerCount: sample?.workers.length,
  );
}

/// Creates the [AdaptiveWorkerScaler] for a run, or null when neither
/// auto-scaling nor memory-driven retirement applies (`--watch --workers`
/// without Flutter memory guard, or no [resourceMonitor]).
AdaptiveWorkerScaler? createWorkerScaler({
  required ResourceMonitor? resourceMonitor,
  required bool keepsWorkers,
  required bool isFlutter,
  required Options options,
  required int? totalMemoryBytes,
}) {
  final needsMemoryWatch = isFlutter && options.memoryGuard;
  if (resourceMonitor == null || (keepsWorkers && !options.autoScaleWorkers && !needsMemoryWatch)) {
    return null;
  }
  if (keepsWorkers && options.autoScaleWorkers) {
    return AdaptiveWorkerScaler.forWatch(
      processors: resourceMonitor.cpuCapacity,
      baseWorkers: options.workers,
      totalMemoryBytes: totalMemoryBytes,
      isFlutter: isFlutter,
      memoryGuard: options.memoryGuard,
    );
  }
  return AdaptiveWorkerScaler(
    processors: resourceMonitor.cpuCapacity,
    baseWorkers: options.workers,
    // --workers is a ceiling, only a lack of memory lowers it.
    maxWorkers: options.autoScaleWorkers ? null : options.workers,
    totalMemoryBytes: totalMemoryBytes,
    isFlutter: isFlutter,
    memoryGuard: options.memoryGuard,
  );
}
