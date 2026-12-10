import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// End-to-end tests verifying that default per-file isolation and
/// `--isolate-tests` never report a failing, stalling, crashed, or skipped
/// test as passed, never silently drop a test result, and keep coverage
/// accurate across retries.
void main() {
  late Directory temp;
  late String projectRoot;
  late String cacheRoot;
  final hottestEntry = File('bin/hottest.dart').absolute.path;

  setUpAll(() {
    temp = Directory.systemTemp.createTempSync('hottest_isolation_');
    projectRoot = (Directory('${temp.path}/fixture')..createSync()).resolveSymbolicLinksSync();
    cacheRoot = (Directory('${temp.path}/cache')..createSync()).resolveSymbolicLinksSync();

    // Reuse hottest's already-resolved package_config.json (offline, no pub get)
    // with all relative URIs resolved against hottest's checkout, plus `fixture`.
    final sourceConfigFile = File('.dart_tool/package_config.json').absolute;
    final sourceConfigDir = sourceConfigFile.parent.uri;
    final config = jsonDecode(sourceConfigFile.readAsStringSync()) as Map<String, dynamic>;
    final packages = [
      for (final raw in (config['packages'] as List).cast<Map<String, dynamic>>())
        {...raw, 'rootUri': sourceConfigDir.resolve(raw['rootUri'] as String).toString()},
      {
        'name': 'fixture',
        'rootUri': Directory(projectRoot).uri.toString(),
        'packageUri': 'lib/',
        'languageVersion': '3.5',
      },
    ];
    final past = DateTime.now().subtract(const Duration(minutes: 5));
    File('$projectRoot/pubspec.yaml')
      ..writeAsStringSync('name: fixture\nenvironment:\n  sdk: ^3.5.0\ndev_dependencies:\n  test: any\n')
      ..setLastModifiedSync(past);
    File('$projectRoot/.dart_tool/package_config.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode({...config, 'packages': packages}));

    File('$projectRoot/lib/state.dart')
      ..createSync(recursive: true)
      ..writeAsStringSync('''
int counter = 0;
bool initialized = false;
bool flipped = false;

int alwaysHit() {
  return 1;
}

int onlyIfAlonePasses() {
  return 2;
}

int onlyIfFlakyPasses() {
  return 3;
}
''');

    void writeTest(String name, String content) {
      File('$projectRoot/test/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync(content);
    }

    // 1. Intra-file pollution: fails in file order, passes alone.
    writeTest('intra_file_fail_test.dart', '''
import 'package:fixture/state.dart';
import 'package:test/test.dart';

void main() {
  test('first pollutes state', () {
    expect(alwaysHit(), 1);
    counter = 99;
  });
  test('second fails in order and passes alone', () {
    expect(counter, 0);
    expect(onlyIfAlonePasses(), 2);
  });
}
''');

    // 2. Failing test whose retry calls markTestSkipped.
    writeTest('fail_then_skip_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test('fails then skips on retry', () {
    final marker = File('.fail_then_skip_marker');
    if (!marker.existsSync()) {
      marker.writeAsStringSync('1');
      fail('run 1 failure');
    }
    markTestSkipped('skipped on retry');
  });
}
''');

    // 3. Static skip, runtime markTestSkipped, and normal pass.
    writeTest('skipped_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('passing test', () => expect(1, 1));
  test('statically skipped', () => fail('must not run'), skip: 'static reason');
  test('runtime skipped', () {
    markTestSkipped('runtime reason');
  });
}
''');

    // 4. Stalling/timing-out test.
    writeTest('timeout_test.dart', '''
import 'dart:async';
import 'package:test/test.dart';

void main() {
  test('fast pass', () => expect(1, 1));
  test(
    'stalls forever',
    () => Completer<void>().future,
    timeout: const Timeout(Duration(milliseconds: 200)),
  );
}
''');

    // 5. Test whose isolate kills itself mid-test.
    writeTest('kill_isolate_test.dart', '''
import 'dart:isolate';
import 'package:test/test.dart';

void main() {
  test('kills its own isolate', () async {
    Isolate.current.kill(priority: Isolate.immediate);
    await Future<void>.delayed(const Duration(seconds: 5));
  });
  test('subsequent test still runs', () => expect(true, isTrue));
}
''');

    // 6. Static mutation in main() that flips declaration order of a later file.
    writeTest('decl_a_test.dart', '''
import 'package:fixture/state.dart';
import 'package:test/test.dart';

void main() {
  flipped = true;
  test('a', () => expect(true, isTrue));
}
''');
    writeTest('decl_b_test.dart', '''
import 'package:fixture/state.dart';
import 'package:test/test.dart';

void main() {
  if (flipped) {
    test('must fail', () => fail('must fail executed'));
    test('smoke', () => expect(true, isTrue));
  } else {
    test('smoke', () => expect(true, isTrue));
    test('must fail', () => fail('must fail executed'));
  }
}
''');

    // 7. Broken file: every test fails; count executions to verify <= 2 runs.
    writeTest('broken_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  for (var i = 0; i < 4; i++) {
    test('broken \$i', () {
      File('.broken_runs').writeAsStringSync('\$i\\n', mode: FileMode.append);
      fail('always fails \$i');
    });
  }
}
''');

    // 8. Order-dependent file (passes under file isolation, fails under --isolate-tests).
    writeTest('order_dependent_test.dart', '''
import 'dart:io';
import 'package:fixture/state.dart';
import 'package:test/test.dart';

void main() {
  test('sets state', () {
    File('.order_runs').writeAsStringSync('0\\n', mode: FileMode.append);
    initialized = true;
  });
  test('relies on state', () {
    File('.order_runs').writeAsStringSync('1\\n', mode: FileMode.append);
    expect(initialized, isTrue);
  });
}
''');

    // 9. Cross-file statics + Directory.current reset (including deleted cwd on POSIX).
    writeTest('iso_a_test.dart', '''
import 'dart:io';
import 'package:fixture/state.dart';
import 'package:test/test.dart';

void main() {
  test('mutates static and changes cwd', () {
    expect(counter, 0);
    counter++;
    final tmp = Directory('build/tmp_cwd').absolute..createSync(recursive: true);
    Directory.current = tmp;
    if (!Platform.isWindows) {
      tmp.deleteSync();
    }
  });
}
''');
    writeTest('iso_b_test.dart', '''
import 'dart:io';
import 'package:fixture/state.dart';
import 'package:test/test.dart';

void main() {
  test('sees fresh static and project cwd', () {
    expect(counter, 0);
    counter++;
    expect(File('pubspec.yaml').existsSync(), isTrue);
  });
}
''');

    // 10. Flaky first test that only calls onlyIfFlakyPasses() when it passes.
    writeTest('flaky_first_cov_test.dart', '''
import 'dart:io';
import 'package:fixture/state.dart';
import 'package:test/test.dart';

void main() {
  test('flaky first test', () {
    final marker = File('.flaky_cov_marker');
    if (!marker.existsSync()) {
      marker.writeAsStringSync('1');
      fail('transient failure before lib call');
    }
    expect(onlyIfFlakyPasses(), 3);
  });
}
''');

    // 11. A main that only throws after another file's main ran in the same
    // isolate, and one that always throws.
    File('$projectRoot/lib/declare_state.dart').writeAsStringSync('bool declaredA = false;\n');
    writeTest('alone_a_test.dart', '''
import 'package:fixture/declare_state.dart';
import 'package:test/test.dart';

void main() {
  declaredA = true;
  test('a declares first', () => expect(declaredA, isTrue));
}
''');
    writeTest('alone_b_test.dart', '''
import 'package:fixture/declare_state.dart';
import 'package:test/test.dart';

void main() {
  if (declaredA) {
    throw StateError('declared after alone_a_test.dart in one isolate');
  }
  test('b declares alone', () => expect(declaredA, isFalse));
  test('b fails', () => fail('b fails executed'));
}
''');
    writeTest('alone_throws_test.dart', '''
import 'package:test/test.dart';

void main() {
  throw StateError('main always throws');
}
''');

    // 12. A file whose tearDownAll crashes the worker process, and a file
    // that runs after it in the same worker. The crashing file has the
    // longer tests, so it runs first.
    writeTest('teardown_crash_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  tearDownAll(() {
    stderr.writeln('tearDownAll is about to crash');
    exit(3);
  });
  test('passes before tearDownAll crashes', () async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
  test('also passes before tearDownAll crashes', () async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
}
''');
    writeTest('after_teardown_crash_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('runs after the other file crashed in tearDownAll', () => expect(true, isTrue));
}
''');
  });

  tearDownAll(() {
    if (temp.existsSync()) {
      temp.deleteSync(recursive: true);
    }
  });

  /// Runs hottest inside [projectRoot] with a JSON file reporter and parses
  /// every test outcome by name.
  Future<_RunOutcome> runHottest(List<String> args) async {
    final reportFile = File('$projectRoot/report_${DateTime.now().microsecondsSinceEpoch}.json');
    if (reportFile.existsSync()) {
      reportFile.deleteSync();
    }
    final result = await Process.run(
      Platform.resolvedExecutable,
      [hottestEntry, '--file-reporter=json:${reportFile.path}', ...args],
      workingDirectory: projectRoot,
      environment: {
        ...Platform.environment,
        'XDG_CACHE_HOME': cacheRoot,
        'LOCALAPPDATA': cacheRoot,
        'HOTTEST_NO_UPDATE_CHECK': '1',
      },
    );
    final outcomes = <String, ({String result, bool skipped})>{};
    final namesById = <int, String>{};
    if (reportFile.existsSync()) {
      for (final line in reportFile.readAsLinesSync()) {
        if (line.trim().isEmpty) {
          continue;
        }
        final event = jsonDecode(line) as Map<String, dynamic>;
        switch (event['type']) {
          case 'testStart':
            final test = event['test'] as Map<String, dynamic>;
            namesById[test['id'] as int] = test['name'] as String;
          case 'testDone':
            final id = event['testID'] as int;
            final name = namesById[id]!;
            outcomes[name] = (result: event['result'] as String, skipped: event['skipped'] == true);
        }
      }
      reportFile.deleteSync();
    }
    return _RunOutcome(
      exitCode: result.exitCode,
      stdout: '${result.stdout}',
      stderr: '${result.stderr}',
      tests: outcomes,
    );
  }

  test('intra-file failure that passes alone still fails with exit 1 and diagnostic', () async {
    final run = await runHottest(['--workers=1', 'test/intra_file_fail_test.dart']);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests.keys, unorderedEquals(['first pollutes state', 'second fails in order and passes alone']));
    expect(run.tests['first pollutes state'], (result: 'success', skipped: false));
    expect(run.tests['second fails in order and passes alone'], (result: 'failure', skipped: false));
    expect(run.stdout, contains('passed alone in a fresh isolate'));
  });

  test('failing test whose retry calls markTestSkipped stays failed (never erased)', () async {
    final marker = File('$projectRoot/.fail_then_skip_marker');
    if (marker.existsSync()) {
      marker.deleteSync();
    }
    final run = await runHottest(['--workers=1', 'test/fail_then_skip_test.dart']);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests['fails then skips on retry'], (result: 'failure', skipped: false));
  });

  test('static and runtime skipped tests are reported as skipped, never passed or dropped', () async {
    final run = await runHottest(['--workers=1', 'test/skipped_test.dart']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests.keys, unorderedEquals(['passing test', 'statically skipped', 'runtime skipped']));
    expect(run.tests['passing test'], (result: 'success', skipped: false));
    expect(run.tests['statically skipped'], (result: 'success', skipped: true));
    expect(run.tests['runtime skipped'], (result: 'success', skipped: true));
  });

  test('stalling/timing-out test fails and is never misclassified as passed or ordered', () async {
    final orderedFile = File('$projectRoot/build/hottest/ordered.json');
    if (orderedFile.existsSync()) {
      orderedFile.deleteSync();
    }
    final run = await runHottest(['--workers=1', 'test/timeout_test.dart']);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests.keys, unorderedEquals(['fast pass', 'stalls forever']));
    expect(run.tests['fast pass'], (result: 'success', skipped: false));
    expect(run.tests['stalls forever'], (result: 'failure', skipped: false));
    if (orderedFile.existsSync()) {
      expect(orderedFile.readAsStringSync(), isNot(contains('timeout_test.dart')));
    }
  });

  test('test that kills its own isolate fails fast and does not drop subsequent tests', () async {
    final stopwatch = Stopwatch()..start();
    final run = await runHottest(['--workers=1', 'test/kill_isolate_test.dart']);
    stopwatch.stop();
    expect(run.exitCode, 1, reason: run.combined);
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 15)));
    expect(run.tests.keys, unorderedEquals(['kills its own isolate', 'subsequent test still runs']));
    expect(run.tests['kills its own isolate'], (result: 'failure', skipped: false));
    expect(run.tests['subsequent test still runs'], (result: 'success', skipped: false));
  });

  test('filtered --name run still runs the requested failing test when main() mutates statics', () async {
    final run = await runHottest([
      '--workers=1',
      '--name',
      'must fail',
      'test/decl_a_test.dart',
      'test/decl_b_test.dart',
    ]);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests.keys, ['must fail']);
    expect(run.tests['must fail'], (result: 'failure', skipped: false));
  });

  test('every test in a broken file runs at most twice and all failures are reported', () async {
    final runsFile = File('$projectRoot/.broken_runs');
    if (runsFile.existsSync()) {
      runsFile.deleteSync();
    }
    final run = await runHottest(['--workers=1', 'test/broken_test.dart']);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests.keys, unorderedEquals(['broken 0', 'broken 1', 'broken 2', 'broken 3']));
    for (final entry in run.tests.entries) {
      expect(entry.value, (result: 'failure', skipped: false), reason: entry.key);
    }
    final counts = <String, int>{};
    for (final line in runsFile.readAsLinesSync()) {
      counts.update(line.trim(), (n) => n + 1, ifAbsent: () => 1);
    }
    for (var i = 0; i < 4; i++) {
      expect(counts['$i'], inInclusiveRange(1, 2), reason: 'broken $i ran ${counts['$i']} times');
    }
  });

  for (final mode in [
    const <String>[],
    ['--isolate-tests'],
  ]) {
    test(
      'a file that only declares alone runs in a fresh isolate, one that never declares fails ${mode.join(' ')}',
      () async {
        final run = await runHottest([
          ...mode,
          '--workers=1',
          'test/alone_a_test.dart',
          'test/alone_b_test.dart',
          'test/alone_throws_test.dart',
        ]);
        expect(run.exitCode, 1, reason: run.combined);
        expect(
          run.tests.keys,
          unorderedEquals(['a declares first', 'b declares alone', 'b fails', 'loading test/alone_throws_test.dart']),
          reason: run.combined,
        );
        expect(run.tests['a declares first'], (result: 'success', skipped: false), reason: run.combined);
        expect(run.tests['b declares alone'], (result: 'success', skipped: false), reason: run.combined);
        expect(run.tests['b fails'], (result: 'failure', skipped: false), reason: run.combined);
        expect(run.tests['loading test/alone_throws_test.dart'], (result: 'failure', skipped: false));
        expect(run.combined, contains('main always throws'));
      },
    );
  }

  test('--isolate-tests catches order-dependent tests in a single run with no replay', () async {
    final runsFile = File('$projectRoot/.order_runs');
    if (runsFile.existsSync()) {
      runsFile.deleteSync();
    }
    final perFile = await runHottest(['--workers=1', 'test/order_dependent_test.dart']);
    expect(perFile.exitCode, 0, reason: perFile.combined);
    expect(perFile.tests['sets state'], (result: 'success', skipped: false));
    expect(perFile.tests['relies on state'], (result: 'success', skipped: false));

    runsFile.deleteSync();
    final perTest = await runHottest(['--isolate-tests', '--workers=1', 'test/order_dependent_test.dart']);
    expect(perTest.exitCode, 1, reason: perTest.combined);
    expect(perTest.tests['sets state'], (result: 'success', skipped: false));
    expect(perTest.tests['relies on state'], (result: 'failure', skipped: false));
    final counts = <String, int>{};
    for (final line in runsFile.readAsLinesSync()) {
      counts.update(line.trim(), (n) => n + 1, ifAbsent: () => 1);
    }
    expect(counts, {'0': 1, '1': 1});
  });

  test('isolates cross-file statics and resets Directory.current even after cwd deletion', () async {
    final run = await runHottest(['--workers=1', 'test/iso_a_test.dart', 'test/iso_b_test.dart']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.stdout, isNot(contains('flaky')));
    expect(run.tests['mutates static and changes cwd'], (result: 'success', skipped: false));
    expect(run.tests['sees fresh static and project cwd'], (result: 'success', skipped: false));
  });

  test('coverage excludes lines only hit in diagnostic alone-rechecks and includes passing flaky retries', () async {
    final marker = File('$projectRoot/.flaky_cov_marker');
    if (marker.existsSync()) {
      marker.deleteSync();
    }
    final covFile = File('$projectRoot/coverage/lcov.info');
    if (covFile.existsSync()) {
      covFile.deleteSync();
    }
    final run = await runHottest([
      '--coverage',
      '--workers=1',
      'test/intra_file_fail_test.dart',
      'test/flaky_first_cov_test.dart',
    ]);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests['second fails in order and passes alone'], (result: 'failure', skipped: false));
    expect(run.tests['flaky first test'], (result: 'success', skipped: false));

    final lcov = covFile.readAsStringSync();
    final stateSection = lcov.split('end_of_record').firstWhere((s) => s.contains('SF:lib/state.dart'));
    // Line 5: alwaysHit (hit once), Line 9: onlyIfAlonePasses (MUST be 0!), Line 13: onlyIfFlakyPasses (hit once).
    expect(stateSection, contains('DA:5,1'));
    expect(stateSection, contains('DA:9,0'));
    expect(stateSection, contains('DA:13,1'));
  });

  test('a tearDownAll that crashes the worker as its last file keeps the results and is reported', () async {
    final run = await runHottest(['--workers=1', 'test/teardown_crash_test.dart']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests['passes before tearDownAll crashes'], (result: 'success', skipped: false));
    expect(run.tests['also passes before tearDownAll crashes'], (result: 'success', skipped: false));
    expect(run.stdout, isNot(contains('flaky')));
    expect(run.stdout, contains('tearDownAll of test/teardown_crash_test.dart crashed'));
    expect(run.stdout, contains('tearDownAll is about to crash'));
  });

  test('a tearDownAll that crashes the worker before the next file is not blamed on that file', () async {
    final run = await runHottest([
      '--workers=1',
      'test/teardown_crash_test.dart',
      'test/after_teardown_crash_test.dart',
    ]);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests.keys, hasLength(3));
    expect(run.tests['passes before tearDownAll crashes'], (result: 'success', skipped: false));
    expect(run.tests['also passes before tearDownAll crashes'], (result: 'success', skipped: false));
    expect(run.tests['runs after the other file crashed in tearDownAll'], (result: 'success', skipped: false));
    expect(run.stdout, isNot(contains('flaky')));
    expect(run.stdout, isNot(contains('after_teardown_crash_test.dart')));
    expect(run.stdout, contains('tearDownAll of test/teardown_crash_test.dart crashed'));
  });
}

class _RunOutcome {
  _RunOutcome({required this.exitCode, required this.stdout, required this.stderr, required this.tests});

  final int exitCode;
  final String stdout;
  final String stderr;
  final Map<String, ({String result, bool skipped})> tests;

  String get combined => 'exit=$exitCode\nstdout:\n$stdout\nstderr:\n$stderr';
}
