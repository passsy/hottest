import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/analysis.dart';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/compile/fingerprint.dart';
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
import 'package:hottest/src/run/directory_watches.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/import_graph.dart';
import 'package:hottest/src/run/project_analysis.dart';
import 'package:hottest/src/run/read_reruns.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/saved_results.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

// Keep the helper across watch session restarts.
Analysis? _watchAnalysis;

/// Keeps compiler and workers alive and hot reloads source changes.
///
/// Watches every package the tests compile from: this project, path
/// dependencies, the pub cache and the Flutter SDK. A changed lockfile or
/// package config restarts compiler and workers.
Future<void> runWatch(Options options) async {
  final inputClosed = Completer<void>();
  // Paused between sessions, so what is typed then waits for the next one.
  final input =
      stdin
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            null,
            onDone: () {
              _keepStdinOpen();
              inputClosed.complete();
            },
          )
        ..pause();
  var filter = options.name;
  final dill = watchDill();
  var isQuitting = false;
  var isOutputClosed = false;

  /// Exits without waiting for the running tests.
  Future<void> quitNow(int code) async {
    if (isQuitting) {
      return;
    }
    isQuitting = true;
    try {
      // First, the others can fail.
      await Worker.killAll();
      deleteOwnKernels(dill);
      if (!isOutputClosed) {
        clearScreen();
        if (!isInteractiveTerminal()) {
          // Whoever waits for the end of the run in the log.
          stdout.writeln('${_timeOfDay()}  stopped');
        }
        await stdout.flush();
      }
    } finally {
      exit(code);
    }
  }

  // Nobody reads the output anymore, as with `| head -1`. The code is that of
  // a program that SIGPIPE ends.
  for (final sink in [stdout, stderr]) {
    unawaited(
      sink.done.then(
        (_) {},
        onError: (_) {
          isOutputClosed = true;
          return quitNow(141);
        },
      ),
    );
  }
  ProcessSignal.sigint.watch().listen((_) => quitNow(130));
  // Windows has none.
  if (!Platform.isWindows) {
    ProcessSignal.sigterm.watch().listen((_) => quitNow(143));
  }
  var isRestart = false;
  try {
    while (true) {
      ({String? filter, bool restart}) session;
      try {
        session = await watchSession(options, input, filter, dill);
      } on CompileError catch (error) {
        // Without an input nobody can press Enter.
        if (!isRestart || isQuitting || inputClosed.isCompleted) {
          rethrow;
        }
        stdout.writeln(error);
        const message = 'compile failed, fix the error and press Enter.';
        stdout.writeln(isInteractiveTerminal() ? '$message q or Ctrl+C quits.' : '${_timeOfDay()}  done: $message');
        final line = await Future.any([_nextLine(input), inputClosed.future.then((_) => null)]);
        if (line == null) {
          rethrow;
        }
        session = (filter: _filterFrom(line, filter), restart: line != 'q');
      } on AssetBundleError catch (error) {
        if (!isRestart || isQuitting) {
          rethrow;
        }
        stdout.writeln(error.message);
        const message = 'bundling the assets failed, waiting for a change of the assets or the pubspec.';
        if (isInteractiveTerminal()) {
          stdout.writeln('$message Enter tries again, q or Ctrl+C quits.');
        } else {
          stdout.writeln('${_timeOfDay()}  done: $message');
        }
        final typed = _nextLine(input);
        final line = await Future.any([typed, error.inputsChanged(cancelled: typed).then((_) => '')]);
        if (!input.isPaused) {
          input.pause();
        }
        session = (filter: _filterFrom(line, filter), restart: line != 'q');
      }
      isRestart = true;
      filter = session.filter;
      if (!session.restart) {
        break;
      }
    }
  } on Object catch (error, stackTrace) {
    if (isQuitting) {
      // Ctrl+C ended the compiler too, quitNow exits.
      await Completer<Never>().future;
    }
    // Before the log says that it stopped, both can go to one file.
    warn(switch (error) {
      UsageException() => error.message,
      CompileError() => '$error',
      _ => 'Unhandled exception:\n$error\n$stackTrace',
    });
    await quitNow(error is UsageException ? 64 : 255);
  }
  await quitNow(0);
}

