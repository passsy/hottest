import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/run/history.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/run_limited.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:vm_service/vm_service.dart' as vm;

/// Worker slots a pool of one binding is done with, for the pools of other
/// bindings that still have tests.
class FreeSlots {
  int _free = 0;
  final List<void Function()> _listeners = [];

  void addListener(void Function() listener) => _listeners.add(listener);

  void removeListener(void Function() listener) => _listeners.remove(listener);

  void release() {
    _free++;
    for (final listener in List.of(_listeners)) {
      listener();
    }
  }

  bool take() {
    if (_free == 0) {
      return false;
    }
    _free--;
    return true;
  }

  final List<bool Function(Worker worker)> _takers = [];

  void addTaker(bool Function(Worker worker) taker) => _takers.add(taker);

  void removeTaker(bool Function(Worker worker) taker) => _takers.remove(taker);

  /// Hands [worker] with its slot to a pool of its binding that still has
  /// tests, so a worker of a pool without a binding that got one while it ran
  /// a test keeps running tests, with the files of that binding. False when
  /// no pool takes it.
  bool donate(Worker worker) => List.of(_takers).any((take) => take(worker));
}

/// One [WorkerPool] per test binding, as tests of different bindings can't
/// share an isolate and Flutter only runs a binding on the root isolate.
///
/// Test indices count through the pools in order.
class Pools {
  Pools(this._sdk, this._dill, this._options, List<String> testFiles)
    : _testFiles = [for (final file in testFiles) file.substring('test/'.length)];

  final Sdk _sdk;

  /// The test files, relative to `test/`, in the order the entry declares
  /// them.
  final List<String> _testFiles;
  final File _dill;
  final Options _options;
  final History _history = History();
  final List<WorkerPool> _pools = [];
  final FreeSlots _freeSlots = FreeSlots();

  /// The test files, like `test/a_test.dart`, whose main threw also alone in
  /// a fresh worker, with the error. Like `flutter test`, each counts as a
  /// failed test.
  final Map<String, String> undeclarable = {};

  /// The tests of all pools, in declaration order per pool.
  List<Declaration> get declarations => [for (final pool in _pools) ...pool.declarations];

  Future<List<Declaration>> get locatedDeclarations async => [
    for (final pool in _pools) ...await pool.locatedDeclarations,
  ];

  List<String> get _names => [for (final it in declarations) it.name];

  /// The workers that ran tests, fewer than --workers when the ramp up was
  /// faster than the suite.
  /// The workers that ran tests at the same time, at most --workers. More
  /// worker processes start over a run, as a pool that runs out of tests
  /// hands its slot to another one.
  int get workersUsed {
    final started = _pools.fold(0, (sum, it) => sum + it.workerCount);
    return min(_options.workers, started);
  }

  /// Starts a worker that declares all files. The files it leaves out for
  /// their binding go to a next pool, until every file has one. Then the
  /// workers are split by the number of tests.
  Future<List<String>> start() async {
    // The files that wanted another binding last time stay out of the
    // shards, so no shard worker starts again without them and declares its
    // files a second time.
    final knownOther = _history.otherBinding;
    final first = WorkerPool(
      _sdk,
      _dill,
      _options,
      _history,
      _freeSlots,
      files: null,
      firstId: 0,
      findsBindings: _sdk.isFlutter,
      allFiles: [
        for (final file in _testFiles)
          if (!knownOther.contains(file)) file,
      ],
    );
    // Its worker starts while the first pool declares, it declares its
    // files when it gets their tests.
    final bindingFree = _runsWithoutBinding ? _bindingFreePool() : null;
    final startingBindingFree = bindingFree?.startEmpty();
    // Awaited below, after the first pool. Failing before that is no
    // unhandled error, which would end the run without cleaning up.
    startingBindingFree?.ignore();
    final otherBinding = {
      ...await first.start(),
      for (final file in _testFiles)
        if (knownOther.contains(file)) file,
    };
    _history.markOtherBinding(otherBinding);
    if (bindingFree != null) {
      await startingBindingFree;
      final candidates = _bindingFreeFiles(first);
      final viaConfig = await _filesOfBindingConfigs(candidates);
      final moved = first.moveTo(bindingFree, candidates.difference(viaConfig));
      if (first.declarations.isEmpty) {
        await first.exit();
      }
      if (!moved) {
        await bindingFree.exit();
      }
    }
    _pools.addAll([first, ?bindingFree].where((it) => it.declarations.isNotEmpty));
    if (otherBinding.isNotEmpty) {
      await _groupByBinding(otherBinding, host: _pools.firstOrNull);
    }
    // By the time the tests took last time, as tests of one binding can take
    // far longer than those of another. Tests without a time count as the
    // average one.
    final known = [for (final declaration in declarations) ?_history.timings[declaration.name]];
    final averageMs = known.isEmpty ? 1 : max(1, known.fold(0, (sum, ms) => sum + ms) ~/ known.length);
    int weight(WorkerPool pool) {
      var sum = 0;
      for (final declaration in pool.declarations) {
        sum += _history.timings[declaration.name] ?? averageMs;
      }
      return sum;
    }

    final counts = shareWorkers(_options.workers, [for (final pool in _pools) weight(pool)]);
    await Future.wait([for (final (i, pool) in _pools.indexed) pool.grow(counts[i])]);
    return _names;
  }

