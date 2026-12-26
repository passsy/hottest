import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/compile/kernel_cache.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/build_hooks.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/project/test_assets.dart';
import 'package:hottest/src/project/test_files.dart';
import 'package:hottest/src/reads.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/report/failure_logs.dart';
import 'package:hottest/src/report/timeline.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/import_graph.dart';
import 'package:hottest/src/run/project_analysis.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/saved_results.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

/// Keeps compiler and workers alive and hot reloads source changes.
///
/// Watches every package the tests compile from: this project, path
/// dependencies, the pub cache and the Flutter SDK. A changed lockfile or
/// package config restarts compiler and workers.
Future<void> runWatch(Options options) async {
  // Paused between sessions, so what is typed then waits for the next one.
  final input = stdin.transform(utf8.decoder).transform(const LineSplitter()).listen(null)..pause();
  var filter = options.name;
  final dill = watchDill();
  // Without waiting for the running tests.
  bool isQuitting = false;
  Future<void> quitNow(int code) async {
    if (isQuitting) {
      return;
    }
    isQuitting = true;
    try {
      clearScreen();
      if (!isInteractiveTerminal()) {
        // Whoever waits for the end of the run in the log.
        stdout.writeln('${_timeOfDay()}  ${_stopRun?.call() ?? 'stopped'}');
      } else {
        _stopRun?.call();
      }
      deleteOwnKernels(dill);
      await Worker.killAll();
      await stdout.flush();
    } finally {
      exit(code);
    }
  }

  final interrupts = [
    ProcessSignal.sigint.watch().listen((_) => quitNow(130)),
    // Windows has none.
    if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen((_) => quitNow(143)),
  ];
  var isRestart = false;
  while (true) {
    ({String? filter, bool restart}) session;
    try {
      session = await watchSession(options, input, filter, dill);
    } on CompileError catch (error) {
      if (!isRestart) {
        for (final it in interrupts) {
          await it.cancel();
        }
        rethrow;
      }
      stdout.writeln(error);
      const message = 'compile failed, fix the error and press Enter. q quits.';
      stdout.writeln(isInteractiveTerminal() ? message : '${_timeOfDay()}  done: $message');
      final line = await _nextLine(input);
      session = (filter: _filterFrom(line, filter), restart: line != 'q');
    }
    isRestart = true;
    filter = session.filter;
    if (!session.restart) {
      deleteOwnKernels(dill);
      if (!isInteractiveTerminal()) {
        stdout.writeln('${_timeOfDay()}  stopped');
      }
      exit(0);
    }
  }
}

/// Saves what the current run got done and describes it, null between runs.
String Function()? _stopRun;

/// Deletes the kernels of this process, unless the next session starts from
/// them, see [watchDill].
void deleteOwnKernels(File dill) {
  if (dill.path == '$outDir/watch.dill') {
    return;
  }
  for (final file in dill.parent.listSync().whereType<File>()) {
    if (file.path.startsWith(dill.path)) {
      try {
        file.deleteSync();
      } on FileSystemException {
        // A worker still maps it, the next session of this pid reuses it.
      }
    }
  }
}

/// The next line of [input], which is paused before and after.
Future<String> _nextLine(StreamSubscription<String> input) {
  final next = Completer<String>();
  input
    ..onData((line) {
      input.pause();
      next.complete(line);
    })
    ..resume();
  return next.future;
}

/// The name filter after typing [line], with [current] before.
String? _filterFrom(String line, String? current) => switch (line) {
  'a' => null,
  '' || 'q' => current,
  _ => line,
};

/// The changes hot reloaded into the workers of this watch session, in
/// order: copies of the deltas, as the compiler writes the next one to the
/// same file. A worker that starts later, like a fresh one for a test that
/// failed, starts from the kernel of the session and reloads these first, so
/// it runs the code as it is now.
final hotReloads = <String>[];

/// Asset paths that restarted a session because they changed while its tests
/// ran, and their directories for the new files there. Tests write some of
/// them in every run, a restart for each would never end.
final assetsChangedByRuns = <String>{};

/// Locks this process holds while it runs, see [watchDill].
final heldLocks = <RandomAccessFile>[];

/// The kernel of this watch session: `watch.dill`, which a session in this
/// project starts from again, or a kernel of its own while another session
/// has that one.
///
/// Two sessions compiling to one file would load each other's kernels, and
/// on Windows the second can't write a file the first one's workers map.
File watchDill() {
  final lock = File('$outDir/watch.lock');
  try {
    lock.parent.createSync(recursive: true);
    // Released when this process ends, also when it is killed.
    heldLocks.add(lock.openSync(mode: FileMode.append)..lockSync());
    return File('$outDir/watch.dill');
  } on FileSystemException {
    return File('$outDir/watch-$pid.dill');
  }
}

/// Whether another hottest watches this project, see [watchDill].
bool isWatchRunning() {
  final lock = File('$outDir/watch.lock');
  if (!lock.existsSync()) {
    return false;
  }
  RandomAccessFile? file;
  try {
    (file = lock.openSync(mode: FileMode.append)).lockSync();
    return false;
  } on FileSystemException {
    return true;
  } finally {
    file?.closeSync();
  }
}

Future<({String? filter, bool restart})> watchSession(
  Options options,
  StreamSubscription<String> input,
  String? initialFilter,
  File dill,
) async {
  // Until the first test runs, which can take a while on a cold start.
  final status = StatusLine(stdout);
  try {
    return await _watchSession(options, input, initialFilter, dill, status);
  } finally {
    // An error that ends the session gets a line of its own, and the line's
    // timer no longer keeps the process alive.
    status.clear();
  }
}

