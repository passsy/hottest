// Exercises real multi-worker crash recovery with default autoscaling.
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/processors.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';
import 'src/hottest_binary.dart';

void main() {
  final processors = availableProcessors();
  final skipReason = processors <= 1 ? 'Need >1 processor to test adaptive worker scaling.' : false;

  group('Adaptive worker scaling e2e', skip: skipReason, () {
    late Fixture fixture;

    setUpAll(() async {
      fixture = await Fixture.dart('hottest_adaptive_scaling_');
      addTearDown(fixture.dispose);
    });

    test('samples only ready Windows VMs and counts peak workers across park, resume, retire and regrow', () async {
      final result = await Process.run(
        Platform.resolvedExecutable,
        ['--packages=${HottestBinary.packages}', File('test/src/worker_pool_probe.dart').absolute.path],
        workingDirectory: fixture.root,
        environment: fixture.environment,
      );
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    });

    test('samples the busy Dart VM rather than its Windows launcher', () async {
      fixture.write('test/busy_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('busy', () {
    final timer = Stopwatch()..start();
    while (timer.elapsedMilliseconds < 1500) {}
  });
}
''');
      final run = await fixture.run(['test/busy_test.dart'], extraEnvironment: {'HOTTEST_RESOURCES': fixture.root});
      expect(run.exitCode, 0, reason: run.combined);
      final report = jsonDecode(File('${fixture.root}/resources.json').readAsStringSync()) as Map;
      final samples = (report['samples'] as List).cast<Map>();
      expect(
        samples.where((sample) => (sample['cpuCores'] as num) > 0 && (sample['rssBytes'] as int) > 0).length,
        greaterThanOrEqualTo(2),
      );
    }, testOn: 'windows');

    test('recovers cleanly when a worker crashes during a --isolation=test run', () async {
      final baseWorkers = initialWorkerCount(processors);
      final fileCount = max(4, baseWorkers * 2);
      for (var f = 0; f < fileCount; f++) {
        final name = 'w_${f.toString().padLeft(2, '0')}_test.dart';
        fixture.write('test/crash_scale/$name', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test('sleep $f', () async {
    await Future<void>.delayed(const Duration(milliseconds: 250));
  });
  if ($f < 2) {
    test('crash once $f', () {
      final marker = File('.crash_scale_$f');
      if (!marker.existsSync()) {
        marker.writeAsStringSync('1');
        exit(3);
      }
    });
  }
}
''');
      }

      final run = await fixture.run(['--isolation=test', 'test/crash_scale']);
      expect(run.exitCode, 0, reason: run.combined);
      expect(run.tests, hasLength(fileCount + 2));
      expect(run.tests.values, everyElement(passed));
    });
  });
}
