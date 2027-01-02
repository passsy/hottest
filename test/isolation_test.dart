import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/file_scheduler.dart';
import 'package:hottest/src/project/file_comments.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';

/// End-to-end tests verifying that default per-file isolation and
/// `--isolation=test` never report a failing, stalling, crashed, or skipped
/// test as passed, never silently drop a test result, and keep coverage
/// accurate across retries.
void main() {
  late Fixture fixture;
  late String projectRoot;

  setUpAll(() async {
    fixture = await Fixture.dart('hottest_isolation_');
    // In setUpAll, it runs after the last test.
    addTearDown(fixture.dispose);
    projectRoot = fixture.root;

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

    // 8. Order-dependent file (passes under file isolation, fails under --isolation=test).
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
    // A file whose tearDownAlls throw: that of a group left for the next
    // one, synchronously, and that of the file, asynchronously.
    writeTest('teardown_throws_test.dart', '''
import 'package:test/test.dart';

void main() {
  tearDownAll(() async {
    await Future<void>.delayed(Duration.zero);
    fail('file cleanup failed');
  });
  group('a', () {
    tearDownAll(() => fail('group cleanup failed'));
    test('passes in a', () {});
  });
  group('b', () {
    test('passes in b', () {});
  });
}
''');
    // Its tearDownAll needs the second test, which a recheck of the first
    // one alone does not run.
    writeTest('teardown_recheck_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

late String resource;

void main() {
  tearDownAll(() => resource.length);
  test('passes on a recheck', () {
    final marker = File('.teardown_recheck_marker');
    final isRecheck = marker.existsSync();
    marker.writeAsStringSync('');
    expect(isRecheck, isTrue);
  });
  test('sets the resource', () => resource = 'set');
}
''');
    // 13. A file that passes, then one that crashes the worker process.
    File('$projectRoot/lib/before_crash.dart').writeAsStringSync('''
int ranBeforeCrash() {
  return 4;
}
''');
    writeTest('crash_cov_a_test.dart', '''
import 'dart:io';
import 'package:fixture/before_crash.dart';
import 'package:test/test.dart';

void main() {
  test('passes before the crash', () {
    File('.crash_cov_a_pid').writeAsStringSync('\$pid');
    expect(ranBeforeCrash(), 4);
  });
}
''');
    writeTest('crash_cov_b_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test('crashes its worker', () async {
    // The worker it crashed first, not the one of the retry.
    final marker = File('.crash_cov_b_pid');
    if (!marker.existsSync()) {
      marker.writeAsStringSync('\$pid');
    }
    // Time for the coverage snapshot after the file before.
    await Future<void>.delayed(const Duration(seconds: 2));
    exit(3);
  });
}
''');

    // 14. A test whose worker crashes only the first time it runs.
    writeTest('crash_once_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test('crashes its worker once', () {
    final marker = File('.crash_once');
    if (!marker.existsSync()) {
      marker.writeAsStringSync('crashed');
      exit(3);
    }
  });
}
''');

    // 15. Group-scoped tearDownAll across sibling and nested groups.
    writeTest('group_teardown_all_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  void record(String event) {
    File('.group_lifecycle').writeAsStringSync('\$event\\n', mode: FileMode.append);
  }

  var registered = false;

  group('outer', () {
    setUpAll(() {
      record('outer:setUpAll');
    });
    tearDownAll(() {
      record('outer:tearDownAll');
    });

    group('innerA', () {
      setUpAll(() {
        record('innerA:setUpAll');
        expect(registered, isFalse);
        registered = true;
        addTearDown(() {
          record('innerA:addTearDown');
        });
      });
      tearDownAll(() {
        record('innerA:tearDownAll');
        registered = false;
      });

      test('a1', () {
        record('innerA:a1');
        expect(registered, isTrue);
      });
      test('a2', () {
        record('innerA:a2');
        expect(registered, isTrue);
      });
    });

    group('innerB', () {
      setUp(() {
        expect(registered, isFalse, reason: 'innerA tearDownAll must run before innerB setUp');
        registered = true;
      });
      tearDown(() {
        registered = false;
      });
      setUpAll(() {
        record('innerB:setUpAll');
        expect(registered, isFalse, reason: 'innerA tearDownAll must run before innerB setUpAll');
      });
      tearDownAll(() {
        record('innerB:tearDownAll');
      });

      test('b1', () {
        record('innerB:b1');
        expect(registered, isTrue);
      });
    });
  });
}
''');

    // 16. Slow multi-test file alongside a fast file to verify straggler warning.
    writeTest('slow_straggler_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('slow 1', () async {
    await Future<void>.delayed(const Duration(milliseconds: 2600));
  });
  test('slow 2', () async {
    await Future<void>.delayed(const Duration(milliseconds: 2600));
  });
}
''');
    writeTest('fast_neighbor_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('fast', () => expect(1, 1));
}
''');
  });

  Future<RunOutcome> runHottest(List<String> args) => fixture.run(args);

  test('timeline preserves failing results and embeds safe, offline test and resource data', () async {
    const file = 'test/timeline_test.dart';
    fixture.write(file, '''
import 'package:test/test.dart';

void main() {
  test('passes </script><script>unexpected()</script>', () {});
  test('fails', () => fail('expected failure'));
}
''');
    final run = await runHottest(['--timeline', '--workers=1', '--isolation=test', file]);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.stdout, contains('Timeline: build/hottest/timeline.html'));
    final html = File('$projectRoot/build/hottest/timeline.html').readAsStringSync();
    expect(html, isNot(contains('<script>unexpected()')));
    final data =
        jsonDecode(html.split('''<script type='application/json' id='data'>''').last.split('</script>').first) as Map;
    final tests = (data['tests'] as List).cast<Map>();
    expect(tests.map((test) => test['outcome']), unorderedEquals(['passed', 'failed']));
    expect(tests.map((test) => test['name']), contains(contains('</script>')));
    for (final entry in tests) {
      expect(entry['worker'], 0);
      expect(entry['file'], file);
      final schedule = entry['schedule'] as Map;
      expect(schedule['isolation'], 'test');
      expect(schedule['atMs'], lessThanOrEqualTo(entry['startMs'] as num));
      expect(schedule['sharedWith'], isEmpty);
      expect(entry['endMs'], greaterThanOrEqualTo(entry['startMs'] as num));
    }
    final samples = (data['samples'] as List).cast<Map>();
    expect(samples.first['coordinatorRss'], greaterThan(0));
    expect(samples.first['systemRss'], greaterThan(0));
    expect(samples.first, contains('systemCpu'));
  });

  test('intra-file pollution fails by default (file isolation) and passes with --isolation=test', () async {
    final isolated = await runHottest(['--isolation=test', '--workers=1', 'test/intra_file_fail_test.dart']);
    expect(isolated.exitCode, 0, reason: isolated.combined);
    expect(isolated.tests['first pollutes state'], (result: 'success', skipped: false));
    expect(isolated.tests['second fails in order and passes alone'], (result: 'success', skipped: false));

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
    final run = await runHottest(['--isolation=file', '--workers=1', 'test/fail_then_skip_test.dart']);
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

  test('every test in a broken file runs once under --isolation=test and all failures are reported', () async {
    final runsFile = File('$projectRoot/.broken_runs');
    if (runsFile.existsSync()) {
      runsFile.deleteSync();
    }
    final run = await runHottest(['--isolation=test', '--workers=1', 'test/broken_test.dart']);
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
      expect(counts['$i'], 1, reason: 'broken $i ran ${counts['$i']} times');
    }
  });

  for (final mode in [
    const <String>[],
    ['--isolation=test'],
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

  test('order-dependent tests pass by default and fail in a single run under --isolation=test', () async {
    final runsFile = File('$projectRoot/.order_runs');
    if (runsFile.existsSync()) {
      runsFile.deleteSync();
    }
    final perFile = await runHottest(['--workers=1', 'test/order_dependent_test.dart']);
    expect(perFile.exitCode, 0, reason: perFile.combined);
    expect(perFile.tests['sets state'], (result: 'success', skipped: false));
    expect(perFile.tests['relies on state'], (result: 'success', skipped: false));

    runsFile.deleteSync();
    final perTest = await runHottest(['--isolation=test', '--workers=1', 'test/order_dependent_test.dart']);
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

  test('coverage filters generated files and ignored lines across closed file isolates', () async {
    fixture
      ..write('lib/generated.g.dart', '// coverage:ignore-file\nint generated() => 42;\n')
      ..write('lib/counted.dart', '''
int first() => 1;
int ignored() => 2; // coverage:ignore-line
// coverage:ignore-start
int skipped() => 3;
// coverage:ignore-end
int last() => 4;
''');
    for (final name in ['first', 'last']) {
      fixture.write('test/${name}_coverage_test.dart', '''
import 'package:fixture/counted.dart';
import 'package:fixture/generated.g.dart';
import 'package:test/test.dart';

void main() {
  test('$name', () {
    expect($name(), isPositive);
    expect(ignored() + generated(), 44);
  });
}
''');
    }
    final run = await runHottest([
      '--workers=1',
      '--coverage',
      'test/first_coverage_test.dart',
      'test/last_coverage_test.dart',
    ]);
    expect(run.exitCode, 0, reason: run.combined);
    final lcov = File('$projectRoot/coverage/lcov.info').readAsStringSync();
    expect(lcov, 'SF:lib/counted.dart\nDA:1,1\nDA:6,1\nLF:2\nLH:2\nend_of_record\n');
  });

  test('a failed retry cannot hide the next passing retry’s hits in the same file', () async {
    fixture
      ..write('lib/retries.dart', '''
int shared() => 1;
int failedOnly() => 2;
int untouched() => 3;
''')
      ..write('test/retries_test.dart', '''
import 'dart:io';
import 'package:fixture/retries.dart';
import 'package:test/test.dart';

void main() {
  final marker = File('.retry_marker');
  test('fails twice', () {
    if (marker.existsSync()) {
      expect(shared() + failedOnly(), 3);
    }
    fail('intentional');
  });
  test('crashes once', () {
    if (!marker.existsSync()) {
      marker.createSync();
      exit(1);
    }
    expect(shared(), 1);
  });
}
''');
    final run = await runHottest(['--workers=1', '--coverage', 'test/retries_test.dart']);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests, {'fails twice': failed, 'crashes once': passed});
    final lcov = File('$projectRoot/coverage/lcov.info').readAsStringSync();
    expect(lcov, contains('SF:lib/retries.dart\nDA:1,1\nDA:2,0\nDA:3,0\nLF:3\nLH:1\n'));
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
      '--isolation=file',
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

  test('a setUpAll that replaces stdout is not reported as timed out', () async {
    fixture.write('test/stdout_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

class SilentStdout implements Stdout {
  @override
  Future<void> flush() async {}

  @override
  void writeln([Object? object = '']) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

base class Silent extends IOOverrides {
  @override
  Stdout get stdout => SilentStdout();
}

void main() {
  setUpAll(() => IOOverrides.global = Silent());
  test('one', () {});
  test('two', () {});
}
''');
    final run = await fixture.run(['--workers=1', 'test/stdout_test.dart']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests.keys, ['one', 'two']);
  });

  for (final isolation in ['file', 'test']) {
    test('streaming into stdout in setUpAll does not break hooks with --isolation=$isolation', () async {
      final marker = 'stdout_setup_cleanup_$isolation';
      fixture.delete(marker);
      fixture.write('test/stdout_stream_setup_${isolation}_test.dart', '''
import 'dart:async';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  final controller = StreamController<List<int>>();
  setUpAll(() {
    unawaited(stdout.addStream(controller.stream));
    controller.add('from setup\\n'.codeUnits);
  });
  tearDownAll(() {
    File('$marker').writeAsStringSync('x', mode: FileMode.append);
  });
  test('one', () {});
  test('two', () {});
}
''');
      final run = await fixture.run([
        '--workers=1',
        '--isolation=$isolation',
        'test/stdout_stream_setup_${isolation}_test.dart',
      ]);
      expect(run.exitCode, 0, reason: run.combined);
      expect(run.tests, {
        'one': (result: 'success', skipped: false),
        'two': (result: 'success', skipped: false),
      }, reason: run.combined);
      expect(File('$projectRoot/$marker').readAsStringSync(), isolation == 'file' ? 'x' : 'xx');
    });

    test(
      'streaming into stdout in a test still runs and reports failing tearDownAll with --isolation=$isolation',
      () async {
        final marker = 'stdout_body_cleanup_$isolation';
        fixture.delete(marker);
        fixture.write('test/stdout_stream_teardown_${isolation}_test.dart', '''
import 'dart:async';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  final controller = StreamController<List<int>>();
  tearDownAll(() {
    File('$marker').writeAsStringSync('ran');
    throw StateError('cleanup failed');
  });
  test('opens stream', () {
    unawaited(stdout.addStream(controller.stream));
    controller.add('from test\\n'.codeUnits);
  });
}
''');
        final run = await fixture.run([
          '--workers=1',
          '--isolation=$isolation',
          'test/stdout_stream_teardown_${isolation}_test.dart',
        ]);
        expect(run.exitCode, 1, reason: run.combined);
        expect(File('$projectRoot/$marker').readAsStringSync(), 'ran');
        expect(run.tests, {
          'opens stream': (result: 'success', skipped: false),
          '(tearDownAll)': (result: 'failure', skipped: false),
        }, reason: run.combined);
        expect(run.stdout, contains('cleanup failed'));
      },
    );
  }

  test('a setup error during a recheck is shown alongside the original failure', () async {
    fixture.write('test/recheck_setup_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  setUpAll(() {
    final marker = File('setup_ran');
    if (marker.existsSync()) {
      print('output of the second setUpAll');
      throw StateError('port still in use');
    }
    marker.writeAsStringSync('');
  });
  test('fails', () => fail('body failed'));
}
''');
    final run = await fixture.run(['--workers=1', 'test/recheck_setup_test.dart']);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.stdout, contains('body failed'));
    expect(run.stdout, contains('port still in use'));
    expect(run.stdout, contains('output of the second setUpAll'));
  });

  test('an interrupted setup cannot impose its deadline on a sibling', () async {
    fixture.write('test/interrupted_test.dart', '''
import 'dart:isolate';
import 'package:test/test.dart';

void main() {
  group('interrupted', () {
    setUpAll(() => Isolate.current.kill(priority: Isolate.immediate));
    test('blocked', () {});
  }, timeout: const Timeout(Duration(milliseconds: 300)));
  test('sibling', () => Future<void>.delayed(const Duration(milliseconds: 600)));
}
''');
    final run = await fixture.run(['--workers=1', 'test/interrupted_test.dart']);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests['interrupted (setUpAll)']?.result, 'failure', reason: run.combined);
    expect(run.tests['sibling'], (result: 'success', skipped: false), reason: run.combined);
  });

  test('a synchronously blocked setup times out once for the group', () async {
    fixture.write('test/blocking_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  group('blocked', () {
    setUpAll(() {
      File('attempts').writeAsStringSync('x', mode: FileMode.append);
      sleep(const Duration(seconds: 3));
    });
    test('one', () {});
    test('two', () {});
  }, timeout: const Timeout(Duration(milliseconds: 300)));
  test('after', () {});
}
''');
    final run = await fixture.run(['--workers=1', '--isolation=test', 'test/blocking_test.dart']);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.stdout, contains('setUpAll timed out'));
    expect(run.stdout, contains('2 tests not run'));
    expect(run.tests['after'], (result: 'success', skipped: false));
    expect(File('$projectRoot/attempts').readAsStringSync(), 'x');
  });

  test('a setUpAll that timed out cannot change a later sibling', () async {
    fixture.write('test/late_setup_test.dart', '''
import 'package:test/test.dart';

var state = 'clean';

void main() {
  group('slow', () {
    setUpAll(() async {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      state = 'changed by the timed-out setUpAll';
    });
    test('blocked', () {});
  }, timeout: const Timeout(Duration(milliseconds: 300)));
  test('sibling', () async {
    expect(state, 'clean');
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(state, 'clean');
  });
}
''');
    final run = await fixture.run(['--workers=1', 'test/late_setup_test.dart']);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests['slow (setUpAll)']?.result, 'failure');
    expect(run.tests['slow blocked']?.skipped, isTrue);
    expect(run.tests['sibling'], (result: 'success', skipped: false), reason: run.combined);
  });

  for (final isolation in ['file', 'test']) {
    test('a setup that exits its worker blocks its group once with --isolation=$isolation', () async {
      final file = 'test/exit_setup_${isolation}_test.dart';
      fixture.write(file, '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  group('broken', () {
    setUpAll(() {
      File('setup_runs_$isolation').writeAsStringSync('x', mode: FileMode.append);
      exit(3);
    });
    test('one', () {});
    test('two', () {});
  });
  test('outside', () {});
}
''');
      final run = await runHottest(['--workers=1', '--isolation=$isolation', file]);
      expect(run.exitCode, 1, reason: run.combined);
      expect(run.tests['broken (setUpAll)'], (result: 'failure', skipped: false));
      expect(run.tests['broken one']?.skipped, isTrue);
      expect(run.tests['broken two']?.skipped, isTrue);
      expect(run.tests['outside'], (result: 'success', skipped: false));
      expect(File('$projectRoot/setup_runs_$isolation').readAsStringSync(), 'x');
    });

    test('same-named groups keep their hook results apart with --isolation=$isolation', () async {
      fixture.write('test/same_name_test.dart', '''
import 'package:test/test.dart';

void main() {
  group('same', () {
    setUpAll(() {});
    test('one', () {});
  });
  group('same', () {
    setUpAll(() => fail('second setup fails'));
    test('two', () {});
  });
  group('same', () {
    setUpAll(() => fail('third setup fails'));
    test('three', () {});
  });
}
''');
      final run = await fixture.run(['--workers=1', '--isolation=$isolation', 'test/same_name_test.dart']);
      expect(run.tests['same one'], (result: 'success', skipped: false), reason: run.combined);
      expect(run.tests['same (setUpAll) #2']?.result, 'failure', reason: run.combined);
      expect(run.tests['same (setUpAll) #3']?.result, 'failure', reason: run.combined);
    });
  }

  test('a setup in the second file preserves report order', () async {
    fixture.write('test/order_a_test.dart', '''
import 'package:test/test.dart';
void main() {
  test('first', () {});
}
''');
    fixture.write('test/order_b_test.dart', '''
import 'package:test/test.dart';
void main() {
  setUpAll(() {});
  test('second', () {});
}
''');
    const files = ['test/order_a_test.dart', 'test/order_b_test.dart'];
    final run = await fixture.run(['--workers=1', ...files]);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.suites, orderedEquals(files));
  });

  test('a failed setUpAll is not tried again and its file is not skipped next time', () async {
    const file = 'test/failed_once_setup_test.dart';
    fixture.write(file, '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  group('inside', () {
    setUpAll(() {
      final marker = File(r'${fixture.temp.resolveSymbolicLinksSync()}/setup_attempted');
      if (!marker.existsSync()) {
        marker.writeAsStringSync('');
        fail('first setup failed');
      }
    });
    test('one', () {});
    test('two', () {});
  });
  test('outside', () {});
}
''');
    const args = ['--workers=1', '--skip-unchanged', file];
    final run = await runHottest(args);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.stdout, contains('first setup failed'));
    expect(run.stdout, contains('✗ 1 failed  ✓ 1 passed  ○ 2 skipped'));
    final next = await runHottest(args);
    expect(next.exitCode, 0, reason: next.combined);
    expect(next.stdout, contains('✓ 3 passed'));
  });

  for (final isolation in ['file', 'test']) {
    test('failed setUpAll blocks only its descendants with --isolation=$isolation', () async {
      const file = 'test/failed_setup_test.dart';
      fixture.write(file, '''
