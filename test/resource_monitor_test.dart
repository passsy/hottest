import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/processors.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/windows_resources.dart';
import 'package:hottest/src/worker_scaler.dart';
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
    expect(stats[0], (pid: 101, ownRssBytes: 20480 * 1024, rssBytes: 20480 * 1024, pcpu: 12.5, cpuTimeMs: 1250));
    expect(stats[1], (pid: 202, ownRssBytes: 102400 * 1024, rssBytes: 102400 * 1024, pcpu: 140.0, cpuTimeMs: 62500));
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

  test('parseProcPidTreeStat parses 10ms ticks and rss pages even with spaces/parens in comm', () {
    const raw =
        '4242 (flutter tester (1)) S 1 4242 4242 0 -1 4194304 100 0 0 0 '
        '125 25 30 10 20 0 4 0 1000 5000000 1024 18446744073709551615 '
        '0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0';
    expect(parseProcPidTreeStat(raw), (ppid: 1, ownCpuMs: 1500, childCpuMs: 400, rssBytes: 1024 * 4096));
  });

  test('Linux proc scan counts a grandchild through a non-UTF-8 process name', () {
    final proc = Directory.systemTemp.createTempSync('hottest_proc_');
    addTearDown(() => proc.deleteSync(recursive: true));
    for (final pid in [10, 11, 12]) {
      final name = pid == 11 ? '\xff' : 'dart';
      File('${proc.path}/$pid/stat')
        ..createSync(recursive: true)
        ..writeAsStringSync('$pid ($name) S ${pid - 1} 0 0 0 0 0 0 0 0 0 10 0 0 0 0 0 0 0 0 0 1', encoding: latin1);
    }
    final stat = sampleLinuxProcessTrees(
      [10],
      includeDescendantsOf: {10},
      hasTaskChildren: false,
      procRoot: proc.path,
    ).single;
    expect(stat.ownRssBytes, greaterThan(0));
    expect(stat.rssBytes, 3 * stat.ownRssBytes);
  });

  group('sampleProcessTrees', () {
    ({Map<int, ProcessTreeEntry> processes, List<int> Function(int) childrenOf}) fixture() {
      final processes = <int, ProcessTreeEntry>{
        // CPU of exited workers and the live workers belong to no coordinator.
        10: (ppid: 1, ownCpuMs: 50, childCpuMs: 9000, rssBytes: 100),
        20: (ppid: 10, ownCpuMs: 10, childCpuMs: 200, rssBytes: 120),
        21: (ppid: 20, ownCpuMs: 300, childCpuMs: 50, rssBytes: 250),
        22: (ppid: 21, ownCpuMs: 400, childCpuMs: 0, rssBytes: 350),
        30: (ppid: 10, ownCpuMs: 80, childCpuMs: 0, rssBytes: 150),
        99: (ppid: 1, ownCpuMs: 5000, childCpuMs: 0, rssBytes: 999),
      };
      List<int> childrenOf(int pid) {
        return [
          for (final MapEntry(:key, :value) in processes.entries)
            if (value.ppid == pid) key,
        ];
      }

      return (processes: processes, childrenOf: childrenOf);
    }

    test('stops at another requested worker', () {
      final (:processes, :childrenOf) = fixture();
      final stats = sampleProcessTrees(
        [20, 21],
        includeDescendantsOf: {20, 21},
        read: (pid) => processes[pid],
        childrenOf: childrenOf,
      );
      expect(stats.first.rssBytes, 120);
      expect(stats.first.cpuTimeMs, 210);
      expect(stats.last.rssBytes, 250 + 350);
    });

    test('sums the descendants of workers and keeps the coordinator on its own', () {
      final (:processes, :childrenOf) = fixture();
      List<ProcessStat> sample() {
        return sampleProcessTrees(
          [10, 20, 30],
          includeDescendantsOf: {20, 30},
          read: (pid) => processes[pid],
          childrenOf: childrenOf,
        );
      }

      expect(sample(), [
        (pid: 10, ownRssBytes: 100, rssBytes: 100, pcpu: 0.0, cpuTimeMs: 50),
        (pid: 20, ownRssBytes: 120, rssBytes: 120 + 250 + 350, pcpu: 0.0, cpuTimeMs: 10 + 200 + 300 + 50 + 400),
        (pid: 30, ownRssBytes: 150, rssBytes: 150, pcpu: 0.0, cpuTimeMs: 80),
      ]);

      // 22 exits and its CPU time moves to 21.
      processes.remove(22);
      processes[21] = (ppid: 20, ownCpuMs: 310, childCpuMs: 450, rssBytes: 250);
      expect(sample()[1], (pid: 20, ownRssBytes: 120, rssBytes: 120 + 250, pcpu: 0.0, cpuTimeMs: 10 + 200 + 310 + 450));
    });

    test('never counts a child twice that is reaped during the walk', () {
      final (:processes, :childrenOf) = fixture();
      final stats = sampleProcessTrees(
        [20],
        includeDescendantsOf: {20},
        read: (pid) => processes[pid],
        childrenOf: (pid) {
          final children = childrenOf(pid);
          if (pid == 21) {
            processes.remove(22);
            processes[21] = (ppid: 20, ownCpuMs: 300, childCpuMs: 450, rssBytes: 250);
          }
          return children;
        },
      );
      expect(stats.single.cpuTimeMs, 10 + 200 + 300 + 50);
    });

    test('ignores a listed child whose PID now belongs to another parent', () {
      final processes = fixture().processes;
      final stats = sampleProcessTrees(
        [30],
        includeDescendantsOf: {30},
        read: (pid) => processes[pid],
        childrenOf: (pid) => pid == 30 ? [99] : const [],
      );
      expect(stats.single, (pid: 30, ownRssBytes: 150, rssBytes: 150, pcpu: 0.0, cpuTimeMs: 80));
    });
  });

  group('WindowsProcessTrees', () {
    ({Map<int, int> parentByPid, Map<int, WindowsProcessStat> processes, ProcessStat Function() sample}) fixture() {
      final trees = WindowsProcessTrees();
      final parentByPid = {1: 0, 10: 1, 11: 10};
      final processes = <int, WindowsProcessStat>{
        1: (rssBytes: 1, cpuTimeMs: 100, createdTicks: 1),
        10: (rssBytes: 20, cpuTimeMs: 200, createdTicks: 2),
        11: (rssBytes: 300, cpuTimeMs: 3000, createdTicks: 3),
      };
      ProcessStat sample() {
        return trees
            .sample([1], includeDescendantsOf: {1}, parentByPid: parentByPid, read: (pid) => processes[pid])
            .single;
      }

      return (parentByPid: parentByPid, processes: processes, sample: sample);
    }

    test('stops at another requested worker', () {
      final (:parentByPid, :processes, sample: _) = fixture();
      final stats = WindowsProcessTrees().sample(
        [1, 10],
        includeDescendantsOf: {1, 10},
        parentByPid: parentByPid,
        read: (pid) => processes[pid],
      );
      expect(stats.first.rssBytes, 1);
      expect(stats.first.cpuTimeMs, 100);
      expect(stats.last.rssBytes, 20 + 300);
    });

    test('keeps the CPU time of exited children', () {
      final (:parentByPid, :processes, :sample) = fixture();
      expect(sample(), (pid: 1, ownRssBytes: 1, rssBytes: 321, pcpu: 0.0, cpuTimeMs: 3300));
      parentByPid.remove(11);
      processes.remove(11);
      expect(sample(), (pid: 1, ownRssBytes: 1, rssBytes: 21, pcpu: 0.0, cpuTimeMs: 3300));
    });

    test('does not count a process twice after it could not be read', () {
      final (parentByPid: _, :processes, :sample) = fixture();
      sample();
      // 11 is not reached either while its parent can't be read.
      final child = processes.remove(10)!;
      expect(sample().cpuTimeMs, 3300);
      processes[10] = child;
      processes[11] = (rssBytes: 300, cpuTimeMs: 3050, createdTicks: 3);
      expect(sample().cpuTimeMs, 3350);
    });

    test('counts a process with a reused PID from zero', () {
      final (parentByPid: _, :processes, :sample) = fixture();
      sample();
      processes[11] = (rssBytes: 300, cpuTimeMs: 4000, createdTicks: 9);
      expect(sample().cpuTimeMs, 3300 + 4000);
    });

    test('ignores a child older than its parent', () {
      final (parentByPid: _, :processes, :sample) = fixture();
      processes[11] = (rssBytes: 300, cpuTimeMs: 3000, createdTicks: 1);
      expect(sample(), (pid: 1, ownRssBytes: 1, rssBytes: 21, pcpu: 0.0, cpuTimeMs: 300));
    });
  });

  test('Windows reports physical memory and ignores an exited worker', () async {
    expect(availableMemoryBytes(), greaterThan(0));
    final child = await Process.start('cmd.exe', ['/d', '/c', 'exit', '0']);
    await child.exitCode;
    expect(windowsProcessStat(child.pid), isNull);
  }, testOn: 'windows');

  test('macOS available memory counts inactive pages under normal pressure and respects pressure levels', () {
    // Panic snapshot under warn/critical pressure: inactive anonymous pages
    // are not counted so startup stays at 1 worker.
    const pageSize = 16384;
    final panicStrict = macAvailableMemoryBytes(
      pageSize: pageSize,
      free: 914,
      purgeable: 0,
      fileBacked: 37,
      inactive: 500000,
      pressure: MemoryPressure.warn,
    );
    expect(panicStrict, 951 * pageSize);
    expect(affordableWorkers(13, totalMemoryBytes: 64 << 30, availableBytes: panicStrict), 1);

    // Critical pressure preserves the real strict measurement for logs and
    // resources.json, while workerMemoryBudget and affordableWorkers enforce
    // the critical gate directly.
    final criticalStrict = macAvailableMemoryBytes(
      pageSize: pageSize,
      free: 50000,
      purgeable: 10000,
      fileBacked: 500000,
      inactive: 500000,
      pressure: MemoryPressure.critical,
    );
    expect(criticalStrict, 560000 * pageSize);
    expect(
      workerMemoryBudget(
        totalMemoryBytes: 64 << 30,
        workerBytes: 4 << 30,
        availableBytes: criticalStrict,
        pressure: MemoryPressure.critical,
      ),
      0,
    );
    expect(
      affordableWorkers(
        13,
        totalMemoryBytes: 64 << 30,
        availableBytes: criticalStrict,
        pressure: MemoryPressure.critical,
      ),
      1,
    );

    // Normal pressure takes max(free - spec + purgeable + fileBacked, free + inactive)
    // so inactive pages are counted without double-counting inactive file-backed pages.
    expect(
      macAvailableMemoryBytes(pageSize: 1, free: 10, speculative: 2, purgeable: 5, fileBacked: 20, inactive: 100),
      110,
    );
    expect(
      macAvailableMemoryBytes(pageSize: 1, free: 10, speculative: 2, purgeable: 5, fileBacked: 80, inactive: 30),
      93,
    );

    expect(macMemoryPressureFromLevel(null), isNull);
    expect(macMemoryPressureFromLevel(0), isNull);
    expect(macMemoryPressureFromLevel(1), MemoryPressure.normal);
    expect(macMemoryPressureFromLevel(2), MemoryPressure.warn);
    expect(macMemoryPressureFromLevel(4), MemoryPressure.critical);
  });

  test('processMemoryBytes measures a live process', () {
    expect(processMemoryBytes(pid), greaterThan(0));
  });

  test('macOS reports memory pressure and unused memory', () {
    expect(currentMemoryPressure(), isNotNull);
    expect(unusedMemoryBytes(), inInclusiveRange(0, availableMemoryBytes()!));
  }, testOn: 'mac-os');

  test('nested memory limits include sibling usage in the parent', () {
    final dirs = cgroupDirectories('0::/parent/child');
    const parent = '/sys/fs/cgroup/parent';
    final files = {
      '/proc/meminfo': 'MemAvailable: 256 kB',
      '$parent/memory.max': '8000',
      '$parent/memory.current': '7300',
      '$parent/memory.stat': 'inactive_file 100',
      '$parent/child/memory.max': '4000',
      '$parent/child/memory.current': '1000',
    };
    expect(tightestMemoryLimit(dirs, (path) => files[path]), 4000);
    expect(linuxMemoryHeadroom(dirs, (path) => files[path]), 800);
    files['$parent/memory.max'] = 'max';
    expect(linuxMemoryHeadroom(dirs, (path) => files[path]), 3000);
  });

  test('Linux used RAM excludes available memory and preserves missing samples', () {
    expect(linuxUsedMemoryBytes('MemTotal: 1024 kB\nMemAvailable: 256 kB'), 768 * 1024);
    expect(linuxUsedMemoryBytes('MemTotal: 1024 kB'), isNull);
    expect(linuxAvailableMemoryBytes('MemTotal: 1024 kB\nMemAvailable: 256 kB'), 256 * 1024);
    // A container of 8000 bytes with 7000 in use, 500 of them file cache, on a
    // host with plenty left.
    int? inContainer(String max) => linuxAvailableMemoryBytes(
      'MemAvailable: 256 kB',
      memoryMax: '$max\n',
      memoryCurrent: '7000\n',
      memoryStat: 'anon 6000\ninactive_file 500\n',
    );
    expect(inContainer('8000'), 1500);
    expect(inContainer('max'), 256 * 1024);
    expect(linuxUsedMemoryBytes('MemTotal: 8 kB\nMemAvailable: 10 kB'), isNull);

    // Container-scoped used memory matches the cgroup limit instead of host RAM.
    const mb = 1024 * 1024;
    final containerFiles = {
      '/proc/meminfo': 'MemTotal: ${16 * 1024 * 1024} kB\nMemAvailable: ${10 * 1024 * 1024} kB\n',
      '/sys/fs/cgroup/memory.max': '${512 * mb}\n',
      '/sys/fs/cgroup/memory.current': '${200 * mb}\n',
      '/sys/fs/cgroup/memory.stat': 'inactive_file ${50 * mb}\n',
    };
    expect(linuxSystemMemoryBytes(const ['/sys/fs/cgroup'], (path) => containerFiles[path]), 150 * mb);
    // Uncapped process falls back to host MemTotal - MemAvailable.
    containerFiles['/sys/fs/cgroup/memory.max'] = 'max\n';
    expect(linuxSystemMemoryBytes(const ['/sys/fs/cgroup'], (path) => containerFiles[path]), 6 * 1024 * mb);
  });

  test('ResourceSample.toJson serializes all optional telemetry when present and omits nulls', () {
    const full = ResourceSample(
      tMs: 1250,
      cpuCores: 3.456,
      rssBytes: 512 * 1024 * 1024,
      workerOwnRssBytes: 512 * 1024 * 1024,
      coordinatorCpuCores: 0.124,
      coordinatorRssBytes: 64 * 1024 * 1024,
      workers: {0: (cpuCores: 1.729, rssBytes: 256 * 1024 * 1024), 1: (cpuCores: 1.724, rssBytes: 256 * 1024 * 1024)},
      systemCpuCores: 6.789,
      systemMemoryBytes: 24 << 30,
      availableMemoryBytes: 8 << 30,
      memoryPressure: MemoryPressure.warn,
    );
    expect(full.toJson(), {
      'tMs': 1250,
      'cpuCores': 3.46,
      'rssBytes': 512 * 1024 * 1024,
      'coordinatorCpuCores': 0.12,
      'coordinatorRssBytes': 64 * 1024 * 1024,
      'systemCpuCores': 6.79,
      'systemMemoryBytes': 24 << 30,
      'availableMemoryBytes': 8 << 30,
      'memoryPressure': 'warn',
      'workers': {
        '0': {'cpuCores': 1.73, 'rssBytes': 256 * 1024 * 1024},
        '1': {'cpuCores': 1.72, 'rssBytes': 256 * 1024 * 1024},
      },
    });

    for (final level in MemoryPressure.values) {
      final sample = ResourceSample(
        tMs: 100,
        cpuCores: 0,
        rssBytes: 0,
        workerOwnRssBytes: 0,
        coordinatorCpuCores: 0,
        coordinatorRssBytes: 0,
        workers: const {},
        memoryPressure: level,
      );
      expect(sample.toJson()['memoryPressure'], level.name);
    }

    const minimal = ResourceSample(
      tMs: 500,
      cpuCores: 1.0,
      rssBytes: 1024,
      workerOwnRssBytes: 1024,
      coordinatorCpuCores: 0.05,
      coordinatorRssBytes: 512,
      workers: {},
    );
    final minimalJson = minimal.toJson();
    expect(minimalJson, {
      'tMs': 500,
      'cpuCores': 1.0,
      'rssBytes': 1024,
      'coordinatorCpuCores': 0.05,
      'coordinatorRssBytes': 512,
      'workers': <String, Object?>{},
    });
    expect(minimalJson.containsKey('systemCpuCores'), isFalse);
    expect(minimalJson.containsKey('systemMemoryBytes'), isFalse);
    expect(minimalJson.containsKey('availableMemoryBytes'), isFalse);
    expect(minimalJson.containsKey('memoryPressure'), isFalse);
  });

  test('ResourceMonitor.toJson summarizes optional telemetry when present and omits when absent', () {
    final populated = ResourceMonitor(clock: Stopwatch(), liveWorkers: () => const [], processors: 8);
    populated.samples.addAll(const [
      ResourceSample(
        tMs: 250,
        cpuCores: 2.0,
        rssBytes: 200 << 20,
        workerOwnRssBytes: 200 << 20,
        coordinatorCpuCores: 0.1,
        coordinatorRssBytes: 50 << 20,
        workers: {0: (cpuCores: 2.0, rssBytes: 200 << 20)},
        systemCpuCores: 4.126,
        systemMemoryBytes: 20 << 30,
        availableMemoryBytes: 12 << 30,
        memoryPressure: MemoryPressure.normal,
      ),
      ResourceSample(
        tMs: 500,
        cpuCores: 4.0,
        rssBytes: 400 << 20,
        workerOwnRssBytes: 400 << 20,
        coordinatorCpuCores: 0.2,
        coordinatorRssBytes: 60 << 20,
        workers: {0: (cpuCores: 2.0, rssBytes: 200 << 20), 1: (cpuCores: 2.0, rssBytes: 200 << 20)},
        systemCpuCores: 7.454,
        systemMemoryBytes: 26 << 30,
        availableMemoryBytes: 5 << 30,
        memoryPressure: MemoryPressure.warn,
      ),
      ResourceSample(
        tMs: 750,
        cpuCores: 3.0,
        rssBytes: 300 << 20,
        workerOwnRssBytes: 300 << 20,
        coordinatorCpuCores: 0.1,
        coordinatorRssBytes: 55 << 20,
        workers: {0: (cpuCores: 3.0, rssBytes: 300 << 20)},
        systemCpuCores: 5.0,
        systemMemoryBytes: 23 << 30,
        availableMemoryBytes: 7 << 30,
        memoryPressure: MemoryPressure.warn,
      ),
    ]);

    final populatedJson = populated.toJson(
      processors: 8,
      workers: 2,
      totalMs: 1000,
      testsMs: 800,
      tests: const [],
      totalMemoryBytes: 32 << 30,
    );
    expect(populatedJson['meta'], {
      'processors': 8,
      'workers': 2,
      'totalMs': 1000,
      'testsMs': 800,
      'totalMemoryBytes': 32 << 30,
      'avgCpuCores': 3.0,
      'peakCpuCores': 4.0,
      'peakSystemCpuCores': 7.45,
      'avgRssBytes': 300 << 20,
      'peakRssBytes': 400 << 20,
      'peakSystemMemoryBytes': 26 << 30,
      'minAvailableMemoryBytes': 5 << 30,
      'memoryPressureCounts': {'normal': 1, 'warn': 2},
    });

    final sparse = ResourceMonitor(clock: Stopwatch(), liveWorkers: () => const [], processors: 8);
    sparse.samples.add(
      const ResourceSample(
        tMs: 250,
        cpuCores: 1.5,
        rssBytes: 100 << 20,
        workerOwnRssBytes: 100 << 20,
        coordinatorCpuCores: 0.05,
        coordinatorRssBytes: 40 << 20,
        workers: {},
      ),
    );
    final sparseMeta =
        sparse.toJson(processors: 8, workers: 1, totalMs: 500, testsMs: 400, tests: const [])['meta']!
            as Map<String, Object?>;
    expect(sparseMeta, {
      'processors': 8,
      'workers': 1,
      'totalMs': 500,
      'testsMs': 400,
      'avgCpuCores': 1.5,
      'peakCpuCores': 1.5,
      'avgRssBytes': 100 << 20,
      'peakRssBytes': 100 << 20,
    });
    expect(sparseMeta.containsKey('totalMemoryBytes'), isFalse);
    expect(sparseMeta.containsKey('peakSystemCpuCores'), isFalse);
    expect(sparseMeta.containsKey('peakSystemMemoryBytes'), isFalse);
    expect(sparseMeta.containsKey('minAvailableMemoryBytes'), isFalse);
    expect(sparseMeta.containsKey('memoryPressureCounts'), isFalse);
  });

  test('the recent CPU of the machine averages one second and forgets older samples', () async {
    final sampler = _FakeSampler();
    var now = 0;
    final monitor = ResourceMonitor(
      clock: Stopwatch(),
      liveWorkers: () => const [],
      processors: 8,
      sampler: sampler,
      nowMs: () => now,
    );
    Future<double?> recent(int tMs, double? cores) async {
      now = tMs;
      sampler.cores = cores;
      await monitor.sampleOnce();
      return monitor.samples.last.recentSystemCpuCores;
    }

    expect(await recent(0, 2), 2);
    expect(await recent(500, 4), 3);
    expect(await recent(1000, 6), 5);
    // The OS tells nothing for a moment.
    expect(await recent(1500, null), 6);
    expect(await recent(2000, null), isNull);
  });

  test('ResourceMonitor requests descendants only for workers, not the coordinator', () async {
    final sampler = _FakeSampler()
      ..stats = [
        (pid: 100, ownRssBytes: 10, rssBytes: 10, pcpu: 0, cpuTimeMs: 0),
        (pid: 200, ownRssBytes: 20, rssBytes: 200, pcpu: 0, cpuTimeMs: 0),
        (pid: 300, ownRssBytes: 30, rssBytes: 300, pcpu: 0, cpuTimeMs: 0),
      ];
    var now = 0;
    final monitor = ResourceMonitor(
      clock: Stopwatch(),
      liveWorkers: () => const [(workerId: 1, pid: 200), (workerId: 2, pid: 300)],
      coordinatorPid: 100,
      processors: 8,
      sampler: sampler,
      nowMs: () => now,
    );
    now = 250;
    await monitor.sampleOnce();
    expect(sampler.lastPids, [100, 200, 300]);
    expect(sampler.lastIncludeDescendantsOf, {200, 300});
    expect(monitor.samples.single.workerOwnRssBytes, 50);
    expect(monitor.samples.single.rssBytes, 500);
  });

  group('ResourceMonitor CPU of a worker whose counter drops', () {
    /// Samples a worker every 250ms and returns its cores after the first one.
    Future<List<double>> coresOf(List<int> cpuTimesMs, {int Function(int index)? workerIdAt}) async {
      var workerId = 1;
      final sampler = _FakeSampler();
      var now = 0;
      final monitor = ResourceMonitor(
        clock: Stopwatch(),
        liveWorkers: () => [(workerId: workerId, pid: 200)],
        coordinatorPid: 100,
        processors: 8,
        sampler: sampler,
        nowMs: () => now,
      );
      for (final (index, cpuTimeMs) in cpuTimesMs.indexed) {
        workerId = workerIdAt?.call(index) ?? 1;
        now += 250;
        sampler.stats = [(pid: 200, cpuTimeMs: cpuTimeMs, pcpu: 0, ownRssBytes: 0, rssBytes: 0)];
        await monitor.sampleOnce();
      }
      return [for (final sample in monitor.samples.skip(1)) sample.workers.values.single.cpuCores];
    }

    test('spreads the time over both intervals after a temporary drop', () async {
      expect(await coresOf([307, 26, 407, 657]), [0, 0.2, 1]);
    });

    test('starts over from the lower counter after a permanent drop', () async {
      expect(await coresOf([10000, 1000, 1250, 1500]), [0, 0, 1]);
    });

    test('starts over when a new worker gets the same PID', () async {
      expect(await coresOf([100, 5000, 5250], workerIdAt: (index) => index == 0 ? 1 : 2), [0, 1]);
    });
  });

  test('ResourceMonitor counts CPU and memory of subprocesses spawned by a worker', () async {
    final dir = await Directory.systemTemp.createTemp('hottest_child_cpu_');
    addTearDown(() => dir.deleteSync(recursive: true));

    final childScript = File('${dir.path}/burn.dart')
      ..writeAsStringSync('''
import 'dart:io';

void main(List<String> args) {
  final durationMs = int.parse(args[0]);
  final allocated = List<int>.filled(4 * 1024 * 1024, 1);
  final watch = Stopwatch()..start();
  var acc = 0;
  while (watch.elapsedMilliseconds < durationMs) {
    for (var i = 0; i < 100000; i++) {
      acc = (acc + i + allocated[i % allocated.length]) & 0x7fffffff;
    }
  }
  stdout.writeln(acc);
}
''');

    final workerScript = File('${dir.path}/worker.dart')
      ..writeAsStringSync('''
import 'dart:io';

Future<void> main(List<String> args) async {
  stdout.writeln('READY');
  await stdout.flush();
  await Process.run(Platform.resolvedExecutable, [args[0], '300']);
  stdout.writeln('DONE');
  await stdout.flush();
  await Future<void>.delayed(const Duration(seconds: 10));
}
''');

    final worker = await Process.start(Platform.resolvedExecutable, [workerScript.path, childScript.path]);
    addTearDown(() async {
      worker.kill();
      await worker.exitCode;
    });

    final lines = worker.stdout.transform(utf8.decoder).transform(const LineSplitter()).asBroadcastStream();
    final doneFuture = lines.firstWhere((line) => line == 'DONE');
    await lines.firstWhere((line) => line == 'READY');

    final clock = Stopwatch()..start();
    final monitor = ResourceMonitor(
      clock: clock,
      liveWorkers: () => [(workerId: 1, pid: worker.pid)],
      interval: const Duration(milliseconds: 100),
    )..start();
    addTearDown(monitor.stop);

    await doneFuture;
    await monitor.stop();
    // The child has been reaped, so the last sample is the worker alone.
    final samplesBefore = monitor.samples.length;
    await monitor.sampleOnce();
    expect(monitor.samples, hasLength(samplesBefore + 1));
    expect(monitor.samples.last.workers, contains(1));

    final workerCpus = [for (final sample in monitor.samples) ?sample.workers[1]?.cpuCores];
    final workerRss = [for (final sample in monitor.samples) ?sample.workers[1]?.rssBytes];
    expect(workerCpus, isNotEmpty);
    final peakCpu = workerCpus.reduce((a, b) => a > b ? a : b);
    expect(peakCpu, greaterThan(0.1), reason: 'busy child process CPU should be attributed to its worker');

    // The idle parent after child exit should hold noticeably less memory than peak (parent + child).
    final peakRss = workerRss.reduce((a, b) => a > b ? a : b);
    final afterExitRss = workerRss.last;
    expect(peakRss, greaterThan(afterExitRss + 10 * 1024 * 1024));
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
    expect(monitor.samples.first.availableMemoryBytes, inExclusiveRange(0, availableMemoryBytes()!));
    expect(monitor.samples.first.coordinatorRssBytes, greaterThan(10 * 1024 * 1024));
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
      totalMemoryBytes: availableMemoryBytes(),
      tests: const [
        TestTimelineEntry(
          name: 'test/a_test.dart (setUpAll)',
          file: 'test/a_test.dart',
          worker: 0,
          hook: true,
          startMs: 0,
          endMs: 10,
          ms: 10,
          cpuMs: null,
          outcome: 'passed',
        ),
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
    final meta = encoded['meta']! as Map;
    expect(meta['processors'], 8);
    expect(meta['totalMemoryBytes'], availableMemoryBytes());
    expect(meta['peakSystemCpuCores'], isA<num>());
    expect(meta['peakSystemMemoryBytes'], greaterThan(0));
    expect(meta['minAvailableMemoryBytes'], greaterThan(0));
    expect((encoded['tests']! as List).single, containsPair('name', 'test/a_test.dart passes'));
    expect((encoded['hooks']! as List).single, containsPair('name', 'test/a_test.dart (setUpAll)'));
    final firstSample = (encoded['samples']! as List).first as Map;
    expect(firstSample['systemMemoryBytes'], greaterThan(0));
    expect(firstSample['availableMemoryBytes'], greaterThan(0));
    if (Platform.isMacOS) {
      expect(firstSample['memoryPressure'], isA<String>());
      expect(meta['memoryPressureCounts'], isA<Map>());
    }
  });
}

class _FakeSampler implements ResourceSampler {
  double? cores;
  List<int>? lastPids;
  Set<int>? lastIncludeDescendantsOf;
  List<ProcessStat>? stats;

  @override
  double? systemCpuCores(int tMs) => cores;

  @override
  int? systemMemoryBytes() => null;

  @override
  int? memoryHeadroomBytes({MemoryPressure? pressure}) => null;

  @override
  MemoryPressure? memoryPressure() => null;

  @override
  Future<List<ProcessStat>> processStats(List<int> pids, {Set<int> includeDescendantsOf = const {}}) async {
    lastPids = List.of(pids);
    lastIncludeDescendantsOf = Set.of(includeDescendantsOf);
    return stats ?? [(pid: pids.first, cpuTimeMs: 0, pcpu: 0, ownRssBytes: 0, rssBytes: 0)];
  }
}
