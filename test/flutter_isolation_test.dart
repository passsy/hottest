// A cold compile of a Flutter test takes longer than the default 30s on CI.
@Timeout.factor(4)
@Tags(['flutter'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'src/e2e.dart';

/// End-to-end tests of the Flutter path, where each file runs in a
/// lightweight engine that flutter_tester's `Spawn` starts: hottest never
/// reports a failing, hanging, crashed or skipped test as passed, never
/// drops a result, tells flaky tests from failures, and keeps coverage
/// accurate across retries. The Dart counterpart is isolation_test.dart.
/// No test was reported flaky, in a `⚠ flaky:` header or the summary.
final _noFlaky = isNot(matches(RegExp(r'flaky:|\d+ flaky')));

void main() {
  group('Flutter', skip: skipWithoutFlutter, () {
    late Fixture fixture;

    setUpAll(() async {
      fixture = await Fixture.flutter('hottest_flutter_isolation_');
      // In setUpAll, it runs after the last test of the group.
      addTearDown(fixture.dispose);
      _writeTests(fixture);
    });

    test('file retries recycle the process even within a single file', () async {
      const file = 'test/retry_recycle_test.dart';
      fixture.write(file, '''
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() {
    File('retry_pids').writeAsStringSync('\$pid\\n', mode: FileMode.append);
  });
  for (var i = 0; i < 202; i++) {
    test('retry \$i', () => fail('intentional'));
  }
}
''');
      final run = await fixture.run(['--workers=1', '--isolation=file', file]);
      expect(run.exitCode, 1, reason: run.combined);
      expect(run.tests, {for (var i = 0; i < 202; i++) 'retry $i': failed});
      final processes = File('${fixture.root}/retry_pids').readAsLinesSync();
      expect(processes, hasLength(203)); // One file engine and 202 retries.
      expect(processes.toSet().length, greaterThan(1));
      for (final pid in processes.toSet()) {
        expect(processes.where((id) => id == pid).length, lessThanOrEqualTo(200));
      }
    });

    test('each part of a parallel file gets an engine with its own setup', () async {
      const file = 'test/parallel_parts_test.dart';
      fixture.write(file, '''
// hottest: parallel
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

int testsInEngine = 0;
void main() {
  void log(String line) => File('parallel_log').writeAsStringSync('\$line\\n', mode: FileMode.append);
  setUpAll(() => log('setUpAll'));
  tearDownAll(() => log('tearDownAll \$testsInEngine'));
  for (int i = 0; i < 40; i++) {
    testWidgets('part \$i', (tester) async => testsInEngine++);
  }
}
''');
      final run = await fixture.run(['--workers=1', file]);
      expect(run.exitCode, 0, reason: run.combined);
      expect(run.tests, {for (int i = 0; i < 40; i++) 'part $i': passed});
      final log = File('${fixture.root}/parallel_log').readAsLinesSync();
      expect(log.where((it) => it == 'setUpAll'), hasLength(32));
      // On one worker, each part is taken down before the next one starts.
      expect([for (final (i, line) in log.indexed) line == 'setUpAll' == i.isEven], everyElement(isTrue));
      expect(log.where((it) => it == 'tearDownAll 2'), hasLength(8));
    });

    test('engine recycling starts exactly one replacement per retired worker', () async {
      const file = 'test/recycle_test.dart';
      const count = 202;
      fixture
        ..write('lib/recycle.dart', '''
int first() => 1;
int last() => 2;
int cleanup() => 3;
''')
        ..write(file, '''
import 'package:fixture/recycle.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDownAll(() => expect(cleanup(), 3));
  for (var index = 0; index < $count; index++) {
    test('engine \$index', () {
      if (index == 0) expect(first(), 1);
      if (index == $count - 1) expect(last(), 2);
    });
  }
}
''')
        ..write(
          'build/hottest/timings.json',
          jsonEncode({
            'version': 1,
            'files': {file: List.filled(count, 3000)},
          }),
        );
      final run = await Process.run(
        Platform.resolvedExecutable,
        [
          '--packages=${File('.dart_tool/package_config.json').absolute.path}',
          fixture.hottest,
          '--workers=1',
          '--isolation=test',
          '--isolate-fonts',
          '--coverage',
          file,
        ],
        workingDirectory: fixture.root,
        environment: {...fixture.environment, 'HOTTEST_RESOURCES': fixture.root},
      );
      expect(run.exitCode, 0, reason: '${run.stdout}\n${run.stderr}');
      final report = jsonDecode(File('${fixture.root}/resources.json').readAsStringSync()) as Map;
      final meta = report['meta'] as Map;
      final samples = (report['samples'] as List).cast<Map>();
      expect(meta['totalMemoryBytes'], greaterThan(0));
      expect(samples, isNotEmpty);
      expect(meta['minAvailableMemoryBytes'], isA<int>());
      expect(samples.first['availableMemoryBytes'], isA<int>());
      if (Platform.isMacOS) {
        expect(meta['memoryPressureCounts'], isA<Map>());
        expect(samples.first['memoryPressure'], isA<String>());
      }
      expect(report['tests'], hasLength(count));
      final workers = (report['tests'] as List).cast<Map>().map((entry) => entry['worker'] as int).toSet();
      expect(workers.length, greaterThan(1));
      final lcov = File('${fixture.root}/coverage/lcov.info').readAsStringSync();
      expect(lcov, contains('SF:lib/recycle.dart\nDA:1,1\nDA:2,1\nDA:3,${workers.length}\nLF:3\nLH:3\n'));
      expect(workers, orderedEquals(List.generate(workers.length, (index) => index)));
    });

    test('a file without its own setUpAll is shared before its first test ends under --isolation=test', () async {
      const file = 'test/shared_test.dart';
      fixture.write(file, r'''
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (int i = 0; i < 2; i++) {
    test('meets the other worker $i', () async {
      final dir = Directory('shared-workers')..createSync();
      File('${dir.path}/$pid').createSync();
      final elapsed = Stopwatch()..start();
      while (dir.listSync().length < 2 && elapsed.elapsed < const Duration(seconds: 20)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(dir.listSync(), hasLength(2));
    });
  }
}
''');
      final run = await fixture.run(['--isolation=test', '--workers=2', file]);
      expect(run.exitCode, 0, reason: run.combined);
    });

    /// Per-file isolation, the default, and `--isolation=test`.
    const modes = {
      'file isolation': <String>[],
      '--isolation=test': ['--isolation=test'],
    };

    for (final MapEntry(key: mode, value: modeArgs) in modes.entries) {
      group(mode, () {
        Future<RunOutcome> run(List<String> args) => fixture.run([...modeArgs, '--workers=1', ...args]);

        test('a failing test fails with exit 1, the passing test of its file passes', () async {
          final run_ = await run(['test/failing_test.dart']);
          expect(run_.exitCode, 1, reason: run_.combined);
          expect(run_.tests, {'passes': passed, 'widget test fails': failed});
        });

        test('a failing test whose retry calls markTestSkipped stays failed', () async {
          fixture
            ..delete('.fail_then_skip_marker')
            ..runCounts();
          final run_ = await run(['test/fail_then_skip_test.dart']);
          expect(run_.exitCode, 1, reason: run_.combined);
          expect(run_.tests, {'fails then skips on retry': failed});
          // File isolation reruns the failure, which then skips itself.
          // Per-test isolation runs every test once.
          expect(fixture.runCounts(), {'failed': 1, if (!modeArgs.contains('--isolation=test')) 'skipped': 1});
        });

        test('skip: and markTestSkipped are skipped, never passed or dropped', () async {
          final run_ = await run(['test/skipped_test.dart']);
          expect(run_.exitCode, 0, reason: run_.combined);
          expect(run_.tests, {
            'passing test': passed,
            'statically skipped': skipped,
            'statically skipped widget test': skipped,
            'runtime skipped': skipped,
            'runtime skipped widget test': skipped,
          });
        });

        test('a hanging test times out and fails', () async {
          final run_ = await run(['test/timeout_test.dart']);
          expect(run_.exitCode, 1, reason: run_.combined);
          expect(run_.tests, {'fast pass': passed, 'stalls forever': failed});
        });

        test('a test that kills its engine fails fast, the next test of its file still runs', () async {
          final run_ = await run(['test/kill_engine_test.dart']);
          expect(run_.exitCode, 1, reason: run_.combined);
          // The test waits 10 minutes after the kill. Had hottest missed
          // that the engine ended, it would have waited for its hang limit.
          // The test's own time leaves out compiles and startup.
          expect(run_.durations['kills its own engine'], lessThan(const Duration(seconds: 10)), reason: run_.combined);
          expect(run_.tests, {'kills its own engine': failed, 'subsequent test still runs': passed});
        });

        test('MaterialApp initialRoute and the default route do not leak between files', () async {
          final run_ = await run(['test/initial_route_test.dart', 'test/default_route_test.dart']);
          expect(run_.exitCode, 0, reason: run_.combined);
          expect(run_.stdout, _noFlaky);
          expect(run_.tests, {
            'shows the initialRoute': passed,
            'starts at / and pushes a named route': passed,
            'starts at the home route': passed,
          });
        });

        test('statics and Directory.current start fresh in every file', () async {
          final run_ = await run(['test/statics_a_test.dart', 'test/statics_b_test.dart']);
          expect(run_.exitCode, 0, reason: run_.combined);
          expect(run_.stdout, _noFlaky);
          expect(run_.tests, {'a sees fresh statics': passed, 'b sees fresh statics': passed});
        });

        test('loading custom fonts reuses workers by default and recycles with --isolate-fonts', () async {
          // Make both font tests fit in one warm batch, regardless of host speed.
          void resetFontRun() {
            fixture
              ..delete('.font_a_pids')
              ..delete('.font_b_pid')
              ..write(
                'build/hottest/timings.json',
                '{"version":1,"files":{"test/font_loader_a_test.dart":[1,1],"test/font_loader_b_test.dart":[1]}}',
              );
          }

          resetFontRun();
          final shared = await run(['test/font_loader_a_test.dart', 'test/font_loader_b_test.dart']);
          expect(shared.exitCode, 0, reason: shared.combined);
          expect(shared.stdout, _noFlaky);
          final sharedAPids = File('${fixture.root}/.font_a_pids').readAsLinesSync().toSet();
          final sharedBPid = File('${fixture.root}/.font_b_pid').readAsStringSync().trim();
          expect(sharedAPids, hasLength(1), reason: 'workers stay warm across font loads by default');
          expect(sharedBPid, sharedAPids.single, reason: 'workers are not recycled for fonts without --isolate-fonts');

          resetFontRun();
          final isolated = await run([
            '--isolate-fonts',
            'test/font_loader_a_test.dart',
            'test/font_loader_b_test.dart',
          ]);
          expect(isolated.exitCode, 0, reason: isolated.combined);
          expect(isolated.stdout, _noFlaky);
          expect(isolated.tests, {
            'loads a custom font (first)': passed,
            'loads a custom font (second)': passed,
            'runs in a clean worker without the custom font': passed,
          });
          final aPids = File('${fixture.root}/.font_a_pids').readAsLinesSync().toSet();
          final bPid = File('${fixture.root}/.font_b_pid').readAsStringSync().trim();
          final perFile = !modeArgs.contains('--isolation=test');
          expect(
            aPids,
            hasLength(perFile ? 1 : 2),
            reason: perFile
                ? 'tests of the same font-loading file share one engine under --isolation=file'
                : 'every test gets a recycled worker with clean FontCollection under per-test isolation',
          );
          expect(
            aPids,
            isNot(contains(bPid)),
            reason: 'another file must get a recycled worker with clean FontCollection',
          );
        });

        for (final configFirst in [true, false]) {
          final order = configFirst ? 'after' : 'before';
          test('--isolate-fonts keeps fonts of a flutter_test_config.dart from the files $order it', () async {
            const withConfig = ['test/config_fonts/a_test.dart', 'test/config_fonts/b_test.dart'];
            const plain = 'test/without_config_fonts_test.dart';
            const pids = ['.config_font_pids', '.config_a_pid', '.config_b_pid'];
            pids.forEach(fixture.delete);
            // The longest file runs first.
            fixture.write(
              'build/hottest/timings.json',
              jsonEncode({
                'version': 1,
                'files': {
                  for (final file in withConfig) file: [if (configFirst) 900 else 100],
                  plain: [500],
                },
              }),
            );
            final isolated = await run(['--isolate-fonts', ...withConfig, plain]);
            expect(isolated.exitCode, 0, reason: isolated.combined);
            expect(isolated.stdout, _noFlaky);
            expect(isolated.tests, hasLength(3));
            String pid(String name) => File('${fixture.root}/$name').readAsStringSync().trim();
            expect(pid('.config_a_pid'), pid('.config_b_pid'), reason: 'files with the same config share a worker');
          });
        }

        test('--isolate-fonts keeps fonts from later files wherever a file loads them', () async {
          // Each file checks that it sees no fonts but its own.
          const files = [
            'test/fonts_in_config/a_test.dart',
            'test/fonts_in_custom_binding/a_test.dart',
            'test/fonts_in_main_test.dart',
            'test/fonts_without_binding_test.dart',
            'test/fonts_in_tear_down_all_test.dart',
            'test/no_fonts_test.dart',
          ];
          // The longest file runs first.
          fixture.write(
            'build/hottest/timings.json',
            jsonEncode({
              'version': 1,
              'files': {
                for (final (i, file) in files.indexed) file: [900 - i * 100],
              },
            }),
          );
          final isolated = await run(['--isolate-fonts', ...files]);
          expect(isolated.exitCode, 0, reason: isolated.combined);
          expect(isolated.stdout, _noFlaky);
          expect(isolated.tests, {
            'config': passed,
            'custom binding': passed,
            'main': passed,
            'without binding': passed,
            'tearDownAll': passed,
            'no fonts': passed,
          });

          // Quick tests, so the worker gets all of the file at once.
          const killing = 'test/fonts_then_kill_test.dart';
          fixture
            ..runCounts()
            ..write('build/hottest/timings.json', '{"version":1,"files":{"$killing":[1,1,1]}}');
          final killed = await run(['--isolate-fonts', '--coverage', killing]);
          expect(killed.exitCode, 1, reason: killed.combined);
          expect(killed.stdout, _noFlaky);
          expect(killed.tests, {'loads a font, kills its engine': failed, 'runs without the font': passed});
          expect(fixture.runCounts(), {'runs without the font': 1});

          // No other worker adds the code that never ran.
          final killedLast = await run(['--isolate-fonts', '--coverage', '--name', 'kills its engine', killing]);
          expect(killedLast.tests, {'loads a font, kills its engine': failed});
          expect(
            File('${fixture.root}/coverage/lcov.info').readAsStringSync(),
            contains('SF:lib/state.dart\nDA:5,0'),
            reason: 'coverage also lists code that never ran',
          );

          final killedInTearDown = await run([
            '--isolate-fonts',
            'test/fonts_then_kill_in_tear_down_all_test.dart',
            'test/no_fonts_test.dart',
          ]);
          expect(killedInTearDown.exitCode, 0, reason: killedInTearDown.combined);
          expect(killedInTearDown.stdout, _noFlaky);
          expect(killedInTearDown.tests, {'kills in tearDownAll': passed, 'no fonts': passed});

          final shared = await run(files);
          expect(shared.exitCode, 1, reason: shared.combined);
          expect(shared.tests['no fonts'], failed, reason: 'without --isolate-fonts the fonts leak');
        });
      });
    }

    group('flaky check', () {
      test('a first test that fails once and passes on its rerun is flaky, and passes', () async {
        fixture
          ..delete('.flaky_first_marker')
          ..runCounts();
        final run = await fixture.run(['--isolation=file', '--workers=1', 'test/flaky_first_test.dart']);
        expect(run.exitCode, 0, reason: run.combined);
        expect(run.tests, {'fails once': passed, 'passes': passed});
        expect(run.stdout, contains('flaky: test/flaky_first_test.dart "fails once"'));
        expect(run.stdout, contains('passed on a rerun in a fresh engine'));
        expect(run.stdout, contains('⚠ 1 flaky'));
        expect(fixture.runCounts(), {'fails once': 2, 'passes': 1});
      });

      test('a test that fails after earlier tests of its file and passes alone still fails', () async {
        fixture.runCounts();
        final run = await fixture.run(['--isolation=file', '--workers=1', 'test/intra_file_test.dart']);
        expect(run.exitCode, 1, reason: run.combined);
        expect(run.tests, {'pollutes a static': passed, 'fails after it, passes alone': failed});
        expect(run.stdout, _noFlaky);
        expect(run.stdout, contains('passed alone in a fresh engine'));
        expect(fixture.runCounts(), {'pollutes a static': 1, 'fails after it, passes alone': 2});
      });

      test('--isolate-fonts reruns a failed test without the fonts of earlier tests of its file', () async {
        final run = await fixture.run(['--isolate-fonts', '--workers=1', 'test/fonts_in_file_test.dart']);
        expect(run.exitCode, 1, reason: run.combined);
        expect(run.tests, {'loads a font': passed, 'fails with it, passes alone': failed});
        expect(run.stdout, contains('passed alone in a fresh engine'));
      });

      test('a test that fails alone too is a failure, every test runs at most twice', () async {
        fixture.runCounts();
        final run = await fixture.run(['--isolation=file', '--workers=1', 'test/broken_test.dart']);
        expect(run.exitCode, 1, reason: run.combined);
        expect(run.tests, {for (var i = 0; i < 4; i++) 'broken $i': failed});
        expect(run.stdout, _noFlaky);
        expect(run.stdout, isNot(contains('passed alone')));
        expect(fixture.runCounts(), {for (var i = 0; i < 4; i++) 'broken $i': 2});
      });

      test('--isolation=test runs every test once and reports a test that relies on an earlier one', () async {
        fixture.runCounts();
        final perFile = await fixture.run(['--workers=1', 'test/order_dependent_test.dart']);
        expect(perFile.exitCode, 0, reason: perFile.combined);
        expect(perFile.tests, {'sets state': passed, 'relies on state': passed});
        expect(fixture.runCounts(), {'sets state': 1, 'relies on state': 1});

        final perTest = await fixture.run(['--isolation=test', '--workers=1', 'test/order_dependent_test.dart']);
        expect(perTest.exitCode, 1, reason: perTest.combined);
        expect(perTest.tests, {'sets state': passed, 'relies on state': failed});
        expect(fixture.runCounts(), {'sets state': 1, 'relies on state': 1});

        fixture.runCounts();
        final broken = await fixture.run(['--isolation=test', '--workers=1', 'test/broken_test.dart']);
        expect(broken.exitCode, 1, reason: broken.combined);
        expect(broken.tests, {for (var i = 0; i < 4; i++) 'broken $i': failed});
        expect(fixture.runCounts(), {for (var i = 0; i < 4; i++) 'broken $i': 1});
      });

      test('reruns a file whose setUpAll binds a fixed port only after its engine released the port', () async {
        // A port free right now, not one an engine or VM service of the tests
        // before may have taken meanwhile.
        _writePortTest(fixture, await _freePort());
        fixture
          ..delete('.port_flaky_marker')
          ..runCounts();
        // Alone, so the worker reruns the file on the engine that ran it,
        // not on one that a switch to another file closed.
        final run = await fixture.run(['--isolation=file', '--workers=1', 'test/port_test.dart']);
        expect(run.exitCode, 1, reason: run.combined);
        expect(run.tests, {'fails once': passed, 'pollutes a static': passed, 'fails after it, passes alone': failed});
        // Both reruns bound the port in setUpAll, so they passed.
        expect(run.stdout, contains('flaky: test/port_test.dart "fails once"'));
        expect(run.stdout, contains('passed alone in a fresh engine'));
        expect(run.stdout, isNot(contains('SocketException')));
        // The file ran in order, then each failure alone: three engines,
        // each closed through its tearDownAll.
        expect(fixture.runCounts(), {'setUpAll': 3, 'tearDownAll': 3});
      });
    });

    for (final isolation in ['file', 'test']) {
      test('group hooks that end after their timeout run nothing further with --isolation=$isolation', () async {
        final bodies = File('${fixture.root}/late_bodies_$isolation');
        fixture
          ..write('lib/late_hook.dart', Fixture.largeCoverageLibrary)
          ..write('test/late_hooks_test.dart', '''
@Timeout(Duration(milliseconds: 300))
library;

import 'dart:io';
import 'package:fixture/late_hook.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('cleanup', () {
    tearDownAll(() => Future<void>.delayed(const Duration(milliseconds: 350)));
    test('one', () => expect(covered(), 1));
  });
  test('between', () => File(r'${bodies.path}').writeAsStringSync('b', mode: FileMode.append));
  group('setup', () {
    setUpAll(() => Future<void>.delayed(const Duration(milliseconds: 350)));
    test('blocked', () => File(r'${bodies.path}').writeAsStringSync('x', mode: FileMode.append));
  });
}
''');
        final run = await fixture.run([
          '--workers=1',
          '--coverage',
          '--isolation=$isolation',
          'test/late_hooks_test.dart',
        ]);
        expect(run.exitCode, 1, reason: run.combined);
        expect(run.tests, {
          'cleanup one': (result: 'success', skipped: false),
          'cleanup (tearDownAll)': (result: 'failure', skipped: false),
          'between': (result: 'success', skipped: false),
          'setup (setUpAll)': (result: 'failure', skipped: false),
          'setup blocked': (result: 'success', skipped: true),
        }, reason: run.combined);
        expect(bodies.readAsStringSync(), 'b');
        final lcov = File('${fixture.root}/coverage/lcov.info').readAsStringSync();
        expect(lcov, contains('SF:lib/late_hook.dart\nDA:1,1\nDA:3,1\n'));
      });
    }

    test('--coverage counts passing reruns and leaves out the alone-rechecks of failures', () async {
      fixture.delete('.flaky_first_marker');
      final lcov = File('${fixture.root}/coverage/lcov.info');
      if (lcov.existsSync()) {
        lcov.deleteSync();
      }
      final run = await fixture.run([
        '--isolation=file',
        '--coverage',
        '--workers=1',
        'test/intra_file_test.dart',
        'test/flaky_first_test.dart',
      ]);
      expect(run.exitCode, 1, reason: run.combined);
      expect(run.tests['fails after it, passes alone'], failed);
      expect(run.tests['fails once'], passed);

      final state = lcov.readAsStringSync().split('end_of_record').firstWhere((it) => it.contains('SF:lib/state.dart'));
      // Line 5 in alwaysHit, run once. Line 9 in onlyIfAlonePasses, run only
      // by the alone-recheck, which must not count. Line 13 in
      // onlyIfFlakyPasses, run only by the passing rerun, which counts.
      expect(state, contains('DA:5,1'));
      expect(state, contains('DA:9,0'));
      expect(state, contains('DA:13,1'));
    });

    for (final isolation in ['file', 'test']) {
      test('streaming into stdout in setUpAll or a test does not suppress hooks with --isolation=$isolation', () async {
        final marker = 'stdout_teardown_$isolation';
        fixture.delete(marker);
        fixture
          ..write('test/stdout_stream_setup_${isolation}_test.dart', '''
import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final controller = StreamController<List<int>>();
  setUpAll(() {
    unawaited(stdout.addStream(controller.stream));
    controller.add('from setup\\n'.codeUnits);
  });
  test('one', () {});
  test('two', () {});
}
''')
          ..write('test/stdout_stream_teardown_${isolation}_test.dart', '''
import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final controller = StreamController<List<int>>();
  tearDownAll(() {
    File('$marker').writeAsStringSync('ran');
    throw StateError('cleanup failed');
  });
  test('opens stream', () {
    unawaited(stdout.addStream(controller.stream));
    controller.add('from test\\n'.codeUnits);
  });
}
''');
        final run = await fixture.run([
          '--workers=1',
          '--isolation=$isolation',
          'test/stdout_stream_setup_${isolation}_test.dart',
          'test/stdout_stream_teardown_${isolation}_test.dart',
        ]);
        expect(run.exitCode, 1, reason: run.combined);
        expect(File('${fixture.root}/$marker').readAsStringSync(), 'ran');
        expect(run.tests, {
          'one': passed,
          'two': passed,
          'opens stream': passed,
          '(tearDownAll)': failed,
        }, reason: run.combined);
        expect(run.stdout, contains('cleanup failed'));
        expect(run.stdout, isNot(contains('crashed')));
      });
    }
  });
}

void _writeTests(Fixture fixture) {
  fixture
    ..write('lib/runs.dart', Fixture.runsLibrary)
    ..write('lib/state.dart', '''
int counter = 0;
bool initialized = false;
String? lastRoute;

int alwaysHit() {
  return 1;
}

int onlyIfAlonePasses() {
  return 2;
}

int onlyIfFlakyPasses() {
  return 3;
}
''')
    ..write('test/failing_test.dart', '''
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('passes', () => expect(1, 1));
  testWidgets('widget test fails', (tester) async => expect(1, 2));
}
''')
    ..write('test/fail_then_skip_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('fails then skips on retry', () {
    final marker = File('.fail_then_skip_marker');
    if (!marker.existsSync()) {
      marker.writeAsStringSync('1');
      recordRun('failed');
      fail('first run fails');
    }
    recordRun('skipped');
    markTestSkipped('skipped on retry');
  });
}
''')
    ..write('test/skipped_test.dart', '''
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('passing test', () => expect(1, 1));
  test('statically skipped', () => fail('must not run'), skip: true);
  testWidgets('statically skipped widget test', (tester) async => fail('must not run'), skip: true);
  test('runtime skipped', () {
    markTestSkipped('runtime reason');
  });
  testWidgets('runtime skipped widget test', (tester) async {
    markTestSkipped('runtime reason');
  });
}
''')
    ..write('test/timeout_test.dart', '''
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('fast pass', () => expect(1, 1));
  test(
    'stalls forever',
    () => Completer<void>().future,
    timeout: const Timeout(Duration(milliseconds: 300)),
  );
}
''')
    ..write('test/kill_engine_test.dart', '''
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('kills its own engine', () async {
    Isolate.current.kill(priority: Isolate.immediate);
    await Future<void>.delayed(const Duration(minutes: 10));
  });
  test('subsequent test still runs', () => expect(true, isTrue));
}
''')
    ..write('test/initial_route_test.dart', '''