import 'package:test/test.dart';

void main() {
  group('broken', () {
    setUpAll(() => fail('setup error'));
    tearDownAll(() => fail('cleanup error'));
    test('one', () => fail('body ran'));
    group('nested', () {
      setUpAll(() => fail('nested setup ran'));
      test('two', () => fail('body ran'));
    });
  });
  test('sibling', () {});
}
''');
      final run = await runHottest(['--workers=1', '--isolation=$isolation', '--file-reporter=junit:hooks.xml', file]);
      expect(run.exitCode, 1, reason: run.combined);
      final xml = File('$projectRoot/hooks.xml').readAsStringSync();
      expect(xml, contains('tests="5" failures="2" skipped="2"'));
      expect(xml, contains('name="broken (setUpAll)"'));
      expect(xml, contains('line="5"'), reason: xml);
      expect(run.tests, {
        'broken (setUpAll)': (result: 'failure', skipped: false),
        'broken one': (result: 'success', skipped: true),
        'broken nested two': (result: 'success', skipped: true),
        'broken (tearDownAll)': (result: 'failure', skipped: false),
        'sibling': (result: 'success', skipped: false),
      }, reason: run.combined);
      expect(run.stdout, contains('2 tests not run'));
      expect(run.stdout, contains('setup error'));
      expect(run.stdout, contains('cleanup error'));
      expect(run.stdout, isNot(contains('body ran')));
      expect(run.stdout, isNot(contains('nested setup ran')));
    });

    test('times successful hooks separately with --isolation=$isolation', () async {
      const file = 'test/setup_timing_test.dart';
      fixture.write(file, '''
