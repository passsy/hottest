import 'dart:io';
import 'package:hottest/src/analysis.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/test_report.dart';

/// Says which files run in one worker because of [sharedSetUps].
void reportSharedSetUps(List<SharedSetUp> sharedSetUps, {required bool verbose}) {
  final shown = sharedSetUps.take(verbose ? sharedSetUps.length : 5).toList();
  final warning = sharedSetUpWarning(shown, more: sharedSetUps.length - shown.length, color: isInteractiveTerminal());
  stdout.writeln('\n$warning');
}

/// Says that [file] runs in one worker because [test] relies on [reliesOn],
/// or on several tests before it when that is null.
void reportOrdered(String file, String test, String? reliesOn, {required bool isNew}) {
  final cause = reliesOn == null ? 'the tests before it' : '"$reliesOn"';
  if (!isNew) {
    stdout.writeln('\n↪ test/$file runs in one worker in order, "$test" relies on $cause. Fix it for parallel speed.');
    return;
  }
  stdout
    ..writeln('\n↪ relies on earlier tests: test/$file "$test"')
    ..writeln('  It fails without $cause and passes after, as dart test and flutter test always run them first.')
    ..writeln('  The file now runs in one worker in order, until it changes, which costs the parallel speedup.')
    ..writeln('  Let each test set up what it needs, in setUp or in the test, to run its tests in parallel again.');
}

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
  if (result.ranInOrder) {
    return 'It failed in file order, and passed on an in-order rerun in a fresh $unit.\n'
        'It may be flaky.';
  }
  final after = result.after;
  if (after == null) {
    return 'It failed as the first test of a shared worker, and passed alone in a fresh worker.\n'
        'It may be flaky.';
  }
  final more = switch (result.ranAfter - 1) {
    <= 0 => '',
    1 => ' and 1 other test',
    final n => ' and $n other tests',
  };
  return 'It failed in a shared worker after ${testLabel(names[after])}$more, and passed alone in a fresh worker.\n'
      'It may depend on state an earlier test left behind, or be flaky itself.';
}

/// Prints the output and errors of failed and flaky tests, flaky ones as
/// they failed in the shared worker.
void reportFailures(List<String> names, Map<int, TestResult> results, {bool flutter = true}) {
  final unit = flutter ? 'engine' : 'isolate';
  for (final MapEntry(key: index, value: result) in results.entries) {
    final header = switch (result.outcome) {
      TestOutcome.failed =>
        result.passedAlone
            ? '✗ ${testLabel(names[index])}\n'
                  '  It failed after earlier tests of its file, and passed alone in a fresh $unit.\n'
                  '  It may depend on state an earlier test of its file left behind, or be flaky itself.'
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

/// The file and the rest of a test's name, which starts with the file.
/// A test as hottest prints it, its name quoted to tell it from the text
/// around it: `test/a_test.dart "group test"`.
String testLabel(String fullName) {
  final (file, name) = splitTestName(fullName);
  return 'test/$file "$name"';
}

(String, String) splitTestName(String name) {
  final space = name.indexOf(' ');
  return space < 0 ? (name, '') : (name.substring(0, space), name.substring(space + 1));
}
