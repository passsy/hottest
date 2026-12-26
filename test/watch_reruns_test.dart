@Timeout.factor(4)
library;

import 'dart:io';

import 'package:test/test.dart';

import 'src/e2e.dart';

/// End-to-end tests of watch rerun ergonomics: soft-cancelling queued tests,
/// labeling outdated runs, and tighter per-file loop protection.
void main() {
  test('soft-cancels queued tests when a Dart file changes mid-run', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/fast.dart', 'int value() => 1;\n')
      ..write('test/fast_test.dart', '''
import 'package:fixture/fast.dart';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('fast', () {
  recordRun('fast \${value()}');
  expect(value(), isPositive);
});
''');
    for (var i = 1; i <= 4; i++) {
      fixture.write('test/slow${i}_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('slow$i', () async {
  recordRun('slow$i');
  await Future<void>.delayed(const Duration(seconds: 2));
});
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 5);
    await watch.next('Watching ');
    fixture.runCounts();

    // Start a full run, wait for the first test to start, then edit lib/fast.dart.
    watch.send('');
    final waited = Stopwatch()..start();
    while (fixture.runCounts().isEmpty) {
      expect(waited.elapsed, lessThan(const Duration(seconds: 30)), reason: watch.log);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fixture.write('lib/fast.dart', 'int value() => 2;\n');

    final interrupted = await watch.next(RegExp(r'  interrupted: .*\(fast\.dart changed\)'));
    expect(interrupted, contains('passed'), reason: watch.log);
    fixture.runCounts();
    // What did not run follows with the change.
    final rest = await watch.next(RegExp(r'\d passed'));
    final runs = fixture.runCounts();
    expect(runs['fast 2'], 1, reason: watch.log);
    expect(runs.keys.where((it) => it.startsWith('slow')).length, inInclusiveRange(2, 4), reason: '$rest ${watch.log}');
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a save interrupts the first run, also a test that blocks its worker', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/value.dart', 'int value() => 1;\n')
      ..write('test/a_blocks_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:fixture/value.dart';
import 'package:test/test.dart';

void main() => test('blocks', () {
  recordRun('blocks \${value()}');
  if (value() == 1) sleep(const Duration(seconds: 25));
});
''')
      ..write('test/b_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('b', () => recordRun('b'));
''');
    final watch = await fixture.watch(['--workers=1']);
    final log = File('${fixture.root}/build/runs.log');
    while (!log.existsSync() || !log.readAsStringSync().contains('blocks')) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    final sinceSave = Stopwatch()..start();
    await watch.next(RegExp(r'  interrupted: .*\(value\.dart changed\)'));
    await watch.next('value.dart changed (compiled');
    // Killed for the change, it did not fail.
    await watch.next(RegExp(r'  done: ✓ \d passed  '));
    expect(sinceSave.elapsed, lessThan(const Duration(seconds: 15)), reason: watch.log);
    expect(fixture.runCounts(), {'blocks 1': 1, 'blocks 2': 1, 'b': 1}, reason: watch.log);
    expect(watch.log, isNot(contains('✗')));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a save interrupts the recheck of a failure', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/value.dart', 'int value() => 1;\n')
      ..write('test/a_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:fixture/value.dart';
import 'package:test/test.dart';

void main() => test('a', () {
  final isRecheck = File('ran').existsSync();
  File('ran').createSync();
  recordRun('a \${value()} \$isRecheck');
  if (value() == 1 && isRecheck) sleep(const Duration(seconds: 25));
  expect(value(), 2);
});
''');
    final watch = await fixture.watch(['--workers=1']);
    final log = File('${fixture.root}/build/runs.log');
    while (!log.existsSync() || !log.readAsStringSync().contains('a 1 true')) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    final sinceSave = Stopwatch()..start();
    await watch.next(RegExp(r'  interrupted: .*\(value\.dart changed\)'));
    await watch.nextSummary(passed: 1);
    expect(sinceSave.elapsed, lessThan(const Duration(seconds: 15)), reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('runs the tests that a save kept from running, though it does not affect them', () async {
    final fixture = await _fixture();
    fixture
      ..write('shared.txt', '0')
      ..write('solo.txt', '0')
      ..write('test/solo_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('solo', () => recordRun('solo \${File('solo.txt').readAsStringSync()}'));
''');
    for (var i = 0; i < 4; i++) {
      fixture.write('test/t${i}_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('t$i', () async {
  final shared = File('shared.txt').readAsStringSync();
  recordRun('t$i');
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  expect(shared, '0');
});
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 5);
    await watch.next('Watching ');
    fixture.runCounts();
    await _pause();
    fixture.write('shared.txt', '1');
    while (fixture.runCounts().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fixture.write('solo.txt', '1');
    await watch.next(RegExp(r'  interrupted: .*\(solo\.txt changed\)'));
    await watch.next(RegExp('  done: ✗ .*3 failed'));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a save during the rerun for a file that the test writes itself counts', () async {
    final fixture = await _fixture();
    fixture
      ..write('input.txt', '1')
      ..write('test/none_test.dart', "import 'package:test/test.dart';\nvoid main() => test('none', () {});\n")
      ..write('test/writes_test.dart', r'''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('writes', () async {
  recordRun('writes ${File('input.txt').readAsStringSync()}');
  final now = DateTime.now().microsecondsSinceEpoch;
  File('out.txt').writeAsStringSync('$now');
  File('out_$now/deep/new.txt').createSync(recursive: true);
  await Future<void>.delayed(const Duration(milliseconds: 1500));
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2, states: const ['done', 'outdated']);
    fixture.runCounts();
    // The rerun for out.txt.
    while (fixture.runCounts().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fixture.write('input.txt', '2');
    await watch.nextSummary(passed: 1, states: const ['done', 'outdated']);
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'writes 2': 1}, reason: watch.log);
    // And then it stops.
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(fixture.runCounts(), isEmpty, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a save during a run for other tests is not done before they ran', () async {
    final fixture = await _fixture();
    fixture
      ..write('slow.txt', '1')
      ..write('data.txt', 'ok')
      ..write('test/slow_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('slow', () async {
  File('slow.txt').readAsStringSync();
  recordRun('slow');
  await Future<void>.delayed(const Duration(milliseconds: 1200));
});
''')
      ..write('test/data_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('data', () => expect(File('data.txt').readAsStringSync(), 'ok'));
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    fixture.runCounts();
    await _pause();
    fixture.write('slow.txt', '2');
    while (fixture.runCounts().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fixture.write('data.txt', 'bad');
    final state = RegExp('  (done|interrupted|outdated): ');
    expect(await watch.next(state), allOf(contains('  outdated: '), isNot(contains('=>'))), reason: watch.log);
    expect(await watch.next(state), allOf(contains('  done: '), endsWith('  => 1 of 2 tests fail')));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('an interrupted run is done when its change is undone', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/value.dart', 'int value() => 1;\n')
      ..write('test/fails_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:fixture/value.dart';
import 'package:test/test.dart';

void main() => test('fails', () async {
  value();
  recordRun('fails');
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  fail('no');
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 0, failed: 1);
    fixture.runCounts();
    watch.send('');
    while (fixture.runCounts().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    // Longer than a save takes to settle.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    fixture.write('lib/value.dart', 'int value() => 1;\n');
    final state = RegExp('  (done|interrupted|outdated): ');
    expect(await watch.next(state), contains('  interrupted: '), reason: watch.log);
    expect(await watch.next(state), allOf(contains('  done: '), endsWith('  => 1 test fails')));
    expect(fixture.runCounts(), isEmpty, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a test file that stops loading ends with done, its failure is still known after', () async {
    final fixture = await _fixture();
    fixture
      ..write('data.txt', 'ok')
      ..write('test/a_test.dart', "import 'package:test/test.dart';\n\nvoid main() => test('a', () {});\n")
      ..write('test/loads_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  if (File('data.txt').readAsStringSync() == 'bad') throw 'bad data';
  test('fails', () => fail('no'));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1, failed: 1);
    await watch.next('Watching ');
    await _pause();
    fixture.write('data.txt', 'bad');
    expect(await watch.next('  done: '), endsWith('  done: 1 test file does not load'));
    await _pause();
    fixture.write('data.txt', 'good');
    await watch.next('still failing: 1 in test/loads_test.dart');
    expect(await watch.next('  done: '), endsWith('  => 1 of 2 tests fail'));
    watch.send('nothing');
    expect(await watch.next('  done: '), endsWith('  => no matching tests'));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('saving two files in turn, each during a run, counts every time', () async {
    final fixture = await _fixture();
    fixture
      ..write('a.txt', '0')
      ..write('b.txt', '0')
      ..write('test/none_test.dart', "import 'package:test/test.dart';\nvoid main() => test('none', () {});\n")
      ..write('test/both_test.dart', r'''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('both', () async {
  recordRun('${File('a.txt').readAsStringSync()} ${File('b.txt').readAsStringSync()}');
  await Future<void>.delayed(const Duration(milliseconds: 1300));
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    fixture.runCounts();
    watch.send('');
    for (final (file, value, run) in [('a.txt', '1', '0 0'), ('b.txt', '1', '1 0'), ('a.txt', '2', '1 1')]) {
      while (!fixture.runCounts().containsKey(run)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      fixture.write(file, value);
    }
    while (!fixture.runCounts().containsKey('2 1')) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(watch.log, isNot(contains('did not rerun')));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('Enter runs all tests though one of them writes what it reads', () async {
    final fixture = await _fixture();
    fixture.write('test/writes_test.dart', r'''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('writes', () async {
  recordRun('writes');
  File('out.txt').writeAsStringSync('${DateTime.now()}');
  await Future<void>.delayed(const Duration(milliseconds: 900));
});
''');
    for (var i = 0; i < 2; i++) {
      fixture.write('test/t${i}_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('t$i', () async {
  recordRun('t$i');
  await Future<void>.delayed(const Duration(milliseconds: 300));
});
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    await watch.next('did not rerun');
    fixture.runCounts();
    watch.send('');
    expect(await watch.nextSummary(passed: 3), isNot(contains('interrupted')), reason: watch.log);
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(fixture.runCounts(), {'writes': 1, 't0': 1, 't1': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('runs a test that reads a Dart file by its path, also when others import it', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', '''
import 'package:fixture/a.dart';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('imports', () => recordRun('imports \${a()}'));
''')
      ..write('test/none_test.dart', "import 'package:test/test.dart';\nvoid main() => test('none', () {});\n")
      ..write('test/doc_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('reads', () => recordRun('reads \${File('lib/a.dart').readAsStringSync().contains('2')}'));
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');
    fixture.runCounts();
    await _pause();
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'imports 2': 1, 'reads true': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('an image that a tearDownAll writes while the next file waits reruns nothing', () async {
    final fixture = await _fixture();
    for (var i = 0; i < 2; i++) {
      fixture.write('test/t${i}_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  tearDownAll(() async {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    File('p$i.png').writeAsStringSync('\${DateTime.now()}');
  });
  test('t$i', () => recordRun('t$i'));
}
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    expect(await watch.nextSummary(passed: 2), isNot(contains('outdated')), reason: watch.log);
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(fixture.runCounts(), {'t0': 1, 't1': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('marks a run outdated when a read file changes while it is running', () async {
    final fixture = await _fixture();
    fixture
      ..write('fixtures/data.txt', '1')
      ..write('test/slow_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('slow', () async {
  final value = File('fixtures/data.txt').readAsStringSync();
  recordRun('slow \$value');
  await Future<void>.delayed(const Duration(seconds: 2));
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.runCounts();

    await _pause();
    fixture.write('fixtures/data.txt', '2');
    final waited = Stopwatch()..start();
    while (!fixture.runCounts().containsKey('slow 2')) {
      expect(waited.elapsed, lessThan(const Duration(seconds: 30)), reason: watch.log);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    // Edit while the sole test is running (nothing queued to soft-cancel).
    fixture.write('fixtures/data.txt', '3');

    final firstSummary = await watch.nextSummary(passed: 1, states: const ['outdated']);
    expect(firstSummary, contains('(fixtures/data.txt changed during run)'), reason: watch.log);
    final rerunSummary = await watch.nextSummary(passed: 1);
    expect(rerunSummary, isNot(contains('outdated')), reason: watch.log);
    expect(fixture.runCounts(), {'slow 3': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('ignores no-op rewrites and scopes loop suppression per file and path', () async {
    final fixture = await _fixture();
    fixture
      ..write('same.txt', 'constant')
      ..write('input.txt', '1')
      ..write('other.txt', '1')
      ..write('test/noop_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('noop', () {
  recordRun('noop');
  File('same.txt').writeAsStringSync(File('same.txt').readAsStringSync());
});
''')
      ..write('test/writes_test.dart', r'''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('writes', () async {
  final input = File('input.txt').readAsStringSync();
  recordRun('writes $input');
  File('out.txt').writeAsStringSync('${DateTime.now().microsecondsSinceEpoch}');
  await Future<void>.delayed(const Duration(milliseconds: 800));
});
''')
      ..write('test/other_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('other', () {
  recordRun('other \${File('other.txt').readAsStringSync()}');
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3, states: const ['done', 'outdated']);
    // Run 1 discovers same.txt and out.txt; run 2 settles both:
    // noop_test rewrites same.txt with identical bytes (ignored!), while
    // writes_test writes new bytes to out.txt and hits loop protection.
    final settleSummary = await watch.nextSummary(passed: 2);
    expect(settleSummary, isNot(contains('same.txt')), reason: watch.log);
    await watch.next('test/writes_test.dart did not rerun, though out.txt changed while tests ran.');
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(fixture.runCounts(), {'noop': 2, 'writes 1': 2, 'other 1': 1}, reason: watch.log);
    expect(watch.log, isNot(contains('noop_test.dart did not rerun')), reason: watch.log);

    // A real edit to same.txt runs noop_test exactly once: its own identical
    // rewrite triggers no extra rerun and no outdated/did-not-rerun message.
    await _pause();
    fixture.write('same.txt', 'constant2');
    final noopSummary = await watch.nextSummary(passed: 1);
    expect(noopSummary, isNot(contains('outdated')), reason: watch.log);
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(fixture.runCounts(), {'noop': 1}, reason: watch.log);
    expect(watch.log, isNot(contains('noop_test.dart did not rerun')), reason: watch.log);

    // Even though (writes_test, out.txt) is suppressed, editing input.txt while
    // writes_test is running STILL reruns writes_test (scoped per path).
    await _pause();
    fixture.write('input.txt', '2');
    final waited = Stopwatch()..start();
    while (!fixture.runCounts().containsKey('writes 2')) {
      expect(waited.elapsed, lessThan(const Duration(seconds: 30)), reason: watch.log);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fixture.write('input.txt', '3');
    await watch.nextSummary(passed: 1, states: const ['done', 'outdated']);
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'writes 3': 1}, reason: watch.log);

    // Editing other.txt while writes_test is running is outside other_test's
    // run window, so it never trips loop protection even across consecutive runs.
    for (final value in ['2', '3']) {
      await _pause();
      fixture.write('input.txt', 'run_$value');
      final wait = Stopwatch()..start();
      while (!fixture.runCounts().containsKey('writes run_$value')) {
        expect(wait.elapsed, lessThan(const Duration(seconds: 30)), reason: watch.log);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      fixture.write('other.txt', value);
      await watch.nextSummary(passed: 1, states: const ['outdated']);
      await watch.nextSummary(passed: 1);
      expect(fixture.runCounts(), {'other $value': 1}, reason: watch.log);
    }
    expect(watch.log, isNot(contains('other_test.dart did not rerun')), reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });
}

Future<Fixture> _fixture() async {
  final fixture = await Fixture.dart('hottest_watch_reruns_');
  addTearDown(fixture.dispose);
  fixture.write('lib/runs.dart', Fixture.runsLibrary);
  return fixture;
}

Future<void> _pause() => Future<void>.delayed(Duration(milliseconds: Platform.isWindows ? 1100 : 150));
