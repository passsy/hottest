import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/worker_scaler.dart';
import 'package:test/test.dart';

ResourceSample _sample({
  required int tMs,
  required double cpuCores,
  required int rssBytes,
  required int workerCount,
  int? freeMemoryPercent,
}) {
  final perCpu = workerCount == 0 ? 0.0 : cpuCores / workerCount;
  final perRss = workerCount == 0 ? 0 : rssBytes ~/ workerCount;
  return ResourceSample(
    tMs: tMs,
    cpuCores: cpuCores,
    rssBytes: rssBytes,
    coordinatorCpuCores: 0.05,
    coordinatorRssBytes: 30 * 1024 * 1024,
    workers: {for (var i = 0; i < workerCount; i++) i: (cpuCores: perCpu, rssBytes: perRss)},
    freeMemoryPercent: freeMemoryPercent,
  );
}

void main() {
  const gb = 1024 * 1024 * 1024;

  test('usableMemoryBytes parses /proc/meminfo and honors cgroup memory.max', () {
    const meminfo = '''
MemTotal:       32768000 kB
MemFree:        16000000 kB
''';
    expect(usableMemoryBytes(meminfo: meminfo), 32768000 * 1024);
    expect(usableMemoryBytes(meminfo: meminfo, memoryMax: '8589934592'), 8589934592);
    expect(usableMemoryBytes(meminfo: meminfo, memoryMax: 'max'), 32768000 * 1024);
  });

  test('Options enables autoScaleWorkers only when --workers and --watch are omitted', () {
    expect(Options.parse(const []).autoScaleWorkers, isTrue);
    expect(Options.parse(const ['-j', '8']).autoScaleWorkers, isFalse);
    expect(Options.parse(const ['--workers=12']).autoScaleWorkers, isFalse);
    expect(Options.parse(const ['--watch']).autoScaleWorkers, isFalse);
  });

  test('does not scale up during warmup or when CPU is already saturated', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 13, totalMemoryBytes: 64 * gb, isFlutter: true);
    final lowCpuSamples = [
      _sample(tMs: 3000, cpuCores: 4.5, rssBytes: 7 * gb, workerCount: 13),
      _sample(tMs: 4000, cpuCores: 4.5, rssBytes: 7 * gb, workerCount: 13),
    ];
    // Still inside 5s warmup.
    expect(
      scaler.workersToAdd(elapsedMs: 4000, currentWorkers: 13, remainingWorkMs: 1200000, samples: lowCpuSamples),
      0,
    );

    // After warmup, CPU-bound suite (13.5 / 18 cores) adds 0 workers.
    final highCpuSamples = [
      _sample(tMs: 6000, cpuCores: 13.5, rssBytes: 7 * gb, workerCount: 13),
      _sample(tMs: 7000, cpuCores: 13.8, rssBytes: 7 * gb, workerCount: 13),
    ];
    expect(
      scaler.workersToAdd(elapsedMs: 7000, currentWorkers: 13, remainingWorkMs: 500000, samples: highCpuSamples),
      0,
    );
  });

  test('scales wait-bound suites in smooth capped steps with cooldown', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 13, totalMemoryBytes: 64 * gb, isFlutter: true);
    final waitSamples = [
      _sample(tMs: 6000, cpuCores: 4.8, rssBytes: 7 * gb, workerCount: 13),
      _sample(tMs: 7000, cpuCores: 5.0, rssBytes: 7 * gb, workerCount: 13),
    ];
    // First scale-up step is capped at maxStep = 7 (13 -> 20).
    final firstAdd = scaler.workersToAdd(
      elapsedMs: 7000,
      currentWorkers: 13,
      remainingWorkMs: 1500000,
      samples: waitSamples,
    );
    expect(firstAdd, scaler.maxStep);

    // Inside cooldown (7000 + 2000 < 7000 + 4000): adds 0.
    expect(
      scaler.workersToAdd(
        elapsedMs: 9000,
        currentWorkers: 13 + firstAdd,
        remainingWorkMs: 1400000,
        samples: [
          _sample(tMs: 8000, cpuCores: 7.0, rssBytes: 11 * gb, workerCount: 13 + firstAdd),
          _sample(tMs: 9000, cpuCores: 7.2, rssBytes: 11 * gb, workerCount: 13 + firstAdd),
        ],
      ),
      0,
    );

    // After cooldown: scales up another step while CPU is still well below target.
    final secondAdd = scaler.workersToAdd(
      elapsedMs: 12000,
      currentWorkers: 13 + firstAdd,
      remainingWorkMs: 1200000,
      samples: [
        _sample(tMs: 11000, cpuCores: 7.5, rssBytes: 12 * gb, workerCount: 13 + firstAdd),
        _sample(tMs: 12000, cpuCores: 7.8, rssBytes: 12 * gb, workerCount: 13 + firstAdd),
      ],
    );
    expect(secondAdd, greaterThan(0));
  });

  test('enforces RAM budget so extra workers never exhaust system memory', () {
    // 16 GB machine -> 55% budget = 8.8 GB.
    final scaler = AdaptiveWorkerScaler(processors: 12, baseWorkers: 9, totalMemoryBytes: 16 * gb, isFlutter: true);
    // Already at 8.5 GB RSS -> no RAM headroom left even though CPU is low.
    final highRamSamples = [
      _sample(tMs: 6000, cpuCores: 2.5, rssBytes: (8.5 * gb).round(), workerCount: 9),
      _sample(tMs: 7000, cpuCores: 2.5, rssBytes: (8.5 * gb).round(), workerCount: 9),
    ];
    expect(
      scaler.workersToAdd(elapsedMs: 7000, currentWorkers: 9, remainingWorkMs: 600000, samples: highRamSamples),
      0,
    );
  });

  test('does not scale up when little remaining work is left', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 13, totalMemoryBytes: 64 * gb, isFlutter: true);
    final samples = [
      _sample(tMs: 6000, cpuCores: 4.0, rssBytes: 7 * gb, workerCount: 13),
      _sample(tMs: 7000, cpuCores: 4.0, rssBytes: 7 * gb, workerCount: 13),
    ];
    // 40s total remaining across 13 workers is only ~3s wall time (< 6s floor).
    expect(scaler.workersToAdd(elapsedMs: 7000, currentWorkers: 13, remainingWorkMs: 40000, samples: samples), 0);
  });

  test('flutterEnginesBeforeRecycle scales with available RAM and worker count', () {
    // Unknown memory falls back to a safe default.
    expect(flutterEnginesBeforeRecycle(totalMemoryBytes: null, workers: 8), 120);
    // 64 GB with 13 workers -> capped at 200 engines/worker.
    expect(flutterEnginesBeforeRecycle(totalMemoryBytes: 64 * gb, workers: 13), 200);
    // 64 GB with 32 adaptive workers -> tighter per-worker budget (~85 engines).
    expect(flutterEnginesBeforeRecycle(totalMemoryBytes: 64 * gb, workers: 32), inInclusiveRange(80, 100));
    // 16 GB with 6 workers -> ~138 engines/worker.
    expect(flutterEnginesBeforeRecycle(totalMemoryBytes: 16 * gb, workers: 6), inInclusiveRange(130, 150));
    // Tight 4 GB container with 8 workers -> clamped at floor of 40 engines.
    expect(flutterEnginesBeforeRecycle(totalMemoryBytes: 4 * gb, workers: 8), 40);
  });

  test('does not scale up while less than half of the system memory is free', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 13, totalMemoryBytes: 64 * gb, isFlutter: true);
    int add(int free) {
      final samples = [
        _sample(tMs: 6000, cpuCores: 4.8, rssBytes: 7 * gb, workerCount: 13, freeMemoryPercent: free),
        _sample(tMs: 7000, cpuCores: 5.0, rssBytes: 7 * gb, workerCount: 13, freeMemoryPercent: free),
      ];
      return scaler.workersToAdd(elapsedMs: 7000, currentWorkers: 13, remainingWorkMs: 1500000, samples: samples);
    }

    expect(add(40), 0);
    expect(add(80), greaterThan(0));
  });

  test('recyclesForMemory recycles a worker that outgrew its share or under memory pressure', () {
    bool recycles({int engines = 10, int? rss, int workers = 13, int? free}) {
      return recyclesForMemory(
        engines: engines,
        rssBytes: rss,
        workers: workers,
        totalMemoryBytes: 64 * gb,
        freeMemoryPercent: free,
      );
    }

    // 64 GB / 2 / 13 workers is about 2.46 GB per worker.
    expect(recycles(rss: 2 * gb, free: 60), isFalse);
    expect(recycles(rss: 3 * gb, free: 60), isTrue);
    // More workers, smaller share.
    expect(recycles(rss: 1 * gb, workers: 36, free: 60), isTrue);
    // Under pressure, once a worker ran enough engines to be worth restarting.
    expect(recycles(rss: 1 * gb, free: 20), isFalse);
    expect(recycles(engines: 20, rss: 1 * gb, free: 20), isTrue);
    // Nothing measured, nothing to decide on.
    expect(recycles(), isFalse);
  });
}
