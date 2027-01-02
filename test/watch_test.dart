// A cold compile of a Flutter test takes longer than the default 30s on CI.
@Timeout.factor(4)
library;

import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/project/file_comments.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';
import 'src/hottest_binary.dart';

/// End-to-end tests of `hottest --watch` under file isolation: a saved
/// change hot reloads into the workers, the tests run again on the new code,
/// and every rerun starts each file with fresh statics.
void main() {
  test('a fixed setUpAll leaves the summary and loses its log', () async {
    final fixture = await Fixture.dart('hottest_watch_setup_');
    addTearDown(fixture.dispose);
    fixture
      ..write('lib/a.dart', 'bool ready() => false;\n')
      ..write('test/a_test.dart', '''
import 'package:fixture/a.dart';
import 'package:test/test.dart';

void main() {
  setUpAll(() {
    if (!ready()) throw StateError('broken');
  });
  test('a', () {});
}
''');
    List<File> setUpLogs() => Directory(
      '${fixture.root}/build/hottest/failures',
    ).listSync().whereType<File>().where((file) => file.path.contains('__setUpAll_')).toList();

    final watch = await fixture.watch(['--workers=1']);
    expect(await watch.next('  done: '), contains('1 setUpAll failed'));
    await watch.next('Watching ');
    expect(setUpLogs(), hasLength(1), reason: watch.log);

    fixture.write('lib/a.dart', 'bool ready() => true;\n');
    expect(await watch.nextSummary(passed: 1), isNot(contains('setUpAll failed')));
    expect(setUpLogs(), isEmpty, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  for (final isolation in ['file', 'test']) {
    test('a hanging setUpAll after hot reload still blocks its group once with --isolation=$isolation', () async {
      final fixture = await Fixture.dart('hottest_watch_hang_${isolation}_');
      addTearDown(fixture.dispose);
      final attempts = File('${fixture.temp.resolveSymbolicLinksSync()}/attempts');
      fixture
        ..write('lib/hang.dart', 'bool shouldHang() => false;\n')
        ..write('test/hang_test.dart', '''
import 'dart:async';
import 'dart:io';
import 'package:fixture/hang.dart';
import 'package:test/test.dart';

void main() {
  group('hanging', () {
    setUpAll(() async {
      if (!shouldHang()) return;
      File(r'${attempts.path}').writeAsStringSync('x', mode: FileMode.append);
      await Completer<void>().future;
    });
    test('one', () {});
    test('two', () {});
    test('three', () {});
  }, timeout: const Timeout(Duration(milliseconds: 300)));
  test('sibling', () {});
}
''');
      final watch = await fixture.watch(['--workers=1', '--isolation=$isolation', 'test/hang_test.dart']);
      await watch.nextSummary(passed: 4);
      await watch.next('Watching ');

      fixture.write('lib/hang.dart', 'bool shouldHang() => true;\n');
      await watch.next(RegExp(r'hang\.dart changed \(compiled in \d+ms, reloaded in \d+ms\)'));
      final done = await watch.next('  done: ');
      expect(done, contains('1 passed'), reason: watch.log);
      expect(done, contains('3 skipped'), reason: watch.log);
      expect(done, contains('1 setUpAll failed'), reason: watch.log);
      expect(attempts.readAsStringSync(), 'x', reason: watch.log);
      expect(watch.log, isNot(contains(RegExp('restart', caseSensitive: false))));
      expect(await watch.quit(), 0, reason: watch.log);
    });
  }

  test('`${FileComment.parallel.text}` in a save that does not compile waits for the next one that does', () async {
    final fixture = await Fixture.dart('hottest_watch_parallel_');
    addTearDown(fixture.dispose);
    // Outside the project, a change there reruns nothing.
    final workers = Directory('${fixture.temp.path}/workers');
    const file = 'test/parallel_test.dart';
    final source =
        '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  tearDownAll(() {});
  for (int i = 0; i < 4; i++) {
    test('\$i', () async {
      File(r'${workers.path}/' '\$pid').createSync(recursive: true);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
  }
}
''';
    int takeWorkers() {
      final count = workers.listSync().length;
      workers.deleteSync(recursive: true);
      return count;
    }

    fixture.write(file, source);
    final watch = await fixture.watch(['--workers=2', '--isolation=test', file]);
    await watch.nextSummary(passed: 4);
    await watch.next('Watching ');
    expect(takeWorkers(), 1);

    fixture.write(file, '${FileComment.parallel.text}\n$source void broken() => missing();\n');
    await watch.next('compile failed');
    watch.send('');
    await watch.next('old code, the last change does not compile');
    expect(takeWorkers(), 1, reason: watch.log);

    fixture.write(file, '${FileComment.parallel.text}\n$source');
    await watch.nextSummary(passed: 4);
    expect(takeWorkers(), 2, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('`${FileComment.parallel.text}` applies from the save that adds it', () async {
    final fixture = await Fixture.dart('hottest_watch_parallel_');
    addTearDown(fixture.dispose);
    // Outside the project, a change there reruns nothing.
    final setUps = File('${fixture.temp.path}/setups');
    final source =
        '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  setUpAll(() => File(r'${setUps.path}').writeAsStringSync('x', mode: FileMode.append));
  test('a', () {});
  test('b', () {});
  test('c', () {});
}
''';
    int takeSetUps() {
      final count = setUps.lengthSync();
      setUps.deleteSync();
      return count;
    }

    fixture.write('test/parallel_test.dart', source);
    final watch = await fixture.watch(['--workers=2', 'test/parallel_test.dart']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');
    expect(takeSetUps(), 1);

    fixture.write('test/parallel_test.dart', '${FileComment.parallel.text}\n$source');
    await watch.nextSummary(passed: 3);
    expect(takeSetUps(), 3, reason: watch.log);

    fixture.write('test/parallel_test.dart', source);
    await watch.nextSummary(passed: 3);
    expect(takeSetUps(), 1, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('watch reports unavailable annotations and discovers prefixed annotations after a save', () async {
    final fixture = await Fixture.dart('hottest_watch_annotations_');
    addTearDown(fixture.dispose);
    final blocked = File('${fixture.cache}/hottest/analysis')..createSync(recursive: true);
    fixture.write('test/a_test.dart', '''
import 'package:test/test.dart';
void main() => test('a', () {});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');

    // This file must never reach the VM compiler.
    fixture.write('test/browser_test.dart', '''
@t.TestOn('browser')
library;
import 'package:test/test.dart' as t;
void main() => missing();
''');
    await watch.next('Cannot read test annotations in test/browser_test.dart');
    blocked.deleteSync();
    fixture.write('test/skipped_test.dart', '''
@t.Skip()
library;
import 'package:test/test.dart' as t;
void main() => t.test('skipped', () => t.fail('should be skipped'));
''');
    await watch.next('Test files were added');
    await watch.next('done: ✓ 1 passed  ○ 1 skipped');
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('in a pipe, a run is short and ends with what changed', () async {
    final fixture = await Fixture.dart('hottest_watch_log_');
    addTearDown(fixture.dispose);
    fixture
      ..write('lib/a.dart', 'int a() => 1;\nint b() => 1;\n')
      ..write('test/a_test.dart', '''
import 'package:fixture/a.dart';
import 'package:test/test.dart';

void main() {
  test('a', () => expect(a(), 2));
  test('b', () => expect(b(), 2));
  test('c', () => expect(a(), lessThan(3)));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1, failed: 2);
    expect(watch.log, contains('✗ test/a_test.dart:5 "a"'));
    final path = RegExp(r'build/hottest/failures/\S+__a_\w+\.log').firstMatch(watch.log)![0]!;
    expect(File('${fixture.root}/$path').readAsStringSync(), allOf(contains('Expected: <2>'), contains('#0')));
    // Without the errors and hints for a keyboard.
    for (final noise in ['Expected', '#0', 'Enter', 'cores', 'fixed', '\x1B']) {
      expect(watch.log.split('Watch started').last, isNot(contains(noise)));
    }
    await watch.next('Watching ');

    // A one-shot run links its own log and leaves those of other tests alone.
    final result = await Process.run(
      Platform.resolvedExecutable,
      [...await HottestBinary.command, '--name=b'],
      workingDirectory: fixture.root,
      environment: fixture.localEnvironment,
      includeParentEnvironment: false,
      stdoutEncoding: utf8,
    );
    expect(result.exitCode, 1, reason: '${result.stderr}');
    expect(result.stdout, contains(RegExp(r'build/hottest/failures/\S+__b_\w+\.log')));
    expect(File('${fixture.root}/$path').readAsStringSync(), contains('Expected: <2>'));

    fixture.write('lib/a.dart', 'int a() => 3;\nint b() => 2;\n');
    await watch.next('fixed: 1 in test/a_test.dart');
    await watch.next('still failing: 1 in test/a_test.dart');
    await watch.next('new failures: 1 in test/a_test.dart');
    expect(await watch.nextSummary(passed: 1, failed: 2), endsWith('  => 2 of 3 tests fail'));

    fixture.write('lib/a.dart', 'int a() => ;\n');
    await watch.next('done: compile failed');
    expect(await watch.quit(), 0, reason: watch.log);
    await watch.next('  stopped');
  });

  test('--live=log prints the errors of a failure too', () async {
    final fixture = await Fixture.dart('hottest_watch_log_');
    addTearDown(fixture.dispose);
    fixture.write('test/a_test.dart', '''
import 'package:test/test.dart';
void main() => test('a', () => expect(1, 2));
''');
    final watch = await fixture.watch(['--workers=1', '--live=log']);
    await watch.next('✗ test/a_test.dart:2 "a"');
    await watch.next('  Expected: <2>');
    await watch.next('  build/hottest/failures/');
    await watch.next('  done: ');
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('in a pipe, tests with the same name count each', () async {
    final fixture = await Fixture.dart('hottest_watch_names_');
    addTearDown(fixture.dispose);
    fixture
      ..write('lib/a.dart', 'int a() => 1;\nint b() => 2;\n')
      ..write('test/a_test.dart', '''
import 'package:fixture/a.dart';
import 'package:test/test.dart';

void main() {
  tearDownAll(() => throw StateError('broken'));
  test('same', () => expect(a(), 2));
  test('same', () => expect(b(), 2));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    expect(await watch.nextSummary(passed: 1, failed: 2), endsWith('  => 1 of 2 tests fail, 1 tearDownAll failed'));
    expect(watch.log, contains('✗ test/a_test.dart "(tearDownAll)"\n  build/hottest/failures/'));
    await watch.next('Watching ');

    fixture.write('lib/a.dart', 'int a() => 2;\nint b() => 1;\n');
    await watch.next('fixed: 1 in test/a_test.dart');
    await watch.next('new failures: 1 in test/a_test.dart');
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('Dart: hot reloads a change and reruns the tests on it', () async {
    final fixture = await Fixture.dart('hottest_watch_dart_');
    addTearDown(fixture.dispose);
    await _editReloadRerun(fixture, testImport: 'package:test/test.dart', testFunction: 'test');
  });

  test('keeps watching while the pubspec has no name', () async {
    final fixture = await Fixture.dart('hottest_watch_pubspec_');
    addTearDown(fixture.dispose);
    fixture.write('test/a_test.dart', '''
import 'package:test/test.dart';

void main() => test('a', () {});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.next(RegExp(r'^\d\d:\d\d:\d\d  Watch started$'));
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');

    fixture.write('pubspec.yaml', '');
    watch.send('');
    await watch.next('  Rerun requested');
    await watch.nextSummary(passed: 1);
    // The prompt after the run is the one that needs the name.
    watch.send('');
    await watch.nextSummary(passed: 1);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('Dart: watches test files outside test/ with no test/ folder or lib/ import', () async {
    final fixture = await Fixture.dart('hottest_watch_outside_test_');
    addTearDown(fixture.dispose);
    fixture.write('e2e/flow_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('e2e flow', () {
    expect(1, 2);
  });
}
''');

    final watch = await fixture.watch(['--workers=1', 'e2e']);
    await watch.nextSummary(failed: 1, passed: 0);
    await watch.next('Watching ');

    fixture.write('e2e/flow_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('e2e flow', () {
    expect(2, 2);
  });
}
''');
    await watch.next(RegExp(r'^\d\d:\d\d:\d\d  flow_test\.dart changed \(compiled in \d+ms, reloaded in \d+ms\)$'));
    await watch.nextSummary(passed: 1);
    expect(watch.log, isNot(contains(RegExp('restart', caseSensitive: false))));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('Flutter: hot reloads a change and reruns the tests on it', tags: 'flutter', skip: skipWithoutFlutter, () async {
    final fixture = await Fixture.flutter('hottest_watch_flutter_');
    addTearDown(fixture.dispose);
    await _editReloadRerun(fixture, testImport: 'package:flutter_test/flutter_test.dart', testFunction: 'testWidgets');
  });

  test(
    'Flutter: --isolate-fonts drops the fonts of the run before',
    () async {
      final fixture = await Fixture.flutter('hottest_watch_fonts_');
      addTearDown(fixture.dispose);
      String fonts({required bool load}) =>
          '''
import 'dart:io';
import 'dart:ui';

Future<void> loadAllAppFonts() async {
  final artifacts = File(Platform.resolvedExecutable).parent.parent.parent;
  final roboto = File('\${artifacts.path}/material_fonts/Roboto-Regular.ttf');
  if ($load) await loadFontFromList(roboto.readAsBytesSync(), fontFamily: 'Config');
}
''';
      String config({required bool load}) =>
          '''
import 'dart:async';
import 'package:fixture/fonts.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  if ($load) await loadAllAppFonts();
  await testMain();
}
''';
      fixture
        ..write('lib/fonts.dart', fonts(load: true))
        ..write('test/flutter_test_config.dart', config(load: true))
        ..write('test/font_test.dart', '''
import 'dart:io';
import 'dart:ui';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('draws squares', () {
    for (final family in ['Config', 'File']) {
      final builder = ParagraphBuilder(ParagraphStyle(fontFamily: family, fontSize: 10))..addText('Hello');
      final paragraph = builder.build()..layout(const ParagraphConstraints(width: 1000));
      expect(paragraph.maxIntrinsicWidth, 50, reason: family);
    }
  });
  test('loads a font', () async {
    final artifacts = File(Platform.resolvedExecutable).parent.parent.parent;
    final roboto = File('\${artifacts.path}/material_fonts/Roboto-Regular.ttf');
    await loadFontFromList(roboto.readAsBytesSync(), fontFamily: 'File');
  });
}
''');

      final watch = await fixture.watch(['--workers=1', '--isolate-fonts', 'test/font_test.dart']);
      await watch.nextSummary(failed: 1, passed: 1);
      await watch.next('Watching ');

      // The config calls it from another library.
      fixture.write('lib/fonts.dart', fonts(load: false));
      await watch.nextSummary(passed: 2);
      fixture.write('lib/fonts.dart', fonts(load: true));
      await watch.nextSummary(failed: 1, passed: 1);
      fixture.write('test/flutter_test_config.dart', config(load: false));
      await watch.nextSummary(passed: 2);
      expect(watch.log, isNot(contains(RegExp('restart', caseSensitive: false))));

      // The last test of the run before loaded a font. Both names match.
      watch.send('s');
      await watch.nextSummary(passed: 2, filter: 's');
      expect(await watch.quit(), 0, reason: watch.log);
    },
    tags: 'flutter',
    skip: skipWithoutFlutter,
  );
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

  final watch = await fixture.watch(['--workers=1', '--timeline-path=reports/watch.html', 'test/answer_test.dart']);
  final timeline = File('${fixture.root}/reports/watch.html');
  await watch.nextSummary(failed: 1, passed: 1);
  expect(timeline.readAsStringSync(), contains('starts with fresh statics'));
  await watch.next('Watching ');

  // Each edit hot reloads into the running workers, a restart of the watch
  // session would run the new code too, without any reload.
  fixture.write('lib/answer.dart', 'int answer() {\n  return 2;\n}\n');
  await watch.next(RegExp(r'^\d\d:\d\d:\d\d  answer\.dart changed \(compiled in \d+ms, reloaded in \d+ms\)$'));
  await watch.nextSummary(passed: 2);

  // A name filter typed in reruns, in fresh engines or isolates that see the
  // reloaded code. The filter in the summary tells this run from a rerun of
  // the save above.
  watch.send('starts with fresh statics');
  await watch.nextSummary(passed: 1, filter: 'starts with fresh statics');
  watch.send('answers');
  await watch.next('  Filter "answers" requested');
  await watch.nextSummary(passed: 1, filter: 'answers');
  expect(timeline.readAsStringSync(), isNot(contains('starts with fresh statics')));
  expect(timeline.readAsStringSync(), contains('answers 2'));

  fixture.write('lib/answer.dart', 'int answer() {\n  return 3;\n}\n');
  await watch.next(RegExp(r'^\d\d:\d\d:\d\d  answer\.dart changed \(compiled in \d+ms, reloaded in \d+ms\)$'));
  await watch.nextSummary(failed: 1, passed: 0, filter: 'answers');
  // Back to all tests.
  watch.send('a');
  await watch.next('  All tests requested');
  await watch.nextSummary(failed: 1, passed: 1);
  expect(watch.log, isNot(contains(RegExp('restart', caseSensitive: false))));
  expect(RegExp('Watching ').allMatches(watch.log), hasLength(1), reason: watch.log);

  expect(await watch.quit(), 0, reason: watch.log);
}
