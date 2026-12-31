import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/cli/session.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/report/failure_logs.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';
import 'src/hottest_binary.dart';

Declaration _declaration(String file, String name) =>
    (file: file, name: '$file $name', url: null, line: null, column: null, timeoutMs: null);

void main() {
  group('FailureLogs', () {
    late Directory temp;
    late FailureLogs logs;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('hottest_failure_logs_');
      logs = FailureLogs(directory: '${temp.path}/failures', now: () => DateTime.utc(2026, 12, 24, 22));
    });

    tearDown(() {
      if (temp.existsSync()) {
        temp.deleteSync(recursive: true);
      }
    });

    test('deletes only logs of covered files, also of files that are gone', () {
      final cart = logs.writeTearDownFailure(testFile: 'test/cart/gone_test.dart', errors: ['error'])!;
      final login = logs.writeTearDownFailure(testFile: 'test/login/form_test.dart', errors: ['error'])!;

      FailureLogs(directory: logs.directory, covers: const TestScope({'test/cart'}).covers).clearAll();
      expect(File(cart).existsSync(), isFalse);
      expect(File(login).existsSync(), isTrue);
      FailureLogs(directory: logs.directory, covers: const TestScope({'test/login'}).covers).retainTests([]);
      expect(File(login).existsSync(), isFalse);
    });

    test('keeps the logs of a test whose name has a line like the one with the file', () {
      final test = _declaration('test/cart/parser_test.dart', 'parses\nFile: test/login/input.txt');
      final failure = logs.writeFailure(
        test: test,
        result: TestResult(1, const ['error'], null),
        isolation: Isolation.file,
        flutter: false,
      )!;
      final recheck = logs.writeRecheck(
        test: test,
        retry: TestResult(1, const ['error'], null),
        flutter: false,
        becameFlaky: false,
        passedAlone: false,
      )!;

      FailureLogs(directory: logs.directory, covers: const TestScope({'test/login'}).covers).clearAll();
      expect(File(failure).existsSync(), isTrue);
      expect(File(recheck).existsSync(), isTrue);
      FailureLogs(directory: logs.directory, covers: const TestScope({'test/cart'}).covers).clearAll();
      expect(File(failure).existsSync(), isFalse);
      expect(File(recheck).existsSync(), isFalse);
    });

    test('writes failure and separate recheck file, and clears both on pass', () {
      logs.clearAll();
      final dir = Directory('${temp.path}/failures');
      expect(dir.existsSync(), isTrue);
      expect(dir.listSync(), isEmpty);

      final declaration = _declaration('test/foo_test.dart', "group doesn't crash");
      final failPath = logs.writeFailure(
        test: declaration,
        result: TestResult(
          42,
          ['Bad state: boom\n#0 main (test/foo_test.dart:10)'],
          'printed line 1\nprinted line 2',
          worker: const WorkerId(3),
        ),
        isolation: Isolation.file,
        flutter: false,
      )!;
      expect(failPath, endsWith('.log'));
      expect(failPath, isNot(endsWith('.recheck.log')));

      final failContent = File(failPath).readAsStringSync();
      expect(failContent, contains('Test:      test/foo_test.dart "group doesn\'t crash"'));
      expect(failContent, contains('Status:    FAILED'));
      expect(failContent, contains('Duration:  42ms'));
      expect(failContent, contains('Worker:    3'));
      expect(failContent, contains("Rerun:     hottest test/foo_test.dart -n 'group doesn'\\''t crash'"));
      expect(failContent, contains('Bad state: boom'));
      expect(failContent, contains('printed line 1\nprinted line 2'));

      final recheckPath = logs.writeRecheck(
        test: declaration,
        retry: TestResult(15, const [], 'recheck stdout'),
        flutter: false,
        becameFlaky: true,
        passedAlone: false,
        diagnosis: 'It failed as the first test of its file, and passed on a rerun in a fresh isolate.',
      )!;
      expect(recheckPath, endsWith('.recheck.log'));
      expect(recheckPath, isNot(failPath));
      expect(dir.listSync(), hasLength(2));

      final recheckContent = File(recheckPath).readAsStringSync();
      expect(recheckContent, contains('Status:    FLAKY (passed on recheck)'));
      expect(recheckContent, contains('Original:  $failPath'));
      expect(recheckContent, contains('--- Diagnosis ---'));
      expect(recheckContent, contains('recheck stdout'));

      // Writing a fresh failure removes any stale recheck file from earlier runs.
      logs.writeFailure(
        test: declaration,
        result: TestResult(10, ['second error'], null),
        isolation: Isolation.file,
        flutter: false,
      );
      expect(File(recheckPath).existsSync(), isFalse);
      expect(dir.listSync(), hasLength(1));

      // Clearing the test leaves the folder empty.
      logs.clearTest(declaration);
      expect(dir.listSync(), isEmpty);
    });

    test('gives distinct files to tests with similar punctuation and prunes removed tests', () {
      final declaration = _declaration('test/a_test.dart', 'foo (1)');
      final first = logs.writeFailure(
        test: declaration,
        result: TestResult(1, ['err 1'], null),
        isolation: Isolation.test,
        flutter: false,
      )!;
      final second = logs.writeFailure(
        test: _declaration('test/a_test.dart', 'foo [1]'),
        result: TestResult(1, ['err 2'], null),
        isolation: Isolation.test,
        flutter: false,
      )!;
      expect(first, isNot(second));
      expect(File(first).existsSync(), isTrue);
      expect(File(second).existsSync(), isTrue);

      // Keeping only the first test deletes the second's failure log.
      logs.retainTests([declaration]);
      expect(File(first).existsSync(), isTrue);
      expect(File(second).existsSync(), isFalse);

      // Removing all tests empties the folder.
      logs.retainTests(const []);
      expect(Directory('${temp.path}/failures').listSync(), isEmpty);
    });

    test('keeps the tearDownAll failure and crash of one file apart', () {
      const file = 'test/my dir/a_test.dart';
      final failPath = logs.writeTearDownFailure(testFile: file, errors: ['tearDown boom'])!;
      expect(File(failPath).readAsStringSync(), contains('tearDown boom'));

      final crashPath = logs.writeTearDownCrash(
        testFile: file,
        crashes: [(file: file, exitCode: 139, log: 'segfault log')],
      )!;
      expect(File(failPath).readAsStringSync(), contains('tearDown boom'));
      expect(File(crashPath).readAsStringSync(), contains('WORKER CRASHED (exit code 139)'));
      expect(File(crashPath).readAsStringSync(), contains('segfault log'));

      logs.retainTests([_declaration(file, 'passes')]);
      expect(Directory('${temp.path}/failures').listSync(), hasLength(2));

      logs.clearTearDownFailure(file);
      expect(File(failPath).existsSync(), isFalse);
      expect(File(crashPath).existsSync(), isTrue);
      logs.clearTearDownCrash(file);
      expect(Directory('${temp.path}/failures').listSync(), isEmpty);
    });

    test('gives tests with the same name their own logs', () {
      final declaration = _declaration('test/a_test.dart', 'same');
      String write(int occurrence) => logs.writeFailure(
        test: declaration,
        occurrence: occurrence,
        result: TestResult(1, ['err $occurrence'], null),
        isolation: Isolation.file,
        flutter: false,
      )!;
      final first = write(0);
      final second = write(1);
      expect(File(first).readAsStringSync(), contains('err 0'));
      expect(File(second).readAsStringSync(), contains('err 1'));

      logs.retainTests([declaration, _declaration('test/a_test.dart', 'other'), declaration]);
      expect(File(first).existsSync(), isTrue);
      expect(File(second).existsSync(), isTrue);

      logs.clearTest(declaration, occurrence: 1);
      expect(File(first).existsSync(), isTrue);
      expect(File(second).existsSync(), isFalse);
    });

    test('says how a test that passed alone differs, and reruns its whole file', () {
      final path = logs.writeRecheck(
        test: _declaration('test/a_test.dart', 'leaks'),
        retry: TestResult(1, const [], null),
        flutter: true,
        becameFlaky: false,
        passedAlone: true,
        diagnosis: 'It passed alone.',
        differingSettings: ['view.physicalSize: 1 instead of 2'],
      )!;
      final content = File(path).readAsStringSync();
      expect(content, contains('Status:    PASSED ALONE (possible state leak)'));
      expect(content, contains('It passed alone.'));
      expect(content, contains('  view.physicalSize: 1 instead of 2'));
      expect(content, contains('Rerun:     hottest test/a_test.dart\n'));
      final spaced = logs.writeTearDownFailure(testFile: 'test/my dir/a_test.dart', errors: ['no'])!;
      expect(File(spaced).readAsStringSync(), contains("Rerun:     hottest 'test/my dir/a_test.dart'\n"));
    });

    test('keeps the name of a test file deep in folders', () {
      final path = logs.writeTearDownFailure(
        testFile: 'test/features/authentication/presentation/widgets/login_form_test.dart',
        errors: ['boom'],
      );
      expect(path, contains('login_form_test__tearDownAll'));
    });

    test('prints a log it cannot write', () {
      File('${temp.path}/failures').writeAsStringSync('not a folder');
      final printed = _BufferSink();
      final path = IOOverrides.runZoned(() {
        logs
          ..clearAll()
          ..retainTests(const [])
          ..clearTest(_declaration('test/a_test.dart', 'fails'));
        return logs.writeFailure(
          test: _declaration('test/a_test.dart', 'fails'),
          result: TestResult(1, ['the error'], 'the output'),
          isolation: Isolation.file,
          flutter: false,
        );
      }, stderr: () => printed);
      expect(path, isNull);
      expect(printed.text, allOf(contains('Could not write'), contains('the error'), contains('the output')));
    });
  });

  group('LiveProgress failure links', () {
    test('prints only test label and log path above live view, never inline error body', () {
      final sink = _BufferSink();
      final progress = LiveProgress(sink, workers: 1);
      progress
        ..queued(const PoolId(0), 1, const Duration(milliseconds: 10), 1)
        ..started(const WorkerId(0), 'test/a_test.dart', 'fails')
        ..finished(
          const WorkerId(0),
          'test/a_test.dart',
          'fails',
          TestOutcome.failed,
          const Duration(milliseconds: 12),
          pool: const PoolId(0),
          expected: Duration.zero,
          errors: ['SECRET_ERROR_BODY_SHOULD_NOT_APPEAR'],
          failureLog: 'build/hottest/failures/test_a_test__fails_123456.log',
        )
        ..rechecked(
          'test/a_test.dart',
          'fails',
          status: 'flaky',
          took: const Duration(milliseconds: 8),
          flaky: true,
          failureLog: 'build/hottest/failures/test_a_test__fails_123456.recheck.log',
        )
        ..done();

      final plain = _onScreen(sink.text);
      expect(plain, contains('✗ test/a_test.dart "fails" (12ms)'));
      expect(plain, contains('build/hottest/failures/test_a_test__fails_123456.log'));
      expect(plain, contains('⚠ flaky test/a_test.dart "fails" (8ms)'));
      expect(plain, contains('build/hottest/failures/test_a_test__fails_123456.recheck.log'));
      expect(plain, isNot(contains('SECRET_ERROR_BODY_SHOULD_NOT_APPEAR')));
    });

    test('a warning stays on screen above the live view', () {
      final sink = _BufferSink();
      final progress = LiveProgress(sink, workers: 4);
      progress
        ..queued(const PoolId(0), 1, const Duration(milliseconds: 10), 1)
        ..started(const WorkerId(0), 'test/a_test.dart', 'fails')
        ..message('before');
      warn('the error\nthe output');
      progress
        ..message('after')
        ..done();
      expect(_onScreen(sink.text), 'before\nthe error\nthe output\nafter\n');
    });
  });

  test('in a pipe, a run prints each failure once and links its log', () async {
    final fixture = await Fixture.dart('hottest_short_log_');
    addTearDown(fixture.dispose);
    fixture.write('test/fail_test.dart', '''
import 'package:test/test.dart';
void main() {
  test('passes', () {});
  test('breaks', () => expect(1, 2));
}
''');
    final result = await fixture.runLocal([]);
    expect(result.exitCode, 1, reason: '${result.stderr}');
    final lines = '${result.stdout}'.trimRight().split('\n').map((it) => it.trimRight()).toList();
    expect(lines, isNot(contains(matches(r'^finding the test files: (?:[0-9]+ms|1\.\ds)$'))));
    // Steps and counts only when they take long, as on a busy machine.
    final failure = lines.indexWhere((it) => it.startsWith('✗ test/'));
    expect(failure, isNot(-1), reason: '${result.stdout}');
    expect(lines.skip(failure), [
      matches(r'^✗ test/fail_test\.dart:4 "breaks" \(.+\)$'),
      startsWith('  build/hottest/failures/test_fail_test__breaks_'),
      matches(
        '^Result: ✗ 1 failed  ✓ 1 passed  in .+, '
        r'now running the failed test alone to see if it is flaky \(--isolation=test skips this\)$',
      ),
      matches(r'^✗ test/fail_test\.dart:4 "breaks" failed again \(.+\)$'),
      lines[failure + 1].replaceFirst('.log', '.recheck.log'),
      matches('^✗ 1 failed  ✓ 1 passed  in .+ on 1 workers\$'),
    ]);
    expect(File('${fixture.root}/${lines[failure + 1].trim()}').readAsStringSync(), contains('Expected: <2>'));

    for (final long in [
      await fixture.runLocal(['--live=log']),
      for (final key in ['CI', 'TF_BUILD', 'TEAMCITY_VERSION', 'JENKINS_URL', 'CODEBUILD_BUILD_ID'])
        await fixture.runLocal([], extraEnvironment: {key: 'true'}),
    ]) {
      expect(long.stdout, allOf(contains('sum of test time'), contains('Expected: <2>')));
      expect(long.stdout, contains('Result: ✗ 1 failed'));
      expect(long.stdout, isNot(contains('failed again')));
    }

    // Each has a log file of its own.
    fixture.write('test/fail_test.dart', '''
import 'package:test/test.dart';
void main() {
  test('same', () => fail('the first'));
  test('same', () => fail('the second'));
  test('same', () {});
}
''');
    for (final isolation in ['file', 'test']) {
      final same = await fixture.runLocal(['--isolation=$isolation']);
      final links = RegExp(r'^  (build/hottest/failures/\S+(?<!recheck)\.log)$', multiLine: true);
      final logs = [
        for (final link in links.allMatches('${same.stdout}'.replaceAll('\r', '')))
          File('${fixture.root}/${link[1]}').readAsStringSync(),
      ];
      expect(logs, unorderedEquals([contains('the first'), contains('the second')]), reason: '${same.stdout}');
    }

    // One rerun for the first test of a file, another for those after it.
    fixture.write('test/fail_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';
void main() {
  for (final name in ['first', 'second']) {
    test(name, () {
      final marker = File('build/\$name');
      if (marker.existsSync()) {
        markTestSkipped('not again');
        return;
      }
      marker.createSync(recursive: true);
      fail('once');
    });
  }
}
''');
    final skipped = await fixture.runLocal([]);
    expect(skipped.exitCode, 1, reason: '${skipped.stderr}');
    final output = '${skipped.stdout}';
    expect(output, isNot(contains('failed again')));
    expect(output, isNot(contains('could not be rechecked')));
    expect(output, contains(RegExp('^✗ 2 failed  ✓ 0 passed  in .+ workers', multiLine: true)));
    for (final name in ['first', 'second']) {
      final recheck = RegExp(
        '✗ test/fail_test\\.dart "$name" skipped on recheck .+\\s+(.+\\.recheck\\.log)',
      ).firstMatch(output);
      expect(recheck, isNotNull, reason: output);
      expect(File('${fixture.root}/${recheck!.group(1)}').readAsStringSync(), contains('SKIPPED ON RECHECK'));
    }

    // A rerun that kills its worker stops the rest of that file's reruns.
    fixture.write('test/fail_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';
void main() {
  test('passes', () {});
  test('crashes on recheck', () {
    final marker = File('build/crash_recheck');
    if (marker.existsSync()) {
      exit(3);
    }
    marker.createSync(recursive: true);
    fail('first failure');
  });
  test('left unchecked', () => fail('second failure'));
}
''');
    final crashed = await fixture.runLocal([]);
    expect(crashed.exitCode, 1, reason: '${crashed.stderr}');
    final crashedOutput = '${crashed.stdout}';
    final crashedLines = crashedOutput.trimRight().split('\n').map((it) => it.trimRight()).toList();
    expect(
      crashedLines,
      contains(
        matches(
          '^Result: ✗ 2 failed  ✓ 1 passed  in .+, '
          r'now running the 2 failed tests alone to find flaky ones \(--isolation=test skips this\)$',
        ),
      ),
      reason: crashedOutput,
    );
    expect(crashedLines.where((it) => it.contains('failed again')), [
      matches(r'^✗ test/fail_test\.dart "crashes on recheck" failed again \(.+\)$'),
    ], reason: crashedOutput);
    expect('.recheck.log'.allMatches(crashedOutput), hasLength(1), reason: crashedOutput);
    final recheckFiles = Directory(
      '${fixture.root}/build/hottest/failures',
    ).listSync().where((it) => it.path.endsWith('.recheck.log')).toList();
    expect(recheckFiles, hasLength(1), reason: crashedOutput);
    expect(crashedLines.where((it) => it.contains('could not be rechecked')), [
      '1 failed test could not be rechecked',
    ], reason: crashedOutput);
    expect(crashedLines[crashedLines.length - 2], '1 failed test could not be rechecked', reason: crashedOutput);
    expect(crashedLines.last, matches(r'^✗ 2 failed  ✓ 1 passed  in .+ on 1 workers$'), reason: crashedOutput);
  });

  test('in a pipe, a run next to another one keeps its logs and prints the errors', () async {
    final fixture = await Fixture.dart('hottest_overlap_');
    addTearDown(fixture.dispose);
    fixture.write('test/fail_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';
void main() {
  test('breaks', () => expect(1, Platform.environment.containsKey('FIXED') ? 1 : 2));
  test('waits', () async {
    while (!File('go').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  });
}
''');
    const args = ['--workers=1', '--isolation=test'];
    final first = await Process.start(
      Platform.resolvedExecutable,
      [...await HottestBinary.command, ...args],
      workingDirectory: fixture.root,
      environment: fixture.localEnvironment,
      includeParentEnvironment: false,
    );
    addTearDown(first.kill);
    final errors = first.stderr.transform(utf8.decoder).join();
    final path = Completer<String>();
    final firstEnded = first.stdout.transform(utf8.decoder).transform(const LineSplitter()).forEach((line) {
      if (line.startsWith('  build/hottest/failures/')) {
        path.complete(line.trim());
      }
    });
    final log = File('${fixture.root}/${await path.future}');

    final second = await fixture.runLocal([...args, '--name=breaks']);
    expect(second.exitCode, 1, reason: '${second.stdout}${second.stderr}');
    expect(
      second.stdout,
      allOf(contains('finding the test files:'), contains('Expected: <2>'), isNot(contains('build/hottest/failures/'))),
    );
    expect(log.readAsStringSync(), contains('Expected: <2>'));

    final watch = await fixture.watch(['--workers=1', '--name=breaks']);
    await watch.next('Watching ');
    final watchPath = RegExp(r'build/hottest/failures-watch/\S+\.log').firstMatch(watch.log)![0]!;
    expect(log.readAsStringSync(), contains('Expected: <2>'));

    fixture.write('go', '');
    await firstEnded;
    expect(await first.exitCode, 1, reason: await errors);
    expect(log.existsSync(), isTrue);

    // The watch has its own folder, so this run replaces the logs of the first.
    final rerun = await fixture.runLocal(args, extraEnvironment: {'FIXED': 'true'});
    expect(rerun.exitCode, 0, reason: '${rerun.stdout}${rerun.stderr}');
    expect(log.existsSync(), isFalse);
    expect(File('${fixture.root}/$watchPath').readAsStringSync(), contains('Expected: <2>'));
  });

  test('a watch next to a run deletes the old logs of files that the run does not cover', () async {
    final fixture = await Fixture.dart('hottest_partial_overlap_');
    addTearDown(fixture.dispose);
    fixture
      ..write('test/a_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';
void main() => test('waits', () async {
  File('started').writeAsStringSync('');
  while (!File('go').existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
});
''')
      ..write('test/b_test.dart', '''
import 'package:test/test.dart';
void main() => test('is fixed', () {});
''');
    final run = fixture.runLocal(['--workers=1', 'test/a_test.dart']);
    while (!File('${fixture.root}/started').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final logs = FailureLogs(directory: '${fixture.root}/build/hottest/failures');
    final ofRun = logs.writeTearDownFailure(testFile: 'test/a_test.dart', errors: ['error'])!;
    final old = logs.writeTearDownFailure(testFile: 'test/b_test.dart', errors: ['error'])!;

    final watch = await fixture.watch(['--workers=1', '--name=is fixed']);
    await watch.next('Watching ');
    expect(File(ofRun).existsSync(), isTrue);
    expect(File(old).existsSync(), isFalse);

    fixture.write('go', '');
    final result = await run;
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('an interactive run links every failure to its log instead of printing it', testOn: 'posix', () async {
    final fixture = await Fixture.dart('hottest_tty_failures_');
    addTearDown(fixture.dispose);
    fixture
      ..write('test/flaky_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';
void main() => test('flaky once', () {
  final marker = File('build/flaky_marker');
  if (marker.existsSync()) {
    return;
  }
  marker.createSync(recursive: true);
  throw StateError('FLAKY_ERROR');
});
''')
      ..write('test/same_test.dart', '''
import 'package:test/test.dart';
void main() {
  test('fails twice', () {
    print('FIRST_OUTPUT');
    throw StateError('FIRST_ERROR');
  });
  test('fails twice', () => throw StateError('SECOND_ERROR'));
  test('fails twice', () {});
}
''')
      ..write('test/tear_down_test.dart', '''
import 'package:test/test.dart';
void main() {
  tearDownAll(() => throw StateError('TEAR_DOWN_ERROR'));
  test('passes', () {});
}
''')
      ..write('test/crash_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';
void main() {
  tearDownAll(() => exit(3));
  test('passes', () {});
}
''');
    final run = await fixture.runInTerminal(['--workers=1']);
    final plain = await fixture.runInTerminal(['--name=fails twice'], term: 'dumb');
    expect(plain.output, allOf(contains('FIRST_ERROR'), contains('sum of test time')));
    final printed = _onScreen(run.output);
    expect(run.exitCode, 1, reason: printed);

    final logs = {
      for (final file in Directory('${fixture.root}/build/hottest/failures').listSync().whereType<File>())
        file.uri.pathSegments.last: file.readAsStringSync(),
    };
    Matcher logOf(String file, List<String> texts, {bool recheck = false}) {
      return contains(
        predicate<MapEntry<String, String>>(
          (it) => it.key.contains(file) && it.key.endsWith('.recheck.log') == recheck && texts.every(it.value.contains),
          '${recheck ? 'recheck log' : 'log'} of $file with $texts',
        ),
      );
    }

    expect(
      logs.entries,
      allOf([
        logOf('same_test', ['FIRST_ERROR', 'FIRST_OUTPUT']),
        logOf('same_test', ['SECOND_ERROR']),
        logOf('same_test', ['FAILED ON RECHECK', 'FIRST_ERROR'], recheck: true),
        logOf('same_test', ['FAILED ON RECHECK', 'SECOND_ERROR'], recheck: true),
        logOf('tear_down_test', ['TEAR_DOWN_ERROR']),
        logOf('crash_test', ['WORKER CRASHED (exit code 3)']),
        logOf('flaky_test', ['FLAKY_ERROR']),
        logOf('flaky_test', ['FLAKY (passed on recheck)', 'Original:  build/hottest/failures/'], recheck: true),
      ]),
      reason: printed,
    );
    for (final name in logs.keys) {
      expect(printed, contains('build/hottest/failures/$name'));
    }
    expect(printed, isNot(anyOf(contains('_ERROR'), contains('FIRST_OUTPUT'))));

    // Where it can't write logs, the run still ends, and prints the errors.
    Directory('${fixture.root}/build/hottest/failures').deleteSync(recursive: true);
    fixture.write('build/hottest/failures', 'not a folder');
    final unwritable = await fixture.runInTerminal(['--workers=1', 'test/same_test.dart']);
    final onScreen = _onScreen(unwritable.output);
    expect(unwritable.exitCode, 1, reason: onScreen);
    expect('failed again'.allMatches(onScreen), hasLength(2), reason: onScreen);
    expect(
      onScreen,
      allOf(contains('FIRST_ERROR'), contains('FIRST_OUTPUT'), contains('SECOND_ERROR'), contains('2 failed')),
    );
  });

  test('--watch deletes the logs of what no longer fails, and keeps the others', testOn: 'posix', () async {
    final fixture = await Fixture.dart('hottest_tty_watch_');
    addTearDown(fixture.dispose);
    fixture
      ..write('build/hottest/failures/of_an_earlier_run.log', '')
      ..write('test/fail_test.dart', '''
import 'package:test/test.dart';
void main() {
  tearDownAll(() => throw StateError('TEAR_DOWN_ERROR'));
  test('fixed', () => throw StateError('FIXED_ERROR'));
  test('removed', () => throw StateError('REMOVED_ERROR'));
}
''')
      ..write('test/crash_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';
void main() {
  tearDownAll(() => exit(3));
  test('passes', () {});
}
''');
    List<String> logs() {
      return [
        for (final file in Directory('${fixture.root}/build/hottest/failures').listSync().whereType<File>())
          if (!file.path.endsWith('.recheck.log')) file.readAsStringSync(),
      ];
    }

    final watch = await fixture.watch(['--workers=1'], inTerminal: true);
    await watch.next('Watching fixture (');
    expect(
      logs(),
      unorderedEquals([
        contains('FIXED_ERROR'),
        contains('REMOVED_ERROR'),
        contains('TEAR_DOWN_ERROR'),
        contains('WORKER CRASHED'),
      ]),
    );
    expect(watch.log, isNot(contains('_ERROR')));

    fixture.write('test/fail_test.dart', '''
import 'package:test/test.dart';
void main() => test('fixed', () {});
''');
    await watch.next('fail_test.dart changed (compiled');
    await watch.next('  (filter: all)');
    expect(logs(), [contains('WORKER CRASHED')]);

    fixture.write('test/crash_test.dart', '''
import 'package:test/test.dart';
void main() => test('passes', () {});
''');
    await watch.next(RegExp(r'crash_test\.dart.* changed \(compiled'));
    await watch.next('  (filter: all)');
    expect(Directory('${fixture.root}/build/hottest/failures').listSync(), isEmpty);
    // The prompt of each round was erased before the next one.
    expect(watch.raw, matches(RegExp(r'Watching fixture[^\n]*\r?\n\r\x1B\[2A\x1B\[J')));

    await watch.next('Watching fixture (');
    expect(await watch.interrupt(), 130);
    expect(watch.raw, endsWith('A\x1B[J'), reason: 'the prompt is gone');
  });

  test('Ctrl+C in --watch ends a running test and brings the cursor back', testOn: 'posix', () async {
    final fixture = await Fixture.dart('hottest_watch_interrupt_');
    addTearDown(fixture.dispose);
    fixture.write('test/slow_test.dart', '''
import 'package:test/test.dart';
void main() => test('sleeps', () => Future<void>.delayed(const Duration(seconds: 60)));
''');
    final watch = await fixture.watch(['--workers=1'], inTerminal: true);
    await watch.next('sleeps');
    expect(await watch.interrupt(), 130);
    expect(watch.raw, endsWith('\x1B[?25h'));
  });
}

/// What a terminal shows after [output], without what was erased.
String _onScreen(String output) {
  final lines = [''];
  for (final match in RegExp(r'\x1B\[([0-9;?]*)([A-Za-z])|\r|\n|[^\x1B\r\n]+').allMatches(output)) {
    switch (match[2] ?? match[0]!) {
      case 'A':
        // The live view moves up only to erase all below.
        lines
          ..length -= int.parse(match[1]!)
          ..last = '';
      case 'K':
        lines.last = '';
      case '\n':
        lines.add('');
      case '\r' || 'J' || 'm' || 'h' || 'l':
        break;
      case final text:
        lines.last += text;
    }
  }
  return lines.join('\n');
}

class _BufferSink implements Stdout {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  final _buffer = StringBuffer();
  String get text => _buffer.toString();

  @override
  void write(Object? object) => _buffer.write(object ?? '');

  @override
  void writeln([Object? object = '']) => _buffer.writeln(object ?? '');

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) => _buffer.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _buffer.writeCharCode(charCode);

  @override
  void add(List<int> data) => _buffer.write(utf8.decode(data));

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<dynamic> addStream(Stream<List<int>> stream) async {}

  @override
  Future<dynamic> close() async {}

  @override
  Future<dynamic> get done async {}

  @override
  Encoding get encoding => utf8;

  @override
  set encoding(Encoding value) {}

  @override
  Future<dynamic> flush() async {}
}
