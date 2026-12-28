import 'dart:async';
import 'dart:io';
import 'package:hottest/src/cli/cache.dart';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/cli/run_once.dart';
import 'package:hottest/src/cli/update.dart';
import 'package:hottest/src/cli/watch.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/compile/package_kernel_cache.dart';
import 'package:hottest/src/embedded_sources.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/windows_resources.dart';

const usage = '''
Runs the tests of a Flutter or Dart project in warm workers.

Usage: hottest [options] [paths...]
       hottest upgrade [version]    Install the latest release, or that one.
       hottest cache [clean | max-size [size]]
                                    Show, delete or limit the kernel cache.

Run it in the project, after pub get. Without paths it runs test/, paths
may name test files or folders anywhere in the project, like e2e/.
Options take their value as --name=<value> or --name <value>, a flag turns
off as --no-<flag>, and -- ends the options.

Each failure is printed the moment it happens, with a log file that has its
errors and output. For fast feedback, read the output while the tests run and
start on the first failure, long before the slowest test ends.

While you work on the code, or to run only some tests, use
  hottest --skip-unchanged --isolation=test [paths...]
It leaves out what still passes, runs the tests of a file in parallel and does
not run failed tests a second time. When you are done, run
  hottest --skip-unchanged
once, which runs the tests of a file in order, like flutter test and CI.

Select tests
  -n, --name=<text>             Only tests whose name contains the text.
  --exclude=<file>[,<file>]     Leave out these test files.
  -t, --tags=<selector>         Only tests whose tags match, repeatable.
  -x, --exclude-tags=<selector> Leave out tests whose tags match, repeatable.
  --total-shards=<n>            Split the tests into n shards,
  --shard-index=<i>             and run shard i, from 0.
  --test-randomize-ordering-seed=<n|random>
                                Shuffle the tests with this seed.
  --skip-unchanged              Leave out test files whose tests all passed in an
                                earlier run and that use no file that changed
                                since. Failed tests always run again.

Run
  --watch                       Keep running: hot reload saved files and rerun.
                                In a pipe or file, each run ends with a line
                                that says done.
  -j, --workers=<n>             Maximum workers. Low memory can reduce this.
                                Default starts at 3 per 4 cores and adapts.
                                Watch mode aims for 80% of the CPU.
                                Also --concurrency, like flutter test.
  --no-memory-guard             Disable RAM limits on worker count and
                                size-based recycling (keeps the 200-engine cap;
                                or set HOTTEST_MEMORY_GUARD=off).
  --isolation=<file|test>       file: a file's tests one after another in a fresh
                                isolate or engine, like flutter test (default).
                                test: every test in a fresh isolate or engine of
                                its own. Runs a file's tests in parallel and
                                catches hidden dependencies between tests.
  --isolate-fonts               Recycle Flutter workers that loaded custom fonts
                                (FontLoader / loadFontFromList) before the next
                                test or file. Off by default for speed.
  --allow-network               Let tests reach the network, which they can't
                                by default. Widget tests keep Flutter's mock.
  --dart-define=<KEY=value>     Like flutter test, repeatable.
  --dart-flags=<flags>          Flags for the Dart VM of the workers.
  --force-compile               Compile even when no source changed.

Report
  --verbose                     Print where the time went.
  --coverage                    Write coverage/lcov.info.
  --coverage-path=<path>        Write the coverage there instead.
  --live=<timeline|workers|log> Show worker progress with their latest tests
                                (default) or without, in interactive terminals.
                                log prints the long log of CI, with a line per
                                second, full errors, scaling and slow tests.
                                With --watch, or in a pipe or file, a short log
                                links to the full errors.
  --timeline                    Write build/hottest/timeline.html with test spans,
                                worker CPU and memory. Refreshes on watch runs.
  --timeline-path=<path>        Write the timeline there instead.
  --file-reporter=<json|junit>:<path>
                                Also write the results to a file, repeatable.

SDK, by default the one pub get ran with
  --flutter-sdk=<folder>        --dart-sdk=<folder>
  --flutter-binary=<path>       --dart-binary=<path>
  --flutter-command=<command>   --dart-command=<command>, like "puro flutter"

  -h, --help                    Print this.
      --version                 Print the version of hottest.

Once a day, hottest looks for a new release and says so after a run, not on
CI and not with HOTTEST_NO_UPDATE_CHECK set.
''';