Future<({String? filter, bool restart})> _watchSession(
  Options options,
  StreamSubscription<String> input,
  String? initialFilter,
  File dill,
  StatusLine status,
) async {
  // The session compiles its kernel anew, with every change so far.
  hotReloads.clear();
  for (final file in dill.parent.existsSync() ? dill.parent.listSync().whereType<File>() : const <File>[]) {
    if (file.path.startsWith('${dill.path}.reload-')) {
      try {
        file.deleteSync();
      } on FileSystemException {
        // Mapped by a worker that is still exiting, overwritten later.
      }
    }
  }
  final sdk = Sdk.locate(options.sdk);
  final packages = PackageConfig.load();

  status.show('running build hooks');
  await runBuildHooks(sdk);
  status.show('bundling assets');
  final bundled = await ensureTestAssets(sdk);
  status.clear();
  if (bundled) {
    stdout.writeln('bundled assets');
  }
  final assetFiles = assetSources().map((it) => File(it).absolute.path).toSet();
  final assetDirectories = assetFiles.map((it) => File(it).parent.path).toSet();

  var phase = Stopwatch()..start();
  final testFiles = selectTestFiles(options);
  final saved = SavedResults.load(sdk, options, packages, testFiles);
  final unchanged = options.skipUnchanged ? saved.check(testFiles, initialFilter) : const UnchangedFiles();
  // Started now, it answers on the first save.
  final analysis = analysisFor(sdk)..warmUp();
  status.show('compiling ${testFiles.length} test files');
  final (:compiler, :entry, :broken) = await compileTestFiles(sdk, dill, options, testFiles);
  saved.sources.settle();
  status.clear();
  stdout.writeln('compiled in ${phase.elapsedMilliseconds}ms');
  reportBroken(broken);
  // They stay out until they change, which restarts the session.
  // shortcut: not for a change of a file that only they import.
  final brokenContents = {for (final file in broken.keys) File(file).absolute.uri.toFilePath(): _contentOf(file)};
  final generatedDirectory = Directory.current.uri.resolve('$outDir/').toFilePath();
  // The compiled content of the project's files, path dependencies
  // included, to see what a change does to variables hot reload keeps.
  // The pub cache and the SDK would cost too much memory.
  final compiled = <String, String>{};
  // Those that start another Dart program.
  final starters = <String>{};
  // The sources by the file they are on disk, which can be several through
  // symlinks.
  final sourcesOfFile = <String, Set<String>>{};
  // The symlinks on the way to a source, by where they are on disk, and where
  // they lead.
  final links = <String, String>{};
  void remember(String path, String source) {
    compiled[path] = source;
    final file = realPath(path);
    (sourcesOfFile[file] ??= {}).add(path);
    if (file != path) {
      for (final link in linksTo(path)) {
        links[link] ??= realPath(link);
      }
    }
    if (startsDartProgram(source)) {
      starters.add(path);
    } else {
      starters.remove(path);
    }
  }

  void readNewSources() {
    // shortcut: the compiler does not name every source that is gone. One
    // that stays here can only cause a needless rerun.
    final sources = compiler.sourcePaths.toSet();
    compiled.removeWhere((path, _) => !sources.contains(path));
    starters.removeWhere((path) => !sources.contains(path));
    for (final path in sources.difference(compiled.keys.toSet())) {
      final isOwn = !isPinnedPath(path, sdk);
      if (isOwn && !path.startsWith(generatedDirectory)) {
        if (_contentOf(path) case final source?) {
          remember(path, source);
        }
      }
    }
  }

  readNewSources();
  final reads = fileReads = FileReads(saved.roots);
  saved.restoreReads(unchanged.skipped.keys, reads);

  phase = Stopwatch()..start();
  status.show('starting workers');
  final stopwatch = Stopwatch();
  final runWindows = FileRunWindows();
  final pool = WorkerPool(
    sdk,
    dill,
    options,
    testFiles,
    timelineClock: options.timelinePath == null ? null : stopwatch,
  );
  runWindows.startDeclaring();
  DateTime declareStart = DateTime.now();
  var names = await pool.start().whenComplete(runWindows.endDeclaring);
  knownFailures.retainTests(names, unloaded: {...broken.keys, ...pool.undeclarable.keys});
  status.clear();
  reportBroken(pool.undeclarable, undeclarable: pool.undeclarable.keys.toSet());
  final why = workerCountReason(options, started: pool.slots, processors: availableCpuCapacity());
  stdout.writeln('up to ${pool.slots} workers, ready in ${phase.elapsedMilliseconds}ms ($why)');

  // The path the compiler and the VM know a file of the project by.
  String pathOf(String file) => File(file).absolute.uri.toFilePath();
  final testPaths = {
    for (final file in testFiles)
      if (!broken.containsKey(file)) file: pathOf(file),
  };
  // Null when it does not show the program as it runs now. A change then
  // reruns all tests, and the graph is read anew after them.
  ImportGraph? graph;

  /// Updates [from], the graph before [changed] was reloaded, or reads a new
  /// one. After a run, as nobody waits for it then and no worker is replaced.
  Future<void> updateGraph(ImportGraph? from, Set<String> changed) async {
    final updated =
        from ??
        ImportGraph(
          entry: pathOf(entry.path),
          configs: {
            for (final MapEntry(key: file, value: path) in testPaths.entries)
              path: switch (sdk.isFlutter ? configOf(file) : null) {
                final config? => pathOf(config),
                null => null,
              },
          },
        );
    try {
      await pool.updateGraph(updated, changed: changed, packages: packages).timeout(const Duration(seconds: 30));
      graph = updated.isComplete ? updated : null;
    } on Object {
      // A worker that just ended. The next run tries again.
      graph = null;
    }
  }

  /// The files that a change of [paths] can affect, null for all.
  Set<String>? affectedBy(Set<String> paths) {
    final current = graph;
    // A new test can move tests of other files into this shard.
    if (current == null || options.totalShards > 1 || !paths.every(current.knows)) {
      return null;
    }
    final affected = current.dependentsOf(paths);
    if (affected == null) {
      return null;
    }
    // Another program can need every file but a test that nothing names.
    bool isNamed(String path) => compiled.entries.any((it) => it.key != path && it.value.contains(baseName(path)));
    final areOnlyTests = affected.length == paths.length && paths.every(testPaths.values.contains);
    if (starters.isEmpty || (areOnlyTests && !paths.any(isNamed))) {
      return affected;
    }
    final startingTests = current.dependentsOf(starters);
    return startingTests == null ? null : {...affected, ...startingTests};
  }

  final prompt = WatchPrompt(stdout);

  /// Starts the log of a run with the time and what caused it.
  void logRun(String cause) => prompt.log('${_timeOfDay()}  $cause');

  // Scripts and agents read the log of a pipe or file. It says at the end of
  // each run that nothing else comes until the next change.
  final isLog = !isInteractiveTerminal();

  // What the log says after `done:` once no change waits. After an interrupted
  // or outdated run the change can turn out to need no other run.
  String? owedDone;

  /// Logs why no test runs for a change.
  void logNoRun(String text) {
    if (isLog) {
      owedDone = text;
    } else {
      prompt.log(text);
    }
  }

  var filter = initialFilter;
  String enterRunsAll() => switch (filter) {
    // Nobody is there to press it.
    _ when !stdout.hasTerminal => '',
    null => ' Enter runs all tests.',
    _ => ' Enter runs all matching tests, a runs all tests.',
  };
  // Names of tests, and files for their tearDownAll, that failed in the last
  // run they were part of.
  final failedTests = <String>{};
  final failedTearDowns = <String>{};
  // Latest outcome of each test that has run, also before this session.
  final testOutcomes = {
    for (final file in unchanged.skipped.keys)
      for (final name in saved.passedOf(file)) name: TestOutcome.passed,
  };

  // Tests can write the files they read. Whether they run now, and when their
  // last run started and ended.
  var isRunning = false;
  var runStart = DateTime.now();
  // Null until the first run ended.
  DateTime? runEnd;
  // Set once the initial run completes, from when on the prompt is shown.
  var isWatching = false;
  // Runs write per-test failure logs here instead of dumping stack traces.
  // Empty folder == no current failures.
  final failureLogs = FailureLogs()..clearAll();
  // Soft-cancellation handle for the currently running pool.runAll, if any.
  RunCancellation? activeRun;
  // Files left unrun when a run was soft-cancelled.
  final carriedFiles = <String>{};
  // Assigned below, after onChange, which it registers.
  late final void Function() watchReads;

  final done = Completer<bool>();
  var busy = Future<void>.value();
  final watchedRoots = <String>{};
  void showPrompt() {
    if (isWatching && !done.isCompleted) {
      prompt.show(
        'Watching ${packageName()} (${watchedRoots.length} package roots). '
        '${stdout.hasTerminal ? 'Enter reruns, a + Enter runs all tests, q + Enter or Ctrl+C quits, any other text filters by name.' : 'Each run ends with a line that says done.'}',
      );
    }
  }

  Timer? debounce;
  var queued = 0;
  void serialize(Future<void> Function() action) {
    queued++;
    busy = busy
        .then((_) => done.isCompleted ? null : action())
        .catchError((Object e, StackTrace s) {
          warn('$e\n$s');
          if (isLog) {
            logNoRun('hottest failed, see the error');
          }
        })
        .whenComplete(() {
          if (--queued == 0) {
            // A change that still settles comes back here.
            if (owedDone case final text? when !done.isCompleted && !(debounce?.isActive ?? false)) {
              owedDone = null;
              prompt.log('${_timeOfDay()}  done: $text');
            }
            showPrompt();
          }
        });
  }

  final subscriptions = <StreamSubscription<Object?>>[];
  // The paths that changed since the last reload started.
  final changed = <String>{};
  // Those that only changed while tests ran.
  final changedInRun = <String>{};
  // The paths a reload took from there, until the compiler accepts them. It
  // forgets them when the compile fails, also when another file fixes it.
  final pending = <String>{};
  void restartWorkers() {
    activeRun?.cancel();
    if (!done.isCompleted) {
      done.complete(true);
    }
  }

  /// What the compiler can know the file at [path] by. A test can import a
  /// file of lib/ by its path too, which is another library.
  Set<Uri> urisOf(String path) => {packages.importUri(path), File(path).absolute.uri};

  bool isSource(String path) => urisOf(path).any(compiler.sources.contains);

  // The changes of files that tests can read, until the tests ran with them.
  final readChanges = <String, _ReadChange>{};
  // When the files changed that the tests ran with last.
  final handledChanges = <String, ({DateTime modified, DateTime changed})>{};
  // Content fingerprints of non-Dart files read by tests, so no-op rewrites
  // with identical bytes do not trigger needless reruns.
  final readDigests = <String, FileDigest>{};
  // The files that tests read and that were there before they ran.
  final olderReads = <String>{};
  // The changes of the run before that test files ran again for, those that
  // happened again then, and how often a file ran again for one in a row.
  final reruns = <WriterKey>{};
  final writers = <WriterKey>{};
  final rerunsInARow = <String, int>{};
  // Whether a file changed that a test file read while it declared its tests.
  // Also without a rerun, as the next run would look for the tests of before.
  var needsNewWorkers = false;

  /// Whether a run can have changed [path].
  bool isOfRun(String path) {
    final end = runEnd;
    if (isRunning || end == null) {
      return true;
    }
    // An event can be late.
    final at = _changedAt(path);
    return at == null ? DateTime.now().difference(end) < const Duration(seconds: 1) : !at.isAfter(end);
  }

  bool isUnchangedRead(String path, _ReadChange change) {
    if (compiled.containsKey(path) && _contentOf(path) == compiled[path]) {
      return true;
    }
    final before = readDigests[path];
    if (before == null) {
      return false;
    }
    final current = digestOfFile(path);
    return current != null && current == before;
  }

  void onReadChange(String path, {required bool isStructural}) {
    final before = readChanges[path];
    final now = DateTime.now();
    final changedAt = _changedAt(path);
    readChanges[path] = (
      isStructural: isStructural || (before?.isStructural ?? false),
      // The event of one that is gone does not tell.
      isDirectory: !FileSystemEntity.isFileSync(path),
      eventAt: now,
      changedAt: changedAt ?? before?.changedAt,
      wasExisting: before?.wasExisting ?? (olderReads.contains(path) || handledChanges.containsKey(path)),
    );
  }

  Map<String, bool> readersOf(String path, _ReadChange change) =>
      reads.readersOf(path, isStructural: change.isStructural, isDirectory: change.isDirectory);

  /// How to name a changed [path] that tests read. One they only find in a
  /// directory says nothing to the user, the tests nowhere mention it.
  String nameOfRead(String path) => switch (reads.listedDirectoryOf(path)) {
    final directory? => 'file in ${_relative(directory)}/',
    null => _relative(path),
  };

  /// Readers of [path], expanding any `flutter_test_config.dart` to the test
  /// files it wraps.
  Map<String, bool> expandedReadersOf(String path, _ReadChange change) {
    final readers = {...readersOf(path, change)};
    final changedConfigs = readers.keys.where((it) => !testPaths.containsKey(it)).toSet();
    for (final file in changedConfigs.isEmpty ? const <String>[] : testPaths.keys) {
      if (changedConfigs.contains(configOf(file))) {
        readers[file] = true;
      }
    }
    return readers;
  }

  /// Whether [change] to [path] happened during the execution (or declaration)
  /// of any test file in [readers], rather than while unrelated tests ran.
  bool isChangeOfRun(String path, _ReadChange change, Map<String, bool> readers) {
    final anyDeclaring = readers.values.any((it) => it);
    return runWindows.wasActive(
      readers.keys,
      eventAt: change.eventAt,
      changedAt: change.changedAt,
      includeDeclaring: anyDeclaring,
    );
  }

  /// Whether the tests can have updated the golden at [path]. They delete none.
  bool isGoldenUpdate(String path, _ReadChange change, Map<String, bool> readers) =>
      path.toLowerCase().endsWith('.png') &&
      FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound &&
      isChangeOfRun(path, change, readers);

  /// The names of the changed files that tests read, but for those at [except].
  Set<String> changedReadNames({Set<String> except = const {}}) => {
    for (final MapEntry(key: path, value: change) in readChanges.entries)
      if (!except.contains(path) && !isUnchangedRead(path, change))
        if (expandedReadersOf(path, change) case final readers
            when readers.isNotEmpty && !isGoldenUpdate(path, change, readers))
          nameOfRead(path),
  };

  Set<WriterKey> writerKeys(String source, String path, _ReadChange change) {
    bool isNew(_ReadChange? change) => change != null && change.isStructural && !change.wasExisting;
    // A new name in every run, also of the directories above it.
    // Linux reports only the topmost one.
    var directory = File(path).parent.path;
    for (var it = directory; it != File(it).parent.path; it = File(it).parent.path) {
      if (isNew(readChanges[it])) {
        directory = File(it).parent.path;
      }
    }
    return {
      (source: source, target: path, isCreated: false),
      if (isNew(change)) (source: source, target: directory, isCreated: true),
    };
  }

  /// Whether [source] itself writes [path] in every run, and would run forever.
  bool isKnownWriter(String source, String path, _ReadChange change) =>
      writerKeys(source, path, change).any((it) => writers.contains(it) || reruns.contains(it)) ||
      (rerunsInARow[source] ?? 0) >= 5;

  bool hasReaders() =>
      readChanges.entries.any((it) => !isUnchangedRead(it.key, it.value) && readersOf(it.key, it.value).isNotEmpty);

  /// Whatever changes during [body] can be the work of the tests, which also
  /// write files while they declare. Calls can nest.
  Future<T> whileTestsRun<T>(Future<T> Function() body) async {
    if (isRunning) {
      return body();
    }
    prompt.hide();
    isRunning = true;
    runStart = DateTime.now();
    runWindows.beginRun();
    try {
      return await body();
    } finally {
      isRunning = false;
      runEnd = DateTime.now();
    }
  }

  /// The state of all tests that match the filter after a run of only some,
  /// where the others still have the result of an earlier run.
  String overallState() => formatWatchOverallState(
    names: names,
    filter: filter,
    outcomes: testOutcomes,
    failedTearDowns: failedTearDowns,
    unloadedFiles: {...broken.keys, ...pool.undeclarable.keys}.length,
  );

  bool isStopped = false;
  void saveResults(Map<int, TestResult> results, Set<String> uncertain) {
    // After a failed compile the workers still have the code before.
    if (pending.isNotEmpty) {
      return;
    }
    saved.record(
      names: names,
      results: results,
      uncertain: {...pool.undeclarable.keys, ...uncertain},
      reads: reads,
      runStart: runStart,
      declareStart: declareStart,
      isStopped: isStopped,
    );
  }

  /// Runs the tests of [files], or all, that match the filter.
  ///
  /// Returns the selected files whose tests did not all finish (non-empty when
  /// soft-cancelled) and whether the run was soft-cancelled.
  Future<({Set<String> incompleteFiles, bool cancelled})> runSelected({Set<String>? files}) async {
    final targets = files ?? testFiles;
    final unknownBefore = filter == null ? reads.unknownOf(targets) : const <String>{};
    if (filter == null) {
      reads.forgetUnknown(targets);
    }
    final expectedCounts = <String, int>{};
    for (final name in names) {
      if (filter != null && !name.contains(filter!)) continue;
      final file = splitTestName(name).$1;
      if (files != null && !files.contains(file)) continue;
      expectedCounts.update(file, (n) => n + 1, ifAbsent: () => 1);
    }
    pool.timeline.clear();
    stopwatch
      ..reset()
      ..start();
    final monitor = ResourceMonitor(
      clock: stopwatch,
      sampleMemory: options.timelinePath != null,
      liveWorkers: () => pool.liveWorkerPids,
    )..start();
    final cancellation = RunCancellation();
    activeRun = cancellation;
    _stopRun = () {
      isStopped = true;
      saveResults(pool.finishedResults, {...takeTearDownFailures().keys, ...tearDownCrashes.map((it) => it.file)});
      return pool.describeStopped();
    };
    final Map<int, TestResult> results;
    try {
      results = await whileTestsRun(
        () => pool
            .runAll(
              names,
              filter,
              files: files,
              resourceMonitor: monitor,
              cancel: cancellation,
              windows: runWindows,
              failureLogs: failureLogs,
            )
            .whenComplete(monitor.stop),
      );
    } finally {
      _stopRun = null;
      if (identical(activeRun, cancellation)) {
        activeRun = null;
      }
    }
    stopwatch.stop();
    watchReads();
    final completedCounts = <String, int>{};
    for (final index in results.keys) {
      final file = splitTestName(names[index]).$1;
      completedCounts.update(file, (n) => n + 1, ifAbsent: () => 1);
    }
    final incompleteFiles = {
      for (final MapEntry(key: file, value: expected) in expectedCounts.entries)
        if ((completedCounts[file] ?? 0) < expected) file,
    };
    if (cancellation.isCancelled && unknownBefore.isNotEmpty) {
      for (final file in unknownBefore) {
        if (incompleteFiles.contains(file)) {
          reads.addUnknown(file);
        }
      }
    }
    if (options.timelinePath case final path?) {
      writeTimeline(path, pool.timeline, monitor, pool.workersUsed);
    }
    final ran = {for (final index in results.keys) names[index]};
    final ranFiles = {for (final name in ran) splitTestName(name).$1};
    final tearDownFailures = takeTearDownFailures();
    reportTearDownFailures(tearDownFailures, failureLogs: failureLogs);
    final crashedTearDowns = reportTearDownCrashes(failureLogs: failureLogs);
    for (final file in ranFiles) {
      if (!tearDownFailures.containsKey(file) && !crashedTearDowns.contains(file)) {
        failureLogs.clearTearDown(file);
      }
    }
    if (!isStopped) {
      saveResults(results, {...tearDownFailures.keys, ...crashedTearDowns});
    }
    final failed = results.values.where((r) => r.outcome == TestOutcome.failed).length + tearDownFailures.length;
    final flaky = results.values.where((r) => r.outcome == TestOutcome.flaky).length;
    final skipped = results.values.where((r) => r.skipped).length;
    final summary = summaryLine(
      passed: results.length + tearDownFailures.length - failed - flaky - skipped,
      failed: failed,
      skipped: skipped,
      flaky: flaky,
      took: stopwatch.elapsed,
      workers: pool.workersUsed,
      color: isInteractiveTerminal(),
    );
    final scope = files == null ? '' : '  (${ranFiles.length} of ${testFiles.length} test files)';
    // A cancelled run whose last tests ended in time is complete, unless it
    // did not get to recheck its failures.
    final isInterrupted = cancellation.isCancelled && (incompleteFiles.isNotEmpty || failed > 0);
    final outdated = <String>[];
    if (!isInterrupted && (isLog || ranFiles.isNotEmpty)) {
      final ranPaths = {for (final file in ranFiles) ?testPaths[file]};
      for (final path in changed) {
        if (compiled.containsKey(path) && _contentOf(path) == compiled[path]) continue;
        // The log says done only when no change waits, also for other tests.
        if (isLog) {
          outdated.add(_relative(path));
          continue;
        }
        if (!isSource(path)) continue;
        final affected = affectedBy({path});
        if (affected == null || affected.any(ranPaths.contains)) {
          outdated.add(_relative(path));
        }
      }
      readChanges.forEach((path, change) {
        if (isUnchangedRead(path, change)) return;
        final readers = expandedReadersOf(path, change);
        final ranReaders = readers.keys.where(isLog ? testPaths.containsKey : ranFiles.contains).toList();
        if (ranReaders.isEmpty) return;
        if (isGoldenUpdate(path, change, readers)) return;
        final ofRun = isChangeOfRun(path, change, readers);
        if (ofRun && ranReaders.every((source) => isKnownWriter(source, path, change))) return;
        outdated.add(nameOfRead(path));
      });
    }
    // The log starts the line with the state.
    String because(String state, String? why) => switch (why) {
      null => isLog ? '' : '  ($state)',
      _ => isLog ? '  ($why)' : '  ($state: $why)',
    };
    final note = isInterrupted
        ? because('interrupted', cancellation.reason)
        : outdated.isNotEmpty
        ? because('outdated', '${formatChangedNames(outdated)} changed during run')
        : '';
    final shownFilter = '  (filter: ${filter ?? 'all'})';
    final end = '$summary$scope$note$shownFilter';
    if (!isLog) {
      prompt.log(end);
    }

    failedTests
      ..removeAll(ran)
      ..retainAll(names)
      ..addAll([
        for (final MapEntry(key: index, value: result) in results.entries)
          if (result.outcome == TestOutcome.failed) names[index],
      ]);
    failedTearDowns
      ..removeAll(ranFiles)
      ..addAll(tearDownFailures.keys);
    if (files != null && !isInterrupted) {
      final matching = {
        for (final name in names)
          if (filter == null || name.contains(filter!)) name,
      };
      final matchingFiles = {for (final name in matching) splitTestName(name).$1};
      final notRun = [
        ...failedTests.where((it) => matching.contains(it) && !ran.contains(it)),
        ...failedTearDowns.where((it) => matchingFiles.contains(it) && !ranFiles.contains(it)),
      ];
      if (notRun.isNotEmpty) {
        prompt.log(
          '${notRun.length} ${notRun.length == 1 ? 'test' : 'tests'} failed before and did not run again, '
          'as the change does not affect them.${enterRunsAll()}',
        );
      }
    }
    for (final MapEntry(key: index, value: result) in results.entries) {
      testOutcomes[names[index]] = result.outcome;
    }
    if (isLog) {
      // After interrupted and outdated another run follows, or owedDone.
      final state = isInterrupted
          ? 'interrupted'
          : outdated.isNotEmpty || cancellation.isCancelled || done.isCompleted
          ? 'outdated'
          : 'done';
      owedDone = state == 'done' ? null : '$summary$scope$shownFilter${overallState()}';
      prompt.log('${_timeOfDay()}  $state: $end${state == 'done' ? overallState() : ''}');
    }
    prompt.log('');
    return (incompleteFiles: incompleteFiles, cancelled: cancellation.isCancelled);
  }

  Future<void> runAndUpdateGraph() async {
    final (:incompleteFiles, :cancelled) = await runSelected();
    if (cancelled && incompleteFiles.isNotEmpty) {
      carriedFiles
        ..clear()
        ..addAll(incompleteFiles);
    }
    if (graph == null && !done.isCompleted) {
      await updateGraph(null, const {});
    }
  }

  /// The test files to run for [readChanges], which it clears. [willRun] are
  /// those that run anyway, null for all.
  Set<String> takeReaders(Set<String>? willRun) {
    final files = <String>{};
    final ofRun = <String>{};
    final newReruns = <WriterKey>{};
    final configs = <String>{};
    final skipped = <String, String>{};
    readChanges.forEach((path, change) {
      if (isUnchangedRead(path, change)) {
        return;
      }
      final readers = readersOf(path, change);
      final changedConfigs = readers.keys.where((it) => !testPaths.containsKey(it)).toSet();
      configs.addAll(changedConfigs);
      // A config runs before each test file it wraps.
      for (final file in changedConfigs.isEmpty ? const <String>[] : testPaths.keys) {
        if (changedConfigs.contains(configOf(file))) {
          readers[file] = true;
        }
      }
      final changeOfRun = isChangeOfRun(path, change, readers);
      final isGolden = isGoldenUpdate(path, change, readers);
      readers.forEach((source, declaring) {
        if (changedConfigs.contains(source)) {
          return;
        }
        needsNewWorkers |= declaring;
        if (!changeOfRun) {
          // A real save outside the test's run clears any prior suppression
          // for this (source, path).
          writers.remove((source: source, target: path, isCreated: false));
          files.add(source);
          return;
        }
        if (willRun != null && !willRun.contains(source)) {
          if (isGolden) {
            return;
          }
          if (isKnownWriter(source, path, change)) {
            writers.addAll(writerKeys(source, path, change));
            skipped[source] = path;
            return;
          }
          ofRun.add(source);
          newReruns.addAll(writerKeys(source, path, change));
        } else {
          files.add(source);
        }
      });
    });
    // Before the tests read them, so a save from now on has a later time and
    // digest.
    for (final path in readChanges.keys) {
      if (_timesOf(path) case final times?) {
        handledChanges[path] = times;
      }
      if (digestOfFile(path) case final digest?) {
        readDigests[path] = digest;
      } else {
        readDigests.remove(path);
      }
    }
    readChanges.clear();
    bool runsAnyway(String source) => files.contains(source) || (willRun ?? testFiles).contains(source);
    // Only the last ones, saves of two files in turn look the same otherwise.
    reruns
      ..removeWhere((it) => runsAnyway(it.source) || ofRun.contains(it.source))
      ..addAll(newReruns.where((it) => !runsAnyway(it.source)));
    rerunsInARow.removeWhere((source, _) => runsAnyway(source));
    for (final source in ofRun.difference(files)) {
      rerunsInARow.update(source, (count) => count + 1, ifAbsent: () => 1);
    }
    files.addAll(ofRun);
    skipped.removeWhere((file, _) => files.contains(file));
    if (skipped.isNotEmpty) {
      final MapEntry(key: file, value: path) = skipped.entries.first;
      final more = skipped.length == 1 ? '' : ' and ${skipped.length - 1} more';
      prompt.log('$file$more did not rerun, though ${_relative(path)} changed while tests ran.${enterRunsAll()}');
    }
    if (files.isNotEmpty || skipped.isNotEmpty) {
      pool.replaceFontsOf({...files, ...skipped.keys, ...configs});
    }
    return files;
  }

  /// Forgets the results of tests that are gone.
  void forgetUndeclared() {
    final declared = names.toSet();
    failureLogs.retainTests(names);
    knownFailures.retainTests(names, unloaded: {...broken.keys, ...pool.undeclarable.keys});
    testOutcomes.removeWhere((name, _) => !declared.contains(name));
  }

  /// Declares the tests again, in new workers when they depend on a file that
  /// changed. False when the session needs to restart for it.
  Future<bool> redeclare() async {
    runWindows.startDeclaring();
    declareStart = DateTime.now();
    try {
      if (needsNewWorkers) {
        needsNewWorkers = false;
        reads.forgetUnknownDeclaring();
        names = await pool.renew();
        forgetUndeclared();
        reportBroken(pool.undeclarable, undeclarable: pool.undeclarable.keys.toSet());
        return true;
      }
      final redeclared = await pool.redeclare();
      if (redeclared == null) {
        prompt.log('A test file no longer declares its tests, restarting workers.');
        restartWorkers();
        return false;
      }
      names = redeclared;
      forgetUndeclared();
      return true;
    } finally {
      runWindows.endDeclaring();
    }
  }

  /// Runs the tests of [files], or all, for a change.
  Future<void> runAffected(Set<String>? files) async {
    bool isSelected(String name) =>
        (filter == null || name.contains(filter!)) && files!.contains(splitTestName(name).$1);
    if (files == null || files.length == testFiles.length) {
      final (:incompleteFiles, :cancelled) = await runSelected();
      if (cancelled && incompleteFiles.isNotEmpty) {
        carriedFiles
          ..clear()
          ..addAll(incompleteFiles);
      }
    } else if (names.any(isSelected)) {
      final (:incompleteFiles, :cancelled) = await runSelected(files: files);
      if (cancelled && incompleteFiles.isNotEmpty) {
        carriedFiles.addAll(incompleteFiles);
      }
    } else if (files.any(pool.undeclarable.containsKey)) {
      // Reported when it did not declare its tests.
      if (isLog) {
        final count = files.where(pool.undeclarable.containsKey).length;
        logNoRun('$count ${count == 1 ? 'test file does' : 'test files do'} not load');
      }
      watchReads();
    } else {
      final matching = files.isEmpty || filter == null ? '' : ' that matches the filter "$filter"';
      logNoRun('The change affects no test$matching.${enterRunsAll()}');
      // The change can be a new directory of a file that a test reads.
      watchReads();
    }
  }

  /// Returns a short reason to soft-cancel the active run when a real change
  /// that just settled supersedes it.
  String? softCancelReason() {
    if (activeRun == null || activeRun!.isCancelled) {
      return null;
    }
    for (final path in changed) {
      if ((pending.isNotEmpty || isSource(path)) &&
          (!compiled.containsKey(path) || _contentOf(path) != compiled[path])) {
        // Don't interrupt while a currently running test is actively writing
        // a Dart file via dart:io (it may be writing the same content in parts).
        if (changedInRun.contains(path)) {
          final readers = reads.readersOf(path, isStructural: false, isDirectory: false);
          if (runWindows.isAnySourceActive(readers.keys)) {
            continue;
          }
        }
        return '${baseName(path)} changed';
      }
    }
    for (final MapEntry(key: path, value: change) in readChanges.entries) {
      if (isUnchangedRead(path, change)) {
        continue;
      }
      final readers = expandedReadersOf(path, change);
      if (readers.isEmpty) {
        continue;
      }
      // Often the work of the test itself. It runs again after this run.
      if (!isChangeOfRun(path, change, readers)) {
        return '${nameOfRead(path)} changed';
      }
    }
    return null;
  }

  final watchStart = DateTime.now();

  /// macOS also reports changes from shortly before the watch.
  bool isFromBefore(String path) => Platform.isMacOS && (_changedAt(path)?.isBefore(watchStart) ?? false);

  /// macOS can report one save several times, also after the tests ran for it.
  bool isHandled(String path) =>
      Platform.isMacOS &&
      switch (_timesOf(path)) {
        final times? => handledChanges[path] == times,
        null => false,
      };

  // Whether an asset changed that the session did not restart for.
  var hasOldAssets = false;
  void onAssetChange(String path) {
    final directory = File(path).parent.path;
    if (!isOfRun(path)) {
      assetsChangedByRuns.remove(path);
      if (!assetFiles.contains(path)) {
        assetsChangedByRuns.remove(directory);
      }
    } else if (assetsChangedByRuns.contains(path) ||
        (!assetFiles.contains(path) && assetsChangedByRuns.contains(directory))) {
      if (!hasOldAssets) {
        prompt.log(
          '${baseName(path)} changed again while tests ran, not restarting.'
          '${stdout.hasTerminal ? ' Enter restarts with it.' : ''}',
        );
      }
      hasOldAssets = true;
      return;
    } else {
      assetsChangedByRuns.addAll([path, directory]);
    }
    prompt.log('${baseName(path)} changed, restarting.');
    restartWorkers();
  }

  final knownTests = testFiles.map(pathOf).toSet();
  // Whether test files came or went since the session started.
  var hasOtherTestFiles = false;

  Set<String> goneTests() => {
    for (final path in knownTests)
      if (!File(path).existsSync()) path,
  };

  /// Notes the test files that are [gone], and of [paths] those that are new
  /// or did not compile when the session started.
  void findOtherTestFiles(Set<String> paths, Set<String> gone) {
    if (paths.any(
      (it) => !gone.contains(it) && brokenContents.containsKey(it) && brokenContents[it] != _contentOf(it),
    )) {
      hasOtherTestFiles = true;
    }
    // Not the empty file an editor creates first, it would not compile.
    final hasNew = paths.any(
      (it) => !knownTests.contains(it) && it.endsWith('_test.dart') && (_contentOf(it)?.contains('main(') ?? false),
    );
    if (gone.isEmpty && !hasNew) {
      return;
    }
    try {
      final selected = selectTestFiles(options).map(pathOf).toSet();
      hasOtherTestFiles |=
          selected.isNotEmpty && (selected.length != knownTests.length || !selected.containsAll(knownTests));
    } on Exception {
      // The only test file given on the command line is gone, or one of them
      // just now. Its tests stay as they were.
    }
  }

  void restartForTestFiles() {
    prompt.log('Test files were added, removed or fixed, restarting.');
    restartWorkers();
  }

  // Assigned below, after onChange, which it registers.
  late final void Function() watchNewRoots;

  void onPathChange(String path, {bool isStructural = false, bool isDirectory = false}) {
    if (done.isCompleted) {
      return;
    }
    // Workers and the asset bundle cache assets, a restart rebundles them.
    // A new file in an asset directory may be a new asset.
    final isAsset = assetFiles.contains(path) || assetDirectories.contains(File(path).parent.path);
    if (isAsset) {
      onAssetChange(path);
      return;
    }
    final target = links[inRealDirectory(path)];
    if (target != null && target != realPath(path)) {
      prompt.log('${baseName(path)} links to another place, restarting.');
      restartWorkers();
      return;
    }
    if (path.startsWith(generatedDirectory)) {
      return;
    }
    final isDart = path.endsWith('.dart');
    // A renamed directory is one event, without its files.
    final directory = withSeparator(File(path).absolute.path);
    final isTestDirectory = knownTests.any((it) => it.startsWith(directory));
    // A directory is also modified when something in it is, which has an event
    // of its own.
    final canBeRead =
        (isStructural || !isDirectory) && reads.isInScope(path) && !isFromBefore(path) && !isHandled(path);
    if (isDart || isTestDirectory) {
      final file = File(path).absolute.path;
      if (isOfRun(path) && !(changed.contains(file) && !changedInRun.contains(file))) {
        changedInRun.add(file);
      } else {
        changedInRun.remove(file);
      }
      changed.add(file);
    }
    if (canBeRead) {
      onReadChange(path, isStructural: isStructural);
    }
    if (!isDart && !isTestDirectory && !canBeRead) {
      return;
    }
    debounce?.cancel();
    debounce = Timer(const Duration(milliseconds: 100), () {
      if (softCancelReason() case final reason?) {
        activeRun?.cancel(reason);
      }
      serialize(() async {
        final failedBefore = pending.isNotEmpty;
        // A test that writes the same source in every run would rerun forever.
        // Not checked before, as it can write it in parts.
        changed.removeWhere(
          (it) =>
              changedInRun.contains(it) &&
              !pending.contains(it) &&
              compiled.containsKey(it) &&
              _contentOf(it) == compiled[it],
        );
        changedInRun.clear();
        final isRead = hasReaders();
        if (changed.isEmpty && !isRead) {
          if (!failedBefore) {
            readChanges.clear();
          }
          if (carriedFiles.isNotEmpty) {
            final resume = {...carriedFiles};
            carriedFiles.clear();
            await whileTestsRun(() {
              logRun('Continuing the interrupted run');
              return runAffected(options.totalShards > 1 ? null : resume);
            });
          }
          return;
        }
        for (final path in changed) {
          pending
            ..add(path)
            ..addAll(sourcesOfFile[realPath(path)] ?? const {});
        }
        changed.clear();
        saved.refresh(pending.where((it) => it.endsWith('.dart')));
        final gone = goneTests();
        findOtherTestFiles(pending, gone);
        // The compiler still has the gone ones, but can't read them again.
        pending.removeWhere((it) => gone.contains(it) || !it.endsWith('.dart'));
        // Only files the tests compile from matter, a new file is in an
        // import. Not checked before, as the compile that ended just now can
        // have added it. A failed one can wait for a file it does not know.
        if (!failedBefore) {
          pending.removeWhere((it) => !isSource(it));
        }
        if (done.isCompleted) {
          return;
        }
        if (pending.isEmpty) {
          if (hasOtherTestFiles) {
            restartForTestFiles();
            return;
          }
          final changedNames = changedReadNames();
          final files = takeReaders(const {});
          if (files.isEmpty) {
            if (carriedFiles.isNotEmpty) {
              final resume = {...carriedFiles};
              carriedFiles.clear();
              await whileTestsRun(() {
                logRun('Continuing the interrupted run');
                return runAffected(options.totalShards > 1 ? null : resume);
              });
            }
            return;
          }
          if (carriedFiles.isNotEmpty) {
            files.addAll(carriedFiles);
          }
          carriedFiles.clear();
          await whileTestsRun(() async {
            if (needsNewWorkers) {
              await redeclare();
            }
            logRun('${formatChangedNames(changedNames)} changed'.replaceFirst(RegExp('^file in '), 'File in '));
            // As in affectedBy, a new test can move others into this shard.
            await runAffected(options.totalShards > 1 ? null : files);
          });
          return;
        }
        prompt.hide();
        final paths = {...pending};
        final contents = {for (final path in paths) path: ?_contentOf(path)};
        final retained = <String>[];
        // Files the analyzer can't read, which may hide a changed initializer.
        final unread = <String>[];
        for (final MapEntry(key: path, value: content) in contents.entries) {
          if (!isSource(path)) {
            // New, no worker has a value of its variables.
            continue;
          }
          final (:changed, :parses) = await analysis.changedInitializers(before: compiled[path], after: content);
          retained.addAll([for (final name in changed) '${baseName(path)} $name']);
          if (parses != true) {
            unread.add(baseName(path));
          }
        }
        final stopwatch = Stopwatch()..start();
        final delta = await compiler.recompile(entry, [for (final path in paths) ...urisOf(path)]);
        saved.sources.settle();
        if (delta == null) {
          // The program still imports it when it imports a change.
          if (gone.isNotEmpty && hasOtherTestFiles) {
            restartForTestFiles();
            return;
          }
          // A package missing from the package config fails the compile
          // far from the cause, the user may not have seen the hint at the
          // pubspec save.
          try {
            checkPackageConfigCurrent(packageConfig: packageConfigPath, package: Directory.current.path);
            logNoRun('compile failed, fix the error and save again');
          } on UsageException catch (error) {
            logNoRun(error.message);
          }
          return;
        }
        // Not before it compiles, a new session ends on an error.
        if (retained.isNotEmpty) {
          prompt.log('${retained.join(', ')} changed its initializer, restarting workers.');
          compiler.reject();
          restartWorkers();
          return;
        }
        if (unread.isNotEmpty) {
          final by = analysis.analyzer ?? 'No analyzer';
          prompt.log("$by can't read ${unread.join(', ')}, restarting workers in case an initializer changed.");
          compiler.reject();
          restartWorkers();
          return;
        }
        if (hasOtherTestFiles) {
          compiler.reject();
          restartForTestFiles();
          return;
        }
        final compileMs = stopwatch.elapsedMilliseconds;
        // Nothing of the program before needs a new file, and what imports it
        // now changed too.
        final sources = paths.where(isSource).toSet();
        final affected = affectedBy(sources);
        final before = sources.every((it) => graph?.knows(it) ?? false) ? graph : null;
        // Until it shows the new code, also when something throws before.
        graph = null;
        final reloaded = await pool.hotReload(
          delta,
          isAffected: (file) =>
              affected == null || before == null || !before.knows(pathOf(file)) || affected.contains(pathOf(file)),
        );
        if (!reloaded) {
          compiler.reject();
          prompt.log('Restarting workers.');
          restartWorkers();
          return;
        }
        final known = compiler.sourcePaths.toSet();
        compiler.accept();
        // The VM keeps a library that nothing imports, as it was. One that is
        // imported again can have changed since.
        final imported = compiler.sourcePaths.toSet().difference(known);
        pending.clear();
        final copy = File('${dill.path}.reload-${hotReloads.length}.dill');
        cloneOrCopy(File(delta), copy.path);
        hotReloads.add(copy.path);
        final files = affected == null
            ? null
            : {
                for (final MapEntry(key: file, value: path) in testPaths.entries)
                  if (affected.contains(path)) file,
              };
        if (files != null && carriedFiles.isNotEmpty) {
          files.addAll(carriedFiles);
        }
        carriedFiles.clear();
        // Before the new content counts as the one that tests ran with.
        final changedNames = {...paths.map(baseName), ...changedReadNames(except: paths)};
        final readers = takeReaders(files);
        contents.forEach(remember);
        readNewSources();
        await whileTestsRun(() async {
          if (!await redeclare()) {
            return;
          }
          files?.addAll(readers);
          watchNewRoots();
          logRun(
            '${formatChangedNames(changedNames)} changed '
            '(compiled in ${compileMs}ms, reloaded in ${stopwatch.elapsedMilliseconds - compileMs}ms)',
          );
          await runAffected(files);
        });
        if (!done.isCompleted) {
          await updateGraph(before, {...paths, ...imported});
        }
      });
    });
  }

  void onChange(FileSystemEvent event) {
    final isStructural = event is! FileSystemModifyEvent;
    onPathChange(event.path, isStructural: isStructural, isDirectory: event.isDirectory);
    // On Linux, a save that renames a temporary file to the source.
    if (event is FileSystemMoveEvent) {
      if (event.destination case final destination?) {
        onPathChange(destination, isStructural: true, isDirectory: event.isDirectory);
      }
    }
  }

  // Directories watched one by one, where a recursive watch can't be had.
  final watchedDirectories = <String>{};
  // Those of symlinks outside them, without their subdirectories.
  final watchedParents = <String>{};

  // Package roots of all compiled sources, and the directories of compiled
  // files outside any package (such as test files in test/, e2e/ or elsewhere).
  watchNewRoots = () {
    // A watch does not follow a symlink in its directory.
    final paths = {...compiler.sourcePaths, ...sourcesOfFile.keys, ...brokenContents.keys};
    final roots = watchRoots(
      paths,
      packageRootOf: packages.rootOf,
      generatedDirectory: generatedDirectory,
      extraDirectories: assetDirectories,
    );
    watchedRoots.addAll(roots);
    // inotify watches no subdirectories, and Directory.watch on Linux then
    // only reports the files right in a root, none in lib. Each directory
    // of a compiled source or an asset gets a watch of its own instead,
    // which are the only files onChange acts on.
    // shortcut: a directory deleted and created again is no longer watched,
    // a restart of the watcher watches it again.
    if (Platform.isLinux) {
      final directories = {
        for (final path in paths)
          if (!path.startsWith(generatedDirectory)) File(path).parent.path,
        ...assetDirectories,
        for (final link in links.keys) File(link).parent.path,
      };
      for (final directory in directories.difference(watchedDirectories)) {
        if (Directory(directory).existsSync()) {
          watchedDirectories.add(directory);
          subscriptions.add(Directory(directory).watch().listen(onChange));
        }
      }
      return;
    }
    for (final root in roots.difference(watchedDirectories)) {
      if (Directory(root).existsSync()) {
        watchedDirectories.add(root);
        subscriptions.add(Directory(root).watch(recursive: true).listen(onChange));
      }
    }
    for (final link in links.keys) {
      final parent = File(link).parent.path;
      final isWatched = watchedDirectories.any((it) => parent == it || parent.startsWith(withSeparator(it)));
      if (!isWatched && watchedParents.add(parent)) {
        subscriptions.add(Directory(parent).watch().listen(onChange));
      }
    }
  };

  /// Watches what the tests read, where no watch above does.
  var isWatchErrorReported = false;
  watchReads = () {
    final directories = <String>{};
    final trees = [
      if (reads.hasUnknown)
        for (final root in reads.roots) (ReadKind.tree, root),
    ];
    for (final (kind, path) in reads.paths.followedBy(trees)) {
      if (Platform.isLinux) {
        final closest = _closestDirectory(kind == ReadKind.path ? File(path).parent.path : path);
        directories.add(closest);
        if (kind == ReadKind.tree && closest == path) {
          directories.addAll(_directoriesBelow(path, reads.isInScope));
        }
      } else if (!watchedDirectories.any((it) => path == it || path.startsWith(withSeparator(it)))) {
        directories.addAll(reads.roots.where((it) => path == it || path.startsWith(withSeparator(it))));
      }
    }
    final added = directories.difference(watchedDirectories).where((it) => Directory(it).existsSync()).toSet();
    for (final directory in added) {
      watchedDirectories.add(directory);
      subscriptions.add(
        Directory(directory)
            .watch(recursive: !Platform.isLinux)
            .listen(
              onChange,
              // Linux limits how many directories a user can watch.
              onError: (Object error) {
                if (!isWatchErrorReported) {
                  isWatchErrorReported = true;
                  prompt.log('Can not watch ${_relative(directory)} and maybe more: $error');
                }
              },
              // Deleted, it can come back.
              onDone: () => watchedDirectories.remove(directory),
            ),
      );
    }
    // Those saved during the run, before the watch.
    for (final (_, path) in added.isEmpty ? const <(ReadKind, String)>[] : reads.paths.toList()) {
      final isAdded = added.any((it) => path.startsWith(withSeparator(it)));
      if (isAdded && (_changedAt(path)?.isAfter(runStart) ?? false)) {
        onPathChange(path, isStructural: !olderReads.contains(path) && !handledChanges.containsKey(path));
      }
    }
    // Snapshot content digests of read files that existed untouched since
    // before the run started, so future no-op rewrites are ignored without
    // swallowing events from this run that are still in flight.
    for (final (kind, path) in reads.paths) {
      if (kind != ReadKind.path || readChanges.containsKey(path) || readDigests.containsKey(path)) {
        continue;
      }
      final changedAt = _changedAt(path);
      if (changedAt == null || !changedAt.isBefore(runStart)) {
        continue;
      }
      olderReads.add(path);
      // Windows tells whole seconds only.
      if (changedAt.isBefore(runStart.subtract(const Duration(seconds: 1)))) {
        if (digestOfFile(path) case final digest?) {
          readDigests[path] = digest;
        }
      }
    }
  };

  watchNewRoots();

  // A save is several file events, on macOS and on Windows. The hint is
  // printed once until it changes.
  String? pubGetHint;
  void onDependencies(FileSystemEvent event) {
    final name = baseName(event.path);
    if (name == 'pubspec.yaml' || name == 'pubspec_overrides.yaml') {
      // pub get then rewrites the package config, which restarts.
      try {
        checkPackageConfigCurrent(packageConfig: packageConfigPath, package: Directory.current.path);
        pubGetHint = null;
      } on UsageException catch (error) {
        if (error.message != pubGetHint) {
          prompt.log(error.message);
        }
        pubGetHint = error.message;
      }
      return;
    }
    if (name == 'pubspec.lock' || name == 'package_config.json') {
      if (!done.isCompleted) {
        prompt.log('$name changed, restarting.');
        done.complete(true);
      }
    }
  }

  var quits = false;
  input
    ..onData((line) {
      if (stdin.hasTerminal && stdin.echoMode) {
        prompt.typed(line);
      }
      if (line == 'q') {
        // Also while the last run before a restart goes on.
        quits = true;
        activeRun?.cancel('quit');
        if (!done.isCompleted) {
          done.complete(false);
        }
        return;
      }
      if (done.isCompleted) {
        filter = _filterFrom(line, filter);
        return;
      }
      if (activeRun != null && !activeRun!.isCancelled) {
        activeRun!.cancel(line.isEmpty ? 'rerun requested' : 'filter changed');
      }
      serialize(() async {
        // Not before, a run that is still going has the filter before.
        filter = _filterFrom(line, filter);
        if (hasOldAssets) {
          restartWorkers();
          return;
        }
        carriedFiles.clear();
        takeReaders(null);
        await whileTestsRun(() async {
          if (needsNewWorkers) {
            await redeclare();
          }
          logRun(switch (line) {
            '' => 'Rerun requested',
            'a' => 'All tests requested',
            _ => 'Filter "$line" requested',
          });
          await runAndUpdateGraph();
        });
      });
    })
    ..resume();
  // After the watches and the keys, to notice both during it.
  serialize(() async {
    logRun('Watch started');
    if (options.skipUnchanged && unchanged.reasons.isNotEmpty) {
      prompt.log(unchanged.describeRunning());
    }
    if (unchanged.skipped.isEmpty) {
      await runAndUpdateGraph();
    } else {
      bool isLeft(String name) =>
          (filter == null || name.contains(filter!)) && !unchanged.skipped.containsKey(splitTestName(name).$1);
      prompt.log(unchanged.describeSkipped());
      if (names.any(isLeft)) {
        await runAffected(testFiles.where((it) => !unchanged.skipped.containsKey(it)).toSet());
      } else {
        logNoRun('nothing to run  (filter: ${filter ?? 'all'})${overallState()}');
        watchReads();
      }
      if (!done.isCompleted) {
        await updateGraph(null, const {});
      }
    }
    // macOS also reports changes from shortly before the watch.
    changed.removeWhere((it) => compiled.containsKey(it) && _contentOf(it) == compiled[it]);
  });
  await busy;
  isWatching = true;

  // In a pub workspace the package's own pubspec sits apart from the lockfile.
  if (File(lockfilePath).absolute.parent.path != Directory.current.path) {
    subscriptions.add(Directory.current.watch().listen(onDependencies));
  }
  subscriptions
    ..add(File(lockfilePath).parent.watch().listen(onDependencies))
    ..add(File(packageConfigPath).parent.watch().listen(onDependencies));
  // A log gets it right after the first run.
  if (queued == 0 || !isInteractiveTerminal()) {
    showPrompt();
  }

  final restart = await done.future;
  prompt.hide();
  input.pause();
  debounce?.cancel();
  for (final subscription in subscriptions) {
    await subscription.cancel();
  }
  await busy;
  await pool.exit();
  await compiler.quit();
  return (filter: filter, restart: restart && !quits);
}