import 'dart:ui' as ui;
import 'package:fixture/state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('shows the initialRoute', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        initialRoute: '/b',
        routes: {
          '/': (_) => const Text('home'),
          '/b': (_) => const Text('route-b'),
        },
      ),
    );
    expect(find.text('route-b'), findsOneWidget);
    expect(find.text('home'), findsNothing);
  });

  testWidgets('starts at / and pushes a named route', (tester) async {
    expect(ui.PlatformDispatcher.instance.defaultRouteName, '/');
    expect(tester.binding.platformDispatcher.defaultRouteName, '/');
    await tester.pumpWidget(
      MaterialApp(
        routes: {
          '/': (_) => const Text('home'),
          '/c': (_) => const Text('route-c'),
        },
      ),
    );
    expect(find.text('home'), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator)).pushNamed('/c');
    await tester.pumpAndSettle();
    expect(find.text('route-c'), findsOneWidget);
    lastRoute = '/c';
  });
}
''')
    ..write('test/default_route_test.dart', '''
import 'dart:ui' as ui;
import 'package:fixture/state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('starts at the home route', (tester) async {
    expect(lastRoute, isNull);
    // The test binding answers / on its own, the engine is what an app
    // that reads the route before the binding exists sees.
    expect(ui.PlatformDispatcher.instance.defaultRouteName, '/');
    expect(tester.binding.platformDispatcher.defaultRouteName, '/');
    await tester.pumpWidget(
      MaterialApp(
        routes: {
          '/': (_) => const Text('home'),
          '/b': (_) => const Text('route-b'),
          '/c': (_) => const Text('route-c'),
        },
      ),
    );
    expect(find.text('home'), findsOneWidget);
    expect(find.text('route-b'), findsNothing);
    expect(find.text('route-c'), findsNothing);
  });
}
''');
  for (final name in ['a', 'b']) {
    fixture.write('test/statics_${name}_test.dart', '''
