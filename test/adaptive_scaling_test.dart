// Exercises real multi-worker crash recovery with default autoscaling.
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';
import 'dart:math';

import 'package:hottest/src/processors.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';

void main() {
  final processors = availableProcessors();
  final skipReason = Platform.isWindows
      ? 'ResourceMonitor autoscaling is disabled on Windows.'
      : processors <= 1
      ? 'Need >1 processor to test adaptive worker scaling.'
      : false;

  group('Adaptive worker scaling e2e', skip: skipReason, () {
    late Fixture fixture;

    setUpAll(() async {
      fixture = await Fixture.dart('hottest_adaptive_scaling_');
      addTearDown(fixture.dispose);
    });

    test('recovers cleanly when a worker crashes during a --isolation=test run', () async {
      final baseWorkers = max(1, processors * 3 ~/ 4);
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
