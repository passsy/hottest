import 'dart:io';
import 'dart:math';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/report/failure_logs.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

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

/// The state of all tests, also of those that did not run just now, for the end
/// of a run.
String overallStateText({
  required int passed,
  int failed = 0,
  int skipped = 0,
  int flaky = 0,
  int unloaded = 0,
  int tearDowns = 0,
  bool hasFilter = false,
}) {
  final total = passed + failed + skipped + flaky;
  final String state;
  if (total == 0) {
    state = hasFilter ? 'no matching tests' : 'no tests';
  } else if (skipped > 0 || flaky > 0) {
    state = [
      if (passed > 0) '$passed passed',
      if (failed > 0) '$failed failed',
      if (skipped > 0) '$skipped skipped',
      if (flaky > 0) '$flaky flaky',
    ].join(', ');
  } else if (failed == 0) {
    state = total == 1 ? '1 test passes' : 'all $total tests pass';
  } else {
    state = total == 1 ? '1 test fails' : '$failed of $total tests fail';
  }
  final parts = [
    if (total > 0 || unloaded == 0) state,
    if (tearDowns > 0) '$tearDowns tearDownAll failed',
    if (unloaded > 0) '$unloaded ${unloaded == 1 ? 'test file does' : 'test files do'} not load',
  ];
  return '  => ${parts.join(', ')}';
}

