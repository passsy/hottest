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
    for (int i = 1; i <= 4; i++) {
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

    final interrupted = await watch.next('(interrupted: fast.dart changed)');
    expect(interrupted, contains('passed'), reason: watch.log);
    fixture.runCounts();
    // What did not run follows with the change.
    final rest = await watch.next(RegExp(r'\d passed'));
    final runs = fixture.runCounts();
    expect(runs['fast 2'], 1, reason: watch.log);
    expect(runs.keys.where((it) => it.startsWith('slow')).length, inInclusiveRange(2, 4), reason: '$rest ${watch.log}');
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
    for (int i = 0; i < 4; i++) {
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
    await watch.next('(interrupted: solo.txt changed)');
    // Also the one that failed, as it was not rechecked.
    await watch.next(RegExp('^✗ .*4 failed'));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('rechecks a flaky test after a save interrupted its run', () async {
    final fixture = await _fixture();
    fixture
      ..write('solo.txt', '0')
      ..write('test/solo_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('solo', () => File('solo.txt').readAsStringSync());
''');
    // The first one that runs fails once.
    for (int i = 0; i < 4; i++) {
      fixture.write('test/t${i}_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('t$i', () async {
  final once = File('build/once');
  final fails = once.existsSync();
  if (fails) {
    once.deleteSync();
  }
  recordRun('t$i \$fails');
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  expect(fails, isFalse);
});
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 5);
    await watch.next('Watching ');
    fixture
      ..runCounts()
      ..write('build/once', '');
    await _pause();
    watch.send('');
    Map<String, int> runs = {};
    while (runs.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      runs = fixture.runCounts();
    }
    fixture.write('solo.txt', '1');
    await watch.next('(interrupted: solo.txt changed)');
    await watch.next(RegExp('^✓ .*passed'));
    final flaky = runs.keys.singleWhere((it) => it.endsWith(' true')).split(' ').first;
    expect(fixture.runCounts(), containsPair('$flaky false', 1), reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('keeps the interrupted tests until the code compiles again', () async {
    final fixture = await _fixture();
    fixture
      ..write('notes.txt', '1')
      ..write('lib/value.dart', 'int value() => 1;\n');
    for (int i = 0; i < 3; i++) {
      fixture.write('test/t${i}_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:fixture/value.dart';
import 'package:test/test.dart';

void main() => test('t$i', () async {
  recordRun('t$i \${value()}');
  await Future<void>.delayed(const Duration(milliseconds: 1500));
});
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');
    fixture.runCounts();
    watch.send('');
    while (fixture.runCounts().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fixture.write('lib/value.dart', 'int value() => ;\n');
    await watch.next('(interrupted: value.dart changed)');
    await watch.next('compile failed');
    fixture.runCounts();
    fixture.write('notes.txt', '2');
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(fixture.runCounts(), isEmpty, reason: watch.log);
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    await watch.nextSummary(passed: 3);
    expect(fixture.runCounts(), {'t0 2': 1, 't1 2': 1, 't2 2': 1}, reason: watch.log);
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
    await watch.nextSummary(passed: 2);
    fixture.runCounts();
    // The rerun for out.txt.
    while (fixture.runCounts().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fixture.write('input.txt', '2');
    await watch.nextSummary(passed: 1);
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'writes 2': 1}, reason: watch.log);
    // And then it stops.
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(fixture.runCounts(), isEmpty, reason: watch.log);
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
    for (int i = 0; i < 2; i++) {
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
    for (int i = 0; i < 2; i++) {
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

    final firstSummary = await watch.nextSummary(passed: 1);
    expect(firstSummary, contains('(outdated: fixtures/data.txt changed during run)'), reason: watch.log);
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
    await watch.nextSummary(passed: 3);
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
    await watch.nextSummary(passed: 1);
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
      await watch.nextSummary(passed: 1);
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