  /// Says how the tests split across the pools of workers, when there are
  /// several. After [start], once nothing else is drawn on the line.
  void reportBindings() {
    if (_pools.length <= 1) {
      return;
    }
    String describe(WorkerPool pool) {
      return '${pool.declarations.length} tests in ${pool.workerCount} workers${pool.bindingFree ? ' without one' : ''}';
    }

    stdout.writeln('${_pools.length} test bindings: ${_pools.map(describe).join(', ')}');
  }

  /// Whether files that declare no `testWidgets` run in workers without a
  /// test binding, like in `flutter test`, where a file only sees a binding
  /// when it installs one. In a worker with the default binding a
  /// `ChangeNotifier` reports errors through the binding, for example, and a
  /// test that expects it to throw passes there but fails in `flutter test`.
  ///
  /// Only when the workers know the type of their binding, which only
  /// asserts record, see [_bindingFreeFiles]. Isolated files run without a
  /// binding anyway.
  bool get _runsWithoutBinding => _sdk.isFlutter;

  WorkerPool _bindingFreePool() {
    return WorkerPool(
      _sdk,
      _dill,
      _options,
      _history,
      _freeSlots,
      files: const {},
      firstId: 500000,
      bindingFree: true,
      allFiles: _testFiles,
    );
  }

  /// The files of [first], which declared them on the default binding,
  /// that run without one: no `testWidgets` declares a test of theirs, and
  /// they did not install a binding while they declared in an earlier run.
  ///
  /// None when [first] does not know its binding: then no worker can tell
  /// that a file or a test installed one, and these files share the workers
  /// with the default binding, as before.
  Set<String> _bindingFreeFiles(WorkerPool first) {
    if (first.binding == null) {
      return const {};
    }
    return {...first.widgetFree}.difference(_history.declaresBinding);
  }

  /// Of [files], the ones whose `flutter_test_config.dart` installs a test
  /// binding before their tests declare, like lotti's does for all its files:
  /// they get a binding while they declare, like with the default one, and
  /// in a worker without one each would cost a fresh worker.
  ///
  /// A first run knows none of them. It declares up to two files of each
  /// config alone in a fresh worker without a binding, and when both get
  /// one, the config installs it. What it found is kept by the content of
  /// the config, so the next runs don't ask again.
  Future<Set<String>> _filesOfBindingConfigs(Set<String> files) async {
    final byConfig = <String, List<String>>{};
    for (final file in files) {
      final config = configOf('test/$file');
      if (config != null) {
        (byConfig[config] ??= []).add(file);
      }
    }
    if (byConfig.isEmpty) {
      return const {};
    }
    final cacheFile = File('$outDir/binding_configs.json');
    Map<String, Object?> cache;
    try {
      cache = (jsonDecode(cacheFile.readAsStringSync()) as Map).cast<String, Object?>();
    } on Object {
      cache = {};
    }
    String hashOf(String config) => File(config).readAsStringSync().hashCode.toRadixString(16);
    final installs = <String>{};
    await runLimited(_options.workers, [
      for (final MapEntry(key: config, value: configFiles) in byConfig.entries)
        () async {
          final hash = hashOf(config);
          final known = cache[config];
          if (known is Map && known['hash'] == hash) {
            if (known['installs'] == true) {
              installs.add(config);
            }
            return;
          }
          var probed = 0;
          var withBinding = 0;
          for (final file in configFiles.take(2)) {
            final worker = await Worker.start(WorkerId(_nextGroupId++), _sdk, _dill, _options, {file});
            try {
              final declared = await worker.ready;
              probed++;
              if (declared.binding != null) {
                withBinding++;
                _history.markDeclaresBinding(file);
              }
            } on Object {
              // A file that does not declare tells nothing about its config.
            } finally {
              await worker.exit();
            }
          }
          final doesInstall = probed > 0 && withBinding == probed;
          if (doesInstall) {
            installs.add(config);
          }
          cache[config] = {'hash': hash, 'installs': doesInstall};
        },
    ]);
    try {
      cacheFile.writeAsStringSync(jsonEncode(cache));
    } on FileSystemException {
      // Asks again next time.
    }
    return {for (final config in installs) ...byConfig[config]!};
  }

