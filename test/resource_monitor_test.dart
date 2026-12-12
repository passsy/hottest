import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/resource_monitor.dart';
import 'package:test/test.dart';

void main() {
  test('parsePsTimeMs handles MM:SS.cc, HH:MM:SS, and D-HH:MM:SS formats', () {
    expect(parsePsTimeMs('0:00.01'), 10);
    expect(parsePsTimeMs('1:23.45'), 83450);
    expect(parsePsTimeMs('02:03:04'), (2 * 3600 + 3 * 60 + 4) * 1000);
    expect(parsePsTimeMs('1-00:01:02'), (86400 + 62) * 1000);
    expect(parsePsTimeMs('0:01,50'), 1500);
    expect(parsePsTimeMs('invalid'), isNull);
  });

  test('parsePsOutput parses multi-process ps rows', () {
    const raw = '''
  101  20480  12.5   0:01.25
  202 102400 140.0   1:02.50
''';
    final stats = parsePsOutput(raw);
    expect(stats, hasLength(2));
    expect(stats[0], (pid: 101, rssBytes: 20480 * 1024, pcpu: 12.5, cpuTimeMs: 1250));
    expect(stats[1], (pid: 202, rssBytes: 102400 * 1024, pcpu: 140.0, cpuTimeMs: 62500));
  });

  test('ResourceMonitor samples live processes and serializes summary JSON', () async {
    if (Platform.isWindows) {
      return;
    }
    final clock = Stopwatch()..start();
    final monitor = ResourceMonitor(
      clock: clock,
      liveWorkers: () => const [],
      interval: const Duration(milliseconds: 50),
    )..start();
    await Future<void>.delayed(const Duration(milliseconds: 180));
    await monitor.stop();

    expect(monitor.samples, isNotEmpty);
    expect(monitor.samples.first.coordinatorRssBytes, greaterThan(0));

    final json = monitor.toJson(
      processors: 8,
      workers: 4,
      totalMs: clock.elapsedMilliseconds,
      testsMs: 100,
      tests: const [
        TestTimelineEntry(
          name: 'test/a_test.dart passes',
          file: 'test/a_test.dart',
          worker: 0,
          startMs: 10,
          endMs: 60,
          ms: 48,
          cpuMs: 20,
          outcome: 'passed',
        ),
      ],
    );
    final encoded = jsonDecode(jsonEncode(json)) as Map<String, Object?>;
    expect((encoded['meta']! as Map)['processors'], 8);
    expect(encoded['tests']! as List, hasLength(1));
  });
}
