// A cold compile of a Flutter test takes longer than the default 30s on CI.
@Timeout.factor(4)
library;

import 'package:test/test.dart';

import 'src/e2e.dart';

/// End-to-end tests of `hottest --watch` under file isolation: a saved
/// change hot reloads into the workers, the tests run again on the new code,
/// and every rerun starts each file with fresh statics.
void main() {
  test('Dart: hot reloads a change and reruns the tests on it', () async {
    final fixture = await Fixture.dart('hottest_watch_dart_');
    addTearDown(fixture.dispose);
    await _editReloadRerun(fixture, testImport: 'package:test/test.dart', testFunction: 'test');
  });

  test('Flutter: hot reloads a change and reruns the tests on it', tags: 'flutter', skip: skipWithoutFlutter, () async {
    final fixture = await Fixture.flutter('hottest_watch_flutter_');
    addTearDown(fixture.dispose);
    await _editReloadRerun(fixture, testImport: 'package:flutter_test/flutter_test.dart', testFunction: 'testWidgets');
  });
}

/// Edits a library under a running `hottest --watch` like a user, and reads
/// the summary of every run it starts.
Future<void> _editReloadRerun(Fixture fixture, {required String testImport, required String testFunction}) async {
  // testWidgets passes a tester, test nothing.
  final parameters = testFunction == 'testWidgets' ? '(tester)' : '()';
  fixture
    ..write('lib/answer.dart', 'int answer() {\n  return 1;\n}\n')
    ..write('test/answer_test.dart', '''
import 'package:fixture/answer.dart';
import '$testImport';

int runs = 0;

void main() {
  $testFunction('answers 2', $parameters async {
    expect(answer(), 2);
  });
  $testFunction('starts with fresh statics', $parameters async {
    expect(runs, 0);
    runs++;
  });
}
''');

  final watch = await fixture.watch(['--workers=1', 'test/answer_test.dart']);
  expect(await watch.nextSummary(), allOf(contains('✗ 1 failed'), contains('✓ 1 passed')), reason: watch.log);
  await watch.next('Watching ');

  fixture.write('lib/answer.dart', 'int answer() {\n  return 2;\n}\n');
  await watch.next('answer.dart: compiled in');
  expect(await watch.nextSummary(), allOf(isNot(contains('failed')), contains('✓ 2 passed')), reason: watch.log);

  // Enter reruns, in fresh engines or isolates that see the reloaded code.
  watch.send('');
  expect(await watch.nextSummary(), allOf(isNot(contains('failed')), contains('✓ 2 passed')), reason: watch.log);

  fixture.write('lib/answer.dart', 'int answer() {\n  return 3;\n}\n');
  await watch.next('answer.dart: compiled in');
  expect(await watch.nextSummary(), allOf(contains('✗ 1 failed'), contains('✓ 1 passed')), reason: watch.log);
  expect(watch.log, isNot(contains('Restarting workers')));

  expect(await watch.quit(), 0, reason: watch.log);
}
