import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:hottest/src/cli/hottest.dart';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/cli/watch.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/compile/kernel_cache.dart';
import 'package:hottest/src/compile/package_kernel_cache.dart';
import 'package:hottest/src/coverage.dart';
import 'package:hottest/src/perfetto_trace.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/build_hooks.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/project/test_assets.dart';
import 'package:hottest/src/project/test_files.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/report/failure_logs.dart';
import 'package:hottest/src/report/file_reports.dart';
import 'package:hottest/src/report/timeline.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/import_graph.dart';
import 'package:hottest/src/run/project_analysis.dart';
import 'package:hottest/src/run/saved_results.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/test_report.dart';

/// The exit code of `dart test` and `flutter test` when no test ran.
const noTestsRanExitCode = 79;

Future<int> runOnce(Options options) async {
  // The short log and the live view link to failure logs. Never clear
  // those of a watch session or another run in this project.
  final needsLogs = isInteractiveTerminal() || printsShortLog;
  final lock = needsLogs && !isWatchRunning() ? lockFailureLogs() : null;
  if (lock == null && printsShortLog) {
    printsLog = true;
  }
  final failureLogs = lock == null ? null : FailureLogs();
  // Until the first test runs, which can take a while on a cold start.
  final status = StatusLine(stdout, onlySlow: printsShortLog);
  try {
    return await _runOnce(options, status, failureLogs);
  } finally {
    // An error that ends the run gets a line of its own, and the line's
    // timer no longer keeps the process alive.
    status.clear();
    lock?.closeSync();
  }
}

