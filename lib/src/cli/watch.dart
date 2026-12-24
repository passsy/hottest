import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/compile/kernel_cache.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/build_hooks.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/project/test_assets.dart';
import 'package:hottest/src/project/test_files.dart';
import 'package:hottest/src/reads.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/report/timeline.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/import_graph.dart';
import 'package:hottest/src/run/project_analysis.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

/// Keeps compiler and workers alive and hot reloads source changes.
///
/// Watches every package the tests compile from: this project, path
/// dependencies, the pub cache and the Flutter SDK. A changed lockfile or
/// package config restarts compiler and workers.
Future<void> runWatch(Options options) async {
  final input = stdin.transform(utf8.decoder).transform(const LineSplitter()).asBroadcastStream();
  var filter = options.name;
  final dill = watchDill();
  while (true) {
    final session = await watchSession(options, input, filter, dill);
    filter = session.filter;
    if (!session.restart) {
      if (dill.path != '$outDir/watch.dill') {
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
      exit(0);
    }
  }
}

/// The changes hot reloaded into the workers of this watch session, in
/// order: copies of the deltas, as the compiler writes the next one to the
/// same file. A worker that starts later, like a fresh one for a test that
/// failed, starts from the kernel of the session and reloads these first, so
/// it runs the code as it is now.
final hotReloads = <String>[];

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

Future<({String? filter, bool restart})> watchSession(
  Options options,
  Stream<String> input,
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
  Stream<String> input,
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
  // Started now, it answers on the first save.
  final analysis = analysisFor(sdk)..warmUp();
  status.show('compiling ${testFiles.length} test files');
  final (:compiler, :entry, :broken) = await compileTestFiles(sdk, dill, options, testFiles);
  status.clear();
  stdout.writeln('compiled in ${phase.elapsedMilliseconds}ms');
  // shortcut: a broken file stays out until the watcher restarts.
  reportBroken(broken);
  final generatedDirectory = Directory.current.uri.resolve('$outDir/').toFilePath();
  // The compiled content of the project's files, path dependencies
  // included, to see what a change does to variables hot reload keeps.
  // The pub cache and the SDK would cost too much memory.
  final project = '${Directory.current.path}${Platform.pathSeparator}';
  final hosted = '${Platform.pathSeparator}hosted${Platform.pathSeparator}';
  bool isPinned(String path) =>
      path.contains(hosted) || (sdk.flutterRoot != null && path.startsWith(withSeparator(sdk.flutterRoot!)));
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
      final isOwn = path.startsWith(project) || !isPinned(path);
      if (isOwn && !path.startsWith(generatedDirectory)) {
        if (_contentOf(path) case final source?) {
          remember(path, source);
        }
      }
    }
  }

  readNewSources();
  final reads = fileReads = FileReads([
    Directory.current.path,
    for (final package in packages.packages)
      if (!isPinned(withSeparator(package.root))) package.root,
  ]);

  phase = Stopwatch()..start();
  status.show('starting workers');
  final stopwatch = Stopwatch();
  final pool = WorkerPool(
    sdk,
    dill,
    options,
    testFiles,
    timelineClock: options.timelinePath == null ? null : stopwatch,
  );
  var names = await pool.start();
  status.clear();
  reportBroken(pool.undeclarable, undeclarable: pool.undeclarable.keys.toSet());
  stdout.writeln('${pool.slots} workers ready in ${phase.elapsedMilliseconds}ms');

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

  var filter = initialFilter;
  String enterRunsAll() => 'Enter runs all ${filter == null ? '' : 'matching '}tests.';
  // Names of tests, and files for their tearDownAll, that failed in the last
  // run they were part of.
  final failedTests = <String>{};
  final failedTearDowns = <String>{};

  // Tests can write the files they read. Whether they run now, and when their
  // last run started and ended.
  var isRunning = false;
  var runStart = DateTime.now();
  var runEnd = runStart;
  // Assigned below, after onChange, which it registers.
  late final void Function() watchReads;

  /// Whatever changes during [body] can be the work of the tests, which also
  /// write files while they declare. Calls can nest.
  Future<T> whileTestsRun<T>(Future<T> Function() body) async {
    if (isRunning) {
      return body();
    }
    isRunning = true;
    runStart = DateTime.now();
    try {
      return await body();
    } finally {
      isRunning = false;
      runEnd = DateTime.now();
    }
  }

  /// Runs the tests of [files], or all, that match the filter.
  Future<void> runSelected({Set<String>? files}) async {
    if (filter == null) {
      reads.forgetUnknown(files ?? testFiles);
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
    final results = await whileTestsRun(
      () => pool.runAll(names, filter, files: files, resourceMonitor: monitor).whenComplete(monitor.stop),
    );
    stopwatch.stop();
    watchReads();
    if (options.timelinePath case final path?) {
      writeTimeline(path, pool.timeline, monitor, pool.workersUsed);
    }
    reportFailures(names, results, flutter: sdk.isFlutter);
    final tearDownFailures = takeTearDownFailures();
    reportTearDownFailures(tearDownFailures);
    reportTearDownCrashes();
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
    final ran = {for (final index in results.keys) names[index]};
    final ranFiles = {for (final name in ran) splitTestName(name).$1};
    final scope = files == null ? '' : '  (${ranFiles.length} of ${testFiles.length} test files)';
    stdout.writeln('$summary$scope  (filter: ${filter ?? 'all'})');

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
    if (files != null) {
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
        stdout.writeln(
          '${notRun.length} ${notRun.length == 1 ? 'test' : 'tests'} failed before and did not run again, '
          'as the change does not affect them. ${enterRunsAll()}',
        );
      }
    }
  }

  final done = Completer<bool>();
  var busy = Future<void>.value();
  void serialize(Future<void> Function() action) {
    busy = busy.then((_) => done.isCompleted ? null : action()).catchError((Object e, StackTrace s) {
      stderr.writeln('$e\n$s');
    });
  }

  final subscriptions = <StreamSubscription<Object?>>[];
  final watchedRoots = <String>{};
  // The paths that changed since the last reload started.
  final changed = <String>{};
  // Those that only changed while tests ran.
  final changedInRun = <String>{};
  // The paths a reload took from there, until the compiler accepts them. It
  // forgets them when the compile fails, also when another file fixes it.
  final pending = <String>{};
  void restartWorkers() {
    if (!done.isCompleted) {
      done.complete(true);
    }
  }

  /// What the compiler can know the file at [path] by. A test can import a
  /// file of lib/ by its path too, which is another library.
  Set<Uri> urisOf(String path) => {packages.importUri(path), File(path).absolute.uri};

  bool isSource(String path) => urisOf(path).any(compiler.sources.contains);

  Future<void> runAndUpdateGraph() async {
    await runSelected();
    if (graph == null && !done.isCompleted) {
      await updateGraph(null, const {});
    }
  }

  // The changes of files that tests can read, until the tests ran with them.
  final readChanges = <String, _ReadChange>{};
  // When the files changed that the tests ran with last.
  final handledChanges = <String, ({DateTime modified, DateTime changed})>{};
  // The test files whose last run was for a change during the run before, and
  // those that then changed what they read again. These would rerun forever.
  final reruns = <String>{};
  final writers = <String>{};
  // Whether a file changed that a test file read while it declared its tests.
  // Also without a rerun, as the next run would look for the tests of before.
  var needsNewWorkers = false;

  /// Whether the run that goes on or ended just now can have changed [path].
  bool isOfRun(String path) {
    if (isRunning) {
      return true;
    }
    final at = _changedAt(path);
    if (at != null && at.isAfter(runEnd)) {
      return false;
    }
    // An event can be late.
    return (at != null && !at.isBefore(runStart)) || DateTime.now().difference(runEnd) < const Duration(seconds: 1);
  }

  void onReadChange(String path, {required bool isStructural}) {
    final before = readChanges[path];
    readChanges[path] = (
      isStructural: isStructural || (before?.isStructural ?? false),
      // The event of one that is gone does not tell.
      isDirectory: !FileSystemEntity.isFileSync(path),
      isOfRun: isOfRun(path) && (before?.isOfRun ?? true),
    );
  }

  Map<String, bool> readersOf(String path, _ReadChange change) =>
      reads.readersOf(path, isStructural: change.isStructural, isDirectory: change.isDirectory);

  bool hasReaders() => readChanges.entries.any((it) => readersOf(it.key, it.value).isNotEmpty);

  /// The test files to run for [readChanges], which it clears. [willRun] are
  /// those that run anyway, null for all.
  Set<String> takeReaders(Set<String>? willRun) {
    final files = <String>{};
    final ofRun = <String>{};
    final configs = <String>{};
    final skipped = <String, String>{};
    readChanges.forEach((path, change) {
      final readers = readersOf(path, change);
      final changedConfigs = readers.keys.where((it) => !testPaths.containsKey(it)).toSet();
      configs.addAll(changedConfigs);
      // A config runs before each test file it wraps.
      for (final file in changedConfigs.isEmpty ? const <String>[] : testPaths.keys) {
        if (changedConfigs.contains(configOf(file))) {
          readers[file] = true;
        }
      }
      readers.forEach((source, declaring) {
        if (changedConfigs.contains(source)) {
          return;
        }
        needsNewWorkers |= declaring;
        if (change.isOfRun && willRun != null && !willRun.contains(source)) {
          // An image is a golden that the run updated, not a save.
          final isGolden = path.toLowerCase().endsWith('.png');
          if (isGolden || writers.contains(source) || reruns.contains(source)) {
            if (!isGolden) {
              writers.add(source);
            }
            skipped[source] = path;
            return;
          }
          ofRun.add(source);
        } else {
          files.add(source);
        }
      });
    });
    // Before the tests read them, so a save from now on has a later time.
    for (final path in readChanges.keys) {
      if (_timesOf(path) case final times?) {
        handledChanges[path] = times;
      }
    }
    readChanges.clear();
    reruns
      ..removeAll(files)
      ..removeAll(willRun ?? testFiles)
      ..addAll(ofRun.difference(files));
    files.addAll(ofRun);
    skipped.removeWhere((file, _) => files.contains(file));
    if (skipped.isNotEmpty) {
      final MapEntry(key: file, value: path) = skipped.entries.first;
      final more = skipped.length == 1 ? '' : ' and ${skipped.length - 1} more';
      stdout.writeln('$file$more did not rerun, though ${_relative(path)} changed while tests ran. ${enterRunsAll()}');
    }
    if (files.isNotEmpty || skipped.isNotEmpty) {
      pool.replaceFontsOf({...files, ...skipped.keys, ...configs});
    }
    return files;
  }

  /// Declares the tests again, in new workers when they depend on a file that
  /// changed. False when the session needs to restart for it.
  Future<bool> redeclare() async {
    if (needsNewWorkers) {
      needsNewWorkers = false;
      reads.forgetUnknownDeclaring();
      names = await pool.renew();
      reportBroken(pool.undeclarable, undeclarable: pool.undeclarable.keys.toSet());
      return true;
    }
    final redeclared = await pool.redeclare();
    if (redeclared == null) {
      stdout.writeln('A test file no longer declares its tests, restarting workers.');
      restartWorkers();
      return false;
    }
    names = redeclared;
    return true;
  }

  /// Runs the tests of [files], or all, for a change.
  Future<void> runAffected(Set<String>? files) async {
    bool isSelected(String name) =>
        (filter == null || name.contains(filter!)) && files!.contains(splitTestName(name).$1);
    if (files == null || files.length == testFiles.length) {
      await runSelected();
    } else if (names.any(isSelected)) {
      await runSelected(files: files);
    } else {
      final matching = files.isEmpty || filter == null ? '' : ' that matches the filter "$filter"';
      stdout.writeln('The change affects no test$matching. ${enterRunsAll()}');
      // The change can be a new directory of a file that a test reads.
      watchReads();
    }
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

  Timer? debounce;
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
      stdout.writeln('${baseName(path)} changed, restarting.');
      restartWorkers();
      return;
    }
    final target = links[inRealDirectory(path)];
    if (target != null && target != realPath(path)) {
      stdout.writeln('${baseName(path)} links to another place, restarting.');
      restartWorkers();
      return;
    }
    if (path.startsWith(generatedDirectory)) {
      return;
    }
    final isDart = path.endsWith('.dart');
    // A directory is also modified when something in it is, which has an event
    // of its own.
    final canBeRead =
        (isStructural || !isDirectory) && reads.isInScope(path) && !isFromBefore(path) && !isHandled(path);
    if (isDart) {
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
    if (!isDart && !canBeRead) {
      return;
    }
    debounce?.cancel();
    debounce = Timer(const Duration(milliseconds: 50), () {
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
          return;
        }
        for (final path in changed) {
          pending
            ..add(path)
            ..addAll(sourcesOfFile[realPath(path)] ?? const {});
        }
        changed.clear();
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
          final paths = [
            for (final MapEntry(key: path, value: change) in readChanges.entries)
              if (readersOf(path, change).isNotEmpty) _relative(path),
          ];
          final files = takeReaders(const {});
          if (files.isEmpty) {
            return;
          }
          await whileTestsRun(() async {
            if (needsNewWorkers) {
              await redeclare();
            }
            final more = paths.length > 3 ? ' and ${paths.length - 3} more' : '';
            stdout.writeln('${paths.take(3).join(', ')}$more changed');
            // As in affectedBy, a new test can move others into this shard.
            await runAffected(options.totalShards > 1 ? null : files);
          });
          return;
        }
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
          // A package missing from the package config fails the compile
          // far from the cause, the user may not have seen the hint at the
          // pubspec save.
          try {
            checkPackageConfigCurrent(packageConfig: packageConfigPath, package: Directory.current.path);
            stdout.writeln('compile failed, fix the error and save again');
          } on UsageException catch (error) {
            stdout.writeln(error.message);
          }
          return;
        }
        // Not before it compiles, a new session ends on an error.
        if (retained.isNotEmpty) {
          stdout.writeln('${retained.join(', ')} changed its initializer, restarting workers.');
          compiler.reject();
          restartWorkers();
          return;
        }
        if (unread.isNotEmpty) {
          final by = analysis.analyzer ?? 'No analyzer';
          stdout.writeln("$by can't read ${unread.join(', ')}, restarting workers in case an initializer changed.");
          compiler.reject();
          restartWorkers();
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
          stdout.writeln('Restarting workers.');
          restartWorkers();
          return;
        }
        compiler.accept();
        pending.clear();
        final copy = File('${dill.path}.reload-${hotReloads.length}.dill');
        cloneOrCopy(File(delta), copy.path);
        hotReloads.add(copy.path);
        contents.forEach(remember);
        readNewSources();
        final files = affected == null
            ? null
            : {
                for (final MapEntry(key: file, value: path) in testPaths.entries)
                  if (affected.contains(path)) file,
              };
        final readers = takeReaders(files);
        await whileTestsRun(() async {
          if (!await redeclare()) {
            return;
          }
          files?.addAll(readers);
          watchNewRoots();
          stdout.writeln(
            '${paths.map(baseName).join(', ')}: '
            'compiled in ${compileMs}ms, reloaded in ${stopwatch.elapsedMilliseconds - compileMs}ms',
          );
          await runAffected(files);
        });
        if (!done.isCompleted) {
          await updateGraph(before, paths);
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
    final paths = {...compiler.sourcePaths, ...sourcesOfFile.keys};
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
              onError: (Object error) => stdout.writeln('Can not watch ${_relative(directory)}: $error'),
              // Deleted, it can come back.
              onDone: () => watchedDirectories.remove(directory),
            ),
      );
    }
    // Those saved during the run, before the watch.
    for (final (_, path) in added.isEmpty ? const <(ReadKind, String)>[] : reads.paths.toList()) {
      final isAdded = added.any((it) => path.startsWith(withSeparator(it)));
      if (isAdded && (_changedAt(path)?.isAfter(runStart) ?? false)) {
        onPathChange(path);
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
          stdout.writeln(error.message);
        }
        pubGetHint = error.message;
      }
      return;
    }
    if (name == 'pubspec.lock' || name == 'package_config.json') {
      if (!done.isCompleted) {
        stdout.writeln('$name changed, restarting.');
        done.complete(true);
      }
    }
  }

  subscriptions.add(
    input.listen((line) {
      if (line == 'q') {
        if (!done.isCompleted) {
          done.complete(false);
        }
        return;
      }
      serialize(() async {
        // Not before, a run that is still going has the filter before.
        if (line.isNotEmpty) {
          filter = line;
        }
        takeReaders(null);
        await whileTestsRun(() async {
          if (needsNewWorkers) {
            await redeclare();
          }
          await runAndUpdateGraph();
        });
      });
    }),
  );
  // After the watches and the keys, to notice both during it.
  serialize(() async {
    await runAndUpdateGraph();
    // macOS also reports changes from shortly before the watch.
    changed.removeWhere((it) => compiled.containsKey(it) && _contentOf(it) == compiled[it]);
  });
  await busy;

  // In a pub workspace the package's own pubspec sits apart from the lockfile.
  if (File(lockfilePath).absolute.parent.path != Directory.current.path) {
    subscriptions.add(Directory.current.watch().listen(onDependencies));
  }
  subscriptions
    ..add(File(lockfilePath).parent.watch().listen(onDependencies))
    ..add(File(packageConfigPath).parent.watch().listen(onDependencies));
  stdout.writeln(
    'Watching ${watchedRoots.length} package roots. Enter reruns, typing text sets the name filter, q quits.',
  );

  final restart = await done.future;
  debounce?.cancel();
  for (final subscription in subscriptions) {
    await subscription.cancel();
  }
  await busy;
  await pool.exit();
  await compiler.quit();
  return (filter: filter, restart: restart);
}

/// How a file changed that tests can read: with everything below it, and
/// maybe by the tests themselves.
typedef _ReadChange = ({bool isStructural, bool isDirectory, bool isOfRun});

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
