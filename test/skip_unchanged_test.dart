@Timeout.factor(4)
library;

import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/fingerprint.dart';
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

  group('runs a test file again', () {
    /// Runs [test], which passes, then changes something and expects it to fail.
    Future<void> expectNoticed(
      Fixture fixture,
      String test,
      void Function() change, {
      List<String> firstArgs = const [],
    }) async {
      fixture.write('test/it_test.dart', test);
      await _pause();
      final first = await _run(fixture, ['--skip-unchanged', ...firstArgs, 'test/it_test.dart']);
      expect(first.exitCode, 0, reason: first.combined);
      final same = await _run(fixture, ['--skip-unchanged', ...firstArgs, 'test/it_test.dart']);
      expect(same.stdout, contains('nothing to run'), reason: same.combined);
      change();
      await _pause();
      final changed = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(changed.exitCode, 1, reason: changed.combined);
    }

    test('for a source in a directory named hosted', () async {
      final fixture = await _fixture();
      fixture.write('lib/hosted/pub.dev/it.dart', 'const it = 1;');
      await expectNoticed(fixture, '''
import 'package:fixture/hosted/pub.dev/it.dart';
import 'package:test/test.dart';

void main() => test('it', () => expect(it, 1));
''', () => fixture.write('lib/hosted/pub.dev/it.dart', 'const it = 2;'));
    });

    test('for a source in lib/build that a started program needs', () async {
      final fixture = await _fixture();
      fixture
        ..write('bin/tool.dart', "import '../lib/build/it.dart';\nvoid main() => print(it);")
        ..write('lib/build/it.dart', 'const it = 1;')
        // Like the one of package:test_process.
        ..write('lib/process.dart', '''
import 'dart:io';

class TestProcess {
  static Future<String> start(String executable, List<String> args) async =>
      (await Process.run(Platform.resolvedExecutable, args)).stdout as String;
}
''');
      await expectNoticed(fixture, '''
import 'package:fixture/process.dart';
import 'package:test/test.dart';

void main() => test('it', () async => expect(await TestProcess.start('dart', ['bin/tool.dart']), contains('1')));
''', () => fixture.write('lib/build/it.dart', 'const it = 2;'));
    });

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
      fixture.write('data/a.txt', '1');
      await expectNoticed(fixture, test, () => fixture.write('elsewhere/c.txt', '1'));
    }, skip: Platform.isWindows ? 'Symlinks need extra rights there.' : null);

    test('for a listed symlink that leads to another directory', () async {
      final fixture = await _fixture();
      fixture
        ..write('data/a/it.txt', '1')
        ..write('data/b/it.txt', '2');
      final link = Link('${fixture.root}/data/link')..createSync('a');
      await expectNoticed(fixture, '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('it', () {
  final files = Directory('data').listSync(recursive: true).whereType<File>();
  final linked = files.singleWhere((it) => it.path.contains('link'));
  expect(linked.readAsStringSync(), '1');
});
''', () => link.updateSync('b'));
    }, skip: Platform.isWindows ? 'Symlinks need extra rights there.' : null);

    test('that listed a directory with a symlink out of the project', () async {
      final fixture = await _fixture();
      final outside = Directory('${fixture.temp.path}/outside')..createSync();
      Directory('${fixture.root}/data').createSync();
      Link('${fixture.root}/data/link').createSync(outside.path);
      fixture.write('test/it_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('lists', () {
  recordRun('lists');
  Directory('data').listSync(recursive: true);
});
''');
      for (int i = 0; i < 2; i++) {
        final run = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
        expect(run.exitCode, 0, reason: run.combined);
        expect(fixture.runCounts().keys, ['lists']);
      }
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

    test('for another order of the tests', () async {
      await expectNoticed(
        await _fixture(),
        '''
import 'package:test/test.dart';

bool isFirst = true;
void main() {
  for (int i = 0; i < 6; i++) {
    test('\$i', () {
      if (isFirst) {
        expect(i, isNot(0));
      }
      isFirst = false;
    });
  }
}
''',
        () {},
        firstArgs: ['--test-randomize-ordering-seed=1'],
      );
    });

    test('for a symlinked dart_test.yaml', () async {
      final fixture = await _fixture();
      fixture.write('shared/config.yaml', 'timeout: 30s\n');
      Link('${fixture.root}/dart_test.yaml').createSync('shared/config.yaml');
      await expectNoticed(fixture, '''
import 'package:test/test.dart';

void main() => test('it', () => Future<void>.delayed(const Duration(seconds: 3)));
''', () => fixture.write('shared/config.yaml', 'timeout: 1s\n'));
    }, skip: Platform.isWindows ? 'Symlinks need extra rights there.' : null);

    test('for a dependency that moved', () async {
      final fixture = await _fixture();
      fixture
        ..write('a/lib/dep.dart', 'const it = 1;')
        ..write('b/lib/dep.dart', 'const it = 1;');
      final config = File('${fixture.root}/.dart_tool/package_config.json');
      final before = jsonDecode(config.readAsStringSync()) as Map<String, dynamic>;
      void use(String directory) => config.writeAsStringSync(
        jsonEncode({
          ...before,
          'packages': [
            ...before['packages'] as List,
            {'name': 'dep', 'rootUri': '../$directory', 'packageUri': 'lib/', 'languageVersion': '3.5'},
          ],
        }),
      );
      const test = '''
import 'package:dep/dep.dart';
import 'package:test/test.dart';

void main() => test('it', () => expect(it, 1));
''';
      // Not written again, its imports are only read again when it changes.
      use('a');
      fixture.write('test/it_test.dart', test);
      await _pause();
      await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      use('b');
      final moved = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(moved.exitCode, 0, reason: moved.combined);
      fixture.write('b/lib/dep.dart', 'const it = 2;');
      final changed = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
      expect(changed.exitCode, 1, reason: changed.combined);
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

    test('with two tests of the same name', () async {
      final fixture = await _fixture();
      fixture.write('test/it_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('same', () => fail('it'));
  test('same', () {});
}
''');
      for (int i = 0; i < 2; i++) {
        final run = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
        expect(run.exitCode, 1, reason: run.combined);
      }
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

    for (final (name, file, body) in [
      // From outside the project, where no read counts.
      ('moved another file over one it read', 'a.txt', "File('../moved.txt').renameSync('a.txt');"),
      ('made a symlink it read lead elsewhere', 'link', "Link('link').updateSync('b.txt');"),
    ]) {
      test('that $name', () async {
        final fixture = await _fixture();
        fixture
          ..write('a.txt', '1')
          ..write('b.txt', '2')
          ..write('../moved.txt', '2');
        Link('${fixture.root}/link').createSync('a.txt');
        fixture.write('test/it_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('it', () {
  expect(File('$file').readAsStringSync(), '1');
  $body
});
''');
        await _pause();
        final first = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
        expect(first.exitCode, 0, reason: first.combined);
        final next = await _run(fixture, ['--skip-unchanged', 'test/it_test.dart']);
        expect(next.exitCode, 1, reason: next.combined);
      }, testOn: '!windows');
    }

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

    test('that starts a program when a directory of the project is unreadable', () async {
      final fixture = await _fixture();
      final data = Directory('${fixture.root}/data')..createSync();
      addTearDown(() => Process.runSync('chmod', ['755', data.path]));
      fixture
        ..write('bin/tool.dart', 'void main() {}')
        ..write('test/it_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('starts', () async {
  recordRun('starts');
  await Process.run(Platform.resolvedExecutable, ['bin/tool.dart']);
});
''');
      Process.runSync('chmod', ['000', data.path]);
      await _run(fixture, ['--skip-unchanged']);
      fixture.runCounts();
      final next = await _run(fixture, ['--skip-unchanged']);
      expect(next.exitCode, 0, reason: next.combined);
      expect(fixture.runCounts().keys, ['starts']);
    }, skip: Platform.isWindows ? 'It has no chmod.' : null);
  });

  test('knows the assets that the first run bundled', () async {
    final fixture = await Fixture.flutter('hottest_skip_assets_');
    addTearDown(fixture.dispose);
    final pubspec = File('${fixture.root}/pubspec.yaml');
    pubspec.writeAsStringSync('flutter:\n  assets:\n    - assets/data.txt\n', mode: FileMode.append);
    final get = await Process.run(
      flutterExecutable!,
      ['pub', 'get', '--offline'],
      workingDirectory: fixture.root,
      runInShell: Platform.isWindows,
    );
    expect(get.exitCode, 0, reason: '${get.stderr}');
    // Apart from the reports that the fixture writes, their directory counts too.
    fixture
      ..write('assets/data.txt', '1')
      ..write('test/asset_test.dart', '''
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() => testWidgets('asset', (tester) async {
  expect(await tester.runAsync(() => rootBundle.loadString('assets/data.txt')), '1');
});
''');
    await _pause();
    final first = await _run(fixture, ['--skip-unchanged']);
    expect(first.exitCode, 0, reason: first.combined);
    final same = await _run(fixture, ['--skip-unchanged']);
    expect(same.stdout, contains('nothing to run'), reason: same.combined);
    fixture.write('assets/data.txt', '2');
    final changed = await _run(fixture, ['--skip-unchanged']);
    expect(changed.exitCode, 1, reason: changed.combined);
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

  test('forgets a file whose tearDownAll failed when Ctrl+C is pressed twice', () async {
    final fixture = await _fixture();
    fixture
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
    final next = await _run(fixture, ['--skip-unchanged', 'test/a_test.dart']);
    expect(next.exitCode, 1, reason: next.combined);
  }, skip: Platform.isWindows ? 'Dart can send no Ctrl+C there.' : null);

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

  group('the hash of a test file', () {
    late Directory directory;
    late SourceHashes sources;

    String path(String name) => File('${directory.path}/$name').absolute.uri.toFilePath();
    void write(String name, String content) => File(path(name))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
    String? hash() => sources.hashOf([path('a_test.dart')]);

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
      ('one after a semicolon in a comment', "import 'stub.dart' // web; or\n if (dart.library.io) 'lib/used.dart';"),
      ('one next to text that is no path', "import '%FF.dart'; import '//host/it.dart'; import 'lib/used.dart';"),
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

    test('finds imports fast next to many comments', () {
      write('a_test.dart', "import 'used.dart';\n// import\n${'/* a * b */ /' * 20000}");
      final watch = Stopwatch()..start();
      sources.refresh([path('a_test.dart')]);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('covers a file that is missing first', () {
      write('a_test.dart', "import 'later.dart';");
      sources.refresh([path('a_test.dart')]);
      final before = hash();
      write('later.dart', '');
      expect(sources.changed(), {path('later.dart')});
      sources.refresh([path('later.dart')]);
      expect(hash(), isNot(before));
    });

    test('is not of a source that changed before it compiled', () {
      write('a_test.dart', "import 'used.dart';");
      write('used.dart', '1');
      sources.refresh([path('a_test.dart')]);
      write('used.dart', '10');
      sources.settle();
      expect(sources.isSettled, isFalse);
      sources
        ..refresh([path('used.dart')])
        ..settle();
      expect(sources.isSettled, isTrue);
      // While the tests run.
      write('used.dart', '100');
      sources.settle();
      expect(sources.isSettled, isTrue);
    });

    test('does not trust the time of a file that changed right before it was read', () {
      write('a_test.dart', '1');
      final file = File(path('a_test.dart'));
      final time = file.lastModifiedSync();
      sources.refresh([path('a_test.dart')]);
      final before = hash();
      final json = jsonDecode(jsonEncode(sources)) as Map<String, dynamic>;
      write('a_test.dart', '2');
      file.setLastModifiedSync(time);
      final later = SourceHashes(PackageConfig([]), (_) => false)
        ..restore(json)
        ..refresh([path('a_test.dart')]);
      expect(later.hashOf([path('a_test.dart')]), isNot(before));
    });

    test('takes nothing from a damaged file', () {
      expect(
        () => sources.restore({
          'a': ['1:1', '1', false, <String>[]],
          'b': ['1:1', '1', false, <String>[], 1],
        }),
        throwsA(isA<TypeError>()),
      );
      expect(jsonEncode(sources), '{}');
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
