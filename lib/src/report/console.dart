import 'dart:io';
import 'dart:math';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/file_comments.dart';
import 'package:hottest/src/report/failure_logs.dart';
import 'package:hottest/src/run/hook_result.dart';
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
    return 'It failed as the first test in its $unit, and passed on a rerun in a fresh $unit.\n'
        'It may be flaky.';
  }
  return 'It failed in file order, and passed on an in-order rerun in a fresh $unit.\n'
      'It may be flaky.';
}

/// Prints the output and errors of failed and flaky tests, flaky ones as
/// they failed first.
void reportFailures(List<Declaration> declarations, Map<int, TestResult> results, {bool flutter = true}) {
  final names = [for (final test in declarations) test.name];
  final unit = flutter ? 'engine' : 'isolate';
  for (final MapEntry(key: index, value: result) in results.entries) {
    final test = declarations[index];
    final header = switch (result.outcome) {
      TestOutcome.failed =>
        result.passedAlone
            ? '✗ ${test.file} "${test.testName}"\n'
                  '  It failed after earlier tests of its file, and passed alone in a fresh $unit.\n'
                  '  It may depend on state an earlier test of its file left behind, or be flaky itself.'
                  '${_settingsLines(result.differingSettings).map((line) => '\n$line').join()}'
            : '✗ ${test.file} "${test.testName}"',
      TestOutcome.flaky =>
        '⚠ flaky: ${test.file} "${test.testName}"\n'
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
  int setUps = 0,
  int tearDowns = 0,
  bool noMatch = false,
}) {
  final total = passed + failed + skipped + flaky;
  final String state;
  if (total == 0) {
    state = noMatch ? 'no matching tests' : 'no tests';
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
    if (setUps > 0) '$setUps setUpAll failed',
    if (tearDowns > 0) '$tearDowns tearDownAll failed',
    if (unloaded > 0) '$unloaded ${unloaded == 1 ? 'test file does' : 'test files do'} not load',
  ];
  return '  => ${parts.join(', ')}';
}

/// Says that the selectors of `--tags` and `--exclude-tags` leave no test.
String noTagMatchText({required List<String> tags, required List<String> excludeTags}) {
  final selectors = [for (final tag in tags) '--tags="$tag"', for (final tag in excludeTags) '--exclude-tags="$tag"'];
  return 'No tests ran, no test is left with ${selectors.join(' ')}';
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

/// Show one failure per hook even if per-test isolation ran it repeatedly.
void reportHookFailures(
  List<HookResult> failures,
  List<Declaration> tests,
  Map<int, TestResult> results, {
  FailureLogs? failureLogs,
}) {
  for (final hook in failures) {
    final file = hook.file;
    final blocked = [
      for (final MapEntry(key: i, value: result) in results.entries)
        if (tests[i].file == file && result.blockedBy == hook.name) tests[i].testName,
    ];
    final badge = hook.flaky ? '⚠' : '✗';
    final status = hook.flaky ? ' passed on recheck (flaky)' : '';
    final note = blocked.isEmpty ? '' : ', ${blocked.length} ${blocked.length == 1 ? 'test' : 'tests'} not run';
    final errors = [
      ...hook.errors,
      if (hook.output.isNotEmpty) hook.output.toString(),
      for (final test in blocked) 'Not run: $test',
    ];
    if (failureLogs != null) {
      final path = failureLogs.writeHookFailure(
        testFile: file,
        name: hook.name,
        errors: errors,
        setup: hook.setup,
        flaky: hook.flaky,
      );
      final color = hook.flaky ? 33 : 31;
      _writeLink('\x1B[${color}m$badge\x1B[0m \x1B[2m$file\x1B[0m "${hook.name}"$status$note${_logLine(path)}');
      continue;
    }
    stdout
      ..writeln('\n$badge $file "${hook.name}"$status (${hook.duration.inMilliseconds}ms)$note')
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

/// Returns a warning when a single file dominated a multi-file file-isolation
/// run while other workers sat idle, suggesting to run its tests in parallel or
/// to split the file. Returns null otherwise, and for the [parallel] files.
String? slowFileWarning({
  required List<Declaration> declarations,
  required Map<int, TestResult> results,
  required int testsPhaseMs,
  required int workers,
  Set<String> parallel = const {},
}) {
  final ran = results.entries.where((it) => !it.value.skipped);
  if (ran.map((it) => declarations[it.key].file).toSet().length <= 1) {
    return null;
  }
  final bottlenecks = _dominatingFiles(
    declarations: declarations,
    results: results,
    testsPhaseMs: testsPhaseMs,
    workers: workers,
  ).where((it) => !parallel.contains(it.file)).toList();
  if (bottlenecks.isEmpty) {
    return null;
  }
  final phaseLabel = formatDuration(Duration(milliseconds: testsPhaseMs));
  if (bottlenecks.length == 1) {
    final b = bottlenecks.single;
    final fileLabel = formatDuration(Duration(milliseconds: min(b.ms, testsPhaseMs)));
    return '⚠ ${b.file} (${b.tests} tests) took $fileLabel of the $phaseLabel test run on 1 of $workers workers.\n'
        '  If its tests are independent, add `${FileComment.parallel.text}` at the top of the file to run them across workers, '
        'or split it into smaller test files.';
  }
  final shown = bottlenecks.take(3).toList();
  final more = bottlenecks.length - shown.length;
  return [
    '⚠ ${bottlenecks.length} files took most of the $phaseLabel test run on $workers workers:',
    for (final b in shown)
      '  ${b.file} (${b.tests} tests, ${formatDuration(Duration(milliseconds: min(b.ms, testsPhaseMs)))})',
    if (more > 0) '  and $more more',
    '  If their tests are independent, add `${FileComment.parallel.text}` at the top of the files to run them across workers, or split them into smaller test files.',
  ].join('\n');
}

/// Returns a hint for files that `--isolation=test` kept on one worker while
/// others could have helped, or null. [pinned] has what tears down in each.
/// [workers] is how many the run was allowed to use, as it starts fewer when
/// such a file is all that is left.
String? pinnedFileHint({
  required Map<String, String> pinned,
  required List<Declaration> declarations,
  required Map<int, TestResult> results,
  required List<HookResult> hooks,
  required int testsPhaseMs,
  required int workers,
}) {
  final slow = _dominatingFiles(
    declarations: declarations,
    results: results,
    hooks: hooks,
    testsPhaseMs: testsPhaseMs,
    workers: workers,
  ).where((it) => pinned.containsKey(it.file)).take(3).toList();
  if (slow.isEmpty) {
    return null;
  }
  String took(int ms) => formatDuration(Duration(milliseconds: min(ms, testsPhaseMs)));
  return [
    for (final it in slow)
      '⚠ ${it.file} (${it.tests} tests) ran on one worker for ${took(it.ms)} because of its ${pinned[it.file]}.',
    '  If its tests and setup can run on several workers at once, add `${FileComment.parallel.text}` at the top of the file.',
  ].join('\n');
}

/// The files that kept a run of at least 5 s going on their own, the longest
/// first. The time of [hooks] counts too.
List<({String file, int tests, int ms})> _dominatingFiles({
  required List<Declaration> declarations,
  required Map<int, TestResult> results,
  required int testsPhaseMs,
  required int workers,
  List<HookResult> hooks = const [],
}) {
  if (workers <= 1 || testsPhaseMs < 5000) {
    return const [];
  }
  final byFile = <String, ({int tests, int ms})>{};
  void add(String file, {required int tests, required int ms}) {
    final prev = byFile[file];
    byFile[file] = (tests: (prev?.tests ?? 0) + tests, ms: (prev?.ms ?? 0) + ms);
  }

  for (final MapEntry(key: index, value: result) in results.entries) {
    if (!result.skipped) {
      add(declarations[index].file, tests: 1, ms: result.ms);
    }
  }
  for (final hook in hooks) {
    add(hook.file, tests: 0, ms: hook.duration.inMilliseconds);
  }
  final evenShareMs = byFile.values.fold(0, (sum, it) => sum + it.ms) / workers;
  return [
    for (final MapEntry(key: file, value: stats) in byFile.entries)
      if (stats.tests >= 2 && stats.ms >= testsPhaseMs * 0.75 && stats.ms > evenShareMs * 1.25)
        (file: file, tests: stats.tests, ms: stats.ms),
  ]..sort((a, b) => b.ms.compareTo(a.ms));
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
