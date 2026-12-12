import 'dart:io';
import 'package:hottest/src/analysis.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

/// Says which files run in one worker because of [sharedSetUps].
void reportSharedSetUps(List<SharedSetUp> sharedSetUps, {required bool verbose}) {
  final shown = sharedSetUps.take(verbose ? sharedSetUps.length : 5).toList();
  final warning = sharedSetUpWarning(shown, more: sharedSetUps.length - shown.length, color: isInteractiveTerminal());
  stdout.writeln('\n$warning');
}

/// Says that [file] runs in one worker because [test] relies on [reliesOn],
/// or on several tests before it when that is null. [settings] are the
/// Flutter settings that differed at its start, see [differingSettings].
void reportOrdered(
  String file,
  String test,
  String? reliesOn, {
  required bool isNew,
  List<String> settings = const [],
}) {
  final cause = reliesOn == null ? 'the tests before it' : '"$reliesOn"';
  if (!isNew) {
    stdout.writeln('\n↪ $file runs in one worker in order, "$test" relies on $cause. Fix it for parallel speed.');
    return;
  }
  stdout
    ..writeln('\n↪ relies on earlier tests: $file "$test"')
    ..writeln('  It fails without $cause and passes after, as dart test and flutter test always run them first.');
  _settingsLines(settings).forEach(stdout.writeln);
  stdout
    ..writeln('  The file now runs in one worker in order, until it changes, which costs the parallel speedup.')
    ..writeln(
      '  Let each test create what it needs itself and clean it up with addTearDown, to run its tests in parallel again.',
    );
}

/// The Flutter settings that differed between a test's run alone and in
/// order, and how a test puts them back.
List<String> _settingsLines(List<String> settings) => [
  if (settings.isNotEmpty) ...[
    '  Flutter settings at its start:',
    for (final setting in settings) '    $setting',
    '  An earlier test changes them without putting them back, as addTearDown(tester.view.reset) would.',
  ],
];

/// What happened to a flaky test, only what the run saw: the test it ran
/// after, and that it passed alone.
String flakyStatement(List<String> names, TestResult result, {bool flutter = true}) {
  final unit = flutter ? 'engine' : 'isolate';
  if (result.infraFailure) {
    return 'It failed because its worker or $unit hung or exited, and passed on a rerun in a fresh $unit.\n'
        'It may be flaky.';
  }
  if (result.ranAlone) {
    return 'It failed as the first test of its file, and passed on a rerun in a fresh $unit.\n'
        'It may be flaky.';
  }
  // Only a test that ran in file order gets the in-order rerun.
  return 'It failed in file order, and passed on an in-order rerun in a fresh $unit.\n'
      'It may be flaky.';
}

/// Prints the output and errors of failed and flaky tests, flaky ones as
/// they failed first.
void reportFailures(List<String> names, Map<int, TestResult> results, {bool flutter = true}) {
  final unit = flutter ? 'engine' : 'isolate';
  for (final MapEntry(key: index, value: result) in results.entries) {
    final header = switch (result.outcome) {
      TestOutcome.failed =>
        result.passedAlone
            ? '✗ ${testLabel(names[index])}\n'
                  '  It failed after earlier tests of its file, and passed alone in a fresh $unit.\n'
                  '  It may depend on state an earlier test of its file left behind, or be flaky itself.'
                  '${_settingsLines(result.differingSettings).map((line) => '\n$line').join()}'
            : '✗ ${testLabel(names[index])}',
      TestOutcome.flaky =>
        '⚠ flaky: ${testLabel(names[index])}\n'
            '${flakyStatement(names, result, flutter: flutter).split('\n').map((line) => '  $line').join('\n')}',
      TestOutcome.passed || TestOutcome.skipped => null,
    };
    if (header == null) {
      continue;
    }
    stdout
      ..writeln('\n$header')
      ..writeln(result.output ?? '')
      ..writeln(result.errors.join('\n'));
  }
}

/// Prints why the [broken] test files don't compile, or for those of
/// [undeclarable], why their main threw.
void reportBroken(Map<String, String> broken, {Set<String> undeclarable = const {}}) {
  for (final MapEntry(key: file, value: output) in broken.entries) {
    stdout
      ..writeln(undeclarable.contains(file) ? '\n✗ $file failed to load: its main threw' : '\n✗ $file does not compile')
      ..writeln(output.trim());
  }
}

/// Prints which files' tearDownAll crashed their worker since the last
/// call, with what the worker printed. Their tests' results stand: the
/// tests passed or failed before.
void reportTearDownCrashes() {
  // Once per file, with --isolate-tests it crashes after every test.
  final byFile = <String, List<TearDownCrash>>{};
  for (final crash in tearDownCrashes) {
    (byFile[crash.file] ??= []).add(crash);
  }
  tearDownCrashes.clear();
  for (final MapEntry(key: file, value: crashes) in byFile.entries) {
    final crash = crashes.first;
    final times = crashes.length > 1 ? ', ${crashes.length} times' : '';
    stdout
      ..writeln('\n⚠ tearDownAll of $file crashed its worker (exit code ${crash.exitCode}$times)')
      ..writeln('  The results of its tests stand.');
    final log = crash.log.trim();
    if (log.isNotEmpty) {
      final lines = log.split('\n');
      // The end of a long log, where the crash shows.
      final shown = lines.length > 40 ? ['...', ...lines.sublist(lines.length - 40)] : lines;
      stdout.writeln(shown.map((line) => '  $line').join('\n'));
    }
  }
}

/// The file and the rest of a test's name, which starts with the file.
/// A test as hottest prints it, its name quoted to tell it from the text
/// around it: `test/a_test.dart "group test"`.
String testLabel(String fullName) {
  final (file, name) = splitTestName(fullName);
  return '$file "$name"';
}

(String, String) splitTestName(String name) {
  final space = name.indexOf(' ');
  return space < 0 ? (name, '') : (name.substring(0, space), name.substring(space + 1));
}

/// Returns a one-line tip suggesting `--isolate-files` when a per-test run
/// spent most of its time spawning isolated environments for many tiny tests,
/// or null when per-test isolation did not dominate the run.
String? isolateFilesHint({
  required int ranTests,
  required int fileCount,
  required int testBodyMs,
  required int testsPhaseMs,
  required int workers,
  required bool flutter,
}) {
  if (ranTests < 200 || testsPhaseMs < 2000 || fileCount <= 0 || ranTests <= fileCount * 5) {
    return null;
  }
  final avgTestMs = testBodyMs / ranTests;
  if (avgTestMs > 5) {
    return null;
  }
  final perWorkerBodyMs = testBodyMs / (workers > 0 ? workers : 1);
  if (perWorkerBodyMs >= testsPhaseMs * 0.5) {
    return null;
  }
  final unit = flutter ? 'engine' : 'isolate';
  final avgLabel = avgTestMs < 1 ? '<1ms' : '${avgTestMs.toStringAsFixed(1)}ms';
  return 'Tip: $ranTests small tests averaged $avgLabel each '
      '(${formatDuration(Duration(milliseconds: testBodyMs))} of test work in '
      '${formatDuration(Duration(milliseconds: testsPhaseMs))}). '
      'Try --isolate-files to avoid per-test $unit startup.';
}