/// Deletes the kernels of this process, unless the next session starts from
/// them, see [watchDill].
void deleteOwnKernels(File dill) {
  // Something like flutter clean can delete the directory meanwhile.
  if (dill.path == '$outDir/watch.dill' || !dill.parent.existsSync()) {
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

/// Source and asset directories kept across sessions under the read roots. A session
/// that started while one of them was gone still notices that it is back.
final sourceDirectories = <String>{};

/// The lockfile and package config, when they restarted a session because they
/// changed while its tests ran, as in [assetsChangedByRuns]. Until a run ends
/// that did not change them.
final dependenciesChangedByRuns = <String>{};

/// Takes the place of stdin once it ended, as with `< /dev/null`.
///
/// Dart closes it then, and the pipe to the next process it starts gets its
/// descriptor 0, which breaks that process: the compiler of a restart would
/// hang.
///
/// Another thread closes it, on a busy machine after its last event. Waits for
/// that without a break in which another process could start.
void _keepStdinOpen() {
  if (Platform.isWindows) {
    return;
  }
  final waited = Stopwatch()..start();
  while (_isStdinOpen() && waited.elapsed < const Duration(seconds: 1)) {
    sleep(const Duration(milliseconds: 1));
  }
  heldFiles.add(File('/dev/null').openSync());
}

bool _isStdinOpen() {
  const path = '/dev/fd/0';
  // Not opened when it is a pipe, which can wait for a writer.
  if (FileStat.statSync(path).type != FileSystemEntityType.notFound) {
    return true;
  }
  // Closed, or a device like /dev/null, whose type Dart does not know.
  try {
    File(path).openSync().closeSync();
    return true;
  } on FileSystemException {
    return false;
  }
}

/// Files this process keeps open while it runs: its locks, see [watchDill],
/// and what [_keepStdinOpen] opens.
final heldFiles = <RandomAccessFile>[];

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
    heldFiles.add(lock.openSync(mode: FileMode.append)..lockSync());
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
  // Read below for the last time.
  final dependenciesBefore = _dependencyContents();
  final packages = PackageConfig.load();
  final assets = AssetPackages(sdk, packages);
  if (!options.skipUnchanged) {
    SavedResults.invalidate();
  }

  status.show('running build hooks');
  await runBuildHooks(sdk);
  status.show('bundling assets');
  final bundled = await ensureTestAssets(sdk, assets);
  status.clear();
  if (bundled) {
    stdout.writeln('bundled assets');
  }
  final assetFiles = assetSources(assets).map((it) => File(it).absolute.path).toSet();
  final assetDirectories = withVariantDirectories({
    for (final file in assetFiles) File(file).parent.path,
    if (sdk.isFlutter) ...assets.declaredDirectories,
  });

  var phase = Stopwatch()..start();
  final analysis = _watchAnalysis ??= analysisFor(sdk)..warmUp();
  final arguments = await selectTestFiles(options, analysis);
  final testFiles = arguments.keys.toList();
  final saved = options.skipUnchanged ? SavedResults(sdk, options, packages, initialFilter) : null;
  final candidates = saved?.begin(testFiles) ?? const UnchangedFiles();
  final compileStart = DateTime.now();
  status.show('compiling ${testFiles.length} test files');
  final (:compiler, :entry, :broken, :isEntryIntact) = await compileTestFiles(
    sdk,
    dill,
    options,
    testFiles,
    arguments: arguments,
  );
  saved?.compiled(compiler.sourcePaths);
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
  final isPinned = saved?.isPinned ?? pinnedPaths(sdk, pubCache: packages.pubCache);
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
      if (!isPinned(path) && !path.startsWith(generatedDirectory)) {
        if (_contentOf(path) case final source?) {
          remember(path, source);
        }
      }
    }
  }

  readNewSources();
  final reads = fileReads = FileReads(
    saved?.roots ??
        [
          Directory.current.path,
          for (final package in packages.packages)
            if (!isPinned(package.lib)) package.root,
        ],
  );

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
  // Before the workers declare the tests, a save from now on counts.
  final readReruns = ReadReruns(
    reads: reads,
    windows: runWindows,
    testFiles: testFiles.toSet().difference(broken.keys.toSet()),
    configOf: configOf,
    isAsCompiled: (path) => compiled.containsKey(path) && _contentOf(path) == compiled[path],
  );
  List<String> names = await readReruns.declare(({required inNewWorkers}) => pool.start());
  knownFailures.retainTests(pool.declarations, unloaded: {...broken.keys, ...pool.undeclarable.keys});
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
  // Only once, a save can leave the pubspec without a name for a moment.
  final package = packageName();

  /// Starts the log of a run with the time and what caused it.
  void logRun(String cause) {
    prompt.hide();
    prompt.log('${_timeOfDay()}  $cause');
  }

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
  // The one that the user asked for last, which [filter] becomes when its run
  // starts. A restart before that continues with it.
  var requestedFilter = initialFilter;
  String enterRunsAll() => switch (filter) {
    // Nobody is there to press it.
    _ when !stdout.hasTerminal => '',
    null => ' Enter runs all tests.',
    _ => ' Enter runs all matching tests, a runs all tests.',
  };
  // Failures persist through partial runs.
  final failedTests = <TestId>{};
  final failedHooks = <({String file, String name, bool setup})>{};
  final testOutcomes = <TestId, TestOutcome>{};

  // Set once the initial run completes, from when on the prompt is shown.
  bool isWatching = false;
  // Runs write per-test failure logs here instead of dumping stack traces.
  // Empty folder == no current failures.
  final failureLogs = FailureLogs()..clearAll();
  // Soft-cancellation handle for the currently running pool.runAll, if any.
  RunCancellation? activeRun;
  final interruptStreaks = InterruptStreaks();
  // Whether an asset or a dependency changed that the session did not restart
  // for.
  var needsRestart = false;
  // Whether a change interrupts the active run.
  bool isInterruptible = true;
  // Files left unrun when a run was soft-cancelled.
  final carriedFiles = <String>{};
  // Assigned below, after onChange, which it registers. Returns the directories
  // that it added.
  late final Set<String> Function() watchReads;
  late final void Function(String path, {required bool isStructural, DateTime? eventAt}) onMissedChange;

  final done = Completer<bool>();
  Future<void> busy = Future<void>.value();
  final watchedRoots = <String>{};
  void showPrompt() {
    if (isWatching && !done.isCompleted) {
      prompt.show(
        'Watching $package (${watchedRoots.length} package roots). '
        '${stdout.hasTerminal ? 'Enter reruns, a + Enter runs all tests, q + Enter or Ctrl+C quits, any other text filters by name.' : 'Each run ends with a line that says done.'}',
      );
    }
  }

  Timer? debounce;
  Timer? dependencyDebounce;
  int queued = 0;
  // Those of them that the user asked for with a key.
  int requests = 0;

  /// Logs what [owedDone] holds, unless something still waits that comes back
  /// here.
  void logOwedDone() {
    final isSettled = !(debounce?.isActive ?? false) && !(dependencyDebounce?.isActive ?? false);
    if (owedDone case final text? when queued == 0 && isSettled && !done.isCompleted) {
      owedDone = null;
      prompt.log('${_timeOfDay()}  done: $text');
    }
  }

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
            logOwedDone();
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

  String nameOfRead(ChangedRead read, {bool capitalize = false}) {
    return formatChangedRead(_relative(read.path), isInDirectory: read.isInDirectory, capitalize: capitalize);
  }

  Set<String> namesOf(Iterable<ChangedRead> changed) => {for (final read in changed) nameOfRead(read)};

  /// The state of all tests that match the filter after a run of only some,
  /// where the others still have the result of an earlier run.
  String overallState() => formatWatchOverallState(
    tests: pool.declarations,
    filter: filter,
    selectsTags: options.selectsTags,
    outcomes: testOutcomes,
    failedHooks: failedHooks,
    unloadedFiles: {...broken.keys, ...pool.undeclarable.keys}.length,
  );

  /// Returns a short reason to soft-cancel the active run when a real change
  /// that just settled supersedes it.
  String? softCancelReason() {
    if (activeRun == null || activeRun!.isCancelled || !isInterruptible) {
      return null;
    }
    for (final path in changed) {
      if ((pending.isNotEmpty || isSource(path)) &&
          (!compiled.containsKey(path) || _contentOf(path) != compiled[path])) {
        // Don't interrupt while a currently running test is actively writing
        // a Dart file via dart:io (it may be writing the same content in parts).
        if (changedInRun.contains(path) && runWindows.isAnySourceActive(reads.namersOf(path))) {
          continue;
        }
        return '${baseName(path)} changed';
      }
    }
    if (readReruns.interruptingRead case final read?) {
      return '${nameOfRead(read)} changed';
    }
    return null;
  }

  void skipRestart(String path) {
    if (!needsRestart) {
      prompt.log(
        '${baseName(path)} changed again while tests ran, not restarting.'
        '${stdout.hasTerminal ? ' Enter restarts with it.' : ''}',
      );
    }
    needsRestart = true;
  }

  /// Restarts when the lockfile or the package config changed.
  void checkDependencies() {
    final contents = _dependencyContents();
    // Written again as it was, or changed shortly before the watch, which
    // macOS also reports.
    final changed = [
      for (final MapEntry(key: path, value: content) in contents.entries)
        if (content != dependenciesBefore[path]) path,
    ];
    if (changed.isEmpty || done.isCompleted) {
      logOwedDone();
      return;
    }
    final ofRun = changed.where(readReruns.isOfRun).toSet();
    if (ofRun.length == changed.length && ofRun.every(dependenciesChangedByRuns.contains)) {
      skipRestart(changed.first);
      logOwedDone();
      return;
    }
    dependenciesChangedByRuns
      ..removeAll(changed)
      ..addAll(ofRun);
    prompt.log('${baseName(changed.first)} changed, restarting.');
    restartWorkers();
  }

  /// Not at once, a write is several events and the file is empty first.
  void checkDependenciesSoon() {
    dependencyDebounce?.cancel();
    dependencyDebounce = Timer(const Duration(milliseconds: 100), checkDependencies);
  }

  // Only the initial run has a fresh program. A hot reload may retain state.
  UnchangedFiles reused = const UnchangedFiles();
  bool firstRun = true;
  bool canSave = false;

  /// Runs the tests of [files], or all, that match the filter.
  ///
  /// Returns the selected files whose tests did not all finish (non-empty when
  /// soft-cancelled) and whether the run was soft-cancelled.
  Future<({Set<String> incompleteFiles, bool cancelled})> runSelected({Set<String>? files}) async {
    final initial = firstRun;
    firstRun = false;
    if (!initial) {
      SavedResults.invalidate();
    }
    final targets = files ?? testFiles;
    final unknownBefore = filter == null ? reads.unknownOf(targets) : const <String>{};
    if (filter == null) {
      reads.forgetUnknown(targets);
    }
    final expectedCounts = <String, int>{};
    for (final index in selectTests(pool.declarations, filter, files: files, options: options)) {
      expectedCounts.update(pool.declarations[index].file, (n) => n + 1, ifAbsent: () => 1);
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
    isInterruptible = interruptStreaks.canInterrupt(expectedCounts.keys);
    if (queued > 1) {
      // Another change waits already, this run would be of the code before it.
      if (softCancelReason() ?? (requests > 0 ? 'rerun requested' : null) case final reason?) {
        cancellation.cancel(reason);
      }
    }
    final results = await readReruns.run(
      () async {
        try {
          return await pool
              .runAll(
                names,
                filter,
                files: files,
                resourceMonitor: monitor,
                cancel: cancellation,
                windows: runWindows,
                failureLogs: failureLogs,
                clock: stopwatch,
              )
              .whenComplete(monitor.stop);
        } finally {
          stopwatch.stop();
          if (identical(activeRun, cancellation)) {
            activeRun = null;
          }
        }
      },
      watchReads: watchReads,
      onChange: onMissedChange,
    );
    final completedCounts = <String, int>{};
    for (final index in results.keys) {
      final file = pool.declarations[index].file;
      completedCounts.update(file, (n) => n + 1, ifAbsent: () => 1);
    }
    final incompleteFiles = {
      for (final MapEntry(key: file, value: expected) in expectedCounts.entries)
        if ((completedCounts[file] ?? 0) < expected || cancellation.incompleteFiles.contains(file)) file,
      // Without the recheck that can show that they are flaky.
      for (final index in cancellation.skippedRechecks)
        if (results[index] case final result? when result.ranAlone || result.infraFailure)
          pool.declarations[index].file,
    };
    interruptStreaks.addRun(
      expectedCounts.keys,
      interrupted: cancellation.isCancelled ? incompleteFiles : const {},
      started: {...completedCounts.keys, ...cancellation.killedFiles},
    );
    if (cancellation.isCancelled && unknownBefore.isNotEmpty) {
      for (final file in unknownBefore) {
        if (incompleteFiles.contains(file)) {
          reads.addUnknown(file);
        }
      }
    }
    if (!needsRestart) {
      final contents = _dependencyContents();
      final isOutdated = contents.entries.any((it) => it.value != dependenciesBefore[it.key]);
      if (isOutdated && !(dependencyDebounce?.isActive ?? false)) {
        // The event is still to come, and this run is not done before.
        checkDependenciesSoon();
      }
      if (!cancellation.isCancelled) {
        // No test of this run changes them, so the next change is the user's.
        dependenciesChangedByRuns.removeWhere((path) => contents[path] == dependenciesBefore[path]);
      }
    }
    if (options.timelinePath case final path?) {
      writeTimeline(path, pool.timeline, monitor, pool.workersUsed);
    }
    final keys = testIds(pool.declarations);
    final ran = {for (final index in results.keys) keys[index]};
    final ranFiles = {for (final index in results.keys) pool.declarations[index].file};
    final suiteHooks = pool.hooks.take();
    final reported = suiteHooks.where((h) => h.preventsReuse).toList();
    final failures = reported.where((h) => h.failed).toList();
    final flakyHooks = reported.length - failures.length;
    for (final file in ranFiles) {
      failureLogs.clearHookFailures(file);
    }
    reportHookFailures(reported, pool.declarations, results, failureLogs: failureLogs);
    final crashedTearDowns = reportTearDownCrashes(failureLogs: failureLogs);
    for (final file in ranFiles) {
      if (!crashedTearDowns.contains(file)) {
        failureLogs.clearTearDownCrash(file);
      }
    }
    if (initial && canSave && !cancellation.isCancelled) {
      saved!.finish(
        declarations: pool.declarations,
        results: results,
        uncertain: {...broken.keys, ...pool.undeclarable.keys, ...reported.map((h) => h.file), ...crashedTearDowns},
        reads: reads,
        graph: graph,
        reused: reused,
      );
    }
    final failed = results.values.where((r) => r.outcome == TestOutcome.failed).length + failures.length;
    final flaky = results.values.where((r) => r.outcome == TestOutcome.flaky).length;
    final skipped = results.values.where((r) => r.skipped).length;
    final summary = summaryLine(
      passed: results.length + failures.length - failed - flaky - skipped,
      failed: failed,
      skipped: skipped,
      flaky: flaky + flakyHooks,
      took: stopwatch.elapsed,
      workers: pool.workersUsed,
      color: isInteractiveTerminal(),
    );
    final scope = files == null ? '' : '  (${ranFiles.length} of ${testFiles.length} test files)';
    // A cancelled run whose last tests ended in time is complete, unless it
    // did not get to recheck its failures.
    final isInterrupted =
        cancellation.isCancelled && (incompleteFiles.isNotEmpty || cancellation.skippedRechecks.isNotEmpty);
    final outdated = <String>[];
    if (!isInterrupted && (isLog || ranFiles.isNotEmpty)) {
      final ranPaths = {for (final file in ranFiles) ?testPaths[file]};
      for (final path in changed) {
        // One that did not compile runs once it does, also when it is undone.
        if (!pending.contains(path) && compiled.containsKey(path) && _contentOf(path) == compiled[path]) continue;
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
      outdated.addAll(namesOf(readReruns.outdatedFor(isLog ? testPaths.keys.toSet() : ranFiles)));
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
    // Enter runs the last code that compiled.
    final isOldCode = pending.isNotEmpty;
    final codeNote = isOldCode ? '  (old code, the last change does not compile)' : '';
    final end = '$summary$scope$note$codeNote$shownFilter';
    if (!isLog) {
      // Nothing else on the line shows that a mistyped tag matches no test.
      final isEmptyByTags = options.selectsTags && names.isEmpty && !isOldCode;
      prompt.log(isEmptyByTags ? '$end${overallState()}' : end);
    }

    failedTests
      ..removeAll(ran)
      ..retainAll(keys)
      ..addAll([
        for (final MapEntry(key: index, value: result) in results.entries)
          if (result.outcome == TestOutcome.failed) keys[index],
      ]);
    failedHooks
      ..removeWhere((h) => ranFiles.contains(h.file))
      ..addAll(failures.map((h) => (file: h.file, name: h.name, setup: h.setup)));
    if (files != null && !isInterrupted) {
      final matching = {
        for (final (index, name) in names.indexed)
          if (matchesName(name, filter)) keys[index],
      };
      final matchingFiles = {for (final id in matching) id.file};
      final notRun = [
        ...failedTests.where((it) => matching.contains(it) && !ran.contains(it)),
        ...failedHooks.where((h) => matchingFiles.contains(h.file) && !ranFiles.contains(h.file)),
      ];
      if (notRun.isNotEmpty) {
        prompt.log(
          '${notRun.length} ${notRun.length == 1 ? 'test' : 'tests'} failed before and did not run again, '
          'as the change does not affect them.${enterRunsAll()}',
        );
      }
    }
    for (final MapEntry(key: index, value: result) in results.entries) {
      testOutcomes[keys[index]] = result.outcome;
    }
    if (isLog) {
      // After interrupted and outdated another run follows, or owedDone.
      final state = isInterrupted
          ? 'interrupted'
          : outdated.isNotEmpty ||
                cancellation.isCancelled ||
                done.isCompleted ||
                (dependencyDebounce?.isActive ?? false)
          ? 'outdated'
          : 'done';
      final overall = isOldCode ? '' : overallState();
      owedDone = state == 'done' ? null : '$summary$scope$codeNote$shownFilter$overall';
      prompt.log('${_timeOfDay()}  $state: $end${state == 'done' ? overall : ''}');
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

  /// Says which test files do not rerun, and drops the fonts of all of them.
  void onTaken(ReadersToRun taken) {
    final (:files, :skipped, :configs) = taken;
    if (skipped.isNotEmpty) {
      final MapEntry(key: file, value: path) = skipped.entries.first;
      final more = skipped.length == 1 ? '' : ' and ${skipped.length - 1} more';
      prompt.log('$file$more did not rerun, though ${_relative(path)} changed while tests ran.${enterRunsAll()}');
    }
    if (files.isNotEmpty || skipped.isNotEmpty) {
      pool.replaceFontsOf({...files, ...skipped.keys, ...configs});
    }
  }

  /// Forgets the results of tests that are gone.
  void forgetUndeclared() {
    final declared = testIds(pool.declarations).toSet();
    failureLogs.retainTests(pool.declarations);
    knownFailures.retainTests(pool.declarations, unloaded: {...broken.keys, ...pool.undeclarable.keys});
    testOutcomes.removeWhere((name, _) => !declared.contains(name));
  }

  /// Declares the tests again, in new workers when they depend on a file that
  /// changed. False when the session needs to restart for it.
  Future<bool> redeclare() => readReruns.declare(({required inNewWorkers}) async {
    prompt.hide();
    SavedResults.invalidate();
    if (inNewWorkers) {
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
  });

  /// Runs the tests of [files], or all, for a change.
  Future<void> runAffected(Set<String>? files) async {
    bool isSelected(Declaration test) => matchesName(test.name, filter) && files!.contains(test.file);
    if (files == null || files.length == testFiles.length) {
      final (:incompleteFiles, :cancelled) = await runSelected();
      if (cancelled && incompleteFiles.isNotEmpty) {
        carriedFiles
          ..clear()
          ..addAll(incompleteFiles);
      }
    } else if (pool.declarations.any(isSelected)) {
      final (:incompleteFiles, :cancelled) = await runSelected(files: files);
      if (cancelled && incompleteFiles.isNotEmpty) {
        carriedFiles.addAll(incompleteFiles);
      }
    } else if (files.any(pool.undeclarable.containsKey)) {
      // Reported when it did not declare its tests.
      if (isLog) {
        final count = files.where(pool.undeclarable.containsKey).length;
        logNoRun('$count ${count == 1 ? 'test file does' : 'test files do'} not load');
      } else {
        prompt.log('');
      }
      readReruns.catchUp(watchReads: watchReads, onChange: onMissedChange);
    } else {
      final matching = files.isEmpty || filter == null ? '' : ' that matches the filter "$filter"';
      logNoRun('The change affects no test$matching.${enterRunsAll()}');
      if (!isLog) {
        prompt.log('');
      }
      // The change can be a new directory of a file that a test reads.
      readReruns.catchUp(watchReads: watchReads, onChange: onMissedChange);
    }
  }

  /// Runs the test files that read what changed, and those that an interrupted
  /// run left.
  Future<void> rerunReaders() => readReruns.rerunReaders(
    carried: {...carriedFiles},
    onTaken: onTaken,
    declareAgain: redeclare,
    run: (files, changed) async {
      carriedFiles.clear();
      final names = [for (final (index, read) in changed.indexed) nameOfRead(read, capitalize: index == 0)];
      logRun(names.isEmpty ? 'Continuing the interrupted run' : '${formatChangedNames(names)} changed');
      // As in affectedBy, a new test can move others into this shard.
      await runAffected(options.totalShards > 1 ? null : files);
    },
  );

  void onAssetChange(String path, {required bool isOfRun}) {
    final directory = File(path).parent.path;
    if (!isOfRun) {
      assetsChangedByRuns.remove(path);
      if (!assetFiles.contains(path)) {
        assetsChangedByRuns.remove(directory);
      }
    } else if (assetsChangedByRuns.contains(path) ||
        (!assetFiles.contains(path) && assetsChangedByRuns.contains(directory))) {
      skipRestart(path);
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

  Future<Set<String>> selectedTests() async {
    try {
      return (await selectTestFiles(options, analysis)).keys.map(pathOf).toSet();
    } on TestAnnotationException catch (error) {
      prompt.log(error.message);
      return knownTests;
    } on Exception {
      // A test file given on the command line is gone. Keep the current tests.
      return knownTests;
    }
  }

  /// Notes the test files that are [gone], and of [paths] those that are new
  /// or did not compile when the session started.
  Future<void> findOtherTestFiles(Set<String> paths, Set<String> gone) async {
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
    final selected = await selectedTests();
    hasOtherTestFiles |=
        selected.isNotEmpty && (selected.length != knownTests.length || !selected.containsAll(knownTests));
  }

  void restartForTestFiles() {
    prompt.log('Test files were added, removed or fixed, restarting.');
    restartWorkers();
  }

  // Assigned below, after onChange, which it registers.
  late final void Function() watchNewRoots;

  /// Handles a change of [path]. When it came or went with a [replaced]
  /// directory, that has a change of its own, which reruns what reads [path].
  void onPathChange(
    String path, {
    bool isStructural = false,
    bool isDirectory = false,
    DateTime? eventAt,
    String? replaced,
  }) {
    if (done.isCompleted) {
      return;
    }
    // A file keeps its times when its directory moves.
    final isOfRun = readReruns.isOfRun(replaced ?? path);
    // Workers and the asset bundle cache assets, a restart rebundles them.
    // A new file in an asset directory may be a new asset.
    final isAsset = assetFiles.contains(path) || assetDirectories.contains(File(path).parent.path);
    if (isAsset) {
      onAssetChange(path, isOfRun: isOfRun);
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
    final canBeRead =
        replaced == null &&
        readReruns.add(path, isStructural: isStructural, isDirectory: isDirectory, eventAt: eventAt);
    if (isDart || isTestDirectory) {
      final file = File(path).absolute.path;
      if (isOfRun && !(changed.contains(file) && !changedInRun.contains(file))) {
        changedInRun.add(file);
      } else {
        changedInRun.remove(file);
      }
      changed.add(file);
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
        if (changed.isEmpty) {
          if (!failedBefore) {
            await rerunReaders();
            return;
          }
          if (!readReruns.hasReaders) {
            // The carried tests would run the code of before.
            return;
          }
        }
        for (final path in changed) {
          pending
            ..add(path)
            ..addAll(sourcesOfFile[realPath(path)] ?? const {});
        }
        changed.clear();
        final gone = goneTests();
        await findOtherTestFiles(pending, gone);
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
          await rerunReaders();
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
        final changedReads = readReruns.changedReads(except: paths);
        final taken = readReruns.take(files);
        onTaken(taken);
        contents.forEach(remember);
        readNewSources();
        await readReruns.whileTestsRun(() async {
          if (!await redeclare()) {
            return;
          }
          files?.addAll(taken.files);
          watchNewRoots();
          // One file can have several paths through symlinks.
          final sources = {for (final path in paths) realPath(path): _relative(path)};
          final readNames = namesOf(changedReads);
          final changedNames = {...shortNames(sources.values.toSet(), taken: readNames), ...readNames};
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

  /// Handles the files in [directories] that changed while nothing watched
  /// them, as [path], which is one of them or above them, came or went.
  void onReplaced(String path, Set<String> directories) {
    if (done.isCompleted) {
      return;
    }
    // For tests that read or list something below it, and gone test files.
    onPathChange(path, isStructural: true, isDirectory: true);
    bool isAsCompiled(String file) {
      final sources = {if (compiled.containsKey(file)) file, ...?sourcesOfFile[realPath(file)]};
      return sources.isNotEmpty &&
          sources.every((it) => _contentOf(it) == compiled[it] && !changed.contains(it) && !pending.contains(it));
    }

    // A directory above a path dependency has no readers of its own.
    final replaced = reads.isInScope(path) ? path : null;
    final below = withSeparator(path);
    final files = {
      // Not the assets, a restart would fail until they are back.
      for (final file in {...compiled.keys, ...sourcesOfFile.keys})
        if (file.startsWith(below) && !File(file).existsSync()) file,
      for (final directory in directories) ..._filesIn(directory),
    };
    for (final file in files) {
      if (!isAsCompiled(file)) {
        onPathChange(file, isStructural: true, replaced: replaced);
      }
    }
  }

  bool isWatchErrorReported = false;
  void onWatchError(String directory, Object error) {
    // Linux limits how many directories a user can watch.
    if (!isWatchErrorReported) {
      isWatchErrorReported = true;
      prompt.log('Can not watch ${_relative(directory)} and maybe more: $error');
    }
  }

  // inotify watches no subdirectories, and Directory.watch on Linux then
  // only reports the files right in a root, none in lib. Each directory
  // of a compiled source or an asset gets a watch of its own instead,
  // which are the only files onChange acts on.
  final directoryWatches = Platform.isLinux
      ? DirectoryWatches(roots: reads.roots, onEvent: onChange, onReplaced: onReplaced, onError: onWatchError)
      : null;
  // Watched with their subdirectories, elsewhere.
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
    if (directoryWatches != null) {
      sourceDirectories.addAll([
        for (final path in paths)
          if (!path.startsWith(generatedDirectory)) File(path).parent.path,
        ...assetDirectories,
        for (final link in links.keys) File(link).parent.path,
      ]);
      directoryWatches.add(sourceDirectories);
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
  watchReads = () {
    final directories = <String>{};
    final trees = [
      if (reads.hasUnknown)
        for (final root in reads.roots) (ReadKind.tree, root),
    ];
    for (final (kind, path) in reads.paths.followedBy(trees)) {
      if (directoryWatches != null) {
        final closest = _closestDirectory(kind == ReadKind.path ? File(path).parent.path : path);
        directories.add(closest);
        if (kind == ReadKind.tree && closest == path) {
          directories.addAll(_directoriesBelow(path, reads.isInScope));
        }
      } else if (!watchedDirectories.any((it) => path == it || path.startsWith(withSeparator(it)))) {
        directories.addAll(reads.roots.where((it) => path == it || path.startsWith(withSeparator(it))));
      }
    }
    if (directoryWatches != null) {
      return directoryWatches.add(directories);
    }
    final added = directories.difference(watchedDirectories).where((it) => Directory(it).existsSync()).toSet();
    for (final directory in added) {
      watchedDirectories.add(directory);
      subscriptions.add(
        Directory(directory)
            .watch(recursive: true)
            .listen(
              onChange,
              onError: (Object error) => onWatchError(directory, error),
              // Deleted, it can come back.
              onDone: () => watchedDirectories.remove(directory),
            ),
      );
    }
    return added;
  };
  onMissedChange = onPathChange;

  if (directoryWatches != null) {
    sourceDirectories.removeWhere(
      (directory) => !reads.roots.any((root) => directory == root || directory.startsWith(withSeparator(root))),
    );
  }
  final isRestart = sourceDirectories.isNotEmpty;
  watchNewRoots();
  // A test directory can come back between selection and the first watch.
  // Check the selection itself so excluded files never trigger a restart.
  if (directoryWatches != null && isRestart && (await selectedTests()).any((path) => !knownTests.contains(path))) {
    restartForTestFiles();
  }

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
      checkDependenciesSoon();
    }
  }

  void watchDependencies(Directory directory) {
    subscriptions.add(
      directory.watch().listen(onDependencies, onError: (Object error) => onWatchError(directory.path, error)),
    );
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
      final wanted = requestedFilter = _filterFrom(line, requestedFilter);
      if (done.isCompleted) {
        return;
      }
      if (activeRun != null && !activeRun!.isCancelled) {
        activeRun!.cancel(line.isEmpty ? 'rerun requested' : 'filter changed');
      }
      requests++;
      serialize(() async {
        requests--;
        // Not before, a run that is still going has the filter before.
        filter = wanted;
        if (requests > 0) {
          // The next one runs all tests too, with its filter.
          return;
        }
        if (needsRestart) {
          restartWorkers();
          return;
        }
        carriedFiles.clear();
        interruptStreaks.clear();
        await readReruns.rerunAll(
          onTaken: onTaken,
          declareAgain: redeclare,
          run: () {
            logRun(switch (line) {
              '' => 'Rerun requested',
              'a' => 'All tests requested',
              _ => 'Filter "$line" requested',
            });
            return runAndUpdateGraph();
          },
        );
      });
    })
    ..resume();
  // In a pub workspace the package's own pubspec sits apart from the lockfile.
  if (File(lockfilePath).absolute.parent.path != Directory.current.path) {
    watchDependencies(Directory.current);
  }
  // Absolute, as Linux names the files of a directory by the path of its first
  // watch, also for the watches of onChange.
  watchDependencies(File(lockfilePath).absolute.parent);
  watchDependencies(File(packageConfigPath).absolute.parent);
  // After the watches and the keys, to notice both during it.
  serialize(() async {
    logRun('Watch started');
    if (saved != null) {
      final isCompiledAsOnDisk =
          isEntryIntact &&
          broken.isEmpty &&
          pool.undeclarable.isEmpty &&
          !changedWhileCompiling(compiler.sourcePaths, compileStart) &&
          (!sdk.isFlutter || assetsUpToDate(assets)) &&
          saved.settled;
      if (isCompiledAsOnDisk && candidates.matches(pool.declarations, filter)) {
        reused = candidates;
        reused.restoreReads(reads);
        testOutcomes.addAll(reused.outcomes(pool.declarations, filter));
        canSave = true;
      }
    }
    if (canSave && reused.files.length < testFiles.length) {
      await updateGraph(null, const {});
    }
    if (reused.files.isEmpty) {
      await runAndUpdateGraph();
    } else {
      prompt.log(reused.describeSkipped());
      final left = testFiles.toSet().difference(reused.files.toSet());
      if (pool.declarations.any((test) => left.contains(test.file) && matchesName(test.name, filter))) {
        await runAffected(left);
      } else {
        saved!.finish(
          declarations: pool.declarations,
          results: const {},
          uncertain: const {},
          reads: reads,
          graph: null,
          reused: reused,
        );
        knownFailures.hasRun = true;
        logNoRun('nothing to run  (filter: ${filter ?? 'all'})${overallState()}');
        readReruns.catchUp(watchReads: watchReads, onChange: onMissedChange);
        await updateGraph(null, const {});
      }
    }
    firstRun = false;
    // macOS also reports changes from shortly before the watch.
    changed.removeWhere((it) => compiled.containsKey(it) && _contentOf(it) == compiled[it]);
  });
  await busy;
  isWatching = true;

  // A log gets it right after the first run.
  if (queued == 0 || !isInteractiveTerminal()) {
    showPrompt();
  }

  final restart = await done.future;
  prompt.hide();
  input.pause();
  debounce?.cancel();
  dependencyDebounce?.cancel();
  // A run that ends now can still add subscriptions.
  await busy;
  for (final subscription in subscriptions) {
    await subscription.cancel();
  }
  await directoryWatches?.cancel();
  await pool.exit();
  await compiler.quit();
  return (filter: requestedFilter, restart: restart && !quits);
}

/// Formats the aggregate `  => ...` suffix for a `--watch` log summary line.
String formatWatchOverallState({
  required List<Declaration> tests,
  required String? filter,
  required bool selectsTags,
  required Map<TestId, TestOutcome> outcomes,
  required Set<({String file, String name, bool setup})> failedHooks,
  required int unloadedFiles,
}) {
  final keys = testIds(tests);
  final matching = {
    for (final (index, test) in tests.indexed)
      if (matchesName(test.name, filter)) keys[index],
  };
  // Some never ran, like those of another shard.
  if (!matching.every(outcomes.containsKey)) {
    return '';
  }
  int passed = 0;
  int failed = 0;
  int skipped = 0;
  int flaky = 0;
  for (final id in matching) {
    switch (outcomes[id]!) {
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
  final selectedFiles = {for (final id in matching) id.file};
  final hooks = failedHooks.where((h) => selectedFiles.contains(h.file));
  return overallStateText(
    passed: passed,
    failed: failed,
    skipped: skipped,
    flaky: flaky,
    unloaded: unloadedFiles,
    setUps: hooks.where((h) => h.setup).length,
    tearDowns: hooks.where((h) => !h.setup).length,
    noMatch: tests.isNotEmpty || selectsTags,
  );
}

/// Like `12:16:42`.
String _timeOfDay() {
  String two(int it) => '$it'.padLeft(2, '0');
  final now = DateTime.now();
  return '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
}

/// [path], or the closest directory above it that exists.
String _closestDirectory(String path) {
  String it = path;
  while (!Directory(it).existsSync() && it != File(it).parent.path) {
    it = File(it).parent.path;
  }
  return it;
}

/// The paths of the files in [directory], none when it is gone.
List<String> _filesIn(String directory) {
  try {
    return [for (final file in Directory(directory).listSync().whereType<File>()) file.path];
  } on FileSystemException {
    return const [];
  }
}

/// The directories below [path] that are [isInScope], without hidden ones, see
/// [isVisibleBelow], and those behind symlinks.
Iterable<String> _directoriesBelow(String path, bool Function(String path) isInScope) sync* {
  final List<FileSystemEntity> entities;
  try {
    entities = Directory(path).listSync(followLinks: false);
  } on FileSystemException {
    // Gone by now, or not readable.
    return;
  }
  for (final directory in entities.whereType<Directory>()) {
    if (isInScope(directory.path) && !baseName(directory.path).startsWith('.')) {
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

String? _contentOf(String path) {
  try {
    return File(path).readAsStringSync();
  } on FileSystemException {
    return null;
  }
}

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

/// The contents of the lockfile and the package config, by path.
Map<String, String?> _dependencyContents() => {
  for (final path in [lockfilePath, packageConfigPath]) path: _contentOf(path),
};