import 'package:test/test.dart';

void main() {
  setUpAll(() => Future<void>.delayed(const Duration(milliseconds: 250)));
  tearDownAll(() => Future<void>.delayed(const Duration(milliseconds: 100)));
  test('fast', () {});
}
''');
      final run = await runHottest([
        '--workers=1',
        '--isolation=$isolation',
        '--timeline',
        '--file-reporter=junit:hooks.xml',
        file,
      ]);
      expect(run.exitCode, 0, reason: run.combined);
      final xml = File('$projectRoot/hooks.xml').readAsStringSync();
      expect(xml, contains('tests="1" failures="0"'));
      expect(xml, isNot(contains('setUpAll')));
      final html = File('$projectRoot/build/hottest/timeline.html').readAsStringSync();
      final data =
          jsonDecode(html.split('''<script type='application/json' id='data'>''').last.split('</script>').first) as Map;
      final entries = (data['tests'] as List).cast<Map>();
      expect(entries.where((e) => e['hook'] == true).map((e) => e['name']), [
        '$file (setUpAll)',
        '$file (tearDownAll)',
      ]);
      expect(run.tests.keys, ['fast']);
      expect(run.durations['(setUpAll)']!.inMilliseconds, greaterThanOrEqualTo(240));
      expect(run.durations['(tearDownAll)']!.inMilliseconds, greaterThanOrEqualTo(90));
      expect(run.durations['fast']!.inMilliseconds, lessThan(240));
    });

    test('a tearDownAll that throws fails the run with --isolation=$isolation', () async {
      final run = await runHottest(['--workers=1', '--isolation=$isolation', 'test/teardown_throws_test.dart']);
      expect(run.exitCode, 1, reason: run.combined);
      expect(run.tests['a passes in a'], (result: 'success', skipped: false));
      expect(run.tests['b passes in b'], (result: 'success', skipped: false));
      expect(run.tests['(tearDownAll)'], (result: 'failure', skipped: false));
      expect(run.tests['a (tearDownAll)'], (result: 'failure', skipped: false));
      expect(run.stdout, contains('group cleanup failed'));
      expect(run.stdout, contains('file cleanup failed'));
    });
  }

  test('a tearDownAll timeout does not fail the next test that has not started', () async {
    const file = 'test/teardown_blocks_next_test.dart';
    fixture.write(file, '''
