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
    await _waitForRun(fixture, watch, 'blocks');
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    final sinceSave = Stopwatch()..start();
    await watch.next('(interrupted: value.dart changed)');
    await watch.next('value.dart changed (compiled');
    // Killed for the change, it did not fail.
    await watch.next(RegExp(r'^✓ \d passed  '));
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
    await _waitForRun(fixture, watch, 'a 1 true');
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    final sinceSave = Stopwatch()..start();
    await watch.next('(interrupted: value.dart changed)');
    await watch.nextSummary(passed: 1);
    expect(sinceSave.elapsed, lessThan(const Duration(seconds: 15)), reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a save interrupts a tearDownAll, whose file did not pass then', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/value.dart', 'int value() => 1;\n')
      ..write('test/a_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:fixture/value.dart';
import 'package:test/test.dart';

void main() {
  tearDownAll(() async {
    recordRun('tearDownAll \${value()}');
    if (value() == 1) await Future<void>.delayed(const Duration(seconds: 25));
  });
  test('a', () {});
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await _waitForRun(fixture, watch, 'tearDownAll 1');
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    await watch.next('(interrupted: value.dart changed)');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'tearDownAll 1': 1, 'tearDownAll 2': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  for (final (name, write, seconds) in [
    ('', "File('data.txt').writeAsStringSync(content);", 4),
    (' with another program', r"await Process.run('sh', ['-c', 'echo $content > data.txt']);", 4),
    // Not killed, but the rest of its tests does not start.
    (' with another program and ends in time', r"await Process.run('sh', ['-c', 'echo $content > data.txt']);", 1),
  ]) {
    test(
      'a test that writes a file$name, which another one reads, does not interrupt itself forever',
      () async {
        final fixture = await _fixture();
        fixture
          ..write('data.txt', 'first')
          ..write('test/a_reads_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('reads', () => File('data.txt').readAsStringSync());
''')
          ..write('test/b_writes_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  test('writes', () async {
    final content = '\${DateTime.now().microsecondsSinceEpoch}';
    $write
    await Future<void>.delayed(const Duration(seconds: $seconds));
  });
  // More than a worker gets at once.
  for (var i = 0; i < 150; i++) {
    test('more \$i', () {});
  }
  test('last', () => recordRun('last'));
}
''');
        final watch = await fixture.watch(['--workers=1']);
        // Until then nobody knows who reads the file.
        await _waitForRun(fixture, watch, 'last');
        await watch.next('Watching ');
        fixture.runCounts();
        watch.send('');
        await watch.next('Rerun requested');
        await _waitForRun(fixture, watch, 'last');
        final interrupted = contains('(interrupted: data.txt changed)');
        expect(watch.log, name.isEmpty ? isNot(interrupted) : interrupted);
        expect(await watch.quit(), 0, reason: watch.log);
      },
      testOn: name.isEmpty ? null : '!windows',
    );
  }

  test('a test can replace stdout or stream into it while it names files', () async {
    final fixture = await _fixture();
    fixture.write('test/a_test.dart', '''
import 'dart:async';
import 'dart:io';
import 'package:test/test.dart';

class _Stdout implements Stdout {
  final lines = <Object?>[];

  @override
  void writeln([Object? object = '']) => lines.add(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('replaces', () {
    final fake = _Stdout();
    IOOverrides.runZoned(() {
      File('replaced.txt').existsSync();
      stdout.writeln('mine');
    }, stdout: () => fake);
    expect(fake.lines, ['mine']);
  });
  test('streams', () async {
    final input = StreamController<List<int>>();
    final adding = stdout.addStream(input.stream);
    expect(File('streamed.txt').existsSync(), isFalse);
    await input.close();
    await adding;
  });
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a test that writes a source in parts is not killed for it', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/generated.dart', 'int generated() => 1;\n')
      ..write('test/generates_test.dart', '''
import 'dart:io';
import 'package:fixture/generated.dart';
import 'package:test/test.dart';

void main() => test('generates', () async {
  expect(generated(), 1);
  final sink = File('lib/generated.dart').openWrite()..write('int gen');
  await sink.flush();
  await Future<void>.delayed(const Duration(seconds: 4));
  sink.write('erated() => 1;\\n');
  await sink.close();
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    expect(File('${fixture.root}/lib/generated.dart').readAsStringSync(), 'int generated() => 1;\n');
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
    await watch.next('(interrupted: solo.txt changed)');
    await watch.next(RegExp('^✗ .*3 failed'));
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

/// Waits until a test recorded [run], and leaves it for `runCounts`.
Future<void> _waitForRun(Fixture fixture, WatchSession watch, String run) async {
  final log = File('${fixture.root}/build/runs.log');
  final waited = Stopwatch()..start();
  while (!log.existsSync() || !log.readAsStringSync().contains(run)) {
    expect(waited.elapsed, lessThan(const Duration(seconds: 90)), reason: watch.log);
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