import 'dart:io';
import 'package:fixture/state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('$name sees fresh statics', () {
    expect(counter, 0);
    counter++;
    expect(File('pubspec.yaml').existsSync(), isTrue);
    Directory.current = Directory.systemTemp;
  });
}
''');
  }
  fixture
    ..write('test/flaky_first_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:fixture/state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('fails once', (tester) async {
    recordRun('fails once');
    final marker = File('.flaky_first_marker');
    if (!marker.existsSync()) {
      marker.writeAsStringSync('1');
      fail('fails the first time');
    }
    expect(onlyIfFlakyPasses(), 3);
  });
  test('passes', () => recordRun('passes'));
}
''')
    ..write('test/intra_file_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:fixture/state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('pollutes a static', () {
    recordRun('pollutes a static');
    expect(alwaysHit(), 1);
    counter = 99;
  });
  testWidgets('fails after it, passes alone', (tester) async {
    recordRun('fails after it, passes alone');
    expect(counter, 0);
    expect(onlyIfAlonePasses(), 2);
  });
}
''')
    ..write('test/broken_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (var i = 0; i < 4; i++) {
    testWidgets('broken \$i', (tester) async {
      recordRun('broken \$i');
      fail('always fails \$i');
    });
  }
}
''')
    ..write('test/order_dependent_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:fixture/state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('sets state', () {
    recordRun('sets state');
    initialized = true;
  });
  test('relies on state', () {
    recordRun('relies on state');
    expect(initialized, isTrue);
  });
}
''')
    ..write('test/font_loader_a_test.dart', '''
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() async {
    final loader = FontLoader('CustomTestFont')..addFont(Future.value(ByteData(0)));
    await loader.load();
  });
  testWidgets('loads a custom font (first)', (tester) async {
    File('.font_a_pids').writeAsStringSync('\$pid\\n', mode: FileMode.append);
  });
  testWidgets('loads a custom font (second)', (tester) async {
    File('.font_a_pids').writeAsStringSync('\$pid\\n', mode: FileMode.append);
  });
}
''')
    ..write('test/config_fonts/flutter_test_config.dart', '''
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  await (FontLoader('ConfigTestFont')..addFont(Future.value(ByteData(0)))).load();
  File('.config_font_pids').writeAsStringSync('\$pid\\n', mode: FileMode.append);
  await testMain();
}
''')
    ..write('test/config_fonts/a_test.dart', '''
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a runs with the fonts of its config', () => File('.config_a_pid').writeAsStringSync('\$pid'));
}
''')
    ..write('test/config_fonts/b_test.dart', '''
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('b runs with the fonts of its config', () => File('.config_b_pid').writeAsStringSync('\$pid'));
}
''')
    ..write('test/without_config_fonts_test.dart', '''
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('runs without the fonts of another config', () {
    // This process may load them later, for the files of that config.
    expect(File('.config_font_pids').readAsLinesSync(), isNot(contains('\$pid')));
  });
}
''')
    ..write('test/font_loader_b_test.dart', '''
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('runs in a clean worker without the custom font', (tester) async {
    File('.font_b_pid').writeAsStringSync('\$pid');
  });
}
''')
    ..write('lib/fonts.dart', '''
