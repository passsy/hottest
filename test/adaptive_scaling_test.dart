// Exercises real multi-worker adaptive scale-up, scale-down, and crash recovery.
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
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

    test('scales up during wait-bound phase, survives shift to CPU-bound phase, and passes all tests', () async {
      final baseWorkers = max(1, processors * 3 ~/ 4);
      final waitFiles = baseWorkers * 4;
      final cpuFiles = baseWorkers * 2;
      const waitTestsPerFile = 8;
      const cpuTestsPerFile = 3;

      for (var f = 0; f < waitFiles; f++) {
        final name = 'a_${f.toString().padLeft(3, '0')}_wait_test.dart';
        fixture.write('test/phase/$name', '''
import 'package:test/test.dart';

void main() {
  for (var i = 0; i < $waitTestsPerFile; i++) {
    test('wait $f \$i', () async {
      await Future<void>.delayed(const Duration(milliseconds: 450));
      expect(i, greaterThanOrEqualTo(0));
    });
  }
}
''');
      }

      for (var f = 0; f < cpuFiles; f++) {
        final name = 'z_${f.toString().padLeft(3, '0')}_cpu_test.dart';
        fixture.write('test/phase/$name', '''
import 'package:test/test.dart';

void main() {
  for (var i = 0; i < $cpuTestsPerFile; i++) {
    test('cpu $f \$i', () {
      final sw = Stopwatch()..start();
      var acc = 0;
      while (sw.elapsedMilliseconds < 300) {
        for (var k = 0; k < 10000; k++) {
          acc = (acc * 1664525 + 1013904223 + k) & 0x7fffffff;
        }
      }
      expect(acc, greaterThanOrEqualTo(0));
    });
  }
}
''');
      }

      final profileDir = '${fixture.temp.path}/profile_phase';
      final run = await fixture.run(['test/phase'], extraEnvironment: {'HOTTEST_RESOURCES': profileDir});
      expect(run.exitCode, 0, reason: run.combined);
      final expectedTests = waitFiles * waitTestsPerFile + cpuFiles * cpuTestsPerFile;
      expect(run.tests, hasLength(expectedTests), reason: run.combined);
      expect(run.tests.values, everyElement(passed));

      final resourcesFile = File('$profileDir/resources.json');
      expect(resourcesFile.existsSync(), isTrue);
      final json = jsonDecode(resourcesFile.readAsStringSync()) as Map<String, Object?>;
      final meta = json['meta']! as Map<String, Object?>;
      final samples = (json['samples']! as List).cast<Map<String, Object?>>();

      // Wait-bound phase should scale above baseWorkers when the host isn't externally saturated.
      final systemSamples = [
        for (final s in samples)
          if (s['systemCpuCores'] case final num c) c.toDouble(),
      ];
      expect(systemSamples, isNotEmpty);
      for (final c in systemSamples) {
        expect(c, inInclusiveRange(0.0, processors.toDouble()));
      }
      final minEarlySystemCpu = systemSamples.take(10).reduce(min);
      if (minEarlySystemCpu < processors * 0.60) {
        expect(meta['workers']! as int, greaterThan(baseWorkers), reason: 'expected scale-up during wait-bound phase');
      }
    });

    test('recovers cleanly when a worker crashes during an autoscaled --isolation=test run', () async {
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
