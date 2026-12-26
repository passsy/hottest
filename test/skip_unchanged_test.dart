@Timeout.factor(4)
library;

import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/run/saved_results.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';

/// `--skip-unchanged` leaves out the test files that passed before and that
/// use nothing that changed since.
void main() {
  test('runs only the test files that a change can affect, and failed ones again', () async {
    final fixture = await _fixture();
    // CI saves no results without the option.
    final first = await _run(fixture, [if (Platform.environment.containsKey('CI')) '--skip-unchanged']);
    expect(first.exitCode, 0, reason: first.combined);
    expect(fixture.runCounts(), {'imports 1': 1, 'reads a': 1, 'alone': 1, 'alone two': 1});

    final nothing = await _run(fixture, ['--skip-unchanged']);
    expect(nothing.exitCode, 0, reason: nothing.combined);
    expect(
      nothing.stdout,
      contains('✓ nothing to run  (skipped 3 unchanged test files with 4 passed tests)  => all 4 tests pass'),
    );
    expect(fixture.runCounts(), isEmpty);

    // What the import of the test imports.
    fixture.write('lib/number.dart', 'const number = 2;\n');
    final imported = await _run(fixture, ['--skip-unchanged']);
    expect(imported.exitCode, 1, reason: imported.combined);
    expect(imported.stdout, contains('running 1 test file: 1 changed\n'));
    expect(imported.stdout, contains('(skipped 2 unchanged test files with 3 passed tests)  => 1 of 4 tests fail'));
    expect(fixture.runCounts().keys, ['imports 2']);

    final again = await _run(fixture, ['--skip-unchanged']);
    expect(again.exitCode, 1, reason: again.combined);
    expect(again.stdout, contains('running 1 test file: 1 failed before\n'));
    expect(fixture.runCounts().keys, ['imports 2']);

    // As it was when it passed.
    fixture.write('lib/number.dart', 'const number = 1;\n');
    final restored = await _run(fixture, ['--skip-unchanged']);
    expect(restored.exitCode, 0, reason: restored.combined);
    expect(restored.stdout, contains('nothing to run'));

    fixture.write('data.txt', 'b');
    await _pause();
    final read = await _run(fixture, ['--skip-unchanged']);
    expect(read.exitCode, 0, reason: read.combined);
    expect(fixture.runCounts().keys, ['reads b']);

    // Saved again without a change.
    fixture.write('lib/number.dart', 'const number = 1;\n');
    fixture.write('data.txt', 'b');
    await _pause();
    final same = await _run(fixture, ['--skip-unchanged']);
    expect(same.stdout, contains('nothing to run'), reason: same.combined);

    final everything = await _run(fixture, []);
    expect(everything.exitCode, 0, reason: everything.combined);
    expect(fixture.runCounts(), hasLength(4));
  });

  test('--name only counts what it selects, other options run anew', () async {
    final fixture = await _fixture();
    final one = await _run(fixture, ['--skip-unchanged', '--name=alone two']);
    expect(one.exitCode, 0, reason: one.combined);
    expect(fixture.runCounts().keys, ['alone two']);
    final same = await _run(fixture, ['--skip-unchanged', '--name=alone two']);
    expect(same.stdout, contains('nothing to run'), reason: same.combined);

    // Its other test has no result yet.
    final file = await _run(fixture, ['--skip-unchanged', 'test/alone_test.dart']);
    expect(file.exitCode, 0, reason: file.combined);
    expect(fixture.runCounts(), {'alone': 1, 'alone two': 1});

    final isolated = await _run(fixture, ['--skip-unchanged', '--isolation=test', 'test/alone_test.dart']);
    expect(isolated.exitCode, 0, reason: isolated.combined);
    expect(fixture.runCounts(), {'alone': 1, 'alone two': 1});

    // Each isolation keeps its own results.
    for (final isolation in ['file', 'test']) {
      final again = await _run(fixture, ['--skip-unchanged', '--isolation=$isolation', 'test/alone_test.dart']);
      expect(again.stdout, contains('nothing to run'), reason: again.combined);
    }
  });

  test('stops when a test file no longer compiles, but not for one that never did', () async {
    final fixture = await _fixture();
    fixture.write('test/never_test.dart', 'void main() => missing();');
    final first = await _run(fixture, ['--skip-unchanged']);
    expect(first.exitCode, 1, reason: first.combined);
    expect(first.stdout, contains('=> 1 test file does not load, all 4 other tests pass'));
    expect(first.stdout.indexOf('never_test.dart does not compile'), lessThan(first.stdout.indexOf('passed')));
    fixture
      ..runCounts()
      ..delete('test/never_test.dart')
      ..write('test/imports_test.dart', 'void main() => missing();')
      ..write('data.txt', 'b');
    final stopped = await _run(fixture, ['--skip-unchanged']);
    expect(stopped.exitCode, 1, reason: stopped.combined);
    expect(stopped.stdout, contains('✗ test/imports_test.dart does not compile'));
    expect(stopped.stdout, contains('✗ 1 test file does not compile, no test ran'));
    expect(fixture.runCounts(), isEmpty);
    final all = await _run(fixture, []);
    expect(all.exitCode, 1, reason: all.combined);
    expect(fixture.runCounts(), hasLength(3));

    fixture.write('lib/runs.dart', 'void recordRun(String name) => missing();');
    final library = await _run(fixture, ['--skip-unchanged']);
    expect(library.exitCode, 1, reason: library.combined);
    expect(
      library.stderr,
      allOf(contains('lib/runs.dart:1:'), contains('compile failed, no test ran'), isNot(contains('#0'))),
    );
  });

  test('a test that starts a program needs no test file that nothing names', () async {
    final fixture = await _fixture();
    fixture
      ..write('bin/tool.dart', 'void main() {}')
      ..write('test/starts_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('starts', () {
  recordRun('starts');
  Process.runSync(Platform.resolvedExecutable, ['bin/tool.dart', 'reads_test.dart']);
});
''');
    await _run(fixture, ['--skip-unchanged']);
    fixture.runCounts();
    void append(String path) => File('${fixture.root}/$path').writeAsStringSync('\n// new', mode: FileMode.append);
    append('test/alone_test.dart');
    final unnamed = await _run(fixture, ['--skip-unchanged']);
    expect(unnamed.exitCode, 0, reason: unnamed.combined);
    expect(fixture.runCounts().keys, unorderedEquals(['alone', 'alone two']));
    append('test/reads_test.dart');
    await _run(fixture, ['--skip-unchanged']);
    expect(fixture.runCounts().keys, unorderedEquals(['reads a', 'starts']));
    append('bin/tool.dart');
    await _run(fixture, ['--skip-unchanged']);
    expect(fixture.runCounts().keys, ['starts']);
  });

  test('says when a source changed during the run', () async {
    final fixture = await _fixture();
    fixture.write('test/alone_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('saves', () {
  final number = File('lib/number.dart');
  if (!number.readAsStringSync().contains('saved')) {
    number.writeAsStringSync('const number = 1; // saved');
  }
});
''');
    final run = await _run(fixture, ['--skip-unchanged']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.stdout, contains('number.dart changed during the run, run again to test it.'));
    fixture.runCounts();
    final next = await _run(fixture, ['--skip-unchanged']);
    expect(next.exitCode, 0, reason: next.combined);
    expect(fixture.runCounts().keys, ['imports 1']);
  });

  for (final isWatch in [false, true]) {
    test('keeps what passed when ${isWatch ? '--watch' : 'a run'} is stopped', () async {
      final fixture = await _fixture();
      // Without an earlier timing, files run in their order.
      fixture.write('test/z_slow_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('slow', () async {
  recordRun('slow');
  await Future<void>.delayed(const Duration(seconds: 60));
});
''');
      final session = await fixture.start(['--workers=1', '--skip-unchanged', if (isWatch) '--watch']);
      final waited = Stopwatch()..start();
      final log = File('${fixture.root}/build/runs.log');
      while (!log.existsSync() || !log.readAsStringSync().contains('slow')) {
        expect(waited.elapsed, lessThan(const Duration(seconds: 60)), reason: session.log);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(await session.signal(ProcessSignal.sigint), 130, reason: session.log);
      expect(session.log, contains('stopped: 4 of 5 tests passed, 1 did not run to the end'));
      fixture
        ..runCounts()
        ..delete('test/z_slow_test.dart');
      final next = await _run(fixture, ['--skip-unchanged']);
      expect(next.stdout, contains('=> all 4 tests pass'), reason: next.combined);
      expect(fixture.runCounts(), isEmpty);
    }, skip: Platform.isWindows ? 'Dart can send no Ctrl+C there.' : null);
  }

  test('--watch starts with what is left, and saves its results', () async {
    final fixture = await _fixture();
    final before = await _run(fixture, ['--skip-unchanged', 'test/alone_test.dart', 'test/reads_test.dart']);
    expect(before.exitCode, 0, reason: before.combined);
    fixture.runCounts();

    final watch = await fixture.watch(['--workers=1', '--skip-unchanged']);
    expect(await watch.nextSummary(passed: 1), contains('=> all 4 tests pass'), reason: watch.log);
    await watch.next('Watching ');
    expect(watch.log, contains('skipped 2 unchanged test files with 3 passed tests'));
    expect(fixture.runCounts().keys, ['imports 1']);

    // Known from the earlier run, no test of this session read it.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    fixture.write('data.txt', 'b');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts().keys, ['reads b'], reason: watch.log);
    fixture.write('lib/number.dart', 'const number = 2;\n');
    await watch.nextSummary(passed: 0, failed: 1);
    fixture.runCounts();

    // Next to the session, and without its failure.
    final next = await _run(fixture, ['--skip-unchanged', 'test/imports_test.dart', 'test/alone_test.dart']);
    expect(next.exitCode, 1, reason: next.combined);
    expect(fixture.runCounts().keys, ['imports 2']);
    fixture.write('lib/number.dart', 'const number = 1;\n');
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
    fixture.runCounts();

    final after = await fixture.watch(['--workers=1', '--skip-unchanged']);
    // On Windows, data.txt can have changed after its test started, see _pause.
    await after.next(Platform.isWindows ? 'done: ' : 'done: nothing to run');
    expect(fixture.runCounts().keys, isNot(contains('imports 1')), reason: after.log);
    expect(await after.quit(), 0, reason: after.log);
  });

  test('needs all tests for coverage and shards', () {
    expect(() => Options.parse(['--skip-unchanged', '--coverage']), throwsA(isA<UsageException>()));
    expect(() => Options.parse(['--skip-unchanged', '--total-shards=2']), throwsA(isA<UsageException>()));
    expect(Options.parse(['--skip-unchanged']).skipUnchanged, isTrue);
  });

  group('the hash of a test file', () {
    late Directory directory;
    late SourceHashes sources;

    String path(String name) => File('${directory.path}/$name').absolute.uri.toFilePath();
    void write(String name, String content) => File(path(name))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
    String hash() => sources.hashOf([path('a_test.dart')]);

    setUp(() {
      directory = Directory.systemTemp.createTempSync('hottest_hashes_');
      addTearDown(() => directory.deleteSync(recursive: true));
      sources = SourceHashes(
        PackageConfig([(name: 'app', root: directory.path, lib: path('lib/'))]),
        (it) => it.contains('pinned'),
      );
    });

    for (final (name, directive) in [
      ('an import', "import 'package:app/used.dart';"),
      ('an export', "export 'lib/used.dart' show used;"),
      ('a part', 'part "lib/used.dart";'),
      ('a conditional import', "import 'stub.dart'\n    if (dart.library.io) 'lib/used.dart' as it;"),
      ('one after a comment', "/* part of what doesn't*.dart' */ import 'package:app/used.dart';"),
      ('one through another file', "import 'between.dart';"),
    ]) {
      test('covers $name', () {
        write('a_test.dart', '$directive\nvoid main() {}');
        write('between.dart', "import 'lib/used.dart';");
        write('lib/used.dart', 'var used = 1;');
        write('lib/other.dart', '1');
        sources.refresh([path('a_test.dart')]);
        final before = hash();
        write('lib/other.dart', '2');
        sources.refresh([path('lib/other.dart')]);
        expect(hash(), before);
        write('lib/used.dart', 'var used = 2;');
        sources.refresh([path('lib/used.dart')]);
        expect(hash(), isNot(before));
        write('lib/used.dart', 'var used = 1;');
        sources.refresh([path('lib/used.dart')]);
        expect(hash(), before);
      });
    }

    test('covers a file that is missing first', () {
      write('a_test.dart', "import 'later.dart';");
      sources.refresh([path('a_test.dart')]);
      final before = hash();
      write('later.dart', '');
      expect(sources.changed(), {path('later.dart')});
      sources.refresh([path('later.dart')]);
      expect(hash(), isNot(before));
    });

    test('leaves out packages that never change', () {
      write('a_test.dart', "import 'pinned/it.dart';");
      write('pinned/it.dart', '1');
      sources.refresh([path('a_test.dart')]);
      final before = hash();
      write('pinned/it.dart', '2');
      sources.refresh([path('pinned/it.dart')]);
      expect(hash(), before);
    });
  });
}

/// Windows tells whole seconds only, and a test that reads a file runs again
/// when that changed after the start.
Future<void> _pause() => Future<void>.delayed(Duration(milliseconds: Platform.isWindows ? 2000 : 0));

/// With one worker, as two can overwrite each other's lines in runs.log.
Future<RunOutcome> _run(Fixture fixture, List<String> args) => fixture.run(['--workers=1', ...args]);

Future<Fixture> _fixture() async {
  final fixture = await Fixture.dart('hottest_skip_unchanged_');
  addTearDown(fixture.dispose);
  fixture
    ..write('lib/runs.dart', Fixture.runsLibrary)
    ..write('lib/number.dart', 'const number = 1;\n')
    ..write('lib/uses.dart', "export 'number.dart';\n")
    ..write('data.txt', 'a')
    ..write('test/imports_test.dart', r'''
import 'package:fixture/runs.dart';
import 'package:fixture/uses.dart';
import 'package:test/test.dart';

void main() => test('imports', () {
  recordRun('imports $number');
  expect(number, 1);
});
''')
    ..write('test/reads_test.dart', r'''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('reads', () => recordRun('reads ${File('data.txt').readAsStringSync()}'));
''')
    ..write('test/alone_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  test('alone', () => recordRun('alone'));
  test('alone two', () => recordRun('alone two'));
}
''');
  await _pause();
  return fixture;
}
