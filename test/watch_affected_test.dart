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

  test('notices a save that renames a temporary file to the source', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'int a() => 1;\n')
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/a.dart'], body: 'expect(a(), 1);'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.write('lib/a.dart.tmp', 'int a() => 2;\n');
    File('${fixture.root}/lib/a.dart.tmp').renameSync('${fixture.root}/lib/a.dart');
    await watch.nextSummary(passed: 0, failed: 1);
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
      ..write(
        'test/drive_test.dart',
        _test(
          'drive',
          imports: ['package:fixture/driver.dart'],
          body: "expect(() => drive('test/named_test.dart'), isA<Function>());",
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

  test('notices saves in directories that were deleted and created again', () async {
    final fixture = await _fixture();
    String a(int value) => 'int a() => $value;\n';
    fixture
      ..write('lib/src/deep/a.dart', a(1))
      ..write('test/a_test.dart', _test('a', imports: ['package:fixture/src/deep/a.dart'], body: 'expect(a(), 1);'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');

    /// Recreates the directory with a changed file, then saves that again.
    Future<void> expectNoticed() async {
      // Longer than it takes to notice that the directory is gone.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      fixture.write('lib/src/deep/a.dart', a(2));
      await watch.nextSummary(passed: 0, failed: 1);
      fixture.write('lib/src/deep/a.dart', a(1));
      await watch.nextSummary(passed: 1);
    }

    var moves = 0;
    for (final path in ['lib/src/deep', 'lib/src']) {
      final directory = Directory('${fixture.root}/$path');
      directory.deleteSync(recursive: true);
      await expectNoticed();
      directory.renameSync('${fixture.temp.path}/moved${moves++}');
      await expectNoticed();
    }
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('runs the tests of a directory that was deleted and created again', () async {
    final fixture = await _fixture();
    fixture
      ..write('test/a_test.dart', _test('a'))
      ..write('test/more/b_test.dart', _test('b'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');

    Directory('${fixture.root}/test/more').deleteSync(recursive: true);
    await watch.next('Test files were added, removed or fixed, restarting.');
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.write('test/more/b_test.dart', _test('b'));
    await watch.next('Test files were added, removed or fixed, restarting.');
    await watch.nextSummary(passed: 2);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('notices a test directory restored while the restarted session declares tests', () async {
    final fixture = await _fixture();
    fixture
      ..write('test/more/b_test.dart', _test('b'))
      ..write('test/a_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  // After selection, before any watches start.
  final moved = Directory('build/moved');
  if (moved.existsSync()) {
    moved.renameSync('test/more');
  }
  test('a runs', () => recordRun('a'));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    fixture.runCounts();

    Directory('${fixture.root}/test/more').renameSync('${fixture.root}/build/moved');
    await watch.next('Test files were added, removed or fixed, restarting.');
    await watch.next('Test files were added, removed or fixed, restarting.');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'a': 1, 'b': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  }, skip: !Platform.isLinux);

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

    if (!Platform.isWindows) {
      // Something like flutter clean, Windows keeps the files that are open.
      Directory('${fixture.root}/build').deleteSync(recursive: true);
    }
    fixture.write('test/b_test.dart', _test('b'));
    await watch.next('Test files were added, removed or fixed, restarting.');
    await watch.nextSummary(passed: 2);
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

    fixture.write('lib/a.dart', 'int a() => missing;\n');
    await watch.next('  done: compile failed');
    watch.send('runs');
    await watch.next(
      RegExp(r'  done: ✓ 2 passed .*  \(old code, the last change does not compile\)  \(filter: runs\)$'),
    );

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

  test('restarts for the first variant of an asset in an existing folder', () async {
    final fixture = await _fixture();
    fixture
      ..write('assets/a.txt', 'a')
      ..write('assets/2.0x/unrelated.txt', 'a')
      ..write('build/unit_test_assets/assets/a.txt', 'a')
      ..write('test/a_test.dart', _test('a'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.write('assets/2.0x/a.txt', 'a');
    await watch.next('a.txt changed, restarting.');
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
    'Flutter: goes on while an asset directory is moved away and restarts once it is back',
    () async {
      final fixture = await Fixture.flutter('hottest_watch_affected_assets_');
      addTearDown(fixture.dispose);
      final pubspec = File('${fixture.root}/pubspec.yaml');
      final modified = pubspec.lastModifiedSync();
      // By its name, Flutter can't bundle without it.
      pubspec
        ..writeAsStringSync('flutter:\n  assets:\n    - assets/icons/a.txt\n', mode: FileMode.append)
        ..setLastModifiedSync(modified);
      fixture
        ..write('lib/runs.dart', Fixture.runsLibrary)
        ..write('assets/icons/a.txt', 'a')
        ..write('test/a_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a', (_) async {
    recordRun('a');
    expect(await rootBundle.loadString('assets/icons/a.txt'), 'a');
  });
}
''');
      final watch = await fixture.watch(['--workers=1']);
      await watch.nextSummary(passed: 1);
      await watch.next('Watching ');

      Directory('${fixture.root}/assets/icons').renameSync('${fixture.temp.path}/icons');
      // Longer than it takes to notice that.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      fixture.write('assets/icons/a.txt', 'b');
      await watch.next('a.txt changed, restarting.');
      await watch.nextSummary(passed: 0, failed: 1);
      expect(await watch.quit(), 0, reason: watch.log);
    },
    tags: 'flutter',
    skip: skipWithoutFlutter,
  );

  test(
    'Flutter: ends when an asset is missing at the first start',
    () async {
      final fixture = await Fixture.flutter('hottest_watch_first_asset_');
      addTearDown(fixture.dispose);
      final pubspec = File('${fixture.root}/pubspec.yaml');
      final modified = pubspec.lastModifiedSync();
      pubspec
        ..writeAsStringSync('flutter:\n  assets:\n    - assets/icons/a.txt\n', mode: FileMode.append)
        ..setLastModifiedSync(modified);
      fixture.write('test/a_test.dart', '''
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a', () {});
}
''');
      final watch = await fixture.watch(['--workers=1']);
      expect(await watch.exitCode, isNot(0), reason: watch.log);
      expect(watch.log, contains('assets/icons/a.txt'));
      expect(watch.log, isNot(contains('waiting for a change of the assets')));
    },
    tags: 'flutter',
    skip: skipWithoutFlutter,
  );

  test(
    'Flutter: waits when an asset is missing at a restart and goes on once it is back',
    () async {
      final fixture = await Fixture.flutter('hottest_watch_missing_asset_');
      addTearDown(fixture.dispose);
      final pubspec = File('${fixture.root}/pubspec.yaml');
      final modified = pubspec.lastModifiedSync();
      pubspec
        ..writeAsStringSync('flutter:\n  assets:\n    - assets/icons/a.txt\n', mode: FileMode.append)
        ..setLastModifiedSync(modified);
      fixture
        ..write('lib/runs.dart', Fixture.runsLibrary)
        ..write('assets/icons/a.txt', 'a')
        ..write('test/a_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a', (_) async {
    recordRun('a');
    expect(await rootBundle.loadString('assets/icons/a.txt'), 'a');
  });
}
''');
      final watch = await fixture.watch(['--workers=1']);
      await watch.nextSummary(passed: 1);
      await watch.next('Watching ');
      // Nobody can press Enter.
      await watch.closeInput();

      Directory('${fixture.root}/assets/icons').renameSync('${fixture.temp.path}/icons');
      // Longer than it takes to notice that.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      // The directory is back before all of its files are.
      fixture.write('assets/icons/b.txt', 'b');
      await watch.next('b.txt changed, restarting.');
      await watch.next('done: bundling the assets failed, waiting for a change of the assets or the pubspec.');
      fixture.write('assets/icons/a.txt', 'a');
      await watch.nextSummary(passed: 1);
      expect(await watch.signal(ProcessSignal.sigterm), Platform.isWindows ? isNot(0) : 143, reason: watch.log);
    },
    tags: 'flutter',
    skip: skipWithoutFlutter,
  );

  test(
    'Flutter: Enter retries and q quits while waiting for a missing asset',
    () async {
      final fixture = await Fixture.flutter('hottest_watch_quit_asset_');
      addTearDown(fixture.dispose);
      final pubspec = File('${fixture.root}/pubspec.yaml');
      final modified = pubspec.lastModifiedSync();
      pubspec
        ..writeAsStringSync('flutter:\n  assets:\n    - assets/icons/a.txt\n', mode: FileMode.append)
        ..setLastModifiedSync(modified);
      fixture
        ..write('assets/icons/a.txt', 'a')
        ..write('test/a_test.dart', '''
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a', () {});
}
''');
      final watch = await fixture.watch(['--workers=1']);
      await watch.nextSummary(passed: 1);
      await watch.next('Watching ');
      File('${fixture.root}/assets/icons/a.txt').deleteSync();
      await watch.next('bundling the assets failed');
      // Leave the asset missing so only Enter can trigger another attempt.
      watch.send('');
      await watch.next('bundling the assets failed');
      expect(await watch.quit(), 0, reason: watch.log);
    },
    tags: 'flutter',
    skip: skipWithoutFlutter,
  );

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