import 'dart:io';
import 'dart:ui';

const _families = ['Config', 'CustomBinding', 'Main', 'WithoutBinding', 'TearDownAll', 'InFile'];

var mainStarted = false;

/// Loads Roboto as [family], without a binding.
Future<void> loadRoboto(String family) {
  final artifacts = File(Platform.resolvedExecutable).parent.parent.parent;
  final roboto = File('\${artifacts.path}/material_fonts/Roboto-Regular.ttf');
  return loadFontFromList(roboto.readAsBytesSync(), fontFamily: family);
}

/// The families that draw text as Roboto, not as the squares of the test font.
Set<String> loadedFonts() => {
  for (final family in _families)
    if (_width(family) != 50) family,
};

double _width(String family) {
  final builder = ParagraphBuilder(ParagraphStyle(fontFamily: family, fontSize: 10))..addText('Hello');
  return (builder.build()..layout(const ParagraphConstraints(width: 1000))).maxIntrinsicWidth;
}
''')
    ..write('test/fonts_in_config/flutter_test_config.dart', '''
import 'dart:async';
import 'package:fixture/fonts.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  await loadRoboto('Config');
  final declared = testMain();
  // As with flutter test, which calls main right away.
  if (!mainStarted) throw StateError('main was deferred');
  await declared;
}
''')
    ..write('test/fonts_in_config/a_test.dart', _fontTest('config', ['Config']))
    ..write('test/fonts_in_custom_binding/flutter_test_config.dart', '''
