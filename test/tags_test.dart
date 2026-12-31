import 'package:hottest/src/compile/fingerprint.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';

/// Records each call of `main()` and each test body.
const _mixedTags = '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  recordRun('main');
  test('a', () => recordRun('a'), tags: 'slow');
  test('x', () => recordRun('x'));
  test('b', () => recordRun('b'), tags: 'slow');
  test('c', () => recordRun('c'), tags: 'slow');
}
''';

/// Declares its tests in another order in the isolate of a test than in the
/// worker that lists them. Only `b` fails, so mixed up tests are noticed.
const _otherOrderInIsolates = '''
import 'dart:isolate';

import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  recordRun('main');
  // The isolate of a test is named after its file.
  final names = Isolate.current.debugName == 'main' ? ['a', 'b'] : ['b', 'a'];
  for (final name in names) {
    test(name, () {
      recordRun(name);
      if (name == 'b') fail('b fails');
    }, tags: 'slow');
  }
}
''';

/// The calls of `main()` that list the tests: one in the worker that runs them
/// and one that finds their lines for the JSON report of [Fixture.run].
const _listingCalls = 2;

void main() {
  test('--tags and --exclude-tags select the tests of a Dart project', () async {
    final fixture = await Fixture.dart('hottest_tags_');
    addTearDown(fixture.dispose);
    fixture
      ..write('test/mixed_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('fast', () {});
  test('online', () {}, tags: 'network');
  group('remote', () {
    test('download', () {}, tags: 'network');
  }, tags: 'slow');
}
''')
      ..write('test/file_test.dart', '''
@Tags(['slow'])
library;

import 'package:test/test.dart';

void main() => test('slow file', () {});
''')
      ..write('test/browser_test.dart', '''
@t.TestOn('browser')
library;

import 'package:test/test.dart' as t;

void main() => t.test('browser only', () => t.fail('ran on the VM'));
''')
      ..write('test/skipped_test.dart', '''
@t.Tags(['slow'])
@t.Skip('broken :)')
library;

import 'package:test/test.dart' as t;

void main() => t.test('skipped prefixed file', () => t.fail('should be skipped'));
''')
      ..write('test/prefixed_test.dart', '''
@t.Tags(['slow'])
@t.Timeout.none
@t.TestOn('vm')
library;

import 'package:test/test.dart' as t;

void main() => t.test('slow prefixed file', () {});
''')
      ..write('test/set_tags_test.dart', '''
@Tags({'slow', 'network'})
library;

import 'package:test/test.dart';

void main() => test('slow network set file', () {});
''')
      ..write('test/prefixed_set_tags_test.dart', '''
@t.Tags({'slow', 'network'})
library;

import 'package:test/test.dart' as t;

void main() => t.test('slow network prefixed set file', () {});
''');

    final included = await fixture.run(['--tags=slow', '--tags=network']);
    expect(included.tests, {
      'remote download': passed,
      'slow network set file': passed,
      'slow network prefixed set file': passed,
    }, reason: included.combined);
    final excluded = await fixture.run(['--exclude-tags=slow', '--exclude-tags=network']);
    expect(excluded.tests, {'fast': passed}, reason: excluded.combined);

    final unfiltered = await fixture.run(
      [],
      extraEnvironment: {'HOTTEST_TAGS': '["slow"]', 'HOTTEST_EXCLUDE_TAGS': '["network"]'},
    );
    expect(unfiltered.tests, {
      'fast': passed,
      'online': passed,
      'remote download': passed,
      'slow file': passed,
      'slow network set file': passed,
      'slow prefixed file': passed,
      'slow network prefixed set file': passed,
      'skipped prefixed file': skipped,
    }, reason: unfiltered.combined);
  });

  test('an invalid --tags selector is a usage error', () async {
    final fixture = await Fixture.dart('hottest_tags_invalid_');
    addTearDown(fixture.dispose);

    final result = await fixture.run(['--tags=a &&']);
    expect(result.exitCode, 64, reason: result.combined);
    expect(result.stderr, '--tags takes a selector like "slow && !network", got "a &&": Expected expression.\n');
    expect(result.stdout, isEmpty);
  });

  test('an invalid --exclude-tags selector is a usage error', () async {
    final fixture = await Fixture.dart('hottest_exclude_tags_invalid_');
    addTearDown(fixture.dispose);

    final result = await fixture.run(['--exclude-tags=a &&']);
    expect(result.exitCode, 64, reason: result.combined);
    expect(
      result.stderr,
      '--exclude-tags takes a selector like "slow && !network", got "a &&": Expected expression.\n',
    );
    expect(result.stdout, isEmpty);
  });

  group('tags that leave no test to run', () {
    /// With a single test, tagged `fast`.
    Future<Fixture> createFixture() async {
      final fixture = await Fixture.dart('hottest_tags_none_');
      addTearDown(fixture.dispose);
      fixture.write('test/fast_test.dart', '''
@Tags(['fast'])
library;

import 'package:test/test.dart';

void main() => test('fast', () {});
''');
      return fixture;
    }

    test('exit 79 and name the selectors', () async {
      final fixture = await createFixture();
      final included = await fixture.run(['--tags=slwo', '--exclude-tags=network']);
      expect(included.exitCode, 79, reason: included.combined);
      expect(included.stderr, contains('no test is left with --tags="slwo" --exclude-tags="network"'));
      expect(included.stdout, isNot(contains('0 passed')));

      final excluded = await fixture.run(['--exclude-tags=fast']);
      expect(excluded.exitCode, 79, reason: excluded.combined);
      expect(excluded.stderr, contains('no test is left with --exclude-tags="fast"'));
    });

    test('exit 79 in every shard, but exit 0 when only the shard or --name leaves no tests', () async {
      final fixture = await createFixture();
      final noMatch = await fixture.run(['--tags=slwo', '--total-shards=2', '--shard-index=1']);
      expect(noMatch.exitCode, 79, reason: noMatch.combined);

      final emptyShard = await fixture.run(['--tags=fast', '--total-shards=2', '--shard-index=1']);
      expect(emptyShard.tests, isEmpty, reason: emptyShard.combined);
      expect(emptyShard.exitCode, 0, reason: emptyShard.combined);

      final missingName = await fixture.run(['--tags=fast', '--name=missing']);
      expect(missingName.tests, isEmpty, reason: missingName.combined);
      expect(missingName.exitCode, 0, reason: missingName.combined);
    });

    test('show no matching tests in the --watch summary', () async {
      final fixture = await createFixture();
      final watch = await fixture.watch(['--tags=slwo']);
      expect(await watch.next('  done: '), endsWith('  => no matching tests'));
      await watch.quit();
    });

    test('show no matching tests in an interactive --watch', testOn: 'posix', () async {
      final fixture = await createFixture();
      final watch = await fixture.watch(['--tags=slwo'], inTerminal: true);
      expect(await watch.next('(filter: all)'), contains('  => no matching tests'));
      await watch.quit();
    });

    test('exit 0 with --skip-unchanged when the matching tests passed before', () async {
      final fixture = await createFixture();
      // hottest saves no pass for a file written right before the run.
      await Future<void>.delayed(fileTimeLag);
      final args = ['--tags=fast', '--skip-unchanged'];
      final first = await fixture.run(args);
      expect(first.tests, {'fast': passed}, reason: first.combined);

      final unchanged = await fixture.run(args);
      expect(unchanged.stdout, contains('nothing to run'), reason: unchanged.combined);
      expect(unchanged.exitCode, 0, reason: unchanged.combined);

      // Runs, without a matching test, next to the unchanged file.
      fixture.write('test/other_test.dart', '''
import 'package:test/test.dart';

void main() => test('other', () {});
''');
      final partial = await fixture.run(args);
      expect(partial.tests, isEmpty, reason: partial.combined);
      expect(partial.exitCode, 0, reason: partial.combined);

      final noMatch = await fixture.run(['--tags=slwo', '--skip-unchanged']);
      expect(noMatch.exitCode, 79, reason: noMatch.combined);
    });

    test('exit 1 when a test file does not compile', () async {
      final fixture = await createFixture();
      fixture.write('test/broken_test.dart', 'void main() => missing();');
      final result = await fixture.run(['--tags=slwo']);
      expect(result.exitCode, 1, reason: result.combined);
    });
  });

  group('--isolation=test declares a test file once per test', () {
    test('without tag flags', () async {
      final fixture = await Fixture.dart('hottest_declare_once_');
      addTearDown(fixture.dispose);
      fixture
        ..write('lib/runs.dart', Fixture.runsLibrary)
        ..write('test/a_test.dart', _mixedTags);

      final result = await fixture.run(['--isolation=test', '--workers=1']);
      expect(result.tests, {'a': passed, 'x': passed, 'b': passed, 'c': passed}, reason: result.combined);
      expect(fixture.runCounts(), {'main': _listingCalls + 4, 'a': 1, 'x': 1, 'b': 1, 'c': 1});
    });

    test('with --tags', () async {
      final fixture = await Fixture.dart('hottest_declare_once_');
      addTearDown(fixture.dispose);
      fixture
        ..write('lib/runs.dart', Fixture.runsLibrary)
        ..write('test/a_test.dart', _mixedTags);

      final result = await fixture.run(['--isolation=test', '--workers=1', '--tags=slow']);
      expect(result.tests, {'a': passed, 'b': passed, 'c': passed}, reason: result.combined);
      expect(fixture.runCounts(), {'main': _listingCalls + 3, 'a': 1, 'b': 1, 'c': 1});
    });

    test('with @TestOn', () async {
      final fixture = await Fixture.dart('hottest_declare_once_');
      addTearDown(fixture.dispose);
      fixture
        ..write('lib/runs.dart', Fixture.runsLibrary)
        ..write('test/a_test.dart', "@TestOn('vm')\nlibrary;\n\n$_mixedTags");

      final result = await fixture.run(['--isolation=test', '--workers=1']);
      expect(result.tests, {'a': passed, 'x': passed, 'b': passed, 'c': passed}, reason: result.combined);
      expect(fixture.runCounts(), {'main': _listingCalls + 4, 'a': 1, 'x': 1, 'b': 1, 'c': 1});
    });

    test('with test_on in dart_test.yaml', () async {
      final fixture = await Fixture.dart('hottest_declare_once_');
      addTearDown(fixture.dispose);
      fixture
        ..write('lib/runs.dart', Fixture.runsLibrary)
        ..write('dart_test.yaml', 'test_on: vm\n')
        ..write('test/a_test.dart', _mixedTags);

      final result = await fixture.run(['--isolation=test', '--workers=1']);
      expect(result.tests, {'a': passed, 'x': passed, 'b': passed, 'c': passed}, reason: result.combined);
      expect(fixture.runCounts(), {'main': _listingCalls + 4, 'a': 1, 'x': 1, 'b': 1, 'c': 1});
    });

    test('with tags in dart_test.yaml', () async {
      final fixture = await Fixture.dart('hottest_declare_once_');
      addTearDown(fixture.dispose);
      fixture
        ..write('lib/runs.dart', Fixture.runsLibrary)
        ..write('dart_test.yaml', 'tags:\n  slow:\n    timeout: 1m\n')
        ..write('test/a_test.dart', _mixedTags);

      final result = await fixture.run(['--isolation=test', '--workers=1']);
      expect(result.tests, {'a': passed, 'x': passed, 'b': passed, 'c': passed}, reason: result.combined);
      expect(fixture.runCounts(), {'main': _listingCalls + 4, 'a': 1, 'x': 1, 'b': 1, 'c': 1});
    });
  });

  test('--isolation=test finds tests that main() declares in another order', () async {
    final fixture = await Fixture.dart('hottest_declare_order_');
    addTearDown(fixture.dispose);
    fixture
      ..write('lib/runs.dart', Fixture.runsLibrary)
      ..write('test/a_test.dart', _otherOrderInIsolates);

    final result = await fixture.run(['--isolation=test', '--workers=1']);
    expect(result.tests, {'a': passed, 'b': failed}, reason: result.combined);
    // Each test declares the file again, as another one is at its position.
    expect(fixture.runCounts(), {'main': _listingCalls + 2 * 2, 'a': 1, 'b': 1});
  });

  test('--isolation=test --tags finds tests that main() declares in another order', () async {
    final fixture = await Fixture.dart('hottest_declare_order_tags_');
    addTearDown(fixture.dispose);
    fixture
      ..write('lib/runs.dart', Fixture.runsLibrary)
      ..write('test/a_test.dart', _otherOrderInIsolates);

    final result = await fixture.run(['--isolation=test', '--workers=1', '--tags=slow']);
    expect(result.tests, {'a': passed, 'b': failed}, reason: result.combined);
    // All tests are declared at once, so each test finds its own by name.
    expect(fixture.runCounts(), {'main': _listingCalls + 2, 'a': 1, 'b': 1});
  });

  test(
    '--tags and --exclude-tags select the tests of a Flutter project',
    tags: 'flutter',
    skip: skipWithoutFlutter,
    timeout: const Timeout.factor(4),
    () async {
      final fixture = await Fixture.flutter('hottest_tags_flutter_');
      addTearDown(fixture.dispose);
      fixture.write('test/mixed_test.dart', '''
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('fast', () {});
  test('slow', () {}, tags: 'slow');
  test('online', () {}, tags: ['slow', 'network']);
}
''');

      final result = await fixture.run(['--tags=slow', '--exclude-tags=network']);
      expect(result.tests, {'slow': passed}, reason: result.combined);

      final noMatch = await fixture.run(['--tags=slwo']);
      expect(noMatch.exitCode, 79, reason: noMatch.combined);
    },
  );
}