@Timeout(Duration(milliseconds: 300))
library;

import 'dart:async';
import 'package:test/test.dart';

void main() {
  group('first', () {
    tearDownAll(() => Completer<void>().future);
    test('pass', () {});
  });
  test('next test still runs', () {}, timeout: const Timeout(Duration(milliseconds: 200)));
}
''');
    final run = await runHottest(['--isolation=test', '--workers=1', file]);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.stdout, contains('✗ $file "first (tearDownAll)"'));
    expect(run.stdout, contains('tearDownAll timed out'));
    expect(run.tests, {
      'first pass': (result: 'success', skipped: false),
      'next test still runs': (result: 'success', skipped: false),
      'first (tearDownAll)': (result: 'failure', skipped: false),
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  for (final isolation in ['file', 'test']) {
    test('a setUpAll that ends after its timeout runs none of its tests with --isolation=$isolation', () async {
      const file = 'test/late_setup_test.dart';
      final bodies = File('${fixture.temp.resolveSymbolicLinksSync()}/late_setup_$isolation');
      final teardown = File('${fixture.temp.resolveSymbolicLinksSync()}/late_setup_teardown_$isolation');
      fixture
        ..write('lib/late_hook.dart', Fixture.largeCoverageLibrary)
        ..write(file, '''
import 'dart:io';
import 'package:fixture/late_hook.dart';
import 'package:test/test.dart';