/// Formats the aggregate `  => ...` suffix for a `--watch` log summary line.
String formatWatchOverallState({
  required Iterable<String> names,
  required String? filter,
  required Map<String, TestOutcome> outcomes,
  required Set<String> failedTearDowns,
  required int unloadedFiles,
}) {
  final matching = {
    for (final name in names)
      if (filter == null || name.contains(filter)) name,
  };
  final unloadedNote = unloadedFiles > 0
      ? '$unloadedFiles ${unloadedFiles == 1 ? 'test file does' : 'test files do'} not load'
      : null;
  if (matching.isEmpty) {
    if (unloadedNote != null) {
      return '  => $unloadedNote';
    }
    return names.isEmpty ? '  => no tests' : '  => no matching tests';
  }
  // Some never ran, like those of another shard.
  if (!matching.every(outcomes.containsKey)) {
    return '';
  }
  var passed = 0;
  var failed = 0;
  var skipped = 0;
  var flaky = 0;
  for (final name in matching) {
    switch (outcomes[name]!) {
      case TestOutcome.passed:
        passed++;
      case TestOutcome.failed:
        failed++;
      case TestOutcome.skipped:
        skipped++;
      case TestOutcome.flaky:
        flaky++;
    }
  }
  final files = {for (final name in matching) splitTestName(name).$1};
  final tearDowns = failedTearDowns.intersection(files).length;
  final String state;
  if (skipped > 0 || flaky > 0) {
    state = [
      if (passed > 0) '$passed passed',
      if (failed > 0) '$failed failed',
      if (skipped > 0) '$skipped skipped',
      if (flaky > 0) '$flaky flaky',
    ].join(', ');
  } else if (failed == 0) {
    state = matching.length == 1 ? '1 test passes' : 'all ${matching.length} tests pass';
  } else {
    state = matching.length == 1 ? '1 test fails' : '$failed of ${matching.length} tests fail';
  }
  return ['  => $state', if (tearDowns > 0) '$tearDowns tearDownAll failed', ?unloadedNote].join(', ');
}