  /// Declares each of [files], which want another binding than the default
  /// one, alone in a fresh worker, which tells its binding. Files of one
  /// binding share a pool. A file whose binding no other file shares runs
  /// in a fresh worker of its own in [host], when there is one, as a pool
  /// per file would hold a worker each.
  Future<void> _groupByBinding(Set<String> files, {required WorkerPool? host}) async {
    final alone = <String, Declared>{};
    await runLimited(_options.workers, [
      for (final file in files)
        () async {
          final worker = await Worker.start(WorkerId(_nextGroupId++), _sdk, _dill, _options, {file});
          try {
            alone[file] = await worker.ready;
          } finally {
            await worker.exit();
          }
        },
    ]);
    final byBinding = <String, Set<String>>{};
    for (final MapEntry(key: file, value: declared) in alone.entries) {
      final error = declared.undeclarable[file];
      if (error != null) {
        undeclarable['test/$file'] = error;
        continue;
      }
      if (declared.tests.isEmpty) {
        continue;
      }
      // Without a binding after declaring, it installs one while it runs.
      (byBinding[declared.binding ?? 'own $file'] ??= {}).add(file);
    }
    // A pool holds at least one worker for the whole run, worth it for a
    // group with at least a worker's share of the tests. The files of a
    // smaller group run in fresh workers in the host's slots.
    final known = [for (final it in alone.values) ...it.tests];
    final hostTests = host?.declarations.length ?? 0;
    final perWorker = (hostTests + known.length) / _options.workers;
    var nextId = 1000;
    final groups = Queue.of(byBinding.values);
    while (groups.isNotEmpty) {
      final group = groups.removeFirst();
      final tests = group.fold(0, (sum, file) => sum + alone[file]!.tests.length);
      final isSmall = group.length == 1 || tests < perWorker;
      if (isSmall && host != null) {
        for (final file in group) {
          host.addOwnWorker(file, alone[file]!.tests);
        }
        continue;
      }
      if (group.length == 1 && host != null) {
        host.addOwnWorker(group.single, alone[group.single]!.tests);
        continue;
      }
      final pool = WorkerPool(
        _sdk,
        _dill,
        _options,
        _history,
        _freeSlots,
        files: group,
        firstId: nextId,
        allFiles: _testFiles,
      );
      nextId += 1000;
      // A binding of the same type can still refuse another file, like one
      // that checks that no other binding came first. Those run alone.
      final left = await pool.start();
      if (pool.declarations.isNotEmpty) {
        _pools.add(pool);
      }
      groups.addAll([
        for (final file in left) {file},
      ]);
    }
  }

  int _nextGroupId = 100000;

  Future<Map<int, TestResult>> runAll(List<String> names, String? filter) async {
    final seed = _options.seed;
    if (seed != null) {
      stdout.writeln('Shuffling test order with --test-randomize-ordering-seed=$seed');
    }
    final results = <int, TestResult>{};
    var offset = 0;
    final runs = <Future<void>>[];
    final slots = _pools.fold(0, (sum, it) => sum + it.slots);
    final progress = createProgress(workers: slots);
    // A pool takes the slots of the others when they are done, so one slot
    // in all is one worker at a time. With --isolate-tests every test sets
    // up main() in an engine of its own anyway.
    final splits = slots > 1 && !_options.isolatePerTest;
    // Reports that would break the live view wait until it ends.
    final reports = <void Function()>[];
    for (final pool in _pools) {
      final start = offset;
      final count = pool.declarations.length;
      runs.add(
        pool.runAll(names.sublist(start, start + count), filter, progress, reports, splitsFiles: splits).then((local) {
          results.addAll({for (final e in local.entries) start + e.key: e.value});
        }),
      );
      offset += count;
    }
    try {
      await Future.wait(runs);
    } finally {
      progress.done();
    }
    for (final report in reports) {
      report();
    }
    _history.save();
    return results;
  }

  /// Reloads [delta] into every worker. False when a worker rejected it.
  Future<bool> hotReload(String delta) async {
    final reports = await Future.wait(_pools.map((it) => it.hotReload(delta)));
    return reports.every((ok) => ok);
  }

  /// The names after the reload, or null when a file changed its binding
  /// and needs another pool.
  Future<List<String>?> redeclare() async {
    final otherBindings = await Future.wait(_pools.map((it) => it.redeclare()));
    for (var i = 0; i < _pools.length; i++) {
      // A pool that declares every file leaves out exactly what the next
      // pool declares. One that declares only its own files, as a pool does
      // once it found another binding, leaves out none.
      final declaresAll = _pools[i].files == null;
      final expected = declaresAll && i + 1 < _pools.length ? _pools[i + 1].files! : const <String>{};
      final leftOut = otherBindings[i].toSet();
      if (leftOut.length != expected.length || !expected.containsAll(leftOut)) {
        return null;
      }
    }
    return _names;
  }

  Future<List<vm.SourceReport>> coverage(String package) async {
    return [for (final reports in await Future.wait(_pools.map((it) => it.coverage(package)))) ...reports];
  }

  Future<void> exit() => Future.wait(_pools.map((it) => it.exit()));
}

/// Whether the tests of a file may run in more than one worker, known before
/// the pools start: with more than one slot. A Flutter project gets a pool
/// without a binding next to the one with it, a slot each, see
/// [Pools.start]. With --isolate-tests every test sets up `main()` in an
/// engine of its own, split or not.
bool mayShareFiles(Options options, Sdk sdk) => !options.isolatePerTest && (options.workers > 1 || sdk.isFlutter);

/// Warm workers that pull tests from a shared queue.