void main() {
  test('before', () => expect(covered(), 1));
  group('late', () {
    setUpAll(() => Future<void>.delayed(const Duration(milliseconds: 350)));
    tearDownAll(() => File(r'${teardown.path}').writeAsStringSync('x'));
    test('one', () => File(r'${bodies.path}').writeAsStringSync('1', mode: FileMode.append));
    test('two', () => File(r'${bodies.path}').writeAsStringSync('2', mode: FileMode.append));
  }, timeout: const Timeout(Duration(milliseconds: 300)));
}
''');
      final run = await runHottest(['--workers=1', '--coverage', '--isolation=$isolation', file]);
      expect(run.exitCode, 1, reason: run.combined);
      expect(run.tests, {
        'before': (result: 'success', skipped: false),
        'late (setUpAll)': (result: 'failure', skipped: false),
        'late one': (result: 'success', skipped: true),
        'late two': (result: 'success', skipped: true),
      }, reason: run.combined);
      expect(run.stdout, contains('setUpAll timed out'));
      expect(bodies.existsSync(), isFalse, reason: 'a blocked test ran');
      expect(teardown.existsSync(), isFalse, reason: 'the worker went on after the timeout');
      final lcov = File('$projectRoot/coverage/lcov.info').readAsStringSync();
      expect(lcov, contains('SF:lib/late_hook.dart\nDA:1,1\nDA:3,1\n'));
    });

    test('a tearDownAll that ends after its timeout runs the next test once with --isolation=$isolation', () async {
      const file = 'test/late_teardown_test.dart';
      final bodies = File('${fixture.temp.resolveSymbolicLinksSync()}/late_teardown_$isolation');
      fixture
        ..write('lib/late_hook.dart', Fixture.largeCoverageLibrary)
        ..write(file, '''