/// What finished before the run stopped, including tests still awaiting a retry.
String stoppedText(int total, Iterable<TestOutcome> outcomes) {
  final counts = {for (final outcome in TestOutcome.values) outcome: 0};
  for (final outcome in outcomes) {
    counts[outcome] = counts[outcome]! + 1;
  }
  return [
    'stopped: ${counts[TestOutcome.passed]} of $total tests passed',
    for (final outcome in [TestOutcome.failed, TestOutcome.skipped, TestOutcome.flaky])
      if (counts[outcome]! > 0) '${counts[outcome]} ${outcome.name}',
    if (total > outcomes.length) '${total - outcomes.length} did not run to the end',
  ].join(', ');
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

/// Prints [text], without its colors where nothing shows them.
void _writeLink(String text) =>
    stdout.writeln(isInteractiveTerminal() ? text : text.replaceAll(RegExp(r'\x1B\[[0-9;]*m'), ''));

/// Prints the errors of the tearDownAlls that threw, by file.
///
/// When [failureLogs] is provided (interactive terminal or `--watch`), writes each failure
/// to its own log file and prints only the compact link instead of dumping
/// errors after the run.
void reportTearDownFailures(Map<String, List<String>> failures, {FailureLogs? failureLogs}) {
  for (final MapEntry(key: file, value: errors) in failures.entries) {
    if (failureLogs != null) {
      final path = failureLogs.writeTearDownFailure(testFile: file, errors: errors);
      _writeLink('\x1B[31m✗\x1B[0m \x1B[2m$file\x1B[0m "(tearDownAll)"${_logLine(path)}');
      continue;
    }
    stdout
      ..writeln('\n✗ $file "(tearDownAll)"')
      ..writeln(errors.join('\n').trim());
  }
}

String _logLine(String? path) => path == null ? '' : '\n  \x1B[2m$path\x1B[0m';

/// Prints which files' tearDownAll crashed their worker since the last
/// call, with what the worker printed. Their tests' results stand: the
/// tests passed or failed before.
///
/// Returns the files whose `tearDownAll` crashed so callers can avoid clearing
/// their crash logs.
Set<String> reportTearDownCrashes({FailureLogs? failureLogs}) {
  // Once per file, with --isolation=test it crashes after every test.
  final byFile = <String, List<TearDownCrash>>{};
  for (final crash in tearDownCrashes) {
    (byFile[crash.file] ??= []).add(crash);
  }
  tearDownCrashes.clear();
  for (final MapEntry(key: file, value: crashes) in byFile.entries) {
    final crash = crashes.first;
    final times = crashes.length > 1 ? ', ${crashes.length} times' : '';
    if (failureLogs != null) {
      final path = failureLogs.writeTearDownCrash(testFile: file, crashes: crashes);
      _writeLink(
        '\x1B[33m⚠ tearDownAll of $file crashed its worker (exit code ${crash.exitCode}$times)\x1B[0m${_logLine(path)}',
      );
      continue;
    }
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
  return byFile.keys.toSet();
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

/// Returns a warning when a single file dominated a multi-file file-isolation
/// run while other workers sat idle, suggesting splitting the file (or using
/// `--isolation=test`) to save execution time. Returns null otherwise.
String? slowFileWarning({
  required List<String> names,
  required Map<int, TestResult> results,
  required int testsPhaseMs,
  required int workers,
}) {
  if (workers <= 1 || testsPhaseMs < 5000) {
    return null;
  }
  final byFile = <String, ({int tests, int ms})>{};
  var totalTestMs = 0;
  for (final MapEntry(key: index, value: result) in results.entries) {
    if (result.skipped) {
      continue;
    }
    final file = splitTestName(names[index]).$1;
    final prev = byFile[file];
    byFile[file] = (tests: (prev?.tests ?? 0) + 1, ms: (prev?.ms ?? 0) + result.ms);
    totalTestMs += result.ms;
  }
  if (byFile.length <= 1 || totalTestMs <= 0) {
    return null;
  }
  final evenShareMs = totalTestMs / workers;
  final bottlenecks = [
    for (final MapEntry(key: file, value: stats) in byFile.entries)
      if (stats.tests >= 2 && stats.ms >= testsPhaseMs * 0.75 && stats.ms > evenShareMs * 1.25)
        (file: file, tests: stats.tests, ms: stats.ms),
  ]..sort((a, b) => b.ms.compareTo(a.ms));
  if (bottlenecks.isEmpty) {
    return null;
  }
  final phaseLabel = formatDuration(Duration(milliseconds: testsPhaseMs));
  if (bottlenecks.length == 1) {
    final b = bottlenecks.single;
    final fileLabel = formatDuration(Duration(milliseconds: min(b.ms, testsPhaseMs)));
    return '⚠ ${b.file} (${b.tests} tests) took $fileLabel of the $phaseLabel test run on 1 of $workers workers.\n'
        '  Split it into smaller test files to run it across workers and save time, '
        'or pass --isolation=test if its tests are independent.';
  }
  final shown = bottlenecks.take(3).toList();
  final more = bottlenecks.length - shown.length;
  return [
    '⚠ ${bottlenecks.length} files took most of the $phaseLabel test run on $workers workers:',
    for (final b in shown)
      '  ${b.file} (${b.tests} tests, ${formatDuration(Duration(milliseconds: min(b.ms, testsPhaseMs)))})',
    if (more > 0) '  and $more more',
    '  Split them into smaller test files to run them across workers and save time, or pass --isolation=test if their tests are independent.',
  ].join('\n');
}

/// Returns a tip suggesting `--isolation=file` when a per-test run executed
/// many tiny tests, or null otherwise.
String? isolateFilesHint({
  required int ranTests,
  required int fileCount,
  required int testBodyMs,
  required int testsPhaseMs,
  required bool flutter,
}) {
  if (ranTests < 200 || testsPhaseMs < 2000 || ranTests <= fileCount) {
    return null;
  }
  final avgTestMs = testBodyMs / ranTests;
  if (avgTestMs > 5) {
    return null;
  }
  final unit = flutter ? 'engine' : 'isolate';
  final avgLabel = avgTestMs < 1 ? '<1ms' : '${avgTestMs.toStringAsFixed(1)}ms';
  return 'Tip: $ranTests small tests averaged $avgLabel each '
      '(${formatDuration(Duration(milliseconds: testBodyMs))} of test work in '
      '${formatDuration(Duration(milliseconds: testsPhaseMs))}).\n'
      '  --isolation=file can be faster by reusing one $unit per file, '
      'at the risk of shared state between tests in the same file.';
}
