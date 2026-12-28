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

    final interrupted = await watch.next(RegExp(r'  interrupted: .*\(fast\.dart changed\)'));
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
    await watch.next(RegExp(r'  interrupted: .*\(value\.dart changed\)'));
    await watch.next('value.dart changed (compiled');
    // Killed for the change, it did not fail.
    await watch.next(RegExp(r'  done: ✓ \d passed  '));
    expect(sinceSave.elapsed, lessThan(const Duration(seconds: 15)), reason: watch.log);
    expect(fixture.runCounts(), {'blocks 1': 1, 'blocks 2': 1, 'b': 1}, reason: watch.log);
    expect(watch.log, isNot(contains('✗')));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a save interrupts runs with a filter each time, and stops what a test started', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/value.dart', 'int value() => 1;\n')
      ..write('test/a_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:fixture/value.dart';
import 'package:test/test.dart';

void main() {
  test('slow', () async {
    if (value() < 3) {
      final sleeping = await Process.start('sleep', ['25']);
      recordRun('slow \${value()} pid=\${sleeping.pid}');
      await sleeping.exitCode;
    }
  });
  test('after slow', () => recordRun('after \${value()}'));
}
''');
    final watch = await fixture.watch(['--workers=1', '--name=slow']);
    final pids = <int>[];
    for (int i = 1; i <= 2; i++) {
      await _waitForRun(fixture, watch, 'slow $i');
      final run = fixture.runCounts().keys.singleWhere((it) => it.startsWith('slow $i'));
      pids.add(int.parse(run.split('pid=').last));
      fixture.write('lib/value.dart', 'int value() => ${i + 1};\n');
      await watch.next(RegExp(r'  interrupted: .*\(value\.dart changed\)'), timeout: const Duration(seconds: 15));
    }
    await watch.nextSummary(passed: 2, filter: 'slow');
    // Neither with the code of before.
    expect(fixture.runCounts(), {'after 3': 1}, reason: watch.log);
    expect(pids.where(isProcessRunning), isEmpty);
    expect(await watch.quit(), 0, reason: watch.log);
  }, testOn: '!windows');

  test('a save during a run does not start the tests that wait in the worker, nor a rerun of the old code', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/value.dart', 'int value() => 1;\n')
      ..write('test/a_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:fixture/value.dart';
import 'package:test/test.dart';

void main() {
  // So hottest expects short tests, and sends the last two at once.
  for (int i = 0; i < 10; i++) {
    test('fast \$i', () {});
  }
  test('slow', () async {
    recordRun('slow \${value()}');
    if (value() == 1) await Future<void>.delayed(const Duration(milliseconds: 1500));
  });
  test('after', () => recordRun('after \${value()}'));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await _waitForRun(fixture, watch, 'slow 1');
    // The rerun waits behind this run, the save behind both.
    watch.send('');
    await _pause();
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    await watch.next('value.dart changed (compiled');
    await watch.nextSummary(passed: 12);
    expect(fixture.runCounts(), {'slow 1': 1, 'slow 2': 1, 'after 2': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a save during a tearDownAll does not start the next file', () async {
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
    if (value() == 1) await Future<void>.delayed(const Duration(milliseconds: 1500));
  });
  test('a', () {});
}
''')
      ..write('test/b_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:fixture/value.dart';
import 'package:test/test.dart';

void main() => test('b', () => recordRun('b \${value()}'));
''');
    final watch = await fixture.watch(['--workers=1']);
    await _waitForRun(fixture, watch, 'tearDownAll 1');
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    await watch.next('value.dart changed (compiled');
    await watch.next(RegExp(r'  done: ✓ \d passed'));
    expect(fixture.runCounts().keys, isNot(contains('b 1')), reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('of several requests during a run, only the last one runs', () async {
    final fixture = await _fixture();
    fixture.write('test/a_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  test('slow', () async {
    recordRun('slow');
    await Future<void>.delayed(const Duration(milliseconds: 1500));
  });
  test('fast', () => recordRun('fast'));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await _waitForRun(fixture, watch, 'slow');
    watch
      ..send('')
      ..send('fast');
    await watch.nextSummary(passed: 1, filter: 'fast');
    expect(fixture.runCounts(), {'slow': 1, 'fast': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a changed lockfile interrupts the first run and restarts', () async {
    final fixture = await _fixture();
    fixture.write('test/a_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('a', () async {
  final isFirst = !File('build/first').existsSync();
  if (isFirst) File('build/first').createSync(recursive: true);
  recordRun('a \$isFirst');
  if (isFirst) await Future<void>.delayed(const Duration(seconds: 25));
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await _waitForRun(fixture, watch, 'a true');
    fixture.write('pubspec.lock', 'packages: {}\n');
    await watch.next('pubspec.lock changed, restarting.', timeout: const Duration(seconds: 15));
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'a true': 1, 'a false': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a test that writes the lockfile as it was does not restart', () async {
    final fixture = await _fixture();
    fixture
      ..write('pubspec.lock', 'packages: {}\n')
      ..write('test/a_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  test('writes', () async {
    recordRun('writes');
    final lockfile = File('pubspec.lock');
    lockfile.writeAsStringSync(lockfile.readAsStringSync());
    await Future<void>.delayed(const Duration(milliseconds: 800));
  });
  test('next', () => recordRun('next'));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    // Again for the change of a file that it reads, but only once.
    expect(fixture.runCounts()['next'], lessThanOrEqualTo(2), reason: watch.log);
    expect(watch.log, isNot(contains('restarting')));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a test that changes the lockfile in every run restarts only once', () async {
    final fixture = await _fixture();
    fixture
      ..write('pubspec.lock', 'packages: {}\n')
      ..write('test/a_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  test('writes', () async {
    recordRun('writes');
    File('pubspec.lock').writeAsStringSync('# more\\n', mode: FileMode.append);
    await Future<void>.delayed(const Duration(milliseconds: 800));
  });
  test('next', () => recordRun('next'));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.next('pubspec.lock changed, restarting.');
    await watch.next('pubspec.lock changed again while tests ran, not restarting.');
    await watch.nextSummary(passed: 2);
    expect('pubspec.lock changed, restarting.'.allMatches(watch.log), hasLength(1));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('restarts again for a lockfile that a run between did not change', () async {
    final fixture = await _fixture();
    fixture
      ..write('pubspec.lock', 'packages: {}\n')
      ..write('test/a_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('a', () async {
  final waits = File('build/waits');
  if (!waits.existsSync()) return;
  final round = waits.readAsStringSync();
  waits.deleteSync();
  recordRun('waits \$round');
  await Future<void>.delayed(const Duration(seconds: 25));
});
''')
      ..write('build/waits', '1');
    final watch = await fixture.watch(['--workers=1']);
    await _waitForRun(fixture, watch, 'waits 1');
    fixture.write('pubspec.lock', 'packages: {} # 1\n');
    await watch.next('pubspec.lock changed, restarting.');
    await watch.nextSummary(passed: 1);

    fixture.write('build/waits', '2');
    watch.send('');
    await _waitForRun(fixture, watch, 'waits 2');
    fixture.write('pubspec.lock', 'packages: {} # 2\n');
    await watch.next('pubspec.lock changed, restarting.');
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a run is not done while a change of the lockfile settles', () async {
    final fixture = await _fixture();
    fixture
      ..write('pubspec.lock', 'packages: {}\n')
      ..write('test/a_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('a', () async {
  recordRun('a');
  while (!File('build/ends').existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await _waitForRun(fixture, watch, 'a');
    // Saved again and again until after the run, so the change can't settle
    // before its end.
    for (int i = 0; i < 20; i++) {
      fixture.write('pubspec.lock', 'packages: {} # $i\n');
      if (i == 5) fixture.write('build/ends', '');
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    await watch.next('  outdated: ✓ 1 passed');
    await watch.next('pubspec.lock changed, restarting.');
    expect(watch.log, isNot(contains('  done: ')));
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a restart keeps the filter that waits for the run before', () async {
    final fixture = await _fixture();
    fixture
      ..write('pubspec.lock', 'packages: {}\n')
      ..write('test/a_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  test('slow', () async {
    recordRun('slow');
    await Future<void>.delayed(const Duration(milliseconds: 1500));
  });
  test('fast', () => recordRun('fast'));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await _waitForRun(fixture, watch, 'slow');
    watch.send('fast');
    fixture.write('pubspec.lock', 'packages: {} # changed\n');
    await watch.next('pubspec.lock changed, restarting.');
    await watch.nextSummary(passed: 1, filter: 'fast');
    expect(fixture.runCounts(), {'slow': 1, 'fast': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a run of one shard that a save did not stop is complete', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/value.dart', 'int value() => 1;\n')
      ..write('test/a_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:fixture/value.dart';
import 'package:test/test.dart';

void main() {
  test('mine', () async {
    recordRun('mine \${value()}');
    if (value() == 1) await Future<void>.delayed(const Duration(seconds: 1));
  });
  test('of the other shard', () {});
}
''');
    final watch = await fixture.watch(['--workers=1', '--total-shards=2', '--shard-index=0']);
    await _waitForRun(fixture, watch, 'mine 1');
    fixture.write('lib/value.dart', 'int value() => 2;\n');
    await watch.next('value.dart changed (compiled');
    await watch.nextSummary(passed: 1);
    expect(watch.log, isNot(contains('(interrupted')));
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
    await watch.next(RegExp(r'  interrupted: .*\(value\.dart changed\)'));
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
    await watch.next(RegExp(r'  interrupted: .*\(value\.dart changed\)'));
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'tearDownAll 1': 1, 'tearDownAll 2': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  for (final (name, write, seconds) in [
    ('', "File('data.txt').writeAsStringSync(content);", 4),
    // Not killed, but the rest of its tests does not start.
    (' with another program', r"await Process.run('sh', ['-c', 'echo $content > data.txt']);", 1),
  ]) {
    test('a test that writes a file$name, which another one reads, does not interrupt itself forever', () async {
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
      await fixture.waitForRun('last');
      final interrupted = matches(RegExp(r'  interrupted: .*\(data\.txt changed\)'));
      expect(watch.log, name.isEmpty ? isNot(interrupted) : interrupted);
      expect(await watch.quit(), 0, reason: watch.log);
    }, testOn: name.isEmpty ? null : '!windows');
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

  test('a test can name files after it deleted its working directory', () async {
    final fixture = await _fixture();
    fixture.write('test/a_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('a', () {
  final root = Directory.current.path;
  Directory.current = Directory('gone')..createSync();
  Directory('\$root/gone').deleteSync();
  expect(File('relative.txt').path, 'relative.txt');
  expect(File('\$root/pubspec.yaml').existsSync(), isTrue);
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
  }, testOn: '!windows');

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
    await watch.next(RegExp(r'  interrupted: .*\(solo\.txt changed\)'));
    fixture.runFast();
    // Also the one that failed, as it was not rechecked.
    await watch.next(RegExp('  done: ✗ .*4 failed'));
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
    await watch.next(RegExp(r'  interrupted: .*\(solo\.txt changed\)'));
    fixture.runFast();
    await watch.next(RegExp('  done: ✓ .*passed'));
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
    await watch.next(RegExp(r'  interrupted: .*\(value\.dart changed\)'));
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
    // Again and its recheck, which the interrupted run did not get to.
    expect(fixture.runCounts(), {'fails': 2}, reason: watch.log);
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