import 'dart:io';
import 'package:fixture/late_hook.dart';
import 'package:test/test.dart';

void main() {
  group('late', () {
    tearDownAll(() => Future<void>.delayed(const Duration(milliseconds: 350)));
    test('one', () => expect(covered(), 1));
  }, timeout: const Timeout(Duration(milliseconds: 300)));
  test('next', () => File(r'${bodies.path}').writeAsStringSync('x', mode: FileMode.append));
}
''');
      final run = await runHottest(['--workers=1', '--coverage', '--isolation=$isolation', '--timeline', file]);
      expect(run.exitCode, 1, reason: run.combined);
      expect(run.tests, {
        'late one': (result: 'success', skipped: false),
        'late (tearDownAll)': (result: 'failure', skipped: false),
        'next': (result: 'success', skipped: false),
      }, reason: run.combined);
      expect(run.stdout, contains('tearDownAll timed out'));
      expect(bodies.readAsStringSync(), 'x');
      final html = File('$projectRoot/build/hottest/timeline.html').readAsStringSync();
      final data =
          jsonDecode(html.split('''<script type='application/json' id='data'>''').last.split('</script>').first) as Map;
      final entries = (data['tests'] as List).cast<Map>();
      expect(entries.where((e) => e['hook'] == true).map((e) => e['name']), ['$file late (tearDownAll)']);
      final lcov = File('$projectRoot/coverage/lcov.info').readAsStringSync();
      expect(lcov, contains('SF:lib/late_hook.dart\nDA:1,1\nDA:3,1\n'));
    });
  }

  test('a tearDownAll that throws only in a recheck does not fail the run', () async {
    final run = await runHottest(['--workers=1', 'test/teardown_recheck_test.dart']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.stdout, contains('1 flaky'));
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

  test('a test that crashed its worker runs once more in a fresh one', () async {
    final marker = File('$projectRoot/.crash_once');
    if (marker.existsSync()) {
      marker.deleteSync();
    }
    final run = await runHottest(['--workers=1', 'test/crash_once_test.dart']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests['crashes its worker once'], (result: 'success', skipped: false));
    expect(marker.existsSync(), isTrue, reason: 'it crashed the first time');
  });

  test('coverage keeps the lines of tests that passed in a worker before it crashed', () async {
    final covFile = File('$projectRoot/coverage/lcov.info');
    final pidOfA = File('$projectRoot/.crash_cov_a_pid');
    final pidOfB = File('$projectRoot/.crash_cov_b_pid');
    for (final file in [covFile, pidOfA, pidOfB]) {
      if (file.existsSync()) {
        file.deleteSync();
      }
    }
    final run = await runHottest([
      '--coverage',
      '--workers=1',
      'test/crash_cov_a_test.dart',
      'test/crash_cov_b_test.dart',
    ]);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests['passes before the crash'], (result: 'success', skipped: false));
    expect(run.tests['crashes its worker'], (result: 'failure', skipped: false));
    // Otherwise the crash proves nothing, a fresh worker would run it.
    expect(pidOfA.readAsStringSync(), pidOfB.readAsStringSync(), reason: 'passed in the worker that crashed');

    final lcov = covFile.readAsStringSync();
    final section = lcov.split('end_of_record').firstWhere((s) => s.contains('SF:lib/before_crash.dart'));
    // ranBeforeCrash ran only in the worker that crashed.
    expect(section, contains('DA:1,1'));
  });

  test('group tearDownAll runs when leaving a group before the next sibling group (default file isolation)', () async {
    final log = File('$projectRoot/.group_lifecycle');
    if (log.existsSync()) {
      log.deleteSync();
    }
    final run = await runHottest(['--workers=1', 'test/group_teardown_all_test.dart']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests.values, everyElement((result: 'success', skipped: false)));
    expect(run.tests, hasLength(3));

    final events = log.readAsLinesSync();
    expect(events, [
      'outer:setUpAll',
      'innerA:setUpAll',
      'innerA:a1',
      'innerA:a2',
      'innerA:addTearDown',
      'innerA:tearDownAll',
      'innerB:setUpAll',
      'innerB:b1',
      'innerB:tearDownAll',
      'outer:tearDownAll',
    ]);
  });

  test('group tearDownAll still runs cleanly under --isolation=test', () async {
    final log = File('$projectRoot/.group_lifecycle');
    if (log.existsSync()) {
      log.deleteSync();
    }
    final run = await runHottest(['--isolation=test', '--workers=1', 'test/group_teardown_all_test.dart']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests.values, everyElement((result: 'success', skipped: false)));
    expect(run.tests, hasLength(3));
    final events = log.readAsLinesSync();
    expect(events.where((e) => e == 'outer:tearDownAll'), hasLength(3));
    expect(events.where((e) => e == 'innerA:tearDownAll'), hasLength(2));
    expect(events.where((e) => e == 'innerB:tearDownAll'), hasLength(1));
  });

  test('warns when a single file dominates a multi-file run on multiple workers', () async {
    final run = await runHottest(['--workers=2', 'test/slow_straggler_test.dart', 'test/fast_neighbor_test.dart']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests, hasLength(3));
    expect(run.stdout, contains('⚠ test/slow_straggler_test.dart (2 tests) took'));
    expect(run.stdout, contains('on 1 of 2 workers'));
    expect(run.stdout, contains('add `${FileComment.parallel.text}` at the top of the file'));
  });

  // The first test must report before a helper can join its file.
  const waitForHelper = r'''
