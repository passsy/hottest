// A cold compile of a Flutter test takes longer than the default 30s on CI.
@Timeout.factor(4)
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'src/e2e.dart';

/// End-to-end tests of which test files `hottest --watch` runs after a save.
/// Each test records its run, so they don't trust what hottest prints.
void main() {
  test('runs the test files that need the changed file', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('lib/barrel.dart', "export 'a.dart';\n")
      ..write('lib/b.dart', "part 'b_part.dart';\nint b() => 1;\n")
      ..write('lib/b_part.dart', "part of 'b.dart';\n")
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']))
      ..write('test/barrel_test.dart', _test('barrel', imports: ['package:fixture/barrel.dart']))
      ..write('test/b_test.dart', _test('b', imports: ['package:fixture/b.dart']));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');
    Future<void> expectRuns(Set<String> names) async {
      await watch.nextSummary(passed: names.length);
      expect(fixture.runCounts(), {for (final name in names) name: 1}, reason: watch.log);
    }

    expect(fixture.runCounts().keys, hasLength(3));

    fixture.write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart'], body: '// edited'));
    await expectRuns({'a'});
    expect(watch.log, contains('(1 of 3 test files)'));

    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await expectRuns({'a', 'barrel'});

    // An import between two files that the program had before.
    fixture.write('lib/b.dart', "import 'a.dart';\npart 'b_part.dart';\nint b() => a();\n");
    await expectRuns({'b'});
    fixture.write('lib/a.dart', 'int a() => 3;\n');
    await expectRuns({'a', 'barrel', 'b'});
    fixture.write('lib/b.dart', "part 'b_part.dart';\nint b() => 2;\n");
    await expectRuns({'b'});
    fixture.write('lib/a.dart', 'int a() => 4;\n');
    await expectRuns({'a', 'barrel'});

    // Before Dart 3.14, the VM does not know a part without declarations, and
    // all tests run.
    fixture.write('lib/b_part.dart', "part of 'b.dart';\nint c() => 1;\n");
    await watch.next(RegExp('  done: ✓ [13] passed  in '));
    expect(fixture.runCounts(), containsPair('b', 1), reason: watch.log);
    fixture.write('lib/b_part.dart', "part of 'b.dart';\nint c() => 2;\n");
    await expectRuns({'b'});

    watch.send('');
    await expectRuns({'a', 'barrel', 'b'});
    expect(watch.log, isNot(contains(RegExp('restart', caseSensitive: false))));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('keeps failures in sight that a change does not affect', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('lib/unused.dart', 'int unused() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart', 'package:fixture/unused.dart']))
      ..write('test/b_test.dart', _test('b', body: "fail('b is broken');"));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1, failed: 1);
    await watch.next('Watching ');
    expect(watch.log, isNot(contains('failed before')));

    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.next('1 test failed before and did not run again');
    expect(await watch.nextSummary(passed: 1), endsWith('  => 1 of 2 tests fail'));

    // Only what matches the filter runs.
    watch.send('b runs');
    await watch.nextSummary(passed: 0, failed: 1, filter: 'b runs');
    fixture.write('lib/a.dart', 'int a() => 3;\n');
    await watch.next('The change affects no test that matches the filter "b runs".');

    fixture.write('test/b_test.dart', _test('b'));
    await watch.nextSummary(passed: 1, filter: 'b runs');
    fixture.runCounts();
    fixture.write('test/a_test.dart', _test('a'));
    await watch.next('The change affects no test that matches');
    fixture.write('lib/unused.dart', 'int unused() => 2;\n');
    await watch.next('The change affects no test');
    watch.send('runs');
    await watch.nextSummary(passed: 2, filter: 'runs');
    expect(fixture.runCounts(), {'a': 1, 'b': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('forgets the failure of a tearDownAll that is gone', () async {
    final fixture = await _fixture();
    fixture
      ..write('test/leaf_test.dart', _test('leaf'))
      ..write('test/old_test.dart', '''
import 'package:test/test.dart';

void main() {
  tearDownAll(() => fail('broken'));
  test('old', () {});
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2, failed: 1);
    await watch.next('Watching ');

    fixture.write('test/old_test.dart', 'void main() {}\n');
    await watch.next('The change affects no test.');
    fixture.runCounts();
    fixture.write('test/leaf_test.dart', _test('leaf', body: '// edited'));
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'leaf': 1}, reason: watch.log);
    expect(watch.log, isNot(contains('failed before')));

    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('restarts for a changed initializer once it compiles', () async {
    final fixture = await _fixture();
    const drive = 'int drive() => 1;\n';
    fixture
      ..write('lib/drive.dart', drive)
      ..write('test/drive_test.dart', _test('drive', imports: ['package:fixture/drive.dart']));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');

    fixture.write('lib/drive.dart', '${drive}final a = 1;\nvoid broken() => missing();\n');
    await watch.next('compile failed');
    fixture.write('lib/drive.dart', '${drive}final a = 1;\n');
    await watch.nextSummary(passed: 1);
    fixture.write('lib/drive.dart', '${drive}final a = 2;\nvoid broken() => missing();\n');
    await watch.next('compile failed');
    fixture.write('lib/drive.dart', '${drive}final a = 2;\n');
    await watch.next('changed its initializer, restarting workers.');
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('compiles a change again that another file fixes', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('lib/b.dart', 'int b() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart'], body: 'expect(a(), 1);'))
      // Two libraries of one file.
      ..write('test/b_test.dart', _test('b', imports: ['package:fixture/b.dart'], body: 'expect(b(), 1);'))
      ..write('test/path_test.dart', _test('path', imports: ['../lib/b.dart'], body: 'expect(b(), 1);'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');

    fixture.write('lib/a.dart', "import 'b.dart';\nint a() => two();\n");
    await watch.next('compile failed');
    fixture.write('lib/b.dart', 'int b() => 1;\nint two() => 2;\n');
    await watch.nextSummary(passed: 2, failed: 1);

    // The file it lacks is new.
    fixture.write('lib/a.dart', "import 'c.dart';\nint a() => c();\n");
    await watch.next('compile failed');
    fixture.write('lib/c.dart', 'final cached = 1;\nint c() => cached;\n');
    await watch.nextSummary(passed: 1);
    fixture.write('lib/c.dart', 'final cached = 1;\nint c() => cached + 1;\n');
    await watch.nextSummary(passed: 0, failed: 1);
    expect(watch.log, isNot(contains(RegExp('restart', caseSensitive: false))));

    fixture.write('lib/b.dart', 'int b() => 2;\n');
    await watch.next('1 test failed before');
    await watch.nextSummary(passed: 0, failed: 2);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test(
    'reloads a file through its symlinks',
    skip: Platform.isWindows ? 'Symlinks need admin rights.' : false,
    () async {
      final fixture = await _fixture();
      fixture
        ..write('lib/a.dart', 'int a() => 1;\n')
        ..write('../shared/b.dart', 'int b() => 1;\n')
        ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart'], body: 'expect(a(), 1);'))
        ..write('test/link_test.dart', _test('link', imports: ['package:fixture/link.dart'], body: 'expect(a(), 1);'))
        ..write('test/b_test.dart', _test('b', imports: ['package:fixture/shared/b.dart'], body: 'expect(b(), 1);'));
      Link('${fixture.root}/lib/link.dart').createSync('a.dart');
      Link('${fixture.temp.path}/current').createSync('shared');
      Link('${fixture.root}/lib/shared').createSync('../../current');
      final watch = await fixture.watch(['--workers=1']);
      await watch.nextSummary(passed: 3);
      await watch.next('Watching ');

      fixture.write('lib/a.dart', 'int a() => 2;\n');
      await watch.nextSummary(passed: 0, failed: 2);
      fixture.write('lib/a.dart', 'int a() => 1;\n');
      await watch.nextSummary(passed: 2);
      fixture.write('../shared/b.dart', 'int b() => 2;\n');
      await watch.nextSummary(passed: 0, failed: 1);

      // Another directory behind the second link.
      fixture.write('../third/b.dart', 'int b() => 1;\n');
      Link('${fixture.temp.path}/next').createSync('third');
      Link('${fixture.temp.path}/next').renameSync('${fixture.temp.path}/current');
      await watch.next('current links to another place, restarting.');
      await watch.nextSummary(passed: 3);
      await watch.next('Watching ');

      // Another directory behind the first link, in one step like package managers.
      fixture.write('../other/b.dart', 'int b() => 1;\n');
      Link('${fixture.root}/lib/next').createSync('../../other');
      Link('${fixture.root}/lib/next').renameSync('${fixture.root}/lib/shared');
      await watch.next('shared links to another place, restarting.');
      await watch.nextSummary(passed: 3);
      await watch.next('Watching ');
      fixture.write('../other/b.dart', 'int b() => 3;\n');
      await watch.nextSummary(passed: 0, failed: 1);
      expect('links to another place'.allMatches(watch.log), hasLength(2));
      expect(await watch.quit(), 0, reason: watch.log);
    },
  );

  test(
    'restarts when a symlink behind a symlink leads to another place',
    skip: Platform.isWindows ? 'Symlinks need admin rights.' : false,
    () async {
      final fixture = await _fixture();
      _addPackages(fixture, {'linked': 'link'});
      fixture
        ..write('../old/linked.dart', 'int linked() => 1;\n')
        ..write('../new/linked.dart', 'int linked() => 2;\n')
        ..write('test/a_test.dart', _test('a', imports: ['package:linked/linked.dart'], body: 'expect(linked(), 1);'));
      Directory('${fixture.temp.path}/vendor').createSync();
      Link('${fixture.temp.path}/vendor/lib').createSync('../old/');
      Link('${fixture.root}/link').createSync('../vendor');
      final watch = await fixture.watch(['--workers=1']);
      await watch.nextSummary(passed: 1);
      await watch.next('Watching ');

      Link('${fixture.temp.path}/vendor/next').createSync('../new');
      Link('${fixture.temp.path}/vendor/next').renameSync('${fixture.temp.path}/vendor/lib');
      await watch.next('lib links to another place, restarting.');
      await watch.nextSummary(passed: 0, failed: 1);
      expect(await watch.quit(), 0, reason: watch.log);
    },
  );

  test('hot reloads an atomic Dart save next to an asset', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/data.txt', 'a')
      ..write('build/unit_test_assets/lib/data.txt', 'a')
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart'], body: 'expect(a(), 1);'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.write('lib/new.dart', '');
    fixture.write('lib/.a.dart.swp', '');
    fixture.write('lib/a.dart.tmp', 'int a() => 2;\n');
    File('${fixture.root}/lib/a.dart.tmp').renameSync('${fixture.root}/lib/a.dart');
    await watch.nextSummary(passed: 0, failed: 1);
    expect(watch.log, isNot(contains('restarting.')));
    File('${fixture.root}/lib/data.txt').deleteSync();
    await watch.next('data.txt changed, restarting.');
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('restarts for new Dart samples next to a bundled one', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/sample.dart', '')
      ..write('build/unit_test_assets/lib/sample.dart', '')
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart'], body: 'expect(a(), 1);'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.nextSummary(passed: 0, failed: 1);
    expect(watch.log, isNot(contains('restarting.')));
    fixture.write('lib/new.dart', '');
    await watch.next('new.dart changed, restarting.');
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('runs tests that start another Dart program with every change of its code', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('lib/driver.dart', '''
import 'dart:io';

Future<int> drive(String script) async => (await Process.run(Platform.resolvedExecutable, [script])).exitCode;
''')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']))
      ..write('test/named_test.dart', _test('named'))
      // Only the program outside the worker names this test file.
      ..write('bin/runner.dart', "import '../test/named_test.dart' as named;\nvoid main() => named.main();")
      ..write(
        'test/drive_test.dart',
        _test(
          'drive',
          imports: ['package:fixture/driver.dart'],
          body: "expect(() => drive('bin/runner.dart'), isA<Function>());",
        ),
      );
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');
    fixture.runCounts();

    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts().keys, unorderedEquals(['a', 'drive']), reason: watch.log);
    fixture.write('test/a_test.dart', _test('a'));
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts().keys, ['a'], reason: watch.log);
    fixture.write('test/named_test.dart', _test('named', body: '// edited'));
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts().keys, containsAll(['named', 'drive']), reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('reruns a test whose helper starts a program that another file names', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('lib/executable.dart', "import 'dart:io';\nString get executable => Platform.resolvedExecutable;\n")
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']))
      ..write('test/other_test.dart', _test('other'))
      ..write(
        'test/drive_test.dart',
        _test(
          'drive',
          imports: ['dart:io', 'package:fixture/executable.dart'],
          body: "expect(() => Process.run(executable, ['bin/tool.dart']), isA<Function>());",
        ),
      );
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');
    fixture.runCounts();

    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'a': 1, 'drive': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('knows the imports of a file that changed while nothing imported it', () async {
    final fixture = await _fixture();
    final importsB = _test('a', imports: ['package:fixture/b.dart']);
    fixture
      ..write('lib/b.dart', 'int b() => 1;\n')
      ..write('lib/c.dart', 'int c() => 1;\n')
      ..write('test/a_test.dart', importsB)
      ..write('test/c_test.dart', _test('c', imports: ['package:fixture/c.dart']))
      ..write('test/other_test.dart', _test('other'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');

    fixture.write('test/a_test.dart', _test('a'));
    await watch.nextSummary(passed: 1);
    fixture
      ..write('lib/b.dart', "import 'c.dart';\nint b() => c();\n")
      ..write('test/a_test.dart', importsB);
    await watch.nextSummary(passed: 1);
    fixture.runCounts();

    fixture.write('lib/c.dart', 'int c() => 2;\n');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'a': 1, 'c': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('restarts for a test file that is renamed or deleted', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']))
      ..write('test/old_test.dart', _test('old'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    fixture.runCounts();

    File('${fixture.root}/test/old_test.dart').renameSync('${fixture.root}/test/new_test.dart');
    await watch.next('Test files were added, removed or fixed, restarting.');
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    expect(watch.log, isNot(contains('compile failed')));

    File('${fixture.root}/test/new_test.dart').deleteSync();
    await watch.next('Test files were added, removed or fixed, restarting.');
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.runCounts();
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'a': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('restarts for a deleted test file together with a change that it imports', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']))
      ..write('test/b_test.dart', _test('b', imports: ['package:fixture/a.dart']));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    fixture.runCounts();

    File('${fixture.root}/test/a_test.dart').deleteSync();
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.next('Test files were added, removed or fixed, restarting.');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'b': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('runs a new test file once it compiles', () async {
    final fixture = await _fixture();
    fixture.write('test/a_test.dart', _test('a'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');

    fixture.write('test/new_test.dart', _test('new', body: 'missing();'));
    await watch.next('Test files were added, removed or fixed, restarting.');
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.runCounts();
    fixture.write('test/new_test.dart', _test('new'));
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'a': 1, 'new': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('goes on when a given test file is deleted that did not compile', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']))
      ..write('test/broken_test.dart', _test('broken', body: 'missing();'));
    final watch = await fixture.watch(['--workers=1', 'test/a_test.dart', 'test/broken_test.dart']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    fixture.delete('test/broken_test.dart');
    await Future<void>.delayed(const Duration(seconds: 1));
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.nextSummary(passed: 1);
    expect(watch.log, isNot(contains('restarting')));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('restarts for a renamed directory of tests', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/old/a_test.dart', _test('a', imports: ['package:fixture/a.dart']))
      ..write('test/b_test.dart', _test('b'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');

    Directory('${fixture.root}/test/old').renameSync('${fixture.root}/test/new');
    await watch.next('Test files were added, removed or fixed, restarting.');
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    fixture.runCounts();
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'a': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('waits for a fix when it restarts with a compile error', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']))
      ..write('test/b_test.dart', _test('b', imports: ['package:fixture/a.dart']));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');

    fixture.write('lib/a.dart', 'int a() => missing;\n');
    await watch.next('compile failed');
    File('${fixture.root}/test/a_test.dart').deleteSync();
    expect(await watch.next('  done: compile failed'), endsWith('fix the error and press Enter.'));
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    watch.send('');
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test(
    'waits for a fix when a path package breaks asset bundling on restart',
    () async {
      final fixture = await Fixture.flutter('hottest_watch_assets_');
      addTearDown(fixture.dispose);
      const pubspec = 'name: kit\nenvironment:\n  sdk: ^3.5.0\n';
      fixture
        ..write('../kit/pubspec.yaml', pubspec)
        ..write('lib/runs.dart', Fixture.runsLibrary)
        ..write('test/a_test.dart', Fixture.quietTest(package: 'flutter_test/flutter_test.dart'));
      File('${fixture.root}/pubspec.yaml').writeAsStringSync('  kit:\n    path: ../kit\n', mode: FileMode.append);
      final get = await Process.run(
        flutterExecutable!,
        ['pub', 'get', '--offline'],
        workingDirectory: fixture.root,
        runInShell: Platform.isWindows,
      );
      expect(get.exitCode, 0, reason: '${get.stdout}\n${get.stderr}');
      final watch = await fixture.watch(['--workers=1']);
      await watch.nextSummary(passed: 1);
      await watch.next('Watching ');

      fixture.write('../kit/pubspec.yaml', '${pubspec}flutter:\n  assets:\n    - missing.txt\n');
      await watch.next('missing.txt');
      expect(await watch.next('  done: bundling assets failed'), endsWith('fix the error and press Enter.'));
      fixture.write('../kit/pubspec.yaml', pubspec);
      watch.send('');
      await watch.next('bundled assets');
      await watch.nextSummary(passed: 1);
      expect(fixture.runCounts(), {'none': 2});
      expect(await watch.quit(), 0, reason: watch.log);
    },
    tags: 'flutter',
    skip: skipWithoutFlutter,
  );

  test('ends when it restarts with a compile error and nobody can press Enter', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']))
      ..write('test/b_test.dart', _test('b', imports: ['package:fixture/a.dart']));
    final watch = await fixture.watch(['--workers=1']);
    await watch.closeInput();
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');

    fixture.write('lib/a.dart', 'int a() => missing;\n');
    await watch.next('compile failed');
    File('${fixture.root}/test/a_test.dart').deleteSync();
    await watch.next('  stopped');
    expect(await watch.exitCode, isNot(0), reason: watch.log);
  });

  test('restarts also after its input ended', () async {
    final fixture = await _fixture();
    fixture.write('test/a_test.dart', _test('a'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.closeInput();
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');

    fixture
      ..write('dart_test.yaml', 'skip: true\n')
      ..write('test/b_test.dart', _test('b'));
    await watch.next('Test files were added, removed or fixed, restarting.');
    expect(await watch.next('  done: '), endsWith('=> 2 skipped'));
    expect(await watch.signal(ProcessSignal.sigterm), Platform.isWindows ? isNot(0) : 143, reason: watch.log);
  });

  test('says that it stopped when it ends with an error', () async {
    final fixture = await _fixture();
    fixture.write('test/a_test.dart', _test('a'));
    final watch = await fixture.watch(['--workers=1', 'test/missing_test.dart']);
    await watch.next('  stopped');
    expect(await watch.exitCode, 64, reason: watch.log);
    expect(watch.log, contains('stderr: test/missing_test.dart does not exist'));
  });

  test('a filter after a failed compile says that it runs the old code', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']))
      ..write('test/b_test.dart', _test('b'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');

    final results = File('${fixture.root}/build/hottest/results.json');
    final before = results.readAsStringSync();
    fixture.write('lib/a.dart', 'int a() => missing;\n');
    await watch.next('  done: compile failed');
    watch.send('runs');
    await watch.next(
      RegExp(r'  done: ✓ 2 passed .*  \(old code, the last change does not compile\)  \(filter: runs\)$'),
    );

    expect(results.readAsStringSync(), before);
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    expect(await watch.nextSummary(passed: 1, filter: 'runs'), endsWith('  => all 2 tests pass'));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('compiles again once the only test file given is back', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']));
    final watch = await fixture.watch(['--workers=1', 'test/a_test.dart']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');

    File('${fixture.root}/test/a_test.dart').deleteSync();
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.next('compile failed');
    fixture.write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart']));
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('restarts once for an asset that a test writes in every run', () async {
    final fixture = await _fixture();
    fixture
      ..write('assets/a.txt', 'a')
      ..write('build/unit_test_assets/assets/a.txt', 'a')
      ..write(
        'test/a_test.dart',
        _test(
          'a',
          imports: ['dart:io'],
          body: r"File('assets/${DateTime.now().microsecondsSinceEpoch}.txt').writeAsStringSync('');",
        ),
      );
    final watch = await fixture.watch(['--workers=1']);
    await watch.next(RegExp(r'\.txt changed, restarting\.'));
    await watch.next('changed again while tests ran, not restarting.');
    fixture.runCounts();
    // Longer than a restart takes.
    await Future<void>.delayed(const Duration(seconds: 4));
    expect(fixture.runCounts(), isEmpty, reason: watch.log);

    // A save restarts.
    fixture.write('assets/a.txt', 'b');
    await watch.next('a.txt changed, restarting.');
    await watch.next('Watching ');
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('quits when q is typed in the run before a restart', () async {
    final fixture = await _fixture();
    fixture
      ..write('assets/a.txt', 'a')
      ..write('build/unit_test_assets/assets/a.txt', 'a')
      ..write(
        'test/a_test.dart',
        _test(
          'a',
          imports: ['dart:io'],
          body:
              "File('assets/a.txt').writeAsStringSync('b');"
              'await Future<void>.delayed(const Duration(seconds: 2));',
        ),
      );
    final watch = await fixture.watch(['--workers=1']);
    await watch.next('a.txt changed, restarting.');
    expect(await watch.quit(), 0, reason: watch.log);
    expect(fixture.runCounts(), {'a': 1}, reason: watch.log);
  });

  test('quits when q is typed during a restart', () async {
    final fixture = await _fixture();
    fixture
      ..write('assets/a.txt', 'a')
      ..write('build/unit_test_assets/assets/a.txt', 'a')
      ..write('test/a_test.dart', _test('a'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.write('assets/a.txt', 'b');
    await watch.next('a.txt changed, restarting.');
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('reloads linked packages, also those that a cached package needs', () async {
    final fixture = await _fixture();
    // The cached package imports the one that the project links by its path.
    final packages = {'linked': '../linked', 'cached': '../hosted/pub.dev/cached-1.0.0'};
    _addPackages(fixture, packages);
    String linked(int value) => 'final cache = <int>[];\nint linked() => $value;\n';
    fixture
      ..write('../linked/lib/linked.dart', linked(1))
      ..write(
        '${packages['cached']}/lib/cached.dart',
        "import 'package:linked/linked.dart';\nint cached() => linked();\n",
      )
      ..write(
        'test/cached_test.dart',
        _test('cached', imports: ['package:cached/cached.dart'], body: 'expect(cached(), 1);'),
      )
      ..write(
        'test/linked_test.dart',
        _test('linked', imports: ['package:linked/linked.dart'], body: 'expect(linked(), 1);'),
      )
      ..write('test/other_test.dart', _test('other'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');
    fixture.runCounts();

    fixture.write('../linked/lib/linked.dart', linked(2));
    await watch.nextSummary(passed: 0, failed: 2);
    // A failed test runs again alone.
    expect(fixture.runCounts().keys, unorderedEquals(['cached', 'linked']), reason: watch.log);
    fixture.write('../linked/lib/linked.dart', linked(1));
    await watch.nextSummary(passed: 2);
    // Its variable keeps its initializer.
    expect(watch.log, isNot(contains(RegExp('restart', caseSensitive: false))));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('notices a change during the first run', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write(
        'test/a_test.dart',
        _test(
          'a',
          imports: ['package:fixture/a.dart'],
          body: 'if (a() == 1) await Future<void>.delayed(const Duration(seconds: 25));',
        ),
      );
    final watch = await fixture.watch(['--workers=1']);
    final log = File('${fixture.root}/build/runs.log');
    while (!log.existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fixture.write('lib/a.dart', 'int a() => 2;\n');
    await watch.next(RegExp(r'  interrupted: .*\(a\.dart changed\)'));
    await watch.next('a.dart changed (compiled');
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a shard runs all its tests, as a new one can move others into it', () async {
    final fixture = await _fixture();
    fixture
      ..write('test/a_test.dart', _test('a'))
      ..write('test/b_test.dart', _test('b'))
      ..write('test/c_test.dart', _test('c'));
    final watch = await fixture.watch(['--workers=1', '--total-shards=2', '--shard-index=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    expect(fixture.runCounts(), {'b': 1});
    fixture.write('test/a_test.dart', _test('a').replaceFirst('void main() {', "void main() {\n  test('new', () {});"));
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'a': 1, 'c': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test(
    'Flutter: --isolate-fonts keeps a worker whose fonts a change does not affect',
    () async {
      final fixture = await Fixture.flutter('hottest_watch_affected_fonts_');
      addTearDown(fixture.dispose);
      String fonts(String comment) =>
          '''
import 'dart:io';
import 'dart:ui';

// $comment
Future<void> loadAllAppFonts() async {
  final artifacts = File(Platform.resolvedExecutable).parent.parent.parent;
  final roboto = File('\${artifacts.path}/material_fonts/Roboto-Regular.ttf');
  await loadFontFromList(roboto.readAsBytesSync(), fontFamily: 'Config');
}
''';
      String fontTest(int value) =>
          '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('runs', () {
    recordRun('\$pid');
    expect($value, isPositive);
  });
}
''';
      fixture
        ..write('lib/runs.dart', Fixture.runsLibrary)
        ..write('lib/fonts.dart', fonts('before'))
        ..write('test/flutter_test_config.dart', '''
import 'dart:async';
import 'package:fixture/fonts.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  await loadAllAppFonts();
  await testMain();
}
''')
        ..write('test/a_test.dart', fontTest(1));
      final watch = await fixture.watch(['--workers=1', '--isolate-fonts']);
      await watch.nextSummary(passed: 1);
      await watch.next('Watching ');
      final first = fixture.runCounts().keys.single;

      fixture.write('test/a_test.dart', fontTest(2));
      await watch.nextSummary(passed: 1);
      expect(fixture.runCounts().keys.single, first, reason: watch.log);
      fixture.write('lib/fonts.dart', fonts('after'));
      await watch.nextSummary(passed: 1);
      expect(fixture.runCounts().keys.single, isNot(first), reason: watch.log);
      expect(await watch.quit(), 0, reason: watch.log);
    },
    tags: 'flutter',
    skip: skipWithoutFlutter,
  );
}

Future<Fixture> _fixture() async {
  final fixture = await Fixture.dart('hottest_watch_affected_');
  addTearDown(fixture.dispose);
  fixture.write('lib/runs.dart', Fixture.runsLibrary);
  return fixture;
}

/// Adds packages by their name and their path from the project.
void _addPackages(Fixture fixture, Map<String, String> packages) {
  final config = File('${fixture.root}/.dart_tool/package_config.json');
  final json = jsonDecode(config.readAsStringSync()) as Map<String, dynamic>;
  (json['packages'] as List).addAll([
    for (final MapEntry(key: name, value: path) in packages.entries)
      {
        'name': name,
        'rootUri': Uri.directory(fixture.root).resolve('$path/').toString(),
        'packageUri': 'lib/',
        'languageVersion': '3.5',
      },
  ]);
  config.writeAsStringSync(jsonEncode(json));
}

/// A test file whose test `<name> runs` records that it ran.
String _test(String name, {List<String> imports = const [], String body = ''}) {
  return '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';
${[for (final uri in imports) "import '$uri';"].join('\n')}

void main() {
  test('$name runs', () async {
    recordRun('$name');
    $body
  });
}
''';
}
