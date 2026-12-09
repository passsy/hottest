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
import 'package:hottest/src/run/pools.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/run_limited.dart';
import 'package:hottest/src/run/shared_set_ups.dart';
import 'package:hottest/src/run/timeouts.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/static_state.dart';
import 'package:hottest/src/test_report.dart';
import 'package:vm_service/vm_service.dart' as vm;

class WorkerPool {
  WorkerPool(
    this._sdk,
    this._dill,
    this._options,
    this._history,
    this._freeSlots, {
    required this.files,
    required int firstId,
    this.findsBindings = false,
    this.bindingFree = false,
    this.allFiles = const [],
  }) : _nextId = firstId,
       _id = PoolId(firstId);

  /// Every test file of the program, relative to `test/`, in the order the
  /// entry declares them.
  final List<String> allFiles;

  /// Files that install a test binding no other file shares, which run in a
  /// fresh worker each, see [History.ownWorker].
  final Set<String> ownWorker = {};

  /// The tests of the own worker files, declared once in a worker of their
  /// own.
  final List<Declaration> _ownWorkerTests = [];

  void addOwnWorker(String file, List<Declaration> tests) {
    ownWorker.add(file);
    _ownWorkerTests.addAll(tests);
    declarations = [...declarations, ...tests];
    _indexFiles();
  }

  /// The files each worker declared when it started, by its slot. A worker
  /// declares any other file when it gets its first test of it.
  final List<Set<String>> _shards = [];

  /// Whether this pool's first worker installs the default test binding
  /// before it declares the files, so the files that want another binding
  /// fail to install theirs and go to another pool.
  final bool findsBindings;

  /// Whether this pool's workers start without a test binding and run the
  /// files that install none, see `Pools._runsWithoutBinding`. A worker
  /// that got a binding from a file or a test runs the rest of that file,
  /// as the file's later tests see it in `flutter test` too, then goes to
  /// the pool of that binding, see [FreeSlots.donate].
  final bool bindingFree;

  /// The type of the binding of the pool's workers, from its first one.
  String? binding;

  /// The declared files of this pool that declare no `testWidgets`, see
  /// [Declared.widgetFree].
  final Set<String> widgetFree = {};

  /// Slots other pools no longer need, which this one takes while it has
  /// tests left.
  final FreeSlots _freeSlots;

  final PoolId _id;

  final Sdk _sdk;
  final File _dill;
  final Options _options;
  final History _history;
  final List<Worker> _workers = [];
  int _nextId;

  /// The test files, relative to `test/`, this pool's workers declare. All
  /// files the other pools don't take when null.
  Set<String>? files;

  int get workerCount => _workers.length;

  /// The tests of the program, in declaration order.
  List<Declaration> declarations = const [];

  /// The tests by name with where they are declared, see [_locate].
  Future<Map<String, Declaration>>? _located;

  /// [declarations] with where each test is declared, when a file report
  /// asked for it. The tests of own worker files join after the pool
  /// located its tests, they stay as they are.
  Future<List<Declaration>> get locatedDeclarations async {
    final located = await _located?.catchError((Object _) => <String, Declaration>{});
    if (located == null) {
      return declarations;
    }
    return [for (final declaration in declarations) located[declaration.name] ?? declaration];
  }

  /// Starts the workers and returns the files they left out for their
  /// binding.
  ///
  /// The first pool starts a worker per slot, each declares a share of the
  /// files, as declaring runs every file's main and flutter_test_config,
  /// which can take a while, like Flutter's own that asks Skia Gold. The
  /// pools after it start one worker that declares their files.
  Future<List<String>> start() async {
    if (files == null && allFiles.length > 1) {
      return _startSharded();
    }
    var worker = await Worker.start(WorkerId(_nextId++), _sdk, _dill, _options, files, defaultBinding: findsBindings);
    final declared = await worker.ready;
    declarations = declared.tests;
    _recordBindings([declared]);
    if (declarations.isEmpty) {
      await worker.exit();
      return declared.otherBinding;
    }
    if (declared.otherBinding.isNotEmpty) {
      // Declaring a file runs its main and config, also of the files it
      // left out, which may set up their binding on this one. The pool's
      // workers declare only its own files from now on.
      final own = files = {for (final declaration in declarations) splitTestName(declaration.name).$1};
      await worker.exit();
      worker = await _spawn(shard: own);
      await worker.ready;
    }
    _workers.add(worker);
    _shards.add(files ?? allFiles.toSet());
    _indexFiles();
    if (_options.fileReporters.isNotEmpty) {
      _located = _locate();
    }
    return declared.otherBinding;
  }