/// Like `12:16:42`.
String _timeOfDay() {
  String two(int it) => '$it'.padLeft(2, '0');
  final now = DateTime.now();
  return '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
}

/// How a file changed that tests can read: with everything below it, when the
/// event arrived, its stat time, and whether the file already existed before.
typedef _ReadChange = ({bool isStructural, bool isDirectory, DateTime eventAt, DateTime? changedAt, bool wasExisting});

/// When the file at [path] got its content or its place, see [_timesOf].
DateTime? _changedAt(String path) {
  final times = _timesOf(path);
  if (times == null) {
    return null;
  }
  // A file moved here keeps when it was modified.
  return times.changed.isAfter(times.modified) ? times.changed : times.modified;
}

/// Null when the file at [path] is gone, or a symlink, as the times are those
/// of the file it leads to. On Windows, `changed` is when it was created.
({DateTime modified, DateTime changed})? _timesOf(String path) {
  if (FileSystemEntity.isLinkSync(path)) {
    return null;
  }
  final stat = FileStat.statSync(path);
  if (stat.type == FileSystemEntityType.notFound) {
    return null;
  }
  return (modified: stat.modified, changed: stat.changed);
}

/// [path], or the closest directory above it that exists.
String _closestDirectory(String path) {
  var it = path;
  while (!Directory(it).existsSync() && it != File(it).parent.path) {
    it = File(it).parent.path;
  }
  return it;
}