import 'dart:async';
import 'package:fixture/fonts.dart';
import 'package:flutter_test/flutter_test.dart';

class CustomBinding extends AutomatedTestWidgetsFlutterBinding {}

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  CustomBinding();
  await loadRoboto('CustomBinding');
  await testMain();
}
''')
    ..write('test/fonts_in_custom_binding/a_test.dart', _fontTest('custom binding', ['CustomBinding']))
    ..write('test/fonts_in_main_test.dart', _fontTest('main', ['Main'], main: "await loadRoboto('Main');"))
    ..write(
      'test/fonts_without_binding_test.dart',
      _fontTest('without binding', ['WithoutBinding'], body: "await loadRoboto('WithoutBinding');"),
    )
    ..write(
      'test/fonts_in_tear_down_all_test.dart',
      _fontTest('tearDownAll', [], main: "tearDownAll(() => loadRoboto('TearDownAll'));"),
    )
    ..write('test/no_fonts_test.dart', _fontTest('no fonts', []))
    ..write('test/fonts_then_kill_test.dart', '''
import 'dart:isolate';
import 'package:fixture/fonts.dart';
import 'package:fixture/runs.dart';
import 'package:fixture/state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDownAll(() => counter = 0);
  test('loads a font, kills its engine', () async {
    await loadRoboto('InFile');
    Isolate.current.kill(priority: Isolate.immediate);
    await Future<void>.delayed(const Duration(minutes: 1));
  });
  test('runs without the font', () {
    recordRun('runs without the font');
    expect(loadedFonts(), isEmpty);
  });
}
''')
    ..write('test/fonts_then_kill_in_tear_down_all_test.dart', '''
