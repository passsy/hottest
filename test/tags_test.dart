import 'package:hottest/src/compile/fingerprint.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';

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
''');

    final included = await fixture.run(['--tags=slow', '--tags=network']);
    expect(included.tests, {'remote download': passed}, reason: included.combined);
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
    }, reason: unfiltered.combined);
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
