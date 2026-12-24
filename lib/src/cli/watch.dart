import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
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
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/report/timeline.dart';
import 'package:hottest/src/resource_monitor.dart';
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
  // The compiled content of the project's files, path dependencies
  // included, to see what a change does to variables hot reload keeps.
  // The pub cache and the SDK would cost too much memory.
  final project = '${Directory.current.path}${Platform.pathSeparator}';
  final compiled = {
    for (final path in compiler.sourcePaths)
      if (path.startsWith(project)) path: File(path).readAsStringSync(),
  };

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
  final why = workerCountReason(options, started: pool.slots, processors: availableProcessors());
  stdout.writeln('${pool.slots} workers ready in ${phase.elapsedMilliseconds}ms ($why)');

  var filter = initialFilter;
  Future<void> runSelected() async {
    pool.timeline.clear();
    stopwatch
      ..reset()
      ..start();
    final monitor = ResourceMonitor(
      clock: stopwatch,
      sampleMemory: options.timelinePath != null,
      liveWorkers: () => pool.liveWorkerPids,
    )..start();
    final results = await pool.runAll(names, filter, resourceMonitor: monitor).whenComplete(monitor.stop);
    stopwatch.stop();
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
    stdout.writeln('$summary  (filter: ${filter ?? 'all'})');
  }

  await runSelected();

  var busy = Future<void>.value();
  void serialize(Future<void> Function() action) {
    busy = busy.then((_) => action()).catchError((Object e, StackTrace s) {
      stderr.writeln('$e\n$s');
    });
  }

  final done = Completer<bool>();
  final subscriptions = <StreamSubscription<Object?>>[];
  final watchedRoots = <String>{};
  // Import URI to the path that changed.
  final changed = <Uri, String>{};
  void restartWorkers() {
    if (!done.isCompleted) {
      done.complete(true);
    }
  }

  Timer? debounce;
  // Assigned below, after onChange, which it registers.
  late final void Function() watchNewRoots;

  void onChange(FileSystemEvent event) {
    // Workers and the asset bundle cache assets, a restart rebundles them.
    // A new file in an asset directory may be a new asset.
    final isAsset = assetFiles.contains(event.path) || assetDirectories.contains(File(event.path).parent.path);
    if (isAsset) {
      stdout.writeln('${baseName(event.path)} changed, restarting.');
      if (!done.isCompleted) {
        done.complete(true);
      }
      return;
    }
    if (!event.path.endsWith('.dart')) {
      return;
    }
    // Only files the tests compile from matter, a new file is in an import.
    final uri = packages.importUri(event.path);
    if (!compiler.sources.contains(uri) && !compiler.sources.contains(File(event.path).absolute.uri)) {
      return;
    }
    changed[uri] = File(event.path).absolute.path;
    debounce?.cancel();
    debounce = Timer(const Duration(milliseconds: 50), () {
      final files = changed.keys.toList();
      final paths = changed.values.toList();
      changed.clear();
      serialize(() async {
        final contents = {
          for (final path in paths)
            if (File(path).existsSync()) path: File(path).readAsStringSync(),
        };
        final retained = <String>[];
        // Files the analyzer can't read, which may hide a changed initializer.
        final unread = <String>[];
        for (final MapEntry(key: path, value: content) in contents.entries) {
          final (:changed, :parses) = await analysis.changedInitializers(before: compiled[path], after: content);
          retained.addAll([for (final name in changed) '${baseName(path)} $name']);
          if (parses != true) {
            unread.add(baseName(path));
          }
        }
        if (retained.isNotEmpty) {
          stdout.writeln('${retained.join(', ')} changed its initializer, restarting workers.');
          restartWorkers();
          return;
        }
        final stopwatch = Stopwatch()..start();
        final delta = await compiler.recompile(entry, files);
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
        if (unread.isNotEmpty) {
          final by = analysis.analyzer ?? 'No analyzer';
          stdout.writeln("$by can't read ${unread.join(', ')}, restarting workers in case an initializer changed.");
          compiler.reject();
          restartWorkers();
          return;
        }
        final compileMs = stopwatch.elapsedMilliseconds;
        final reloaded = await pool.hotReload(delta);
        if (!reloaded) {
          compiler.reject();
          stdout.writeln('Restarting workers.');
          restartWorkers();
          return;
        }
        compiler.accept();
        final copy = File('${dill.path}.reload-${hotReloads.length}.dill');
        cloneOrCopy(File(delta), copy.path);
        hotReloads.add(copy.path);
        compiled.addAll(contents);
        final redeclared = await pool.redeclare();
        if (redeclared == null) {
          stdout.writeln('A test file no longer declares its tests, restarting workers.');
          restartWorkers();
          return;
        }
        names = redeclared;
        watchNewRoots();
        stdout.writeln(
          '${files.map((f) => f.pathSegments.last).join(', ')}: '
          'compiled in ${compileMs}ms, reloaded in ${stopwatch.elapsedMilliseconds - compileMs}ms',
        );
        await runSelected();
      });
    });
  }

  // Directories watched one by one, where a recursive watch can't be had.
  final watchedDirectories = <String>{};
  final generatedDirectory = Directory.current.uri.resolve('$outDir/').toFilePath();

  // Package roots of all compiled sources, and the directories of compiled
  // files outside any package (such as test files in test/, e2e/ or elsewhere).
  watchNewRoots = () {
    final roots = watchRoots(
      compiler.sourcePaths,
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
        for (final path in compiler.sourcePaths)
          if (!path.startsWith(generatedDirectory)) File(path).parent.path,
        ...assetDirectories,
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

  // In a pub workspace the package's own pubspec sits apart from the lockfile.
  if (File(lockfilePath).absolute.parent.path != Directory.current.path) {
    subscriptions.add(Directory.current.watch().listen(onDependencies));
  }
  subscriptions
    ..add(File(lockfilePath).parent.watch().listen(onDependencies))
    ..add(File(packageConfigPath).parent.watch().listen(onDependencies))
    ..add(
      input.listen((line) {
        if (line == 'q') {
          if (!done.isCompleted) {
            done.complete(false);
          }
          return;
        }
        if (line.isNotEmpty) {
          filter = line;
        }
        serialize(runSelected);
      }),
    );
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

/// Why a watch session [started] that many workers.
String workerCountReason(Options options, {required int started, required int processors}) {
  if (started < options.workers) {
    return 'free memory allows no more, ${options.workers} otherwise';
  }
  return options.autoScaleWorkers ? '$processors cores, adapts to 80% CPU, -j sets a fixed number' : 'set by --workers';
}
