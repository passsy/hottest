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
  await slow();
});
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 5);
    await watch.next('Watching ');
    fixture
      ..runCounts()
      ..runSlow();

    // Start a full run, wait for the first test to start, then edit lib/fast.dart.
    watch.send('');
    while (fixture.runCounts().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fixture.write('lib/fast.dart', 'int value() => 2;\n');

    final interrupted = await watch.next('(interrupted: fast.dart changed)');
    expect(interrupted, contains('passed'), reason: watch.log);
    fixture
      ..runCounts()
      ..runFast();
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
  await slow();
  expect(shared, '0');
});
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 5);
    await watch.next('Watching ');
    fixture
      ..runCounts()
      ..runSlow();
    await _pause();
    fixture.write('shared.txt', '1');
    while (fixture.runCounts().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fixture.write('solo.txt', '1');
    await watch.next('(interrupted: solo.txt changed)');
    fixture.runFast();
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
  await slow();
  expect(fails, isFalse);
});
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 5);
    await watch.next('Watching ');
    fixture
      ..runCounts()
      ..runSlow()
      ..write('build/once', '');
    await _pause();
    watch.send('');
    Map<String, int> runs = {};
    while (runs.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      runs = fixture.runCounts();
    }
    fixture.write('solo.txt', '1');
    await watch.next('(interrupted: solo.txt changed)');
    fixture.runFast();
    await watch.next(RegExp('^✓ .*passed'));
    final flaky = runs.keys.singleWhere((it) => it.endsWith(' true')).split(' ').first;
    expect(fixture.runCounts(), containsPair('$flaky false', 1), reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('keeps the interrupted tests until the code compiles again', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/notes.txt', '1')
      ..write('lib/value.dart', 'int value() => 1;\n');
    for (int i = 0; i < 3; i++) {
      fixture.write('test/t${i}_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:fixture/value.dart';
import 'package:test/test.dart';

void main() => test('t$i', () async {
  recordRun('t$i \${value()}');
  await slow();
});
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');
    fixture
      ..runCounts()
      ..runSlow();
    watch.send('');
    while (fixture.runCounts().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fixture.write('lib/value.dart', 'int value() => ;\n');
    await watch.next('(interrupted: value.dart changed)');
    await watch.next('compile failed');
    fixture
      ..runCounts()
      ..runFast()
      ..write('lib/notes.txt', '2');
    // Nothing tells that hottest noticed it.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(fixture.runCounts(), isEmpty, reason: watch.log);
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    await watch.nextSummary(passed: 3);
    expect(fixture.runCounts(), {'t0 2': 1, 't1 2': 1, 't2 2': 1}, reason: watch.log);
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
    fixture.write('test/none_test.dart', Fixture.quietTest());
    for (int i = 0; i < 2; i++) {
      fixture.write('test/t${i}_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  tearDownAll(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    File('p$i.png').writeAsStringSync('\${DateTime.now()}');
  });
  test('t$i', () => recordRun('t$i'));
}
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    expect(await watch.nextSummary(passed: 3), isNot(contains('outdated')), reason: watch.log);
    await watch.next('Watching ');
    expect(await watch.settle(), {'t0': 1, 't1': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('does not name a file that its test writes in every run as the cause of a run', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/writes_test.dart', r'''
import 'dart:io';
import 'package:fixture/a.dart';
import 'package:test/test.dart';

void main() => test('writes', () async {
  a();
  File('out.txt').writeAsStringSync('${DateTime.now().microsecondsSinceEpoch}');
  await Future<void>.delayed(const Duration(milliseconds: 1500));
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.next('test/writes_test.dart did not rerun, though out.txt changed while tests ran.');

    await _pause();
    final out = File('${fixture.root}/out.txt');
    final before = out.readAsStringSync();
    watch.send('');
    final waited = Stopwatch()..start();
    while (out.readAsStringSync() == before) {
      expect(waited.elapsed, lessThan(const Duration(seconds: 30)), reason: watch.log);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    final cause = await watch.next('changed (compiled');
    expect(cause, matches(RegExp(r'^\d\d:\d\d:\d\d  a\.dart changed \(')), reason: watch.log);
    await watch.nextSummary(passed: 1);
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
