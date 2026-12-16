import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/file_scheduler.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/worker_scaler.dart';
import 'package:test/test.dart';

ResourceSample _sample({
  required int tMs,
  required double cpuCores,
  required int rssBytes,
  required int workerCount,
  double? systemCpuCores,
  int? availableMemoryBytes,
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
    systemCpuCores: systemCpuCores,
    availableMemoryBytes: availableMemoryBytes,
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
      scaler.decide(
        elapsedMs: 4000,
        activeWorkers: 13,
        liveWorkerCount: 13,
        remainingWorkMs: 1200000,
        samples: lowCpuSamples,
      ),
      (delta: 0, retireParked: false),
    );

    // After warmup, CPU-bound suite (13.5 / 18 cores) holds steady.
    final highCpuSamples = [
      _sample(tMs: 6000, cpuCores: 13.5, rssBytes: 7 * gb, workerCount: 13),
      _sample(tMs: 7000, cpuCores: 13.8, rssBytes: 7 * gb, workerCount: 13),
    ];
    expect(
      scaler.decide(
        elapsedMs: 7000,
        activeWorkers: 13,
        liveWorkerCount: 13,
        remainingWorkMs: 500000,
        samples: highCpuSamples,
      ),
      (delta: 0, retireParked: false),
    );
  });

  test('scales wait-bound suites in smooth capped steps with cooldown', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 13, totalMemoryBytes: 64 * gb, isFlutter: true);
    final waitSamples = [
      _sample(tMs: 6000, cpuCores: 4.8, rssBytes: 7 * gb, workerCount: 13),
      _sample(tMs: 7000, cpuCores: 5.0, rssBytes: 7 * gb, workerCount: 13),
    ];
    // First scale-up step is capped at maxStep = 7 (13 -> 20).
    final first = scaler.decide(
      elapsedMs: 7000,
      activeWorkers: 13,
      liveWorkerCount: 13,
      remainingWorkMs: 1500000,
      samples: waitSamples,
    );
    expect(first, (delta: scaler.maxStep, retireParked: false));

    // Inside cooldown (7000 + 2000 < 7000 + 4000): holds steady.
    expect(
      scaler.decide(
        elapsedMs: 9000,
        activeWorkers: 13 + first.delta,
        liveWorkerCount: 13 + first.delta,
        remainingWorkMs: 1400000,
        samples: [
          _sample(tMs: 8000, cpuCores: 7.0, rssBytes: 11 * gb, workerCount: 13 + first.delta),
          _sample(tMs: 9000, cpuCores: 7.2, rssBytes: 11 * gb, workerCount: 13 + first.delta),
        ],
      ),
      (delta: 0, retireParked: false),
    );

    // After cooldown: CPU climbed by ~2.75 cores (~0.39/worker >= 0.20), so it scales up again.
    final second = scaler.decide(
      elapsedMs: 12000,
      activeWorkers: 13 + first.delta,
      liveWorkerCount: 13 + first.delta,
      remainingWorkMs: 1200000,
      samples: [
        _sample(tMs: 11000, cpuCores: 7.5, rssBytes: 12 * gb, workerCount: 13 + first.delta),
        _sample(tMs: 12000, cpuCores: 7.8, rssBytes: 12 * gb, workerCount: 13 + first.delta),
      ],
    );
    expect(second.delta, greaterThan(0));
    expect(second.retireParked, isFalse);
  });

  test('scales back down to baseWorkers when suite shifts from wait-bound to CPU-bound', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 13, totalMemoryBytes: 64 * gb, isFlutter: true);
    // Wait-bound phase: 13 -> 20.
    final up = scaler.decide(
      elapsedMs: 7000,
      activeWorkers: 13,
      liveWorkerCount: 13,
      remainingWorkMs: 1500000,
      samples: [
        _sample(tMs: 6000, cpuCores: 4.8, rssBytes: 7 * gb, workerCount: 13),
        _sample(tMs: 7000, cpuCores: 5.0, rssBytes: 7 * gb, workerCount: 13),
      ],
    );
    expect(up.delta, 7);
    var active = 13 + up.delta; // 20

    // Suite hits 100% CPU-bound files: 20 workers saturate 17.0 / 18 cores (>= 0.90 * 18 = 16.2).
    // Steps down smoothly (halving excess above baseWorkers: 20 -> 16 -> 14 -> 13) and soft-parks.
    var t = 12000;
    final steps = <int>[];
    while (active > 13) {
      final decision = scaler.decide(
        elapsedMs: t,
        activeWorkers: active,
        liveWorkerCount: 20,
        remainingWorkMs: 800000,
        samples: [
          _sample(tMs: t - 1000, cpuCores: 16.8, rssBytes: 12 * gb, workerCount: 20),
          _sample(tMs: t, cpuCores: 17.0, rssBytes: 12 * gb, workerCount: 20),
        ],
      );
      expect(decision.delta, lessThan(0));
      expect(decision.retireParked, isFalse);
      active += decision.delta;
      steps.add(active);
      t += 5000;
    }
    expect(steps, [16, 14, 13]);

    // Never scales below baseWorkers even while saturated.
    expect(
      scaler.decide(
        elapsedMs: t,
        activeWorkers: 13,
        liveWorkerCount: 20,
        remainingWorkMs: 500000,
        samples: [
          _sample(tMs: t - 1000, cpuCores: 17.0, rssBytes: 12 * gb, workerCount: 20),
          _sample(tMs: t, cpuCores: 17.2, rssBytes: 12 * gb, workerCount: 20),
        ],
      ),
      (delta: 0, retireParked: false),
    );
  });

  test('fractional quotas round up worker sizing but not the CPU saturation threshold', () {
    final limits = resolveLinuxCpuLimits(
      online: 16,
      status: null,
      procSelfCgroup: null,
      readCpuMax: (_) => '250000 100000',
    );
    expect(limits.processors, 3);
    expect(limits.capacity, 2.5);
    final scaler = AdaptiveWorkerScaler(
      processors: limits.capacity,
      baseWorkers: 2,
      totalMemoryBytes: null,
      isFlutter: false,
    );
    expect(scaler.maxWorkers, 6);
    final decision = scaler.decide(
      elapsedMs: 6000,
      activeWorkers: 6,
      liveWorkerCount: 6,
      remainingWorkMs: 90000,
      samples: [
        for (final time in [5500, 6000]) _sample(tMs: time, cpuCores: 2.5, rssBytes: 0, workerCount: 6),
      ],
    );
    expect(decision, (delta: -2, retireParked: false));
  });

  test('incomplete samples block growth but not retirement under RAM pressure', () {
    ScaleDecision decide(int rss, {int active = 12}) =>
        AdaptiveWorkerScaler(processors: 16, baseWorkers: 9, totalMemoryBytes: 16 * gb, isFlutter: true).decide(
          elapsedMs: 6000,
          activeWorkers: active,
          liveWorkerCount: 12,
          remainingWorkMs: 120000,
          samples: [
            _sample(tMs: 5500, cpuCores: 1, rssBytes: rss, workerCount: 12),
            _sample(tMs: 6000, cpuCores: 1, rssBytes: rss, workerCount: 10),
          ],
        );
    expect(decide(4 * gb), (delta: 0, retireParked: false));
    expect(decide(4 * gb, active: 9), (delta: 0, retireParked: false));
    expect(decide(12 * gb), (delta: -4, retireParked: true));
    expect(decide(12 * gb, active: 11), (delta: 0, retireParked: true));
  });

  test('growth during initial ramp-up never lowers the concurrency target', () {
    final scheduler = FileScheduler(
      {
        'file': [0],
      },
      expectedMs: (_) => null,
      workers: 14,
    );
    final pool = WorkerConcurrency(scheduler, live: 3);
    expect(pool.apply((delta: 7, retireParked: false)), 7);
    expect(scheduler.workers, 14);
    while (pool.live < 14) {
      pool.started();
    }
    expect(pool.tryPark(0), isFalse);
  });

  test('parks between files and reuses warm slots as CPU demand changes', () {
    final scheduler = FileScheduler(
      {
        for (var i = 0; i < 10; i++) '$i.dart': [2 * i, 2 * i + 1],
      },
      expectedMs: (_) => 10000,
      workers: 2,
    );
    final pool = WorkerConcurrency(scheduler, live: 2);
    final scaler = AdaptiveWorkerScaler(processors: 4, baseWorkers: 2, totalMemoryBytes: null, isFlutter: false);
    int tick(int time, double cpu) => pool.apply(
      scaler.decide(
        elapsedMs: time,
        activeWorkers: pool.active,
        liveWorkerCount: pool.live,
        remainingWorkMs: scheduler.remainingMs,
        claimableWork: scheduler.claimableWork,
        samples: [
          for (final t in [time - 500, time]) _sample(tMs: t, cpuCores: cpu, rssBytes: 0, workerCount: pool.live),
        ],
      ),
    );
    expect(tick(6000, 0.8), 2);
    pool
      ..started()
      ..started();
    expect(pool.active, 4);
    expect(tick(11000, 0.04), 2); // A drop in CPU can mean more waiting.
    pool
      ..started()
      ..started();
    expect(pool.active, 6);
    scheduler.next(0);
    expect(tick(16000, 3.9), 0);
    expect(pool.tryPark(0), isFalse);
    scheduler.next(0);
    expect(pool.tryPark(0), isTrue);
    expect(pool.tryPark(1), isTrue);
    expect(pool.tryPark(2), isFalse);
    expect(pool.active, 4);
    expect(pool.live, 6);
    expect(tick(21000, 0.2), 0);
    expect(pool.tryResume(0), isTrue);
    expect(pool.tryResume(1), isTrue);
    expect(pool.active, 6);
  });

  test('only adds workers for unclaimed files even if owned files have hours left', () {
    final scheduler = FileScheduler({
      'a': [0, 1],
      'b': [2, 3],
      'c': [4, 5],
    }, expectedMs: (_) => 3600000);
    scheduler
      ..next(0)
      ..next(1);
    int growth() => AdaptiveWorkerScaler(processors: 4, baseWorkers: 2, totalMemoryBytes: null, isFlutter: false)
        .decide(
          elapsedMs: 6000,
          activeWorkers: 2,
          liveWorkerCount: 2,
          remainingWorkMs: scheduler.remainingMs,
          claimableWork: scheduler.claimableWork,
          samples: [
            for (final t in [5000, 6000]) _sample(tMs: t, cpuCores: 0.1, rssBytes: 0, workerCount: 2),
          ],
        )
        .delta;
    expect(growth(), 1);
    scheduler.next(2);
    expect(growth(), 0);
  });

  test('uses systemCpuCores to avoid scaling into external load and scales down if external load spikes', () {
    final scaler = AdaptiveWorkerScaler(processors: 10, baseWorkers: 7, totalMemoryBytes: 32 * gb, isFlutter: true);
    // Workers only get 4.5 cores, but another app uses 4.5 cores -> systemCpu = 9.0 / 10.
    expect(
      scaler.decide(
        elapsedMs: 7000,
        activeWorkers: 7,
        liveWorkerCount: 7,
        remainingWorkMs: 500000,
        samples: [
          _sample(tMs: 6000, cpuCores: 4.5, systemCpuCores: 9.0, rssBytes: 4 * gb, workerCount: 7),
          _sample(tMs: 7000, cpuCores: 4.5, systemCpuCores: 9.0, rssBytes: 4 * gb, workerCount: 7),
        ],
      ),
      (delta: 0, retireParked: false),
    );

    // When machine is quiet, scales up (7 -> 11).
    final up = scaler.decide(
      elapsedMs: 12000,
      activeWorkers: 7,
      liveWorkerCount: 7,
      remainingWorkMs: 500000,
      samples: [
        _sample(tMs: 11000, cpuCores: 3.5, systemCpuCores: 3.7, rssBytes: 4 * gb, workerCount: 7),
        _sample(tMs: 12000, cpuCores: 3.5, systemCpuCores: 3.7, rssBytes: 4 * gb, workerCount: 7),
      ],
    );
    expect(up.delta, 4);

    // External build starts while scaled up: workers have 5.5 cores, systemCpu = 9.4 >= 9.0 -> scales down!
    final down = scaler.decide(
      elapsedMs: 17000,
      activeWorkers: 11,
      liveWorkerCount: 11,
      remainingWorkMs: 450000,
      samples: [
        _sample(tMs: 16000, cpuCores: 3.6, systemCpuCores: 9.4, rssBytes: 6 * gb, workerCount: 11),
        _sample(tMs: 17000, cpuCores: 3.6, systemCpuCores: 9.4, rssBytes: 6 * gb, workerCount: 11),
      ],
    );
    expect(down.delta, lessThan(0));
    expect(down.retireParked, isFalse);

    // Once the external build ends, the scaler can scale back up again.
    final recovered = scaler.decide(
      elapsedMs: 22000,
      activeWorkers: 11 + down.delta,
      liveWorkerCount: 11,
      remainingWorkMs: 400000,
      samples: [
        _sample(tMs: 21000, cpuCores: 3.5, systemCpuCores: 3.7, rssBytes: 6 * gb, workerCount: 11),
        _sample(tMs: 22000, cpuCores: 3.5, systemCpuCores: 3.7, rssBytes: 6 * gb, workerCount: 11),
      ],
    );
    expect(recovered.delta, greaterThan(0));
  });

  test('window averages do not overestimate load when quantized worker samples alternate', () {
    // 4-core machine: actual system CPU is 2.1 cores, quantized worker samples alternate 0 and 4.
    final scaler = AdaptiveWorkerScaler(processors: 4, baseWorkers: 3, totalMemoryBytes: 16 * gb, isFlutter: true);
    final decision = scaler.decide(
      elapsedMs: 7000,
      activeWorkers: 3,
      liveWorkerCount: 3,
      remainingWorkMs: 200000,
      samples: [
        _sample(tMs: 5500, cpuCores: 0.0, systemCpuCores: 2.1, rssBytes: 2 * gb, workerCount: 3),
        _sample(tMs: 6000, cpuCores: 4.0, systemCpuCores: 2.1, rssBytes: 2 * gb, workerCount: 3),
        _sample(tMs: 6500, cpuCores: 0.0, systemCpuCores: 2.1, rssBytes: 2 * gb, workerCount: 3),
        _sample(tMs: 7000, cpuCores: 4.0, systemCpuCores: 2.1, rssBytes: 2 * gb, workerCount: 3),
      ],
    );
    // Window average is 2.0 worker / 2.1 system (< scaleUpThresholdCpu 2.65) -> scales up!
    expect(decision.delta, greaterThan(0));
  });

  test('enforces RAM budget on scale-up, allows unparking warm workers, and retires under RAM pressure', () {
    // 16 GB machine -> 55% budget = 8.8 GB.
    final scaler = AdaptiveWorkerScaler(processors: 12, baseWorkers: 9, totalMemoryBytes: 16 * gb, isFlutter: true);
    // Already at 8.5 GB RSS with no parked workers -> no RAM headroom to spawn new workers.
    expect(
      scaler.decide(
        elapsedMs: 7000,
        activeWorkers: 9,
        liveWorkerCount: 9,
        remainingWorkMs: 600000,
        samples: [
          _sample(tMs: 6000, cpuCores: 2.5, rssBytes: (8.5 * gb).round(), workerCount: 9),
          _sample(tMs: 7000, cpuCores: 2.5, rssBytes: (8.5 * gb).round(), workerCount: 9),
        ],
      ),
      (delta: 0, retireParked: false),
    );

    // With 3 already-live parked workers under budget (8.5 GB), unparking them costs 0 extra RAM.
    final unpark = scaler.decide(
      elapsedMs: 7000,
      activeWorkers: 9,
      liveWorkerCount: 12,
      remainingWorkMs: 600000,
      samples: [
        _sample(tMs: 6000, cpuCores: 2.5, rssBytes: (8.5 * gb).round(), workerCount: 12),
        _sample(tMs: 7000, cpuCores: 2.5, rssBytes: (8.5 * gb).round(), workerCount: 12),
      ],
    );
    expect(unpark, (delta: 3, retireParked: false));

    // Over budget (9.6 GB > 8.8 GB) while parked workers exist -> retires parked workers first.
    final retireParkedFirst = scaler.decide(
      elapsedMs: 12000,
      activeWorkers: 10,
      liveWorkerCount: 12,
      remainingWorkMs: 500000,
      samples: [
        _sample(tMs: 11000, cpuCores: 6.0, rssBytes: (9.6 * gb).round(), workerCount: 12),
        _sample(tMs: 12000, cpuCores: 6.0, rssBytes: (9.6 * gb).round(), workerCount: 12),
      ],
    );
    expect(retireParkedFirst, (delta: 0, retireParked: true));

    // Still over budget with no parked workers left -> scales active workers down with retireParked: true.
    final retireActive = scaler.decide(
      elapsedMs: 17000,
      activeWorkers: 12,
      liveWorkerCount: 12,
      remainingWorkMs: 500000,
      samples: [
        _sample(tMs: 16000, cpuCores: 6.0, rssBytes: (10.5 * gb).round(), workerCount: 12),
        _sample(tMs: 17000, cpuCores: 6.0, rssBytes: (10.5 * gb).round(), workerCount: 12),
      ],
    );
    expect(retireActive.delta, lessThan(0));
    expect(retireActive.retireParked, isTrue);
  });

  test('does not scale up when little remaining work is left', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 13, totalMemoryBytes: 64 * gb, isFlutter: true);
    final samples = [
      _sample(tMs: 6000, cpuCores: 4.0, rssBytes: 7 * gb, workerCount: 13),
      _sample(tMs: 7000, cpuCores: 4.0, rssBytes: 7 * gb, workerCount: 13),
    ];
    // 40s total remaining across 13 workers is only ~3s wall time (< 6s floor).
    expect(
      scaler.decide(elapsedMs: 7000, activeWorkers: 13, liveWorkerCount: 13, remainingWorkMs: 40000, samples: samples),
      (delta: 0, retireParked: false),
    );
  });

  test('Flutter recycling uses live workers for both RAM and remaining work after retirement', () {
    final scheduler = FileScheduler(
      {
        'first': [0],
        'second': [1],
      },
      expectedMs: (_) => 5000,
      workers: 4,
    );
    final pool = WorkerConcurrency(scheduler, live: 4);
    bool recycle(int engines) => pool.shouldRecycleFlutterWorker(engines: engines, totalMemoryBytes: 8 * gb);
    expect(recycle(100), isTrue);
    pool
      ..finished(2)
      ..finished(3);
    expect(pool.peakLive, 4);
    expect(pool.live, 2);
    expect(recycle(80), isFalse);
    scheduler.next(0);
    expect(scheduler.remainingMs, 5000);
    expect(recycle(200), isTrue);
  });

  test('the memory budget shrinks with what other processes leave over', () {
    int? budget({int workers = 0, int? available}) =>
        workerMemoryBudget(totalMemoryBytes: 64 * gb, workerBytes: workers, availableBytes: available);
    expect(budget(), (64 * gb * 0.55).round());
    expect(budget(available: 60 * gb), (64 * gb * 0.55).round());
    expect(budget(workers: 10 * gb, available: 8 * gb), 18 * gb - 64 * gb ~/ 10);
    expect(budget(workers: 2 * gb, available: 1 * gb), 0);
    expect(workerMemoryBudget(totalMemoryBytes: null, workerBytes: 0, availableBytes: gb), isNull);
  });

  test('retires workers below the base count when the machine runs out of memory', () {
    // 64 GB, of which a local model and a VM hold 46 GB.
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 13, totalMemoryBytes: 64 * gb, isFlutter: true);
    ScaleDecision decide(int elapsedMs, int workers, int rssBytes) => scaler.decide(
      elapsedMs: elapsedMs,
      activeWorkers: workers,
      liveWorkerCount: workers,
      remainingWorkMs: 1500000,
      samples: [
        for (final tMs in [elapsedMs - 500, elapsedMs])
          _sample(
            tMs: tMs,
            cpuCores: workers * 0.5,
            rssBytes: rssBytes,
            workerCount: workers,
            availableMemoryBytes: 18 * gb - rssBytes,
          ),
      ],
    );

    final decision = decide(10000, 13, 16 * gb);
    expect(decision.delta, lessThan(0));
    expect(decision.retireParked, isTrue);
    // Within the budget, but without room for another worker.
    expect(decide(20000, 9, 11 * gb), (delta: 0, retireParked: false));
    // The last worker stays, whatever it uses.
    expect(decide(30000, 1, 17 * gb), (delta: 0, retireParked: false));
  });

  test('recycles a Flutter worker that outgrew its share of the budget, however few engines it ran', () {
    final scheduler = FileScheduler(
      {
        'first': [0],
      },
      expectedMs: (_) => 100000,
      workers: 4,
    );
    final pool = WorkerConcurrency(scheduler, live: 4);
    bool recycle(int engines, int workerBytes, {int budgetGb = 8}) => pool.shouldRecycleFlutterWorker(
      engines: engines,
      totalMemoryBytes: 64 * gb,
      workerBytes: workerBytes,
      budgetBytes: budgetGb * gb,
    );
    // Some tests of lotti leave 230 MB behind, each.
    expect(recycle(8, 3 * gb), isTrue);
    expect(recycle(150, gb), isFalse);
    expect(recycle(200, gb), isTrue);
    // A fresh worker stays, however small its share, or the run only starts
    // workers.
    expect(recycle(1, gb, budgetGb: 1), isFalse);
    expect(recycle(2, 600 << 20, budgetGb: 2), isTrue);
    expect(recycle(2, 500 << 20, budgetGb: 2), isFalse);
  });

  test('does not thrash-recycle a worker before it grows past its first-engine baseline', () {
    const mb = 1024 * 1024;
    final scheduler = FileScheduler({
      'first': [0],
    }, expectedMs: (_) => 100000);
    final pool = WorkerConcurrency(scheduler, live: 1);
    bool recycle(int engines, int workerMb, {int baselineMb = 730, int budgetMb = 400}) =>
        pool.shouldRecycleFlutterWorker(
          engines: engines,
          totalMemoryBytes: 16 * gb,
          workerBytes: workerMb * mb,
          baselineBytes: baselineMb * mb,
          budgetBytes: budgetMb * mb,
        );
    // Tight budget (400 MiB) below the worker's fresh 730 MiB baseline:
    // stays alive until it actually grows by > minRecycleGrowthBytes (256 MiB).
    expect(recycle(2, 740), isFalse);
    expect(recycle(20, 730 + 256), isFalse);
    expect(recycle(21, 730 + 257), isTrue);
    // Hard engine ceiling still recycles even without memory growth.
    expect(recycle(maxEnginesBeforeRecycle, 740), isTrue);
    // When budget share is higher than baseline + growth, share still governs.
    expect(recycle(10, 1200, budgetMb: 2048), isFalse);
    expect(recycle(10, 2049, budgetMb: 2048), isTrue);
  });

  test('starts only as many workers as fit the memory that is left', () {
    int affordable(int? availableGb) =>
        affordableWorkers(13, totalMemoryBytes: 64 * gb, availableBytes: availableGb == null ? null : availableGb * gb);
    expect(affordable(null), 13);
    expect(affordable(40), 13);
    expect(affordable(14), 5);
    expect(affordable(1), 1);
  });

  test('scale-up leaves room for every worker to reach the recycling floor', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 4, totalMemoryBytes: 16 * gb, isFlutter: true);
    final decision = scaler.decide(
      elapsedMs: 8000,
      activeWorkers: 4,
      liveWorkerCount: 4,
      remainingWorkMs: 1000000,
      samples: [
        for (final t in [7500, 8000]) _sample(tMs: t, cpuCores: 1, rssBytes: 2 * gb, workerCount: 4),
      ],
    );
    // 8.8 GiB supports five workers at 1.5 GiB each.
    expect(decision.delta, 1);
  });

  test('a small Flutter pool grows one worker at a time with fresh, complete memory data', () {
    ScaleDecision decide({int? free, int age = 0, int count = 2, int peak = gb, int live = 2}) =>
        AdaptiveWorkerScaler(processors: 16, baseWorkers: 12, totalMemoryBytes: 16 * gb, isFlutter: true).decide(
          elapsedMs: 8000,
          sampleClockMs: 12000 + age,
          activeWorkers: 2,
          liveWorkerCount: live,
          remainingWorkMs: 120000,
          samples: [
            for (final time in [11500, 12000])
              _sample(
                tMs: time,
                cpuCores: 1.5,
                rssBytes: time == 11500 ? peak : gb,
                workerCount: count,
                availableMemoryBytes: free,
              ),
          ],
        );
    expect(decide(free: 4 * gb).delta, 1);
    expect(decide(free: 4 * gb, age: 2000).delta, 0);
    expect(decide(free: 4 * gb, count: 1).delta, 0);
    expect(decide(free: 4 * gb, peak: 2 * gb).delta, 0);
    expect(decide(free: 3 * gb).delta, 1);
    expect(decide(free: 2 * gb).delta, 0);
    expect(decide(free: 0, count: 3, live: 3), (delta: 0, retireParked: true));
    expect(decide(free: 0, age: 2000), (delta: -1, retireParked: true));
  });

  test('a light suite can reach 12 workers on 16 CPUs without overcommitting RAM', () {
    const mb = 1024 * 1024;
    ScaleDecision decide(int count, int freeMb, {int growthMb = 0, int? previousFreeMb}) =>
        AdaptiveWorkerScaler(processors: 16, baseWorkers: 12, totalMemoryBytes: 15678 * mb, isFlutter: true).decide(
          elapsedMs: 12000,
          activeWorkers: count,
          liveWorkerCount: count,
          remainingWorkMs: 300000,
          samples: [
            for (final t in [9500, 10000, 10500, 11000, 11500, 12000])
              _sample(
                tMs: t,
                cpuCores: count * 0.75,
                rssBytes: (count * 550 - growthMb * (12000 - t) ~/ 2500) * mb,
                workerCount: count,
                availableMemoryBytes: (t == 9500 ? previousFreeMb ?? freeMb : freeMb) * mb,
              ),
          ],
        );
    expect(decide(5, 3400).delta, 2);
    expect(decide(5, 2787).delta, 1);
    expect(decide(11, 2800).delta, 1);
    expect(decide(5, 2787, growthMb: 400).delta, 0);
    expect(decide(5, 3400, previousFreeMb: 1800).delta, 0);
    expect(decide(11, 1900).delta, 0);
    expect(decide(15, 4000).delta, 0);
  });

  test('a sudden loss of headroom after measured growth retires active workers immediately', () {
    final scaler = AdaptiveWorkerScaler(processors: 16, baseWorkers: 12, totalMemoryBytes: 16 * gb, isFlutter: true);
    ScaleDecision decide(int time, int count, int free) => scaler.decide(
      elapsedMs: time,
      activeWorkers: count,
      liveWorkerCount: count,
      remainingWorkMs: 120000,
      samples: [
        for (final timestamp in [time - 500, time])
          _sample(
            tMs: timestamp,
            cpuCores: 2,
            rssBytes: count * gb ~/ 2,
            workerCount: count,
            availableMemoryBytes: free,
          ),
      ],
    );
    expect(decide(8000, 3, 4 * gb).delta, 1);
    expect(decide(9000, 4, gb ~/ 2), (delta: -3, retireParked: true));
  });

  test('a fractional CPU quota does not disable emergency retirement', () {
    final scaler = AdaptiveWorkerScaler(processors: 0.5, baseWorkers: 4, totalMemoryBytes: 8 * gb, isFlutter: true);
    final decision = scaler.decide(
      elapsedMs: 1000,
      activeWorkers: 4,
      liveWorkerCount: 4,
      remainingWorkMs: 1000,
      samples: [_sample(tMs: 1000, cpuCores: 0.4, rssBytes: 6 * gb, workerCount: 4)],
    );
    expect(decision.delta, lessThan(0));
    expect(decision.retireParked, isTrue);
  });

  test('memory pressure does not wait for the cooldown of a step for the CPU', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 13, totalMemoryBytes: 64 * gb, isFlutter: true);
    ScaleDecision decide(int elapsedMs, int workers, int rssBytes) => scaler.decide(
      elapsedMs: elapsedMs,
      activeWorkers: workers,
      liveWorkerCount: workers,
      remainingWorkMs: 1500000,
      samples: [
        for (final tMs in [elapsedMs - 500, elapsedMs])
          _sample(tMs: tMs, cpuCores: 4, rssBytes: rssBytes, workerCount: workers),
      ],
    );
    expect(decide(10000, 13, 8 * gb).delta, greaterThan(0));
    expect(decide(11000, 16, 40 * gb).delta, lessThan(0));
    // Gives the workers time to leave before the next step.
    expect(decide(12000, 16, 40 * gb).delta, 0);
    expect(decide(13000, 16, 40 * gb).delta, lessThan(0));
  });

  test('--workers is a ceiling that only memory lowers', () {
    ScaleDecision decide({required double cpuCores, required int rssBytes}) =>
        AdaptiveWorkerScaler(
          processors: 18,
          baseWorkers: 8,
          maxWorkers: 8,
          totalMemoryBytes: 64 * gb,
          isFlutter: true,
        ).decide(
          elapsedMs: 10000,
          activeWorkers: 8,
          liveWorkerCount: 8,
          remainingWorkMs: 1500000,
          samples: [
            for (final tMs in [9500, 10000]) _sample(tMs: tMs, cpuCores: cpuCores, rssBytes: rssBytes, workerCount: 8),
          ],
        );
    expect(decide(cpuCores: 2, rssBytes: 8 * gb).delta, 0);
    expect(decide(cpuCores: 18, rssBytes: 8 * gb).delta, 0);
    expect(decide(cpuCores: 2, rssBytes: 40 * gb).delta, lessThan(0));
  });

  test('recycles an oversized worker also when little work is left', () {
    final scheduler = FileScheduler(
      {
        'first': [0],
      },
      expectedMs: (_) => 10,
      workers: 4,
    );
    final pool = WorkerConcurrency(scheduler, live: 4);
    bool recycle(int engines, {int? workerBytes}) => pool.shouldRecycleFlutterWorker(
      engines: engines,
      totalMemoryBytes: 64 * gb,
      workerBytes: workerBytes,
      budgetBytes: workerBytes == null ? null : 8 * gb,
    );
    expect(recycle(8, workerBytes: 3 * gb), isTrue);
    expect(recycle(200, workerBytes: gb), isTrue);
    expect(recycle(199), isFalse);
    expect(
      pool.shouldRecycleFlutterWorker(engines: 2, totalMemoryBytes: 16 * gb, workerBytes: gb + 1, budgetBytes: 4 * gb),
      isTrue,
    );
    expect(recycle(200), isTrue);
    // Retry drives have finished but the warm processes still share RAM.
    for (var slot = 0; slot < 4; slot++) {
      pool.finished(slot);
    }
    expect(
      pool.shouldRecycleFlutterWorker(
        engines: 10,
        totalMemoryBytes: 64 * gb,
        workerBytes: 3 * gb,
        budgetBytes: 8 * gb,
        workerCount: 4,
      ),
      isTrue,
    );
  });

  test('flutterEnginesBeforeRecycle scales with available RAM and worker count', () {
    // Unknown memory falls back to a safe default.
    expect(flutterEnginesBeforeRecycle(totalMemoryBytes: null, workers: 8), 120);
    // 64 GB with 13 workers.
    expect(flutterEnginesBeforeRecycle(totalMemoryBytes: 64 * gb, workers: 13), inInclusiveRange(100, 120));
    // Few workers -> capped at 200 engines/worker.
    expect(flutterEnginesBeforeRecycle(totalMemoryBytes: 64 * gb, workers: 4), 200);
    // 16 GB with 6 workers.
    expect(flutterEnginesBeforeRecycle(totalMemoryBytes: 16 * gb, workers: 6), inInclusiveRange(45, 55));
    // Tight 4 GB container with 8 workers -> clamped at floor of 40 engines.
    expect(flutterEnginesBeforeRecycle(totalMemoryBytes: 4 * gb, workers: 8), 40);
  });
}
