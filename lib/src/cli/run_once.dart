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
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/saved_results.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

Future<int> runOnce(Options options) async {
  // Until the first test runs, which can take a while on a cold start.
  final status = StatusLine(stdout);
  try {
    return await _runOnce(options, status);
  } finally {
    // An error that ends the run gets a line of its own, and the line's
    // timer no longer keeps the process alive.
    status.clear();
  }
}

Future<int> _runOnce(Options options, StatusLine status) async {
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
  final assetsRebuilt = ensureTestAssets(sdk, AssetPackages(sdk, packages)).whenComplete(assetsPhase.stop);
  bool assetsFailed = false;
  // Also join Flutter when another error takes precedence.
  final assetsDone = assetsRebuilt.then(
    (_) {},
    onError: (_) {
      assetsFailed = true;
    },
  );

  var phase = Stopwatch()..start();
  status.show('finding the test files');
  List<String> testFiles = selectTestFiles(options);
  if (testFiles.isEmpty) {
    status.clear();
    await assetsDone;
    stderr.writeln('No test files to run, test files end with _test.dart.');
    return 1;
  }
  if (options.skipUnchanged) {
    // Which tests are left depends on them. Not part of the scan around it.
    phase.stop();
    markPhase('scan');
    status.show('bundling assets');
    final bundled = await assetsRebuilt;
    status.clear();
    phases[bundled ? 'assets' : 'assets (cached)'] = assetsPhase.elapsedMilliseconds;
    markPhase('assets');
    phase.start();
  }
  final testConfig = testConfigEnvironment();
  // CI starts from a fresh checkout, where nothing would read them. A pass in a
  // shuffled order says nothing about the usual one.
  final SavedResults? saved;
  if (options.skipUnchanged || (options.seed == null && !Platform.environment.containsKey('CI'))) {
    saved = SavedResults.load(sdk, options, packages, testFiles, testConfig);
  } else {
    saved = null;
  }
  final unchanged = options.skipUnchanged ? saved!.check(testFiles, options.name) : const UnchangedFiles();
  if (unchanged.files.length == testFiles.length) {
    status.clear();
    writeFileReports(options, const [], const {}, const {}, flutter: sdk.isFlutter);
    final state = overallStateText(
      passed: unchanged.passed,
      skipped: unchanged.skipped,
      hasFilter: options.name != null,
    );
    stdout.writeln('✓ nothing to run  (${unchanged.describeSkipped()})$state');
    return 0;
  }
  if (options.skipUnchanged) {
    status.clear();
    stdout.writeln(unchanged.describeRunning());
  }
  testFiles = testFiles.where((it) => !unchanged.files.contains(it)).toList();
  await writeEntry(testFiles, sdk: sdk);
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
  final onCI = Platform.environment.containsKey('CI');
  Future<void>? cachingPackages;
  bool isEntryIntact = true;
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
    final compileStart = DateTime.now();
    final compiled = await compileTestFiles(sdk, dill, options, testFiles).onError<CompileError>((
      error,
      stackTrace,
    ) async {
      await assetsDone;
      Error.throwWithStackTrace(error, stackTrace);
    });
    final compiler = compiled.compiler;
    broken = compiled.broken;
    isEntryIntact = compiled.isEntryIntact;
    await compiler.quit();
    sourcesFile.writeAsStringSync(compiler.sourcePaths.join('\n'));
    // Before the checks, which then also see a change right after it.
    final compiledFingerprint = compileFingerprint(sourcesFile, compileFlags(sdk, options))!;
    saved?.sources.settle();
    final isOutdated =
        !isEntryIntact || !(saved?.sources.isSettled ?? true) || changedWhileCompiling(sourcesFile, compileStart);
    // Only the flags make the next run compile again.
    fingerprintFile.writeAsStringSync(isOutdated ? flags : compiledFingerprint);
    kernelCache.store(dill);
    if (packageKernels != null && packageKernels.lacksKernels(compiler.sourcePaths)) {
      if (onCI) {
        // CI saves its cache right after the tests, a detached process might
        // not be done by then. A job that keeps no cache would compile for
        // nothing, the first one that does has a cache from this run.
        if (isCachePersisted && !assetsFailed) {
          cachingPackages = packageKernels.fill(sdk, options, entry: compiled.entry, sources: compiler.sourcePaths);
        }
      } else {
        // Not after a failed bundle, which ends the run.
        cachingPackages = assetsRebuilt.then((_) => fillPackageKernelsInBackground());
      }
      // Reported where it is awaited, which can be after the tests.
      cachingPackages?.ignore();
    }
  } else {
    saved?.sources.settle();
  }
  final dillStamp = fileStamp(dill);
  if (broken.isNotEmpty) {
    // Right away, the tests of the others can take minutes.
    status.clear();
    reportBroken(broken);
    if (options.skipUnchanged && broken.keys.any(saved!.hasLoaded)) {
      // The change is not finished. The others run with the next call. Not for
      // a file that never compiled, it would keep them from running at all.
      await cachingPackages;
      writeFileReports(options, const [], const {}, broken, flutter: sdk.isFlutter);
      stdout.writeln(
        '✗ ${broken.length} ${broken.length == 1 ? 'test file does' : 'test files do'} not compile, no test ran',
      );
      return 1;
    }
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
    final bool bundled;
    try {
      bundled = await assetsRebuilt;
    } on Object {
      // Leave no compiler behind, whose own error matters less.
      await cachingPackages?.onError((_, _) {});
      rethrow;
    }
    saved?.refreshAssets(sdk);
    phases[bundled ? 'assets (parallel)' : 'assets (cached)'] = assetsPhase.elapsedMilliseconds;
    phases['wait for assets'] = phase.elapsedMilliseconds;
    markPhase(bundled ? 'assets' : 'wait for assets');
  }
  if (!onCI) {
    await cachingPackages;
  }

  phase = Stopwatch()..start();
  status.show('starting workers');
  final resourceDir = resourceProfileDirectory;
  final recordTimeline = resourceDir != null || options.timelinePath != null;
  final pool = WorkerPool(
    sdk,
    dill,
    options,
    testFiles,
    testConfig: testConfig,
    timelineClock: recordTimeline ? total : null,
  );
  // Also with --workers, whose workers are recycled by the memory they use.
  final resourceMonitor = ResourceMonitor(
    clock: total,
    sampleMemory: recordTimeline,
    liveWorkers: () => pool.liveWorkerPids,
    interval: recordTimeline ? const Duration(milliseconds: 250) : const Duration(milliseconds: 500),
  )..start();
  final reads = fileReads = saved == null ? null : FileReads(saved.roots);
  final runStart = DateTime.now();
  final names = await pool.start();
  status.clear();
  reportBroken(pool.undeclarable, undeclarable: pool.undeclarable.keys.toSet());
  broken = {...broken, ...pool.undeclarable};
  phases['workers ready'] = phase.elapsedMilliseconds;
  markPhase('workers ready');

  phase = Stopwatch()..start();
  // A watch session in this project has its logs there.
  final failureLogs = isInteractiveTerminal() && !isWatchRunning() ? (FailureLogs()..clearAll()) : null;
  bool isStopping = false;
  void save(Map<int, TestResult> results, Set<String> uncertain) {
    if (!isEntryIntact || fileStamp(dill) != dillStamp) {
      // Workers can have the program of another hottest in this project.
      return;
    }
    saved?.record(
      names: names,
      results: results,
      uncertain: {...broken.keys, ...uncertain},
      reads: reads!,
      runStart: runStart,
      declareStart: runStart,
    );
  }

  final interrupts = [
    for (final (signal, code) in [(ProcessSignal.sigint, 130), if (!Platform.isWindows) (ProcessSignal.sigterm, 143)])
      signal.watch().listen((_) async {
        if (isStopping) {
          // The failures of tearDownAll are taken, saving again would miss them.
          return;
        }
        isStopping = true;
        try {
          clearScreen();
          stdout.writeln(pool.describeStopped());
          try {
            save(pool.finishedResults, {...takeTearDownFailures().keys, ...tearDownCrashes.map((it) => it.file)});
          } finally {
            await Worker.killAll();
          }
          await stdout.flush();
        } finally {
          exit(code);
        }
      }),
  ];
  final results = await pool.runAll(names, options.name, resourceMonitor: resourceMonitor, failureLogs: failureLogs);
  for (final it in interrupts) {
    await it.cancel();
  }
  if (isStopping) {
    // Its results are of killed workers, the exit is on its way.
    await Completer<void>().future;
  }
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
  if (onCI && cachingPackages != null) {
    phase = Stopwatch()..start();
    status.show('caching the package kernels for the next checkout');
    await cachingPackages;
    status.clear();
    phases['cache packages'] = phase.elapsedMilliseconds;
  }
  if (failureLogs == null) {
    reportFailures(names, results, flutter: sdk.isFlutter);
  }
  for (final file in broken.keys) {
    stdout.writeln('✗ $file does not load, see its error above');
  }
  final tearDownFailures = takeTearDownFailures();
  reportTearDownFailures(tearDownFailures, failureLogs: failureLogs);
  final tearDownCrashed = reportTearDownCrashes(failureLogs: failureLogs);
  save(results, {...tearDownFailures.keys, ...tearDownCrashed});
  writeFileReports(
    options,
    await pool.locatedDeclarations,
    results,
    broken,
    flutter: sdk.isFlutter,
    tearDownFailures: tearDownFailures,
  );
  final failed =
      results.values.where((r) => r.outcome == TestOutcome.failed).length + broken.length + tearDownFailures.length;
  final flaky = results.values.where((r) => r.outcome == TestOutcome.flaky).length;
  final skipped = results.values.where((r) => r.skipped).length;
  final testMs = results.values.fold<int>(0, (sum, r) => sum + r.ms);
  final isInteractive = isInteractiveTerminal();
  final passed = results.length + broken.length + tearDownFailures.length - failed - flaky - skipped;
  final summary = summaryLine(
    passed: passed,
    failed: failed,
    skipped: skipped,
    flaky: flaky,
    took: total.elapsed,
    workers: pool.workersUsed,
    color: isInteractive,
  );
  if (options.skipUnchanged) {
    final reused = unchanged.files.isEmpty ? '' : '  (${unchanged.describeSkipped()})';
    final state = overallStateText(
      passed: passed + unchanged.passed,
      failed: failed - broken.length - tearDownFailures.length,
      skipped: skipped + unchanged.skipped,
      flaky: flaky,
      tearDowns: tearDownFailures.length,
      hasFilter: options.name != null,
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
      names: names,
      results: results,
      testsPhaseMs: phases['tests'] ?? 0,
      workers: pool.workersUsed,
    );
    if (warning != null) {
      stdout.writeln('\n$warning');
    }
  }
  // Where the time went, for logs and for --verbose.
  if (!isInteractive || options.verbose) {
    for (final e in phases.entries) {
      stdout.writeln('  ${e.key.padRight(18)} ${e.value}ms');
    }
    stdout.writeln('  ${'sum of test time'.padRight(18)} ${testMs}ms');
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
  if (options.skipUnchanged) {
    final Set<String> changed = saved!.sources.changed();
    if (changed.isNotEmpty) {
      stdout.writeln(
        '${formatChangedNames(changed.map((String path) => baseName(withoutSlash(path))))} '
        'changed during the run, run again to test it.',
      );
    }
  }
  return failed == 0 ? 0 : 1;
}