/// The directories below [path] that are [isInScope], without those behind
/// symlinks.
Iterable<String> _directoriesBelow(String path, bool Function(String path) isInScope) sync* {
  final List<FileSystemEntity> entities;
  try {
    entities = Directory(path).listSync(followLinks: false);
  } on FileSystemException {
    // Gone by now, or not readable.
    return;
  }
  for (final directory in entities.whereType<Directory>()) {
    if (isInScope(directory.path)) {
      yield directory.path;
      yield* _directoriesBelow(directory.path, isInScope);
    }
  }
}

/// [path] from the project, when it is in there.
String _relative(String path) {
  final project = withSeparator(Directory.current.path);
  return path.startsWith(project) ? path.substring(project.length).replaceAll(r'\', '/') : path;
}

String? _contentOf(String path) => File(path).existsSync() ? File(path).readAsStringSync() : null;

/// Directories to watch recursively for [sourcePaths]: each compiled package's
/// root, the directory of each compiled file outside any package (such as test
/// files anywhere in the project), and [extraDirectories] (such as assets),
/// leaving out [generatedDirectory] (`build/hottest`) and any directory already
/// inside another root.
Set<String> watchRoots(
  Iterable<String> sourcePaths, {
  required String? Function(String path) packageRootOf,
  required String generatedDirectory,
  Iterable<String> extraDirectories = const [],
}) {
  final generated = withSeparator(generatedDirectory);
  final candidates = <String>{for (final directory in extraDirectories) withoutSlash(directory)};
  for (final path in sourcePaths) {
    final packageRoot = packageRootOf(path);
    if (packageRoot != null) {
      candidates.add(withoutSlash(packageRoot));
      continue;
    }
    if (path.startsWith(generated)) {
      continue;
    }
    candidates.add(withoutSlash(File(path).parent.path));
  }
  // Shortest paths first so a parent root drops its subdirectories.
  final sorted = candidates.toList()..sort((a, b) => a.length.compareTo(b.length));
  final roots = <String>{};
  for (final root in sorted) {
    if (roots.any((parent) => root.startsWith(withSeparator(parent)))) {
      continue;
    }
    roots.add(root);
  }
  return roots;
}

/// Why a watch session [started] that many workers, on [processors] cores,
/// which a container can limit to a part of one.
String workerCountReason(Options options, {required int started, required double processors}) {
  if (started < options.workers) {
    return 'free memory allows no more, ${options.workers} otherwise';
  }
  if (!options.autoScaleWorkers) {
    return 'set by --workers';
  }
  final cores = '${formatCores(processors)} ${processors == 1 ? 'core' : 'cores'}';
  // One core is too few to adapt.
  return '$cores${processors <= 1 ? '' : ', adapts to 80% CPU'}, -j sets a maximum';
}
