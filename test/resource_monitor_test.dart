import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/processors.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/windows_resources.dart';
import 'package:test/test.dart';

void main() {
  test('system CPU samples retain fractional quota limits', () {
    final monitor = ResourceMonitor(clock: Stopwatch(), liveWorkers: () => const [], processors: 2.5);
    expect(monitor.clampSystemCpu(3), 2.5);
    expect(monitor.clampSystemCpu(2.25), 2.25);
    expect(monitor.clampSystemCpu(null), isNull);
  });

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

  test('parseProcStatCpu and procStatCpuCoresFromDelta compute active cores', () {
    const prevRaw = '''
cpu  1000 100 500 8000 400 0 0 0 0 0
cpu0 500 50 250 4000 200 0 0 0 0 0
''';
    const nowRaw = '''
cpu  1600 100 700 8200 400 0 0 0 0 0
''';
    final prev = parseProcStatCpu(prevRaw);
    final now = parseProcStatCpu(nowRaw);
    expect(prev, (active: 1600, total: 10000));
    expect(now, (active: 2400, total: 11000));
    // 800 active / 1000 total = 0.80 * 8 cores = 6.4 cores.
    expect(procStatCpuCoresFromDelta(prev: prev!, now: now!, processors: 8), closeTo(6.4, 1e-6));
  });

  test('parseAllowedCpuIds and parseProcStatCpu filter to affinity-allowed CPUs', () {
    const status = '''
Name:	dart
Cpus_allowed_list:	0-1,3
''';
    final allowed = parseAllowedCpuIds(status);
    expect(allowed, {0, 1, 3});

    // CPU 2 is 100% busy (outside affinity), CPUs 0,1,3 are 50% busy.
    const prevRaw = '''
cpu  0 0 0 0 0 0 0 0
cpu0 100 0 0 100 0 0 0 0
cpu1 100 0 0 100 0 0 0 0
cpu2 1000 0 0 0 0 0 0 0
cpu3 100 0 0 100 0 0 0 0
''';
    const nowRaw = '''
cpu  0 0 0 0 0 0 0 0
cpu0 150 0 0 150 0 0 0 0
cpu1 150 0 0 150 0 0 0 0
cpu2 2000 0 0 0 0 0 0 0
cpu3 150 0 0 150 0 0 0 0
''';
    final prev = parseProcStatCpu(prevRaw, allowedCpus: allowed);
    final now = parseProcStatCpu(nowRaw, allowedCpus: allowed);
    expect(procStatCpuCoresFromDelta(prev: prev!, now: now!, processors: allowed!.length), closeTo(1.5, 1e-6));
  });

  test('parseCgroupCpuUsec parses usage_usec from cgroup v2 cpu.stat', () {
    const stat = '''
usage_usec 123456789
user_usec 100000000
system_usec 23456789
''';
    expect(parseCgroupCpuUsec(stat), 123456789);
    expect(parseCgroupCpuUsec('no_usage_here'), isNull);
  });

  test('macCpuCoresFromTickDelta computes active cores and handles 32-bit wraparound', () {
    // 300 active / 400 total = 0.75 * 10 cores = 7.5 cores, wrapping across 2^32.
    const maxU32 = 0xFFFFFFFF;
    final cores = macCpuCoresFromTickDelta(
      prev: (user: maxU32 - 99, system: 100, idle: maxU32 - 49, nice: 0),
      now: (user: 100, system: 200, idle: 50, nice: 0),
      processors: 10,
    );
    expect(cores, closeTo(7.5, 1e-6));
  });

  test('parseProcPidStat parses 10ms utime/stime ticks and rss pages even with spaces/parens in comm', () {
    const raw =
        '4242 (flutter tester (1)) S 1 4242 4242 0 -1 4194304 100 0 0 0 '
        '125 25 0 0 20 0 4 0 1000 5000000 1024 18446744073709551615 '
        '0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0';
    final stat = parseProcPidStat(raw, pid: 4242);
    expect(stat, (pid: 4242, rssBytes: 1024 * 4096, pcpu: 0.0, cpuTimeMs: 1500));
  });

  test('Windows reports physical memory and ignores an exited worker', () async {
    expect(availableMemoryBytes(), greaterThan(0));
    final child = await Process.start('cmd.exe', ['/d', '/c', 'exit', '0']);
    await child.exitCode;
    expect(windowsProcessStat(child.pid), isNull);
  }, testOn: 'windows');

  test('Linux used RAM excludes available memory and preserves missing samples', () {
    expect(linuxUsedMemoryBytes('MemTotal: 1024 kB\nMemAvailable: 256 kB'), 768 * 1024);
    expect(linuxUsedMemoryBytes('MemTotal: 1024 kB'), isNull);
    expect(linuxUsedMemoryBytes('MemTotal: 8 kB\nMemAvailable: 10 kB'), isNull);
  });

  test('ResourceMonitor samples live processes, system CPU, and serializes summary JSON', () async {
    final clock = Stopwatch()..start();
    final monitor = ResourceMonitor(
      clock: clock,
      liveWorkers: () => const [],
      sampleMemory: true,
      interval: const Duration(milliseconds: 50),
    )..start();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      if (monitor.samples.length >= 2 && monitor.samples.any((s) => s.systemCpuCores != null)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await monitor.stop();

    expect(monitor.samples.length, greaterThanOrEqualTo(2));
    expect(monitor.samples.first.coordinatorRssBytes, greaterThan(0));
    expect(monitor.samples.first.systemMemoryBytes, greaterThan(0));
    final systemSamples = [
      for (final s in monitor.samples)
        if (s.systemCpuCores != null) s.systemCpuCores!,
    ];
    expect(systemSamples, isNotEmpty);
    expect(systemSamples.last, inInclusiveRange(0.0, availableProcessors().toDouble()));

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
