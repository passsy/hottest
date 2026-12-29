@Timeout.factor(4)
library;

import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/project/sdk.dart';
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

    // Another shell can have a different PATH for the same SDK.
    final nothing = await fixture.run(
      ['--workers=1', '--skip-unchanged'],
      extraEnvironment: {
        'PATH': '${fixture.temp.path}${Platform.isWindows ? ';' : ':'}${Platform.environment['PATH']}',
      },
    );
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
    fixture.write('test/skipped_test.dart', '''
import 'package:test/test.dart';

void main() => test('alone two skipped', () => fail('skipped'), skip: true);
''');
    final one = await _run(fixture, ['--skip-unchanged', '--name=alone two']);
    expect(one.exitCode, 0, reason: one.combined);
    expect(one.stdout, contains('=> 1 passed, 1 skipped'));
    expect(fixture.runCounts().keys, ['alone two']);
    final same = await _run(fixture, ['--skip-unchanged', '--name=alone two']);
    // Those without a selected test have no result, only a run of theirs gives one.
    expect(same.stdout, contains('running 2 test files: 2 without a result\n'), reason: same.combined);
    expect(same.stdout, contains('=> 1 passed, 1 skipped'));
    expect(fixture.runCounts(), isEmpty);

    // Its other test has no result yet.
    final file = await _run(fixture, ['--skip-unchanged', 'test/alone_test.dart']);
    expect(file.exitCode, 0, reason: file.combined);
    expect(fixture.runCounts(), {'alone': 1, 'alone two': 1});

    final isolated = await _run(fixture, ['--skip-unchanged', '--isolation=test', 'test/alone_test.dart']);
    expect(isolated.exitCode, 0, reason: isolated.combined);
    expect(fixture.runCounts(), {'alone': 1, 'alone two': 1});
  });

  test('a test that passes alone does not clear its failure after another one', () async {
    final fixture = await _fixture();
    fixture.write('test/it_test.dart', '''
import 'package:test/test.dart';

bool isFirst = true;
void main() {
  test('one', () => isFirst = false);
  test('two', () => expect(isFirst, isTrue));
}
''');
    final both = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
    expect(both.exitCode, 1, reason: both.combined);
    final alone = await _run(fixture, ['--skip-unchanged', '--name=two', 'test/it_test.dart']);
    expect(alone.exitCode, 0, reason: alone.combined);
    final again = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
    expect(again.exitCode, 1, reason: again.combined);
    expect(again.stdout, contains('running 1 test file: 1 failed before\n'));
  });

  test('stops when a test file no longer compiles, but not for one that never did', () async {
    final fixture = await _fixture();
    fixture.write('test/never_test.dart', 'void main() => missing();');
    final first = await _run(fixture, ['--skip-unchanged']);
    expect(first.exitCode, 1, reason: first.combined);
    expect(first.stdout, contains('=> all 4 tests pass, 1 test file does not load'));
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

  group('runs a test file again', () {
    /// Runs [test], which passes, then changes something and expects it to fail.
    Future<void> expectNoticed(Fixture fixture, String test, void Function() change) async {
      fixture.write('test/it_test.dart', test);
      await _pause();
      final first = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(first.exitCode, 0, reason: first.combined);
      final same = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(same.stdout, contains('nothing to run'), reason: same.combined);
      change();
      await _pause();
      final changed = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(changed.exitCode, 1, reason: changed.combined);
    }

    test('for the content of a file that it listed, also behind a symlink', () async {
      final fixture = await _fixture();
      fixture
        ..write('data/a.txt', '1')
        ..write('elsewhere/b.txt', '1');
      Link('${fixture.root}/data/link').createSync('${fixture.root}/elsewhere');
      const test = '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('it', () {
  final files = Directory('data').listSync(recursive: true).whereType<File>();
  expect(files.map((it) => it.readAsStringSync()), ['1', '1']);
});
''';
      await expectNoticed(fixture, test, () => fixture.write('data/a.txt', '2'));
      // As it was when it passed, apart from the new file.
      fixture
        ..write('data/a.txt', '1')
        ..write('elsewhere/c.txt', '1');
      await _pause();
      final added = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(added.exitCode, 1, reason: added.combined);
    }, skip: Platform.isWindows ? 'Symlinks need extra rights there.' : null);

    test('with a new compile for a source that changed while the last one compiled', () async {
      final fixture = await _fixture();
      final number = File('${fixture.root}/lib/number.dart');
      // Both writes have the same time and size, like two within one tick.
      final time = DateTime.now().add(const Duration(hours: 1));
      number.setLastModifiedSync(time);
      final first = await _run(fixture, ['--skip-unchanged', 'test/imports_test.dart']);
      expect(first.exitCode, 0, reason: first.combined);
      number
        ..writeAsStringSync('const number = 2;\n')
        ..setLastModifiedSync(time);
      final next = await _run(fixture, ['--skip-unchanged', 'test/imports_test.dart']);
      expect(next.exitCode, 1, reason: next.combined);
    });

    test('that passed in a shuffled order', () async {
      final fixture = await _fixture();
      const seed = '--test-randomize-ordering-seed=1';
      await _run(fixture, [seed]);
      final watch = await fixture.watch(['--workers=1', seed]);
      await watch.nextSummary(passed: 4);
      expect(await watch.quit(), 0, reason: watch.log);
      expect(File('${fixture.root}/build/hottest/results.json').existsSync(), isFalse);
    });

    test('for a file that another one read first for both', () async {
      final fixture = await _fixture();
      fixture
        ..write('cases.txt', 'one')
        ..write('lib/cases.dart', "import 'dart:io';\nfinal cases = File('cases.txt').readAsLinesSync();\n");
      for (final name in ['a', 'b']) {
        fixture.write('test/${name}_test.dart', '''
import 'package:fixture/cases.dart';
import 'package:test/test.dart';

void main() {
  for (final it in cases) {
    test('$name \$it', () {});
  }
}
''');
      }
      await _pause();
      const files = ['test/a_test.dart', 'test/b_test.dart'];
      await _run(fixture, ['--skip-unchanged', ...files]);
      final same = await _run(fixture, ['--skip-unchanged', ...files]);
      expect(same.stdout, contains('nothing to run'), reason: same.combined);
      fixture.write('cases.txt', 'two');
      final changed = await _run(fixture, ['--skip-unchanged', ...files]);
      expect(changed.tests.keys, {'a two', 'b two'}, reason: changed.combined);
    });

    test('for a symlinked dart_test.yaml', () async {
      final fixture = await _fixture();
      fixture.write('shared/config.yaml', 'timeout: 30s\n');
      Link('${fixture.root}/dart_test.yaml').createSync('shared/config.yaml');
      await expectNoticed(fixture, '''
import 'package:test/test.dart';

void main() => test('it', () => Future<void>.delayed(const Duration(seconds: 1)));
''', () => fixture.write('shared/config.yaml', 'timeout: 100ms\n'));
    }, skip: Platform.isWindows ? 'Symlinks need extra rights there.' : null);

    test('for a dependency that moved', () async {
      final fixture = await _fixture();
      fixture
        ..write('../hosted/pub.dev/mid-1.0.0/lib/mid.dart', "export 'package:dep/dep.dart';")
        ..write('a/lib/dep.dart', 'const it = 1;')
        ..write('b/lib/dep.dart', 'const it = 1;');
      final config = File('${fixture.root}/.dart_tool/package_config.json');
      final before = jsonDecode(config.readAsStringSync()) as Map<String, dynamic>;
      void use(String directory) {
        config.writeAsStringSync(
          jsonEncode({
            ...before,
            'packages': [
              ...before['packages'] as List,
              {'name': 'dep', 'rootUri': '../$directory', 'packageUri': 'lib/', 'languageVersion': '3.5'},
              {
                'name': 'mid',
                'rootUri': '../../hosted/pub.dev/mid-1.0.0',
                'packageUri': 'lib/',
                'languageVersion': '3.5',
              },
            ],
          }),
        );
      }

      const test = '''
import 'package:dep/dep.dart';
import 'package:test/test.dart';

void main() => test('direct', () => expect(it, 1));
''';
      // Not written again, its imports are only read again when it changes.
      use('a');
      fixture
        ..write('test/it_test.dart', test)
        // Depends on it through a package that never changes.
        ..write('test/mid_test.dart', test.replaceAll('direct', 'through mid').replaceAll('dep', 'mid'));
      await _pause();
      await _run(fixture, ['--skip-unchanged', 'test/it_test.dart', 'test/mid_test.dart']);
      use('b');
      final moved = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart', 'test/mid_test.dart']);
      expect(moved.exitCode, 0, reason: moved.combined);
      fixture.write('b/lib/dep.dart', 'const it = 2;');
      final changed = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart', 'test/mid_test.dart']);
      expect(changed.tests, {'direct': failed, 'through mid': failed}, reason: changed.combined);
    });

    test('for a library that a build hook built again', () async {
      final fixture = await _fixture();
      fixture
        ..write('pubspec.yaml', '''
name: fixture
environment:
  sdk: ^3.12.0
dependencies:
  code_assets: any
  hooks: ^2.0.0
dev_dependencies:
  test: any
''')
        // No real library, as no test loads it.
        ..write('hook/build.dart', '''
import 'dart:io';
import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

Future<void> main(List<String> args) => build(args, (input, output) async {
  final source = input.packageRoot.resolve('src/it.c');
  final library = input.outputDirectory.resolve('it.lib');
  File.fromUri(source).copySync(library.toFilePath());
  output.dependencies.add(source);
  output.assets.code.add(
    CodeAsset(package: 'fixture', name: 'it.dart', linkMode: DynamicLoadingBundled(), file: library),
  );
});
''')
        ..write('src/it.c', '1');
      final get = await Process.run(Platform.resolvedExecutable, [
        'pub',
        'get',
        '--offline',
      ], workingDirectory: fixture.root);
      expect(get.exitCode, 0, reason: '${get.stderr}');
      await _pause();
      await _run(fixture, ['--skip-unchanged']);
      final same = await _run(fixture, ['--skip-unchanged']);
      expect(same.stdout, contains('nothing to run'), reason: same.combined);
      fixture
        ..runCounts()
        ..write('src/it.c', '2');
      final next = await _run(fixture, ['--skip-unchanged']);
      expect(next.exitCode, 0, reason: next.combined);
      expect(fixture.runCounts(), hasLength(4));
    });

    test('that deleted the directory of a file it read', () async {
      final fixture = await _fixture();
      fixture
        ..write('gone/deep/data.txt', '1')
        ..write('test/it_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('it', () {
  expect(File('gone/deep/data.txt').existsSync(), isTrue);
  Directory('gone').deleteSync(recursive: true);
});
''');
      await _pause();
      final first = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(first.exitCode, 0, reason: first.combined);
      final next = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(next.exitCode, 1, reason: next.combined);
    });

    test('that read a file after another one deleted the working directory', () async {
      final fixture = await _fixture();
      fixture
        ..write('data.txt', 'ok')
        ..write('test/it_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

final root = Directory.current.path;

void main() {
  test('deletes', () {
    Directory('\$root/gone').createSync();
    Directory.current = '\$root/gone';
    Directory('\$root/gone').deleteSync();
  });
  test('reads', () => expect(File('\$root/data.txt').readAsStringSync(), 'ok'));
}
''');
      await _pause();
      final first = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(first.exitCode, 0, reason: first.combined);
      fixture.write('data.txt', 'bad');
      final next = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(next.exitCode, 1, reason: next.combined);
    }, testOn: '!windows');
  });

  test('knows the assets that the first run bundled', () async {
    final fixture = await Fixture.flutter('hottest_skip_assets_');
    addTearDown(fixture.dispose);
    fixture
      ..write('../kit/pubspec.yaml', '''
name: kit
environment:
  sdk: ^3.3.0
flutter:
  assets:
    - images/data.txt
''')
      ..write('../kit/images/data.txt', 'kit')
      ..write('assets/data.txt', '1')
      ..write('test/asset_test.dart', '''
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() => testWidgets('asset', (tester) async {
  expect(await tester.runAsync(() => rootBundle.loadString('assets/data.txt')), '1');
  expect(await tester.runAsync(() => rootBundle.loadString('packages/kit/images/data.txt')), 'kit');
});
''');
    File('${fixture.root}/pubspec.yaml').writeAsStringSync('''
  kit:
    path: ../kit
flutter:
  assets:
    - assets/data.txt
''', mode: FileMode.append);
    final get = await Process.run(
      flutterExecutable!,
      ['pub', 'get', '--offline'],
      workingDirectory: fixture.root,
      runInShell: Platform.isWindows,
    );
    expect(get.exitCode, 0, reason: '${get.stdout}\n${get.stderr}');
    await _pause();
    final first = await _run(fixture, ['--skip-unchanged']);
    expect(first.exitCode, 0, reason: first.combined);
    // The bundling counts once, in the steps and in the times at the end.
    expect('bundling assets: '.allMatches(first.stdout), hasLength(1), reason: first.combined);
    expect(RegExp('^  .*assets', multiLine: true).allMatches(first.stdout), hasLength(1), reason: first.combined);
    final same = await _run(fixture, ['--skip-unchanged']);
    expect(same.stdout, contains('nothing to run'), reason: same.combined);
    fixture.write('../kit/images/data.txt', 'edited');
    // Flutter alone would reuse the bundle for a replacement with an older timestamp.
    File('${fixture.root}/../kit/images/data.txt').setLastModifiedSync(DateTime(2010));
    final changed = await _run(fixture, ['--skip-unchanged']);
    expect(changed.tests, {'asset': failed}, reason: changed.combined);
    expect(changed.stdout, contains('edited'), reason: changed.combined);
  }, skip: skipWithoutFlutter);

  test('keeps the results of two that save at the same time', () async {
    final fixture = await _fixture();
    final files = ['test/alone_test.dart', 'test/reads_test.dart', 'test/imports_test.dart'];
    await _run(fixture, ['--skip-unchanged', files.first]);
    final lock = File('${fixture.root}/build/hottest/results.json.lock').openSync(mode: FileMode.append)
      ..lockSync(FileLock.blockingExclusive);
    addTearDown(lock.closeSync);
    final waiting = await fixture.start(['--workers=1', '--skip-unchanged', files[1]]);
    final log = File('${fixture.root}/build/runs.log');
    final waited = Stopwatch()..start();
    while (!log.readAsStringSync().contains('reads a')) {
      expect(waited.elapsed, lessThan(const Duration(seconds: 60)), reason: waiting.log);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await Future<void>.delayed(const Duration(seconds: 1));
    final results = File('${fixture.root}/build/hottest/results.json');
    expect(results.readAsStringSync(), isNot(contains('reads_test.dart')), reason: waiting.log);
    lock.unlockSync();
    await waiting.next('passed');
    final next = await _run(fixture, ['--skip-unchanged', ...files.take(2)]);
    expect(next.stdout, contains('nothing to run'), reason: next.combined);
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

  test('forgets files that failed to declare or tear down when Ctrl+C is pressed twice', () async {
    final fixture = await _fixture();
    fixture.write('test/declares_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  if (File('data.txt').readAsStringSync() != 'a') {
    throw StateError('cannot declare');
  }
  test('declares', () {});
}
''');
    final before = await _run(fixture, ['--skip-unchanged', 'test/declares_test.dart']);
    expect(before.exitCode, 0, reason: before.combined);
    fixture
      ..write('data.txt', 'b')
      ..write('test/a_test.dart', '''
import 'package:test/test.dart';

void main() {
  tearDownAll(() => fail('tearDownAll'));
  test('a', () {});
}
''')
      ..write('test/z_slow_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('slow', () async {
  recordRun('slow');
  await Future<void>.delayed(const Duration(seconds: 60));
});
''');
    final session = await fixture.start(['--workers=1', '--skip-unchanged']);
    final log = File('${fixture.root}/build/runs.log');
    final waited = Stopwatch()..start();
    while (!log.existsSync() || !log.readAsStringSync().contains('slow')) {
      expect(waited.elapsed, lessThan(const Duration(seconds: 60)), reason: session.log);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    session.signal(ProcessSignal.sigint).ignore();
    expect(await session.signal(ProcessSignal.sigint), 130, reason: session.log);
    expect(session.log, contains('cannot declare'));
    // Even with the original input, the earlier pass no longer counts.
    fixture.write('data.txt', 'a');
    final next = await _run(fixture, ['--skip-unchanged', 'test/a_test.dart', 'test/declares_test.dart']);
    expect(next.exitCode, 1, reason: next.combined);
    expect(next.stdout, contains('running 2 test files: 2 without a result'), reason: next.combined);
  }, skip: Platform.isWindows ? 'Dart can send no Ctrl+C there.' : null);

  test('--watch starts with what is left, and saves its results', () async {
    final fixture = await _fixture();
    final before = await _run(fixture, ['--skip-unchanged', 'test/alone_test.dart', 'test/reads_test.dart']);
    expect(before.exitCode, 0, reason: before.combined);
    fixture
      ..runCounts()
      ..write('lib/sub/draft.dart', '1');

    final watch = await fixture.watch(['--workers=1', '--skip-unchanged']);
    expect(await watch.nextSummary(passed: 1), contains('=> all 4 tests pass'), reason: watch.log);
    await watch.next('Watching ');
    expect(watch.log, contains('skipped 2 unchanged test files with 3 passed tests'));
    expect(fixture.runCounts().keys, ['imports 1']);

    // Known from the earlier run, no test of this session read it.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    fixture
      ..write('lib/sub/draft.dart', '10')
      ..write('data.txt', 'b');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts().keys, ['reads b'], reason: watch.log);
    // No test imports the draft, the results below are saved all the same.
    Directory('${fixture.root}/lib/sub').renameSync('${fixture.root}/lib/sub2');
    fixture.write('lib/number.dart', 'const number = 2;\n');
    await watch.nextSummary(passed: 0, failed: 1);
    fixture.runCounts();

    // Next to the session, and without its failure.
    final next = await _run(fixture, ['--skip-unchanged', 'test/imports_test.dart', 'test/alone_test.dart']);
    expect(next.exitCode, 1, reason: next.combined);
    expect(fixture.runCounts().keys, ['imports 2']);
    // Not as before, which has a result already.
    fixture.write('lib/number.dart', 'const number = 1; // fixed\n');
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
    fixture
      ..runCounts()
      ..write('test/never_test.dart', 'void main() => missing();');

    final after = await fixture.watch(['--workers=1', '--skip-unchanged']);
    // On Windows, data.txt can have changed after its test started, see _pause.
    await after.next(Platform.isWindows ? 'done: ' : 'done: nothing to run');
    expect(fixture.runCounts().keys, isNot(contains('imports 1')), reason: after.log);
    if (!Platform.isWindows) {
      expect(after.log, isNot(contains('running 1 test file')));
      expect(after.log, contains('skipped 3 unchanged test files'));
    }
    await after.next('Watching ');
    fixture.write('lib/number.dart', 'const number = 3;\n');
    await after.next('new failures: 1 in test/imports_test.dart');
    await after.nextSummary(passed: 0, failed: 1);
    expect(await after.quit(), 0, reason: after.log);
  });

  test('--watch skips and saves nothing after a change during its start', () async {
    final fixture = await _fixture();
    // The tests are declared after the compile and before the watches.
    fixture.write('test/saves_test.dart', '''
import 'dart:io';

void main() {
  final edit = File('build/edit');
  if (edit.existsSync()) {
    edit.renameSync('lib/number.dart');
  }
}
''');
    await _run(fixture, ['--skip-unchanged']);
    final results = File('${fixture.root}/build/hottest/results.json');
    final before = results.readAsStringSync();
    fixture
      ..runCounts()
      ..write('build/edit', 'const number = 1; // new\n');
    final watch = await fixture.watch(['--workers=1', '--skip-unchanged']);
    await watch.next('Something changed during the start');
    // macOS also reports the change, a moment later.
    await watch.nextSummary(passed: 4, states: ['done', 'outdated']);
    // Also not once the change is reloaded.
    fixture.write('lib/number.dart', 'const number = 2;\n');
    await watch.nextSummary(passed: 0, failed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
    expect(results.readAsStringSync(), before);
  });

  test('saves nothing when a test file or the entry changes during the compile', () async {
    final fixture = await _fixture();
    final sdk = _sdkThatEdits(fixture);
    const skipped = "@Skip('later')\nlibrary;\n";
    const test = "import 'package:test/test.dart';\nvoid main() => test('it', () => fail('it'));\n";
    fixture
      ..write('test/it_test.dart', '$skipped$test')
      ..write('build/edits/test/it_test.dart', test);
    final watch = await fixture.watch(['--workers=1', '--skip-unchanged', '--dart-sdk=$sdk', 'test/it_test.dart']);
    await watch.closeInput();
    await watch.next('Something changed during the start');
    await watch.next('1 skipped');
    expect(await watch.signal(ProcessSignal.sigterm), 143, reason: watch.log);
    final results = File('${fixture.root}/build/hottest/results.json');
    expect(results.existsSync(), isFalse, reason: watch.log);

    // As another hottest writes it.
    fixture.write('build/edits/build/hottest/entry.dart', '// other');
    final run = await _run(fixture, ['--skip-unchanged', '--dart-sdk=$sdk', 'test/alone_test.dart']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(File('${fixture.root}/build/hottest/entry.dart').readAsStringSync(), '// other');
    expect(results.existsSync(), isFalse, reason: run.combined);
  }, testOn: '!windows');

  test('--watch runs a test without its @Skip once that is removed', () async {
    final fixture = await _fixture();
    String source(String annotation) {
      return '''
$annotation
library;

import 'package:test/test.dart';

void main() => test('it', () => expect(1, 2));
''';
    }

    fixture.write('test/it_test.dart', source("@Skip('later')"));
    final watch = await fixture.watch(['--workers=1', 'test/it_test.dart']);
    await watch.next('done: ');
    await watch.next('Watching ');
    fixture.write('test/it_test.dart', source('missing'));
    await watch.next('compile failed');
    fixture.write('test/it_test.dart', source(''));
    await watch.next('it_test.dart changed its annotations, restarting.');
    await watch.nextSummary(passed: 0, failed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
    final next = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
    expect(next.exitCode, 1, reason: next.combined);
    expect(next.stdout, contains('running 1 test file: 1 failed before\n'));
  });

  test('--watch saves no result for a test file that it never compiled', () async {
    final fixture = await Fixture.dart('hottest_skip_unchanged_');
    addTearDown(fixture.dispose);
    // Also what WatchSession.settle runs, as another test file would restart
    // the session.
    String testThat(String outcome) =>
        '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('it', () {
  File('quiet.txt').existsSync();
  recordRun('none');
  $outcome;
});
''';
    fixture
      ..write('lib/runs.dart', Fixture.runsLibrary)
      ..write('test/it_test.dart', testThat('expect(1, 1)'))
      // Next to the project, moving it is one event without its file.
      ..write('../other/it_test.dart', testThat('expect(1, 2)'));
    await _pause();
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    Directory('${fixture.root}/test').deleteSync(recursive: true);
    await watch.settle();
    Directory('${fixture.root}/../other').renameSync('${fixture.root}/test');
    await watch.settle();
    // With the program of before.
    watch.send('');
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
    final next = await _run(fixture, ['--skip-unchanged']);
    expect(next.tests, {'it': failed}, reason: next.combined);
  });

  test('a plain run can send Directory.current and Directory to Isolate.run', () async {
    final Fixture fixture = await _fixture();
    fixture.write('test/isolate_dir_test.dart', '''
import 'dart:io';
import 'dart:isolate';
import 'package:test/test.dart';

final class _Holder {
  _Holder(this.directory);
  final Directory directory;
}

void main() {
  test('sends directories across isolates', () async {
    final Directory current = Directory.current;
    final Directory sub = Directory('sub_for_isolate');
    final _Holder holder = _Holder(current);
    expect(await Isolate.run(() => current.existsSync()), isTrue);
    final bool ok = await Isolate.run(() async {
      final Directory created = await sub.create();
      final Directory renamed = await created.rename('sub_moved');
      final List<FileSystemEntity> entries = current.listSync();
      final List<FileSystemEntity> streamed = await current.list().toList();
      final bool hasParent = current.parent.path.isNotEmpty;
      final bool hasAbsolute = current.absolute.path.isNotEmpty;
      final bool holderExists = holder.directory.existsSync();
      renamed.deleteSync();
      return entries.isNotEmpty && streamed.isNotEmpty && hasParent && hasAbsolute && holderExists;
    });
    expect(ok, isTrue);
  });
}
''');
    // Drop CI so the plain run installs ReadRecorder just like a local run.
    final RunOutcome run = await fixture.run(['--workers=1', 'test/isolate_dir_test.dart'], withoutCI: true);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests, {'sends directories across isolates': passed});
  });

  test('a source that changed or is gone since the compile started is not compiled', () {
    final directory = Directory.systemTemp.createTempSync('hottest_compiled_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final source = File('${directory.path}/a.dart')..createSync();
    final sources = File('${directory.path}/sources')..writeAsStringSync(source.path);
    final written = source.lastModifiedSync();
    expect(changedWhileCompiling(sources, written.add(const Duration(minutes: 1))), isFalse);
    expect(changedWhileCompiling(sources, written), isTrue);
    source.deleteSync();
    expect(changedWhileCompiling(sources, written.add(const Duration(minutes: 1))), isTrue);
  });
}

/// A Dart SDK whose compiler moves the files in `build/edits` over those of the
/// project before it says that it is done.
String _sdkThatEdits(Fixture fixture) {
  final real = dartSdkOfHottest();
  final sdk = '${fixture.temp.path}/sdk';
  Directory('$sdk/bin').createSync(recursive: true);
  for (final entry in ['version', 'lib', 'bin/dart', 'bin/snapshots']) {
    Link('$sdk/$entry').createSync('$real/$entry');
  }
  final compiler = File('$sdk/bin/dartaotruntime')
    ..writeAsStringSync('''
#!/bin/sh
"$real/bin/dartaotruntime" "\$@" | while IFS= read -r line; do
  case "\$line" in *".dill 0"*)
    [ -d build/edits ] && cp -R build/edits/. . && rm -r build/edits ;;
  esac
  printf '%s\\n' "\$line"
done
''');
  Process.runSync('chmod', ['+x', compiler.path]);
  return sdk;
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
