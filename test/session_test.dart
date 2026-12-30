// A cold compile of a Flutter test takes longer than the default 30s on CI.
@Timeout.factor(4)
library;

import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/session.dart';
import 'package:hottest/src/report/failure_logs.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';
import 'src/hottest_binary.dart';

/// Several hottest at once in one project.
void main() {
  test('test scopes overlap in the file or folder that is in both', () {
    String? overlap(Set<String> a, Set<String> b, {Set<String> excludes = const {}}) {
      final first = TestScope(a, excludes);
      final second = TestScope(b);
      expect(first.overlap(second), second.overlap(first));
      return first.overlap(second);
    }

    expect(overlap({'test/a_test.dart'}, {'test/b_test.dart'}), isNull);
    expect(overlap({'test/login'}, {'test/cart'}), isNull);
    expect(overlap({'test/login'}, {'test/login_form'}), isNull);
    expect(overlap({'test/a_test.dart'}, {'test/a_test.dart'}), 'test/a_test.dart');
    expect(overlap({'test/login'}, {'test/login/form_test.dart'}), 'test/login/form_test.dart');
    expect(overlap({'e2e', 'test'}, {'tool', 'test/cart'}), 'test/cart');
    expect(overlap({'test'}, {'test/a_test.dart'}, excludes: {'test/a_test.dart'}), isNull);
  });

  test('only the logs of covered test files are deleted, also of files that are gone', () {
    final temp = Directory.systemTemp.createTempSync('hottest_scoped_logs_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final all = FailureLogs(directory: temp.path);
    final cart = all.writeTearDownFailure(testFile: 'test/cart/gone_test.dart', errors: ['error'])!;
    final login = all.writeTearDownFailure(testFile: 'test/login/form_test.dart', errors: ['error'])!;

    FailureLogs(directory: temp.path, covers: const TestScope({'test/cart'}).covers).clearAll();
    expect(File(cart).existsSync(), isFalse);
    expect(File(login).existsSync(), isTrue);
    FailureLogs(directory: temp.path, covers: const TestScope({'test/login'}).covers).retainTests([]);
    expect(File(login).existsSync(), isFalse);
  });

  test('two runs that start at once each run their own test file', () async {
    final fixture = await Fixture.dart('hottest_two_runs_');
    addTearDown(fixture.dispose);
    for (final name in ['a', 'b']) {
      fixture.write('test/${name}_test.dart', _failing(name));
    }
    final runs = await Future.wait([
      for (final name in ['a', 'b']) _run(fixture, ['test/${name}_test.dart']),
    ]);
    for (final (index, name) in ['a', 'b'].indexed) {
      final output = '${runs[index].stdout}';
      expect(runs[index].exitCode, 1, reason: '$output${runs[index].stderr}');
      expect(output, contains(RegExp('^✗ 1 failed  ✓ 1 passed', multiLine: true)));
      expect(File('${fixture.root}/${_logIn(output)}').readAsStringSync(), contains('$name is broken'));
    }
    // A kernel takes a few hundred megabytes in a Flutter app.
    expect(File('${fixture.root}/build/hottest/entry-2.dill').existsSync(), isFalse);
  });

  test('two watches of different files work side by side, a third one of the same file is refused', () async {
    final fixture = await Fixture.dart('hottest_two_watches_');
    addTearDown(fixture.dispose);
    for (final name in ['a', 'b', 'c']) {
      fixture.write('test/${name}_test.dart', _failing(name));
    }
    final [a, b] = await Future.wait([
      for (final name in ['a', 'b']) fixture.watch(['--workers=1', 'test/${name}_test.dart']),
    ]);
    await Future.wait([
      for (final watch in [a, b]) watch.nextSummary(passed: 1, failed: 1),
    ]);
    await Future.wait([
      for (final watch in [a, b]) watch.next('Watching '),
    ]);
    final logs = {
      for (final watch in [a, b]) File('${fixture.root}/${_logIn(watch.log)}'),
    };

    final refused = await _run(fixture, ['--watch', 'test']);
    expect(refused.exitCode, 64, reason: '${refused.stdout}');
    expect(refused.stderr, contains(RegExp(r'^test/[ab]_test\.dart is already watched by another hottest \(pid \d+')));

    final run = await _run(fixture, ['test/c_test.dart']);
    expect(run.exitCode, 1, reason: '${run.stderr}');
    logs.add(File('${fixture.root}/${_logIn('${run.stdout}')}'));
    expect([for (final log in logs) log.existsSync()], [true, true, true]);

    fixture.write('test/a_test.dart', _failing('a').replaceFirst('throw', '// throw'));
    await a.nextSummary(passed: 2);
    fixture.write('test/b_test.dart', _failing('b').replaceFirst('throw', '// throw'));
    await b.nextSummary(passed: 2);
    expect([for (final log in logs) log.existsSync()], [false, false, true]);
  });

  test('two runs that start at once bundle the assets once', tags: 'flutter', skip: skipWithoutFlutter, () async {
    final fixture = await Fixture.flutter('hottest_two_flutter_runs_');
    addTearDown(fixture.dispose);
    final pubspec = File('${fixture.root}/pubspec.yaml');
    fixture
      ..write('pubspec.yaml', '${pubspec.readAsStringSync()}flutter:\n  assets:\n    - data.txt\n')
      ..write('data.txt', 'bundled');
    pubspec.setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 5)));
    for (final name in ['a', 'b']) {
      fixture.write('test/${name}_test.dart', '''
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
void main() => testWidgets('$name', (tester) async {
  expect(await rootBundle.loadString('data.txt'), 'bundled');
});
''');
    }
    final runs = await Future.wait([
      for (final name in ['a', 'b']) _run(fixture, ['test/${name}_test.dart']),
    ]);
    for (final run in runs) {
      expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
      expect(run.stdout, contains('✓ 1 passed'));
    }
  });
}

String _failing(String name) =>
    '''
import 'package:test/test.dart';
void main() {
  test('$name passes', () {});
  test('$name fails', () {
    throw '$name is broken';
  });
}
''';

String _logIn(String output) => RegExp(r'build/hottest/failures/\S+__\w_fails_\w+\.log').firstMatch(output)![0]!;

Future<ProcessResult> _run(Fixture fixture, List<String> args) async {
  return Process.run(
    Platform.resolvedExecutable,
    [...await HottestBinary.command, '--workers=1', ...args],
    workingDirectory: fixture.root,
    environment: fixture.localEnvironment,
    includeParentEnvironment: false,
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
}