Future<void> waitForHelper(String name) async {
  final dir = Directory(name);
  final first = !dir.existsSync();
  dir.createSync();
  File('${dir.path}/$pid').createSync();
  if (first) {
    return;
  }
  final elapsed = Stopwatch()..start();
  while (dir.listSync().length < 2 && elapsed.elapsed < const Duration(seconds: 5)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
''';

  List<Map> timelineTests() {
    final html = File('$projectRoot/build/hottest/timeline.html').readAsStringSync();
    final data =
        jsonDecode(html.split('''<script type='application/json' id='data'>''').last.split('</script>').first) as Map;
    return (data['tests'] as List).cast<Map>().where((e) => e['hook'] != true).toList();
  }

  test('a failed setUpAll still lets other workers join under --isolation=test', () async {
    const file = 'test/blocked_spread_test.dart';
    fixture.write(file, '''
import 'dart:io';
import 'package:test/test.dart';

$waitForHelper
void main() {
  setUpAll(() async {
    await waitForHelper('blocked-workers');
    throw StateError('failed setup');
  });
  for (int i = 0; i < 4; i++) {
    test('blocked \$i', () {});
  }
}
''');
    final run = await runHottest(['--isolation=test', '--workers=2', '--timeline', file]);
    expect(run.exitCode, 1, reason: run.combined);
    final entries = timelineTests();
    expect(entries, hasLength(4));
    expect(entries.map((entry) => entry['worker']).toSet(), hasLength(2));
  });

  test('under --isolation=test, files with tearDownAll or addTearDown in setUpAll stay on one worker '
      'while setUpAll without tear down still spreads', () async {
    // Both bound at once, so the ports differ.
    final tearDownSocket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final addTearDownSocket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final tearDownPort = tearDownSocket.port;
    final addTearDownPort = addTearDownSocket.port;
    await tearDownSocket.close();
    await addTearDownSocket.close();

    const tearDownFile = 'test/fixed_port_teardown_all_test.dart';
    const addTearDownFile = 'test/fixed_port_add_teardown_test.dart';
    const plainSetUpFile = 'test/plain_setup_all_spread_test.dart';

    fixture
      ..write(tearDownFile, '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  late ServerSocket server;
  setUpAll(() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, $tearDownPort);
  });
  tearDownAll(() async {
    await server.close();
  });
  for (int i = 0; i < 5; i++) {
    test('server \$i', () async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(server.port, $tearDownPort);
    });
  }
}
''')
      ..write(addTearDownFile, '''
import 'dart:io';
import 'package:test/test.dart';

Future<ServerSocket> bindFixed(int port) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
  addTearDown(server.close);
  return server;
}

void main() {
  // Neither the first test nor the first group tells that the file tears down.
  test('without port', () {});
  group('other', () {
    setUpAll(() {
      addTearDown(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    });
    test('other', () {});
  });
  group('port', () {
    late ServerSocket server;
    setUpAll(() async {
      server = await bindFixed($addTearDownPort);
    });
    for (int i = 0; i < 5; i++) {
      test('helper \$i', () async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(server.port, $addTearDownPort);
      });
    }
  });
}
''')
      ..write(plainSetUpFile, '''
import 'dart:io';
import 'package:test/test.dart';

$waitForHelper
void main() {
  int value = 0;
  setUpAll(() {
    value = 42;
  });
  for (int i = 0; i < 6; i++) {
    test('spread \$i', () async {
      await waitForHelper('plain-workers');
      if (i == 0) {
        markTestSkipped('skip at runtime');
      }
      expect(value, 42);
    });
  }
  group('browser', () {
    tearDownAll(() {});
    test('never declared', () {});
  }, testOn: 'browser');
}
''');

    final run = await runHottest([
      '--isolation=test',
      '--workers=4',
      '--timeline',
      tearDownFile,
      addTearDownFile,
      plainSetUpFile,
    ]);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests, hasLength(18));
    expect(run.tests['spread 0'], (result: 'success', skipped: true));
    expect(run.tests.values.where((t) => !t.skipped), hasLength(17));

    final entries = timelineTests();
    Set<Object?> workersFor(String file) => {
      for (final entry in entries)
        if (entry['file'] == file) entry['worker'],
    };

    expect(workersFor(tearDownFile), hasLength(1), reason: 'tearDownAll file must stay on one worker');
    expect(workersFor(addTearDownFile), hasLength(1), reason: 'addTearDown-in-setUpAll file must stay on one worker');
    expect(
      workersFor(plainSetUpFile).length,
      greaterThan(1),
      reason: 'setUpAll without tear down should spread across workers',
    );
  });

  test('under --isolation=test, `${FileComment.parallel.text}` shares files that tear down', () async {
    String source(String name, String setUp) =>
        '''
${FileComment.parallel.text}
import 'dart:io';
import 'package:test/test.dart';

$waitForHelper
void main() {
  $setUp
  for (int i = 0; i < 4; i++) {
    test('$name \$i', () => waitForHelper('$name-workers'));
  }
}
''';
    const tearDownFile = 'test/parallel_teardown_all_test.dart';
    const addTearDownFile = 'test/parallel_add_teardown_test.dart';
    fixture
      ..write(tearDownFile, source('tearDownAll', 'tearDownAll(() {});'))
      ..write(addTearDownFile, source('addTearDown', 'setUpAll(() => addTearDown(() {}));'));

    for (final file in [tearDownFile, addTearDownFile]) {
      final run = await runHottest(['--isolation=test', '--workers=2', '--timeline', file]);
      expect(run.exitCode, 0, reason: run.combined);
      expect(timelineTests().map((entry) => entry['worker']).toSet(), hasLength(2), reason: file);
    }
  });

  test('suggests `${FileComment.parallel.text}` when a pinned file holds up the run', () async {
    const file = 'test/pinned_slow_test.dart';
    fixture.write(file, '''
import 'package:test/test.dart';

void main() {
  setUpAll(() async {
    addTearDown(() {});
    await Future<void>.delayed(const Duration(seconds: 3));
  });
  test('one', () {});
  test('two', () {});
}
''');
    final run = await runHottest(['--isolation=test', '--workers=2', file]);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.stdout, contains('⚠ $file (2 tests) ran on one worker for'));
    expect(run.stdout, contains('because of its addTearDown in a setUpAll.'));
    expect(run.stdout, contains('add `${FileComment.parallel.text}` at the top of the file'));
  });

  test('`${FileComment.parallel.text}` splits a file into parts with their own setup and order', () async {
    const file = 'test/parallel_parts_test.dart';
    fixture.write(file, '''
${FileComment.parallel.text}
import 'dart:io';
import 'package:test/test.dart';

$waitForHelper
final log = File('parts/\${DateTime.now().microsecondsSinceEpoch}-\$pid-\${identityHashCode(Object())}');
int next = -1;
void main() {
  setUpAll(() {
    log.createSync(recursive: true);
    log.writeAsStringSync('setUpAll ', mode: FileMode.append);
  });
  tearDownAll(() => log.writeAsStringSync('tearDownAll', mode: FileMode.append));
  for (int i = 0; i < 70; i++) {
    test('t\$i', () async {
      await waitForHelper('part-workers');
      expect(next == -1 || next == i, isTrue, reason: 'in order');
      next = i + 1;
      log.writeAsStringSync('\$i ', mode: FileMode.append);
    });
  }
}
''');
    final run = await runHottest(['--workers=2', '--timeline', file]);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests, hasLength(70));
    expect(timelineTests().map((entry) => entry['worker']).toSet(), hasLength(2));
    final parts = [for (final part in Directory('$projectRoot/parts').listSync().cast<File>()) part.readAsStringSync()];
    expect(parts, hasLength(32));
    expect(
      parts,
      unorderedEquals([
        for (final tests in partsOf(List.generate(70, (i) => i))) 'setUpAll ${tests.join(' ')} tearDownAll',
      ]),
    );
  });

  test('a worker runs the part that failed last time before the other parts and files', () async {
    const file = 'test/parallel_failure_test.dart';
    fixture.write(file, '''
${FileComment.parallel.text}
import 'package:test/test.dart';

void main() {
  test('first', () {});
  test('second', () {});
  test('third', () => fail('failed'));
}
''');
    final args = ['--workers=1', file, 'test/fast_neighbor_test.dart', 'test/decl_a_test.dart'];
    final first = await runHottest(args);
    expect(first.tests, {
      'first': passed,
      'second': passed,
      'third': failed,
      'fast': passed,
      'a': passed,
    }, reason: first.combined);

    final second = await runHottest(['--timeline', ...args]);
    expect(second.tests, first.tests, reason: second.combined);
    expect(timelineTests().first['name'], '$file third', reason: second.combined);
  });

  test('a setUpAll that failed in one part is not tried in the others', () async {
    const file = 'test/parallel_setup_test.dart';
    fixture.write(file, '''
${FileComment.parallel.text}
import 'dart:io';
import 'package:test/test.dart';

void main() {
  group('broken', () {
    setUpAll(() {
      File('setup-attempts').writeAsStringSync('x', mode: FileMode.append);
      throw StateError('setup failed');
    });
    for (int i = 0; i < 40; i++) {
      test('\$i', () {});
    }
  });
  test('outside', () {});
}
''');
    final run = await runHottest(['--workers=1', file]);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.stdout, contains('✗ 1 failed  ✓ 1 passed  ○ 40 skipped'), reason: run.combined);
    expect(File('$projectRoot/setup-attempts').readAsStringSync(), 'x');
  });

  test('a blocked part between two parts of another file keeps their state isolated', () async {
    const broken = 'test/parallel_broken_test.dart';
    const stateful = 'test/parallel_state_test.dart';
    fixture.write(broken, '''
${FileComment.parallel.text}
import 'package:test/test.dart';

void main() {
  setUpAll(() => fail('setup failed'));
  test('one', () {});
  test('two', () {});
}
''');
    fixture.write(stateful, '''
${FileComment.parallel.text}
import 'package:fixture/state.dart';
import 'package:test/test.dart';

void main() {
  test('change state', () => counter++);
  test('fresh state', () => expect(counter, 0));
}
''');
    // Run the failing setup, change state, skip the blocked part, then check state.
    fixture.write('build/hottest/timings.json', '{"version":1,"files":{"$broken":[4,2],"$stateful":[3,1]}}');
    final run = await runHottest(['--workers=1', broken, stateful]);
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.tests, {
      '(setUpAll)': failed,
      'one': skipped,
      'two': skipped,
      'change state': passed,
      'fresh state': passed,
    }, reason: run.combined);
  });
}