import 'dart:isolate';
import 'package:fixture/fonts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDownAll(() async {
    await loadRoboto('TearDownAll');
    Isolate.current.kill(priority: Isolate.immediate);
    await Future<void>.delayed(const Duration(minutes: 1));
  });
  test('kills in tearDownAll', () {});
}
''')
    ..write('test/fonts_in_file_test.dart', '''
import 'package:fixture/fonts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('loads a font', () => loadRoboto('InFile'));
  test('fails with it, passes alone', () => expect(loadedFonts(), isEmpty));
}
''');
}

/// A test file whose test [name] sees the [fonts] and no others.
String _fontTest(String name, List<String> fonts, {String main = '', String body = ''}) =>
    '''
import 'package:fixture/fonts.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> main() async {
  mainStarted = true;
  $main
  test('$name', () async {
    $body
    expect(loadedFonts(), <String>{${fonts.map((it) => "'$it'").join(', ')}});
  });
}
''';

/// port_test.dart, whose setUpAll binds [port] by number.
void _writePortTest(Fixture fixture, int port) {
  fixture.write('test/port_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:fixture/state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ServerSocket server;
  setUpAll(() async {
    recordRun('setUpAll');
    // Throws while another engine of this file holds the port.
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, $port);
  });
  tearDownAll(() async {
    recordRun('tearDownAll');
    await server.close();
  });

  test('fails once', () {
    final marker = File('.port_flaky_marker');
    if (!marker.existsSync()) {
      marker.writeAsStringSync('1');
      fail('fails the first time');
    }
  });
  test('pollutes a static', () {
    counter = 99;
  });
  test('fails after it, passes alone', () {
    expect(counter, 0);
  });
}
''');
}

/// A port no socket is bound to right now.
Future<int> _freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}
