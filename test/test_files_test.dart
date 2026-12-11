// A cold compile of a Flutter test takes longer than the default 30s on CI.
@Timeout.factor(4)
library;

import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/cli/watch.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/project/test_files.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';

void main() {
  test('names test/ files as before', () {
    expect(projectPath('test'), 'test');
    expect(projectPath('test/'), 'test');
    expect(projectPath('test/a_test.dart'), 'test/a_test.dart');
    expect(projectPath('./test/widgets/'), 'test/widgets');
  });

  test('takes test files and folders outside test/, like flutter test', () {
    expect(projectPath('e2e'), 'e2e');
    expect(projectPath('e2e/'), 'e2e');
    expect(projectPath('./e2e/flows/a_test.dart'), 'e2e/flows/a_test.dart');
    expect(projectPath('tool//b_test.dart'), 'tool/b_test.dart');
    expect(projectPath('e2e/flows/../a_test.dart'), 'e2e/a_test.dart');
  });

  test('refuses a path outside the project', () {
    for (final path in ['/tmp/a_test.dart', '../other/test', 'test/../../a_test.dart', 'C:/project/test']) {
      expect(
        () => projectPath(path),
        throwsA(isA<UsageException>().having((it) => it.message, 'message', contains('not in the project'))),
        reason: path,
      );
    }
  });

  test('refuses the whole project, which holds build output and packages too', () {
    for (final path in ['.', './', 'test/..']) {
      expect(
        () => projectPath(path),
        throwsA(isA<UsageException>().having((it) => it.message, 'message', contains('whole project'))),
        reason: path,
      );
    }
  });

  test('refuses an empty path', () {
    expect(
      () => projectPath(''),
      throwsA(isA<UsageException>().having((it) => it.message, 'message', contains('empty path'))),
    );
  });

  test('watchRoots watches test folders outside test/ without build/hottest or redundant subdirs', () {
    final sep = Platform.pathSeparator;
    String p(String relative) => '${sep}proj$sep${relative.replaceAll('/', sep)}';

    // Without any lib/ import, each non-package source directory is watched,
    // subdirectories collapse into their parent, and build/hottest is skipped.
    expect(
      watchRoots(
        [
          p('e2e/a_test.dart'),
          p('e2e/flows/b_test.dart'),
          p('helpers/util.dart'),
          p('build/hottest/entry.dart'),
          p('build/hottest/worker.dart'),
        ],
        packageRootOf: (_) => null,
        generatedDirectory: p('build/hottest'),
        extraDirectories: [p('assets/images')],
      ),
      {p('e2e'), p('helpers'), p('assets/images')},
    );

    // When a compiled source is in the project's lib/, the project root covers
    // its subdirectories so e2e/ and assets/ are not watched a second time.
    expect(
      watchRoots(
        [p('lib/app.dart'), p('e2e/a_test.dart'), p('build/hottest/entry.dart')],
        packageRootOf: (path) => path.startsWith(p('lib/')) ? '${sep}proj' : null,
        generatedDirectory: p('build/hottest'),
        extraDirectories: [p('assets/images')],
      ),
      {'${sep}proj'},
    );
  });

  test('configOf returns canonical project-relative paths, including for root-level tests', () {
    final previous = Directory.current;
    final temp = Directory.systemTemp.createTempSync('hottest_config_of_');
    try {
      File('${temp.path}/flutter_test_config.dart').writeAsStringSync('');
      File('${temp.path}/e2e/flutter_test_config.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync('');
      File('${temp.path}/test/flutter_test_config.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync('');
      Directory.current = temp;

      expect(configOf('a_test.dart'), 'flutter_test_config.dart');
      expect(configOf('other/b_test.dart'), 'flutter_test_config.dart');
      expect(configOf('e2e/flows/c_test.dart'), 'e2e/flutter_test_config.dart');
      expect(configOf('test/d_test.dart'), 'test/flutter_test_config.dart');
    } finally {
      Directory.current = previous;
      temp.deleteSync(recursive: true);
    }
  });

  test('Dart: runs tests outside test/ with reports, excludes, and failure labels', () async {
    final fixture = await Fixture.dart('hottest_outside_test_dart_');
    addTearDown(fixture.dispose);

    fixture
      ..write('e2e/flow_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('passes in e2e', () {
    expect(1 + 1, 2);
  });
}
''')
      ..write('e2e/skip_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('should be excluded', () {
    fail('excluded file ran');
  });
}
''')
      ..write('e2e/fail_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('reports project-relative path', () {
    expect(1, 2);
  });
}
''');

    final passing = await fixture.run([
      '--workers=1',
      '--exclude=./e2e/skip_test.dart',
      '--exclude=e2e/fail_test.dart',
      'e2e',
    ]);
    expect(passing.exitCode, 0, reason: passing.combined);
    expect(passing.suites, {'e2e/flow_test.dart'});
    expect(passing.tests, {'passes in e2e': passed});

    final failing = await fixture.run(['--workers=1', 'e2e/fail_test.dart']);
    expect(failing.exitCode, 1, reason: failing.combined);
    expect(failing.suites, {'e2e/fail_test.dart'});
    expect(failing.stdout, contains('✗ e2e/fail_test.dart "reports project-relative path"'));
    expect(failing.stdout, isNot(contains('test/e2e/fail_test.dart')));
  });

  test(
    'Flutter: e2e/ tests pick up e2e/flutter_test_config.dart, not test/',
    tags: 'flutter',
    skip: skipWithoutFlutter,
    () async {
      final fixture = await Fixture.flutter('hottest_outside_test_flutter_');
      addTearDown(fixture.dispose);

      fixture
        ..write('lib/config_marker.dart', "String activeConfig = 'none';\n")
        ..write('test/flutter_test_config.dart', '''
import 'dart:async';
import 'package:fixture/config_marker.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  activeConfig = 'test';
  await testMain();
}
''')
        ..write('e2e/flutter_test_config.dart', '''
import 'dart:async';
import 'package:fixture/config_marker.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  activeConfig = 'e2e';
  await testMain();
}
''')
        ..write('e2e/flow_test.dart', '''
import 'package:fixture/config_marker.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('uses closest flutter_test_config.dart', (tester) async {
    expect(activeConfig, 'e2e');
  });
}
''');

      final outcome = await fixture.run(['--workers=1', 'e2e']);
      expect(outcome.exitCode, 0, reason: outcome.combined);
      expect(outcome.suites, {'e2e/flow_test.dart'});
      expect(outcome.tests, {'uses closest flutter_test_config.dart': passed});
    },
  );
}