  Future<List<String>> _startSharded() async {
    final shards = _shard(allFiles, min(_options.workers, allFiles.length));
    var workers = await Future.wait([
      for (final shard in shards)
        Worker.start(WorkerId(_nextId++), _sdk, _dill, _options, shard, defaultBinding: findsBindings),
    ]);
    final declared = await Future.wait(workers.map((it) => it.ready));
    final otherBinding = {for (final it in declared) ...it.otherBinding};
    declarations = _merge(declared);
    _recordBindings(declared);
    if (declarations.isEmpty) {
      await Future.wait(workers.map((it) => it.exit()));
      return otherBinding.toList();
    }
    if (otherBinding.isNotEmpty) {
      // Declaring a file runs its main and config, also of the files it
      // left out, which may set up their binding on this one. The pool's
      // workers declare only its own files from now on.
      files = {for (final declaration in declarations) splitTestName(declaration.name).$1};
      workers = await Future.wait([
        for (var i = 0; i < workers.length; i++)
          if (declared[i].otherBinding.isEmpty)
            Future.value(workers[i])
          else
            workers[i].exit().then((_) => _spawn(shard: shards[i].difference(otherBinding))),
      ]);
      await Future.wait(workers.map((it) => it.ready));
      for (var i = 0; i < shards.length; i++) {
        shards[i] = shards[i].difference(otherBinding);
      }
    }
    _workers.addAll(workers);
    _shards.addAll(shards);
    _indexFiles();
    if (_options.fileReporters.isNotEmpty) {
      _located = _locate();
    }
    return otherBinding.toList();
  }

  /// The binding of the pool's workers and the files of [declared] without
  /// a `testWidgets`.
  void _recordBindings(List<Declared> declared) {
    binding = declared.first.binding;
    final tested = {for (final declaration in declarations) splitTestName(declaration.name).$1};
    widgetFree.addAll([
      for (final it in declared)
        for (final file in it.widgetFree)
          if (tested.contains(file)) file,
    ]);
  }

  /// Starts a worker that declares no file yet, for a pool without a test
  /// binding, before [moveTo] tells its files.
  Future<void> startEmpty() async {
    final worker = await _spawn();
    _workers.add(worker);
    _shards.add(const {});
    await worker.ready;
  }