Future<int> _runOnce(Options options, StatusLine status, FailureLogs? failureLogs) async {
  final total = Stopwatch()..start();
  // Hottest itself lives in the cache too, the kernels only after a run.
  // Before this run stores its own, see where it fills the package kernels.
  final isCachePersisted = ['kernel', 'packages'].any((it) => Directory('$cacheRoot/$it').existsSync());
  final sdk = Sdk.locate(options.sdk);
  final phases = <String, int>{};
  final profileDir = profileDirectory;
  final phaseSlices = <PerfettoSlice>[];
  int phaseStartNs = profileDir != null ? developer.Timeline.now * 1000 : 0;
  void markPhase(String name) {
    if (profileDir == null) {
      return;
    }
    final nowNs = developer.Timeline.now * 1000;
    phaseSlices.add(PerfettoSlice(name: name, startNs: phaseStartNs, endNs: nowNs));
    phaseStartNs = nowNs;
  }

  final hooks = Stopwatch()..start();
  status.show('running build hooks');
  await runBuildHooks(sdk);
  if (nativeAssetsFile != null) {
    phases['build hooks'] = hooks.elapsedMilliseconds;
    markPhase('build hooks');
  } else if (profileDir != null) {
    phaseStartNs = developer.Timeline.now * 1000;
  }

  // The bundle is only read by the workers, so it builds while the tests
  // compile. Not while the build hooks run: flutter test runs them again for
  // the bundle, in a configuration of its own, and a hook that writes into
  // its package directory would race with itself (#18).
  final assetsPhase = Stopwatch()..start();
  final packages = PackageConfig.load();
  final assets = AssetPackages(sdk, packages);
  final assetsRebuilt = ensureTestAssets(sdk, assets).whenComplete(assetsPhase.stop);
  // Not awaited before the tests compile.
  unawaited(assetsRebuilt.then((_) {}, onError: (_) {}));

  var phase = Stopwatch()..start();
  status.show('finding the test files');
  final analysis = analysisFor(sdk);
  final arguments = await selectTestFiles(options, analysis).whenComplete(analysis.close);
  List<String> testFiles = arguments.keys.toList();
  if (testFiles.isEmpty) {
    status.clear();
    await assetsRebuilt.then((_) {}, onError: (_) {});
    stderr.writeln('No test files to run, test files end with _test.dart.');
    return 1;
  }
  final plain = options.skipUnchanged ? null : PlainRun.begin(testFiles);
  final SavedResults? saved;
  final UnchangedFiles unchanged;
  if (options.skipUnchanged) {
    phase.stop();
    status.show('bundling assets');
    final bundled = await assetsRebuilt;
    status.clear();
    phases[bundled ? 'assets' : 'assets (cached)'] = assetsPhase.elapsedMilliseconds;
    markPhase('assets');
    phase.start();
    saved = SavedResults(sdk, options, packages, options.name);
    unchanged = saved.begin(testFiles);
    testFiles = testFiles.where((it) => !unchanged.files.contains(it)).toList();
    if (testFiles.isEmpty) {
      writeFileReports(options, const [], const {}, const {}, flutter: sdk.isFlutter);
      final state = overallStateText(passed: unchanged.passed, skipped: unchanged.skipped);
      stdout.writeln('✓ nothing to run  (${unchanged.describeSkipped()})$state');
      return 0;
    }
  } else {
    saved = null;
    unchanged = const UnchangedFiles();
  }
  final compileStart = DateTime.now();
  await writeEntry(testFiles, sdk: sdk, arguments: arguments);
  final dill = File('$outDir/entry${options.dillSuffix}.dill');
  final fingerprintFile = File('${dill.path}.fingerprint');
  final sourcesFile = File('${dill.path}.sources');
  final flags = compileFlags(sdk, options).join(' ');
  final isOtherFlags = fingerprintFile.existsSync() && fingerprintFile.readAsLinesSync().firstOrNull != flags;
  if (isOtherFlags) {
    // Compiled with other defines, whose constants an incremental compile
    // from it would keep.
    for (final file in [dill, sourcesFile, fingerprintFile]) {
      if (file.existsSync()) {
        file.deleteSync();
      }
    }
  }
  final fingerprint = compileFingerprint(sourcesFile, compileFlags(sdk, options));
  final upToDate =
      !options.forceCompile &&
      dill.existsSync() &&
      fingerprint != null &&
      fingerprintFile.existsSync() &&
      fingerprintFile.readAsStringSync() == fingerprint;
  phases['scan'] = phase.elapsedMilliseconds;
  markPhase('scan');

  phase = Stopwatch()..start();
  var broken = const <String, String>{};
  final kernelCache = KernelCache(sdk, options)..restoreTimings();
  var compileLabel = 'compile (cached)';
  Future<void>? cachingPackages;
  bool canSave = saved != null;
  if (!upToDate) {
    compileLabel = 'compile';
    status.show('compiling ${testFiles.length} test files');
    final packageKernels = PackageKernels.load(sdk, options);
    if (!dill.existsSync()) {
      if (kernelCache.restore(dill)) {
        compileLabel = 'compile (from ~/.cache)';
      } else if (packageKernels != null) {
        final seeded = packageKernels.seed(dill);
        if (seeded > 0) {
          compileLabel = 'compile ($seeded cached packages)';
        }
      }
    }
    status.describe(switch (compileLabel) {
      'compile' => 'compiling ${testFiles.length} test files',
      final label =>
        'compiling ${testFiles.length} test files, ${label.substring('compile ('.length, label.length - 1)}',
    });
    final compiled = await compileTestFiles(sdk, dill, options, testFiles, arguments: arguments);
    final compiler = compiled.compiler;
    broken = compiled.broken;
    await compiler.quit();
    sourcesFile.writeAsStringSync(compiler.sourcePaths.join('\n'));
    final compiledFingerprint = compileFingerprint(sourcesFile, compileFlags(sdk, options))!;
    saved?.compiled(compiler.sourcePaths);
    final outdated = !compiled.isEntryIntact || changedWhileCompiling(compiler.sourcePaths, compileStart);
    canSave = canSave && !outdated;
    fingerprintFile.writeAsStringSync(outdated ? flags : compiledFingerprint);
    kernelCache.store(dill);
    if (packageKernels != null && packageKernels.lacksKernels(compiler.sourcePaths)) {
      if (Platform.environment.containsKey('CI')) {
        // CI saves its cache right after the tests, a detached process might
        // not be done by then. A job that keeps no cache would compile for
        // nothing, the first one that does has a cache from this run.
        if (isCachePersisted) {
          cachingPackages = packageKernels.fill(sdk, options, entry: compiled.entry, sources: compiler.sourcePaths);
        }
      } else {
        await fillPackageKernelsInBackground();
      }
    }
  }
  if (canSave) {
    if (upToDate) {
      saved!.compiled(sourcesFile.readAsLinesSync());
      canSave = fingerprint == compileFingerprint(sourcesFile, compileFlags(sdk, options));
    }
    fileReads = FileReads(saved!.roots);
  }
  if (upToDate) {
    // Ends the scan, whose line comes first.
    status.clear();
    status.note('compiling: nothing to do, no source changed since the last run');
  }
  phases[compileLabel] = phase.elapsedMilliseconds;
  markPhase(compileLabel);

  if (!options.skipUnchanged) {
    phase = Stopwatch()..start();
    status.show('bundling assets');
    final bundled = await assetsRebuilt;
    phases[bundled ? 'assets (parallel)' : 'assets (cached)'] = assetsPhase.elapsedMilliseconds;
    phases['wait for assets'] = phase.elapsedMilliseconds;
    markPhase(bundled ? 'assets' : 'wait for assets');
  }
  phase = Stopwatch()..start();
  status.show('starting workers');
  final resourceDir = resourceProfileDirectory;
  final recordTimeline = resourceDir != null || options.timelinePath != null;
  final pool = WorkerPool(sdk, dill, options, testFiles, timelineClock: recordTimeline ? total : null);
  // Also with --workers, whose workers are recycled by the memory they use.
  final resourceMonitor = ResourceMonitor(
    clock: total,
    sampleMemory: recordTimeline,
    liveWorkers: () => pool.liveWorkerPids,
    interval: recordTimeline ? const Duration(milliseconds: 250) : const Duration(milliseconds: 500),
  )..start();
  final names = await pool.start();
  status.clear();
  broken = {...broken, ...pool.undeclarable};
  phases['workers ready'] = phase.elapsedMilliseconds;
  markPhase('workers ready');

  phase = Stopwatch()..start();
  failureLogs?.clearAll();
  // The compiler lists sources for the whole program. The VM knows which
  // test imports which. If it is unavailable, keep the full list.
  Future<ImportGraph?> imports() async {
    if (!canSave || testFiles.length == 1) {
      return null;
    }
    String absolute(String path) => File(path).absolute.uri.toFilePath();
    final graph = ImportGraph(
      entry: absolute('$outDir/entry.dart'),
      configs: {
        for (final file in testFiles)
          absolute(file): switch (sdk.isFlutter ? configOf(file) : null) {
            final config? => absolute(config),
            null => null,
          },
      },
    );
    try {
      await pool.updateGraph(graph, changed: const {}, packages: packages).timeout(const Duration(seconds: 3));
      return graph.isComplete ? graph : null;
    } on Object catch (error, stackTrace) {
      if (options.verbose) {
        stderr.writeln('Could not narrow the compiler inputs to individual tests: $error');
        stderr.writeln(stackTrace);
      }
      return null;
    }
  }

  final dependencies = await imports();
  final results = await pool.runAll(
    names,
    options.name,
    resourceMonitor: resourceMonitor,
    failureLogs: failureLogs,
    clock: total,
  );
  phases['tests'] = phase.elapsedMilliseconds;
  markPhase('tests');
  final coveragePath = options.coveragePath;
  if (coveragePath != null) {
    phase = Stopwatch()..start();
    final package = packageName();
    final coverage = LineCoverage();
    for (final report in await pool.coverage(package)) {
      // Like flutter test: the project's own lib, relative to the project.
      coverage.add(
        report,
        (uri) => uri.startsWith('package:$package/') ? 'lib/${uri.split('/').skip(1).join('/')}' : null,
      );
    }
    final String lcov;
    try {
      lcov = await coverage.toLcov();
    } on FormatException catch (error, stackTrace) {
      stderr.writeln('Could not write coverage: ${error.message}');
      if (options.verbose) stderr.writeln(stackTrace);
      await resourceMonitor.stop();
      await pool.exit();
      return 1;
    }
    File(coveragePath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(lcov);
    phases['coverage'] = phase.elapsedMilliseconds;
    markPhase('coverage');
  }
  await resourceMonitor.stop();
  await pool.exit();
  kernelCache.storeTimings();

  if (options.timelinePath case final path?) {
    writeTimeline(path, pool.timeline, resourceMonitor, pool.workersUsed);
  }
  if (resourceDir != null) {
    File('$resourceDir/resources.json')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode(
          resourceMonitor.toJson(
            processors: availableProcessors(),
            workers: pool.workersUsed,
            totalMs: total.elapsedMilliseconds,
            testsMs: phases['tests'] ?? 0,
            tests: pool.timeline,
            totalMemoryBytes: availableMemoryBytes(),
          ),
        ),
      );
  }

  if (profileDir != null) {
    final workerTraces = pool.perfettoTraces;
    if (workerTraces.isNotEmpty || phaseSlices.isNotEmpty) {
      File('$profileDir/profile.perfetto-trace')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(encodePerfettoTrace(coordinatorSlices: phaseSlices, workers: workerTraces));
    }
    File('$profileDir/tests.json')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode([
          for (final MapEntry(key: index, value: result) in results.entries)
            {
              'name': names[index],
              'ms': result.ms,
              'cpuMs': result.cpuMs,
              'processCpuMs': result.processCpuMs,
              'worker': result.worker?.value,
              'at': result.at,
              'output': result.output,
            },
        ]),
      );
  }
  if (cachingPackages != null) {
    phase = Stopwatch()..start();
    status.show('caching the package kernels for the next checkout');
    await cachingPackages;
    status.clear();
    phases['cache packages'] = phase.elapsedMilliseconds;
  }
  if (failureLogs == null) {
    reportFailures(pool.declarations, results, flutter: sdk.isFlutter);
  }
  reportBroken(broken, undeclarable: pool.undeclarable.keys.toSet());
  final suiteHooks = pool.hooks.take();
  final reported = suiteHooks.where((h) => h.preventsReuse).toList();
  final failures = reported.where((h) => h.failed).toList();
  final flakyHooks = reported.length - failures.length;
  reportHookFailures(reported, pool.declarations, results, failureLogs: failureLogs);
  final crashed = reportTearDownCrashes(failureLogs: failureLogs);
  final uncertain = {...broken.keys, ...reported.map((h) => h.file), ...crashed, ...pool.crashRetriedFiles};
  plain?.finish(
    declarations: pool.declarations,
    selected: selectTests(pool.declarations, options.name, files: null, options: options),
    results: results,
    uncertain: uncertain,
  );
  if (canSave) {
    saved!.finish(
      declarations: pool.declarations,
      results: results,
      uncertain: uncertain,
      reads: fileReads!,
      graph: dependencies,
      reused: unchanged,
    );
  }
  writeFileReports(
    options,
    await pool.locatedDeclarations,
    results,
    broken,
    flutter: sdk.isFlutter,
    hooks: suiteHooks,
    hookLocations: pool.hookLocations,
  );
  final failed = results.values.where((r) => r.outcome == TestOutcome.failed).length + broken.length + failures.length;
  final flaky = results.values.where((r) => r.outcome == TestOutcome.flaky).length;
  final skipped = results.values.where((r) => r.skipped).length;
  final testMs = results.values.fold<int>(0, (sum, r) => sum + r.ms);
  final isInteractive = isInteractiveTerminal();
  // Not when only --name or the shard leaves nothing to run. A test file that
  // --skip-unchanged left out has matching tests.
  final tagsLeaveNone = options.selectsTags && pool.declarations.isEmpty && unchanged.files.isEmpty && failed == 0;
  final passed = results.length + broken.length + failures.length - failed - flaky - skipped;
  final summary = summaryLine(
    passed: passed,
    failed: failed,
    skipped: skipped,
    flaky: flaky + flakyHooks,
    took: total.elapsed,
    workers: pool.workersUsed,
    color: isInteractive,
  );
  if (tagsLeaveNone) {
    stderr.writeln(noTagMatchText(tags: options.tags, excludeTags: options.excludeTags));
  } else if (options.skipUnchanged) {
    final reused = unchanged.files.isEmpty ? '' : '  (${unchanged.describeSkipped()})';
    final state = overallStateText(
      passed: passed + unchanged.passed,
      failed: failed - broken.length - failures.length,
      skipped: skipped + unchanged.skipped,
      flaky: flaky,
      setUps: failures.where((h) => h.setup).length,
      tearDowns: failures.where((h) => !h.setup).length,
      noMatch: options.name != null,
      unloaded: broken.length,
    );
    stdout.writeln('$summary$reused$state');
  } else {
    stdout.writeln(summary);
  }
  if (options.isolatePerTest) {
    final hint = isolateFilesHint(
      ranTests: results.length - skipped,
      fileCount: testFiles.length,
      testBodyMs: testMs,
      testsPhaseMs: phases['tests'] ?? 0,
      flutter: sdk.isFlutter,
    );
    if (hint != null) {
      stdout.writeln(hint);
    }
  } else {
    final warning = slowFileWarning(
      declarations: pool.declarations,
      results: results,
      testsPhaseMs: phases['tests'] ?? 0,
      workers: pool.workersUsed,
    );
    if (warning != null) {
      stdout.writeln('\n$warning');
    }
  }
  // Where the time went, for logs and for --verbose.
  if (options.verbose || !isInteractive && !printsShortLog) {
    for (final e in phases.entries) {
      stdout.writeln('  ${e.key.padRight(18)} ${e.value}ms');
    }
    stdout.writeln('  ${'sum of test time'.padRight(18)} ${testMs}ms');
    for (final setup in [true, false]) {
      final times = suiteHooks.where((h) => h.setup == setup);
      if (times.isEmpty) continue;
      final duration = times.fold(Duration.zero, (sum, h) => sum + h.duration);
      final label = setup ? 'sum of setUpAll' : 'sum of tearDownAll';
      stdout.writeln('  ${label.padRight(18)} ${duration.inMilliseconds}ms');
    }
    final cpuMs = results.values.fold<int>(0, (sum, r) => sum + (r.cpuMs ?? 0));
    if (cpuMs > 0) {
      final testsMs = phases['tests'] ?? 0;
      final cores = availableCpuCapacity();
      final utilization = testsMs > 0 && testMs > 0
          ? ' (${formatCpu(cpuMs / testsMs, cores)} cores, ${(cpuMs * 100 / testMs).round()}% of worker time)'
          : '';
      stdout.writeln('  ${'sum of test cpu'.padRight(18)} ${cpuMs}ms$utilization');
    }
    if (resourceMonitor.samples.isNotEmpty) {
      final cores = resourceMonitor.cpuCapacity;
      final peakGb = formatRamGb(resourceMonitor.peakRssBytes);
      stdout.writeln(
        '  ${'worker cpu'.padRight(18)} avg ${formatCpu(resourceMonitor.avgCpuCores, cores)} cores (peak ${formatCpu(resourceMonitor.peakCpuCores, cores)})',
      );
      stdout.writeln('  ${'peak worker ram'.padRight(18)} $peakGb GB');
    }
    stdout.writeln('  ${'total'.padRight(18)} ${total.elapsedMilliseconds}ms');
    // A hook that runs every time, like for a changed environment variable.
    for (final reason in hookReruns) {
      stdout.writeln('  $reason');
    }
  }
  if (tagsLeaveNone) {
    return noTestsRanExitCode;
  }
  return failed == 0 ? 0 : 1;
}
