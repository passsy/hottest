import 'dart:async';
import 'dart:io';
import 'package:hottest/src/cli/cache.dart';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/cli/run_once.dart';
import 'package:hottest/src/cli/session.dart';
import 'package:hottest/src/cli/update.dart';
import 'package:hottest/src/cli/usage.dart';
import 'package:hottest/src/cli/watch.dart';
import 'package:hottest/src/compile/package_kernel_cache.dart';
import 'package:hottest/src/embedded_sources.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/windows_resources.dart';

Future<void> runHottest(List<String> args) async {
  if (args.contains('-h') || args.contains('--help')) {
    stdout.write(usage());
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
      stdout.write(usage());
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
  const files = SessionFiles.firstRun;
  final sources = files.sources(options.dillSuffix);
  if (!sources.existsSync()) {
    return;
  }
  await PackageKernels.load(sdk, options)?.fill(sdk, options, entry: files.entry, sources: sources.readAsLinesSync());
}