  /// Moves [moving] of this pool's files with their tests to [other], which
  /// already started its workers. Their tests in this pool's workers, which
  /// declared them already, never run. False when none of them is here.
  bool moveTo(WorkerPool other, Set<String> moving) {
    bool isMoving(Declaration declaration) => moving.contains(splitTestName(declaration.name).$1);
    final moved = declarations.where(isMoving).toList();
    if (moved.isEmpty) {
      return false;
    }
    declarations = [
      for (final declaration in declarations)
        if (!isMoving(declaration)) declaration,
    ];
    files = {for (final declaration in declarations) splitTestName(declaration.name).$1};
    _indexFiles();
    other
      ..files = {for (final declaration in moved) splitTestName(declaration.name).$1}
      ..declarations = moved
      .._indexFiles();
    // This pool locates them already.
    other._located = _located;
    return true;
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
    final own = files;
    for (final it in declared) {
      final ofWorker = <String, List<Declaration>>{};
      for (final declaration in it.tests) {
        final file = splitTestName(declaration.name).$1;
        // Workers that started with every file still declare those another
        // pool took over, see [moveTo].
        if (own == null || own.contains(file)) {
          (ofWorker[file] ??= []).add(declaration);
        }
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

  /// Only a worker that [locate]s reports where its tests are declared,
  /// which takes most of its start.
  /// A worker starts with [shard] declared, by default with none, and
  /// declares a file when it gets its first test of it.
  ///
  /// Every worker of the pool with the default binding installs it first,
  /// like the ones that found out which files need another one. Otherwise
  /// the first file a worker declares could leave another binding behind.
  Future<Worker> _spawn({bool locate = false, Set<String> shard = const {}}) {
    return Worker.start(
      WorkerId(_nextId++),
      _sdk,
      _dill,
      _options,
      shard,
      locate: locate,
      defaultBinding: findsBindings,
    );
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
      final running = worker.runBatch([index], addresses: [_address(index)]).single;
      return untilHung(
        running,
        declarations[index].timeoutMs,
        (limit) => TestResult(limit.inMilliseconds, [hungMessage(limit)], worker.log),
        maxLimit: rerunLimit(_history.timings[names[index]]),
      );
    }

    return (worker: worker, run: run);
  }

  Future<Map<int, TestResult>> runAll(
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
    // If any worker's flutter_tester lacked Spawn and fell back to shared mode,
    // use shared-mode semantics for the pool.
    final fellBackToShared = _options.isolation == Isolation.file && _workers.any((w) => w.spawnFallback);
    final isolation = fellBackToShared ? Isolation.shared : _options.isolation;
    if (fellBackToShared) {
      stderr.writeln('Notice: flutter_tester has no Spawn symbol, falling back to shared isolates.');
    }
    // By default (Isolation.file) and with --isolate-tests, every file starts
    // with fresh statics and binding; only a file the worker could not declare
    // needs a worker of its own.
    final ownWorkerFiles = {
      for (final file in {if (isolation == Isolation.shared) ..._history.ownWorker, ...ownWorker})
        if (byFile.containsKey(file)) file,
    };
    // The fresh worker each slot runs an own worker file in, see
    // ownWorkerFiles.
    final ownWorkers = <int, _OwnWorker>{};
    Future<void> closeOwnWorker(int slot) async {
      final own = ownWorkers.remove(slot);
      if (own != null) {
        await _retire(own.worker);
      }
    }

    Future<Worker> ownWorkerFor(int slot, String file) async {
      final own = ownWorkers[slot];
      if (own != null && own.file == file && !own.worker.hasExited) {
        return own.worker;
      }
      await closeOwnWorker(slot);
      // Without the default binding, like flutter test runs the file.
      final worker = await Worker.start(WorkerId(_nextId++), _sdk, _dill, _options, {file});
      ownWorkers[slot] = _OwnWorker(file, worker);
      await worker.ready;
      return worker;
    }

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
        ...ownWorkerFiles,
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
    // Workers that went to a pool of their binding with their slot, see
    // leaveForBinding. They no longer run tests here, so a slot this pool
    // gets back needs a worker of its own again.
    var left = 0;
    int live() => spawned - left;
    void rampUp() {
      if (live() >= slots || scheduler.isDrained) {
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

    // A slot another pool gave up, while tests are left to share.
    void takeFreeSlot() {
      // A new worker starts and warms up for a second or two, worth it
      // only for a few seconds of tests.
      bool worthAnotherWorker() => scheduler.remainingMs ~/ (slots + 1) > 3000;
      while (!scheduler.isDrained && live() >= slots && worthAnotherWorker() && _freeSlots.take()) {
        slots++;
        scheduler.workers = slots;
        rampUp();
      }
    }

    // Watch mode and the static state check keep their workers.
    final keepsWorkers = _options.watch || _options.checkStaticState;

    // A warm worker of a pool without a binding that got this pool's one,
    // with its slot, see [FreeSlots.donate].
    bool takeWorker(Worker worker) {
      if (keepsWorkers || worker.binding != binding || !worker.isIdle || scheduler.isDrained) {
        return false;
      }
      slots++;
      spawned++;
      scheduler.workers = slots;
      _workers.add(worker);
      _shards.add(const {});
      drives.add(drive(_workers.length - 1));
      return true;
    }

    // The slots whose worker went to another pool, which took the slot too.
    final donatedSlots = <int>{};
    var endedDrives = 0;

    // The worker of [slot] in this pool without a binding got one while it
    // ran a test of [file], or declared it. It finishes the file, which
    // sees the binding from then on as in flutter test, then takes no other
    // file. Returns whether it left the slot. The file gets a fresh worker
    // of its own in the next run, or one with the default binding when it
    // installed one while it declared.
    Future<bool> leaveForBinding(int slot, Worker worker, String file) async {
      if (worker.bindingWhileDeclaring) {
        _history.markDeclaresBinding(file);
      } else {
        _history.markOwnWorker(file);
      }
      scheduler.keepTogether(file);
      if (scheduler.claimedBy(slot) == file) {
        return false;
      }
      // Its tests that are left need a worker without a binding. The last
      // one stays, and so does one that no pool of its binding takes, as
      // when that pool is done: a fresh worker without a binding takes its
      // place, and the slot keeps running this pool's tests.
      final isLast = spawned - endedDrives == 1 && !scheduler.isDrained;
      if (keepsWorkers || isLast || !_freeSlots.donate(worker)) {
        await _retire(worker);
        final replacement = _workers[slot] = await _spawn();
        await replacement.ready;
        return false;
      }
      scheduler.leave(slot);
      slots--;
      left++;
      scheduler.workers = max(1, slots);
      donatedSlots.add(slot);
      return true;
    }

    _freeSlots
      ..addListener(takeFreeSlot)
      ..addTaker(takeWorker);
    // Warm workers kept alive after their drive ends so file isolation can
    // run failure checks in 2ms engines/isolates instead of booting fresh
    // processes.
    final retryWorkers = <Worker>[];
    // Slots whose worker stayed alive in retryWorkers; released once retired
    // so another pool cannot oversubscribe --workers.
    var heldRetrySlots = 0;
    // Last test index run on each slot's main worker, to attach a tearDownAll
    // timeout failure if CLOSE_ENGINE hangs at the end of a drive.
    final lastIndexOnSlot = <int, int>{};
    drive = (int slot) async {
      var keptSlot = false;
      try {
        await driveSlot(slot);
        if (!donatedSlots.contains(slot) && _workers[slot].isIdle) {
          if (isolation == Isolation.file) {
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
            } else {
              final hasFailure = results.values.any((r) => !r.passed && !r.skipped);
              if (!keepsWorkers && !hasFailure) {
                await _retire(_workers[slot]);
              } else if (_workers[slot].isIdle) {
                // Snapshot Run-1 coverage before any retry runs on this worker, so
                // diagnostic alone-rechecks of failing tests never pollute lcov.
                await _collectCoverage(_workers[slot]);
                retryWorkers.add(_workers[slot]);
                if (!keepsWorkers) {
                  keptSlot = true;
                  heldRetrySlots++;
                }
              }
            }
          } else if (!keepsWorkers) {
            // Out of work: another pool may start a worker in its slot, this
            // one would only hold memory.
            await _retire(_workers[slot]);
          }
        }
      } finally {
        endedDrives++;
        if (!donatedSlots.contains(slot) && !keptSlot) {
          _freeSlots.release();
        }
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
        final isOwn = ownWorkerFiles.contains(splitTestName(names[batch.first]).$1);
        final Worker worker;
        if (isOwn) {
          try {
            worker = await ownWorkerFor(slot, splitTestName(names[batch.first]).$1);
          } on Object catch (error, stack) {
            for (final index in batch) {
              results[index] = TestResult(
                0,
                ['its own worker did not start: $error\n$stack'],
                null,
                infraFailure: true,
              );
              scheduler.finished(index, ms: 0);
            }
            await closeOwnWorker(slot);
            continue;
          }
        } else {
          await closeOwnWorker(slot);
          worker = _workers[slot];
        }
        if (rampUps > 0) {
          rampUps--;
          rampUp();
        }
        final pending = worker.runBatch(batch, addresses: batch.map(_address).toList());
        var hung = false;
        for (var i = 0; i < batch.length; i++) {
          final index = batch[i];
          final (file, name) = splitTestName(names[index]);
          progress.started(worker.id, file, name);
          final roundTrip = Stopwatch()..start();
          final result = await untilHung(pending[i], declarations[index].timeoutMs, (limit) {
            hung = true;
            return TestResult(limit.inMilliseconds, [hungMessage(limit)], worker.log, infraFailure: true);
          }, maxLimit: isOwn ? null : sharedLimit(_history.timings[names[index]]));
          results[index] = result;
          if (!isOwn) {
            lastIndexOnSlot[slot] = index;
          }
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
        if (isOwn) {
          if (hung || worker.hasExited) {
            await closeOwnWorker(slot);
          }
          continue;
        }
        final gotBinding = bindingFree && worker.binding != null && !hung && !worker.hasExited;
        if (gotBinding) {
          if (await leaveForBinding(slot, worker, splitTestName(names[batch.first]).$1)) {
            return;
          }
          continue;
        }
        if (hung || worker.hasExited) {
          // Hung or crashed: replace the worker. The test already failed.
          // An idle one exits, so its tearDownAll cleans up.
          await (worker.isIdle ? worker.exit() : Future.sync(worker.kill));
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
    _freeSlots
      ..removeListener(takeFreeSlot)
      ..removeTaker(takeWorker);
    await Future.wait([
      for (final slot in [...ownWorkers.keys]) closeOwnWorker(slot),
    ]);

    // A test that installs a binding of its own while it runs fails on the
    // one the worker has, the same way every time. Like flutter test, its
    // file runs again in a fresh worker without one, which counts, and in
    // a worker of its own from now on.
    bool isBindingClash(TestResult result) {
      return result.errors.any(
        (it) => it.contains('Binding is already initialized') || it.contains("'_debugInitializedType == null'"),
      );
    }

    final clashing = isolation == Isolation.shared
        ? {
            for (final MapEntry(key: index, value: result) in results.entries)
              if (!result.passed && isBindingClash(result)) splitTestName(names[index]).$1,
          }.difference(ownWorkerFiles)
        : const <String>{};
    await runLimited(_options.workers, [
      for (final file in clashing)
        () async {
          final (worker: fresh, :run) = await _spawnFor(file, names);
          progress.busy(fresh.id, file, 'rerun in a worker of its own, for its test binding');
          try {
            for (final index in [...byFile[file]!]..sort()) {
              if (!fresh.isIdle) {
                break;
              }
              results[index] = await run(index);
            }
          } finally {
            progress.stopped(fresh.id);
            await _retire(fresh);
          }
          _history.markOwnWorker(file);
        },
    ]);
    if (_options.watch) {
      // Reloads and reruns go to every worker.
      await Future.wait(_workers.map((w) => w.ready));
    }

    // Workers share an isolate across files, and idle workers take tests
    // from the end of long files.
    //
    // With --isolate-tests: every test already ran alone in its own fresh
    // engine or isolate, so failures are final with no replay.
    //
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
    if (isolation == Isolation.file) {
      final unit = _sdk.isFlutter ? 'engine' : 'isolate';
      final failed = [
        for (final e in results.entries)
          if (!e.value.passed && !e.value.skipped && !clashing.contains(splitTestName(names[e.key]).$1)) e.key,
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
          final needsOwn = ownWorkerFiles.contains(file) || clashing.contains(file);
          if (needsOwn) {
            final (worker: fresh, run: _) = await _spawnFor(file, names);
            try {
              await action(fresh);
            } finally {
              await (fresh.isIdle ? fresh.exit() : Future.sync(fresh.kill));
            }
            return;
          }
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
              worker.kill();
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
          final running = worker.runBatch([index], addresses: [_address(index)]).single;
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
      for (var i = 0; i < heldRetrySlots; i++) {
        _freeSlots.release();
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
              _history.markOwnWorker(file);
            }
          }
          progress.stopped(fresh.id);
          if (stillFailing.length < failedInFile.length) {
            await _retire(fresh);
          } else {
            await (fresh.isIdle ? fresh.exit() : Future.sync(fresh.kill));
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
      worker.kill();
      return;
    }
    if (_options.isolatePerFile) {
      // Run any open file engine's tearDownAll before snapshotting coverage so
      // lines executed in tearDownAll are not missed.
      await worker.closeEngine();
    }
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

  /// Declares the tests again and returns the files left out for their
  /// binding.
  Future<List<String>> redeclare() async {
    final all = await Future.wait(_workers.map((w) => w.redeclare()));
    final known = {for (final declaration in declarations) splitTestName(declaration.name).$1}.difference(ownWorker);
    final declared = {
      for (final it in all)
        for (final declaration in it.tests) splitTestName(declaration.name).$1,
    };
    // Files only workers that are gone had declared.
    final missing = known.difference(declared);
    if (missing.isNotEmpty) {
      all.add(await _workers.first.declare(missing));
    }
    declarations = [..._merge(all), ..._ownWorkerTests];
    _indexFiles();
    return {for (final it in all) ...it.otherBinding}.difference(ownWorker).toList();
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
  Future<void> exit() => Future.wait(_workers.map((w) => w.isReady ? w.exit() : Future.sync(w.kill)));
}

/// A fresh worker that runs the tests of one [file], which needs a worker
/// of its own, see [History.ownWorker].
class _OwnWorker {
  const _OwnWorker(this.file, this.worker);

  final String file;
  final Worker worker;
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