Future<void> runHottest(List<String> args) async {
  if (args.contains('-h') || args.contains('--help')) {
    stdout.write(usage);
    return;
  }
  if (args.firstOrNull == 'upgrade') {
    exit(await upgrade(args.sublist(1)));
  }
  if (args.firstOrNull == 'cache') {
    exit(cacheCommand(args.sublist(1)));
  }
  try {
    final options = Options.parse(args);
    if (options.help) {
      stdout.write(usage);
      return;
    }
    if (options.version) {
      stdout.writeln('hottest $hottestVersion');
      return;
    }
    final fillAfter = options.fillPackageKernelsAfter;
    if (fillAfter != null) {
      await fillPackageKernelsAfterExit(fillAfter, options);
      return;
    }
    hottestArguments = args;
    printsLog = options.liveLog;
    final sdk = Sdk.locate(options.sdk);
    // Once at startup, a watch session that restarts reports it instead.
    checkPackageConfigCurrent(packageConfig: packageConfigPath, package: Directory.current.path);
    // Dart 3.0 and older ship only the JIT snapshot of the compiler, and
    // what hottest writes into the project needs the language of 3.3.
    final [major, minor, ...] = [...sdk.languageVersion.split('.').map(int.tryParse), null, null];
    final isTooOld = major == null || minor == null || major < 3 || (major == 3 && minor < 3);
    if (isTooOld || !File(sdk.frontendServer).existsSync()) {
      throw UsageException(
        'hottest needs Dart 3.3 or Flutter 3.19 or newer, the SDK at ${sdk.dartSdk} is Dart ${sdk.languageVersion}.',
      );
    }
    if (options.watch) {
      await runWatch(options);
      return;
    }
    final updateCheck = UpdateCheck.start();
    final code = await runOnce(options);
    final notice = updateCheck?.takeNotice();
    if (notice != null) {
      stderr.writeln(notice);
    }
    exit(code);
  } on UsageException catch (error) {
    stderr.writeln(error.message);
    exit(64);
  } on CompileError catch (error) {
    // The stack trace of hottest would only hide it.
    stderr.writeln('$error\ncompile failed, no test ran');
    exit(1);
  }
}

/// The arguments hottest runs with, to start it again for the package
/// kernels.
List<String> hottestArguments = const [];

/// Makes hottest fill the package kernels once the process with that id
/// exited, see [fillPackageKernelsInBackground].
const fillAfterFlag = '--fill-package-kernels-after';

/// Caches the package kernels of this compile in a process of its own, that
/// waits for this one to exit. A new checkout of a project compiles them
/// again for 7s, which nobody should have to wait for after their tests, and
/// which would slow the tests down when it ran beside them.
Future<void> fillPackageKernelsInBackground() async {
  final executable = Platform.resolvedExecutable;
  final script = Platform.script.toFilePath();
  // A native executable is its own script, the VM needs the snapshot.
  final isNative = Platform.isWindows ? script.toLowerCase() == executable.toLowerCase() : script == executable;
  final arguments = [
    if (!isNative) ...[...Platform.executableArguments, script],
    ...hottestArguments,
    '$fillAfterFlag=$pid',
  ];
  if (Platform.isWindows) {
    // On Windows, ProcessStartMode.detached launches with DETACHED_PROCESS and
    // NUL stdio (bInheritHandles = FALSE), so pipes do not wait for it.
    final child = await Process.start(executable, arguments, mode: ProcessStartMode.detached);
    setWindowsProcessBelowNormalPriority(child.pid);
    return;
  }
  // A detached process keeps the stdout of this one, so `hottest | tee`
  // would wait for it. Its own goes to a log instead.
  final log = File('$outDir/cache_packages.log').absolute.path;
  await Process.start('/bin/sh', [
    '-c',
    'exec "\$@" </dev/null >"$log" 2>&1',
    'sh',
    executable,
    ...arguments,
  ], mode: ProcessStartMode.detached);
}

Future<void> fillPackageKernelsAfterExit(int parent, Options options) async {
  if (Platform.isWindows) {
    setWindowsProcessBelowNormalPriority(pid);
    await waitForWindowsProcessExit(parent);
  } else {
    while (Process.runSync('kill', ['-0', '$parent']).exitCode == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }
  final sdk = Sdk.locate(options.sdk);
  final sources = File('$outDir/entry${options.dillSuffix}.dill.sources');
  if (!sources.existsSync()) {
    return;
  }
  await PackageKernels.load(
    sdk,
    options,
  )?.fill(sdk, options, entry: File('$outDir/entry.dart'), sources: sources.readAsLinesSync());
}
