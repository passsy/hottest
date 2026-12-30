import 'package:test/test.dart';

import 'src/e2e.dart';

/// Declares three tests and records each call of its `main()`.
const _threeTests = '''
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  recordRun('main');
  test('a', () {}, tags: 'slow');
  test('b', () {}, tags: 'slow');
  test('c', () {}, tags: 'slow');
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

  group('--isolation=test declares a test file once per test', () {
    Future<void> expectOneDeclarationPerTest({List<String> args = const [], String header = '', String? config}) async {
      final fixture = await Fixture.dart('hottest_declare_once_');
      addTearDown(fixture.dispose);
      fixture
        ..write('lib/runs.dart', Fixture.runsLibrary)
        ..write('test/a_test.dart', '$header$_threeTests');
      if (config != null) {
        fixture.write('dart_test.yaml', config);
      }

      final result = await fixture.run(['--isolation=test', '--workers=1', ...args]);
      expect(result.tests, {'a': passed, 'b': passed, 'c': passed}, reason: result.combined);
      expect(fixture.runCounts(), {'main': _listingCalls + 3});
    }

    test('without tag flags', () => expectOneDeclarationPerTest());

    test('with --tags', () => expectOneDeclarationPerTest(args: ['--tags=slow']));

    test('with @TestOn', () => expectOneDeclarationPerTest(header: "@TestOn('vm')\nlibrary;\n\n"));

    test('with test_on in dart_test.yaml', () => expectOneDeclarationPerTest(config: 'test_on: vm\n'));

    test('with tags in dart_test.yaml', () {
      return expectOneDeclarationPerTest(config: 'tags:\n  slow:\n    timeout: 1m\n');
    });
  });

  test('--isolation=test finds tests that main() declares in another order', () async {
    final fixture = await Fixture.dart('hottest_declare_order_');
    addTearDown(fixture.dispose);
    fixture
      ..write('lib/runs.dart', Fixture.runsLibrary)
      ..write('test/a_test.dart', '''
import 'dart:isolate';

import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  recordRun('main');
  // The isolate of a test is named after its file.
  final names = Isolate.current.debugName == 'main' ? ['a', 'b'] : ['b', 'a'];
  for (final name in names) {
    test(name, () => recordRun(name));
  }
}
''');

    final result = await fixture.run(['--isolation=test', '--workers=1']);
    expect(result.tests, {'a': passed, 'b': passed}, reason: result.combined);
    // Each test declares the file again, as another one is at its position.
    expect(fixture.runCounts(), {'main': _listingCalls + 2 * 2, 'a': 1, 'b': 1});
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
    },
  );
}
