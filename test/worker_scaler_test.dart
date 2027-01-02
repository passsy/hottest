import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/file_scheduler.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_scheduler.dart';
import 'package:hottest/src/worker_scaler.dart';
import 'package:test/test.dart';

ResourceSample _sample({
  required int tMs,
  required double cpuCores,
  required int rssBytes,
  required int workerCount,
  double? systemCpuCores,
  int? availableMemoryBytes,
  MemoryPressure? memoryPressure,
  List<int>? workerRssBytes,
}) {
  final perCpu = workerCount == 0 ? 0.0 : cpuCores / workerCount;
  final perRss = workerCount == 0 ? 0 : rssBytes ~/ workerCount;
  return ResourceSample(
    tMs: tMs,
    cpuCores: cpuCores,
    rssBytes: rssBytes,
    workerOwnRssBytes: rssBytes,
    coordinatorCpuCores: 0.05,
    coordinatorRssBytes: 30 * 1024 * 1024,
    workers: {
      for (var i = 0; i < workerCount; i++)
        i: (cpuCores: perCpu, rssBytes: workerRssBytes != null ? workerRssBytes[i] : perRss),
    },
    systemCpuCores: systemCpuCores,
    availableMemoryBytes: availableMemoryBytes,
    memoryPressure: memoryPressure,
  );
}

void main() {
  const gb = 1024 * 1024 * 1024;

  test('a 6 GiB subprocess neither recycles its small worker nor raises another worker’s budget', () {
    const large = 1536 << 20;
    const small = 512 << 20;
    const child = 6 * gb;
    final scheduler = FileScheduler({}, expectedMs: (_) => 0, workers: 2);
    final concurrency = WorkerConcurrency(scheduler, live: 2);
    const sample = ResourceSample(
      tMs: 0,
      cpuCores: 0,
      rssBytes: large + small + child,
      workerOwnRssBytes: large + small,
      coordinatorCpuCores: 0,
      coordinatorRssBytes: 0,
      workers: {0: (cpuCores: 0, rssBytes: large), 1: (cpuCores: 0, rssBytes: small + child)},
      availableMemoryBytes: gb,
      memoryPressure: MemoryPressure.normal,
    );
    bool recycle(int id, {bool readable = true}) {
      return isWorkerOversized(
        _MeasuredWorker(WorkerId(id)),
        concurrency: concurrency,
        isFlutter: true,
        memoryGuard: true,
        totalMemoryBytes: 16 * gb,
        sample: sample,
        readMemory: (pid) {
          if (!readable) {
            return null;
          }
          return pid == 100 ? large : small;
        },
      );
    }

    expect(recycle(1), isFalse);
    expect(recycle(1, readable: false), isFalse);
    expect(recycle(0), isTrue);
  });

  test('worker memory is read only where recycling depends on it', () {
    final scheduler = FileScheduler({}, expectedMs: (_) => 0, workers: 2);
    var reads = 0;
    bool recycle({required bool isFlutter, required bool memoryGuard, required int enginesSpawned}) {
      return isWorkerOversized(
        _MeasuredWorker(const WorkerId(0))..enginesSpawned = enginesSpawned,
        concurrency: WorkerConcurrency(scheduler, live: 2),
        isFlutter: isFlutter,
        memoryGuard: memoryGuard,
        totalMemoryBytes: 16 << 30,
        sample: null,
        readMemory: (_) {
          reads++;
          return 512 << 20;
        },
      );
    }

    expect(recycle(isFlutter: false, memoryGuard: true, enginesSpawned: 3), isFalse);
    expect(recycle(isFlutter: true, memoryGuard: true, enginesSpawned: 0), isFalse);
    expect(recycle(isFlutter: true, memoryGuard: false, enginesSpawned: 3), isFalse);
    expect(recycle(isFlutter: true, memoryGuard: false, enginesSpawned: maxEnginesBeforeRecycle), isTrue);
    expect(reads, 0);
    recycle(isFlutter: true, memoryGuard: true, enginesSpawned: 3);
    expect(reads, 1);
  });

  test('usableMemoryBytes parses /proc/meminfo and honors cgroup memory.max', () {
    const meminfo = '''
MemTotal:       32768000 kB
MemFree:        16000000 kB
''';
    expect(usableMemoryBytes(meminfo: meminfo), 32768000 * 1024);
    expect(usableMemoryBytes(meminfo: meminfo, memoryMax: '8589934592'), 8589934592);
    expect(usableMemoryBytes(meminfo: meminfo, memoryMax: 'max'), 32768000 * 1024);
  });

  test('Options enables autoScaleWorkers only when --workers is omitted', () {
    expect(Options.parse(const []).autoScaleWorkers, isTrue);
    expect(Options.parse(const ['-j', '8']).autoScaleWorkers, isFalse);
    expect(Options.parse(const ['--workers=12']).autoScaleWorkers, isFalse);
    expect(Options.parse(const ['--watch']).autoScaleWorkers, isTrue);
    expect(Options.parse(const ['--watch', '-j', '8']).autoScaleWorkers, isFalse);
  });

  test('--watch aims for 80% of the CPU, also with fewer workers than it started with', () {
    ScaleDecision decide({required int workers, required double cpuCores, double? systemCpuCores}) =>
        AdaptiveWorkerScaler.forWatch(
          processors: 18,
          baseWorkers: 10,
          totalMemoryBytes: 64 * gb,
          isFlutter: false,
        ).decide(
          elapsedMs: 6000,
          activeWorkers: workers,
          liveWorkerCount: workers,
          remainingWorkMs: 1200000,
          samples: [
            for (final tMs in [5000, 6000])
              _sample(
                tMs: tMs,
                cpuCores: cpuCores,
                systemCpuCores: systemCpuCores,
                rssBytes: 2 * gb,
                workerCount: workers,
              ),
          ],
        );
    // Tests that wait for other processes.
    expect(decide(workers: 10, cpuCores: 0.5).delta, 5);
    // Within reach of 80%.
    expect(decide(workers: 10, cpuCores: 12.5).delta, 0);
    expect(decide(workers: 12, cpuCores: 15).delta, 0);
    // Also when another app needs the CPU.
    expect(decide(workers: 10, cpuCores: 16).delta, lessThan(0));
    expect(decide(workers: 10, cpuCores: 6, systemCpuCores: 17).delta, lessThan(0));
    expect(decide(workers: 5, cpuCores: 5, systemCpuCores: 18).delta, 0);
    // The processes that the tests start count, a step must not overshoot.
    expect(decide(workers: 7, cpuCores: 0.1, systemCpuCores: 11.9).delta, 1);
    expect(decide(workers: 13, cpuCores: 0.1, systemCpuCores: 17.5).delta, -3);
  });

  test('--watch resumes the workers it paused, though memory allows no new one', () {
    final scaler = AdaptiveWorkerScaler.forWatch(
      processors: 16,
      baseWorkers: 9,
      totalMemoryBytes: 16 * gb,
      isFlutter: true,
    );
    ScaleDecision decide(int elapsedMs, {required int active, required int live, MemoryPressure? pressure}) =>
        scaler.decide(
          elapsedMs: elapsedMs,
          activeWorkers: active,
          liveWorkerCount: live,
          remainingWorkMs: 1200000,
          samples: [
            for (final tMs in [elapsedMs - 1000, elapsedMs])
              _sample(
                tMs: tMs,
                cpuCores: 2,
                rssBytes: 6 * gb,
                workerCount: live,
                availableMemoryBytes: 3 * gb,
                memoryPressure: pressure ?? MemoryPressure.normal,
              ),
          ],
        );
    expect(decide(6000, active: 6, live: 9).delta, greaterThanOrEqualTo(3));
    // Paused ones hold memory, they go before any that runs tests.
    expect(decide(20000, active: 6, live: 9, pressure: MemoryPressure.warn), (delta: 0, retireParked: true));
  });

  test('knows the CPU of the machine only where the OS tells it', () {
    double? share({required double cpuCores, double? systemCpuCores}) {
      final scaler =
          AdaptiveWorkerScaler.forWatch(processors: 8, baseWorkers: 4, totalMemoryBytes: 64 * gb, isFlutter: false)
            ..decide(
              elapsedMs: 6000,
              activeWorkers: 4,
              liveWorkerCount: 4,
              remainingWorkMs: 1200000,
              samples: [
                for (final tMs in [5000, 6000])
                  _sample(tMs: tMs, cpuCores: cpuCores, systemCpuCores: systemCpuCores, rssBytes: gb, workerCount: 4),
              ],
            );
      return scaler.machineCpuShare;
    }

    expect(share(cpuCores: 2, systemCpuCores: 6), 0.75);
    expect(share(cpuCores: 2), isNull);
    expect(share(cpuCores: 9, systemCpuCores: 6), isNull);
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
    expect(decide(9 * gb), (delta: -1, retireParked: true));
    expect(decide(9 * gb, active: 11), (delta: 0, retireParked: true));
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

  test('a pinned file can move only after its worker exits', () async {
    final scheduler = TestScheduler(
      {
        'server.dart': [0, 1, 2],
      },
      expectedMs: (_) => null,
      keepTogether: {'server.dart'},
    );
    final pool = WorkerConcurrency(scheduler, live: 2);
    expect(scheduler.nextBatch(0), [0]);
    scheduler.finished(0, ms: 1);
    expect(pool.tryPark(0), isFalse);
    expect(scheduler.nextBatch(1), isEmpty);
    final waiting = scheduler.changed;
    pool.finished(0);
    expect(scheduler.nextBatch(1), [1]);
    await waiting;
    expect(scheduler.nextBatch(1), [2]);
    expect(scheduler.isDrained, isTrue);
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
    // 16 GB machine without availableMemoryBytes -> 55% fallback budget = 8.8 GB.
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

    // Over budget (9.5 GB > 8.8 GB) while parked workers exist -> retires parked workers first.
    final retireParkedFirst = scaler.decide(
      elapsedMs: 12000,
      activeWorkers: 10,
      liveWorkerCount: 12,
      remainingWorkMs: 500000,
      samples: [
        _sample(tMs: 11000, cpuCores: 6.0, rssBytes: (9.5 * gb).round(), workerCount: 12),
        _sample(tMs: 12000, cpuCores: 6.0, rssBytes: (9.5 * gb).round(), workerCount: 12),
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
        _sample(tMs: 16000, cpuCores: 6.0, rssBytes: 10 * gb, workerCount: 12),
        _sample(tMs: 17000, cpuCores: 6.0, rssBytes: 10 * gb, workerCount: 12),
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

  test('the memory budget uses available RAM minus a capped 2 GiB OS reserve', () {
    expect(osReserveBytes(4 * gb), 4 * gb ~/ 10);
    expect(osReserveBytes(8 * gb), 8 * gb ~/ 10);
    expect(osReserveBytes(16 * gb), 16 * gb ~/ 10);
    expect(osReserveBytes(32 * gb), 2 * gb);
    expect(osReserveBytes(64 * gb), 2 * gb);
    expect(osReserveBytes(128 * gb), 2 * gb);

    int? budget({int workers = 0, int? available, MemoryPressure? pressure}) => workerMemoryBudget(
      totalMemoryBytes: 64 * gb,
      workerBytes: workers,
      availableBytes: available,
      pressure: pressure,
    );
    expect(budget(), (64 * gb * 0.55).round());
    expect(budget(available: 60 * gb), 58 * gb);
    expect(budget(workers: 10 * gb, available: 60 * gb), 62 * gb);
    expect(budget(workers: 10 * gb, available: 8 * gb), 16 * gb);
    expect(budget(available: 1 * gb), 0);
    expect(budget(workers: 4 * gb, available: 20 * gb, pressure: MemoryPressure.critical), 0);
    expect(workerMemoryBudget(totalMemoryBytes: null, workerBytes: 0, availableBytes: gb), isNull);
    expect(
      workerMemoryBudget(totalMemoryBytes: null, workerBytes: 0, availableBytes: gb, pressure: MemoryPressure.critical),
      0,
    );
  });

  test('retires workers below the base count when the machine runs out of memory', () {
    // 64 GB, of which a local model and a VM hold 46 GB (18 GB left; 2 GB reserve -> 16 GB budget).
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

    final decision = decide(10000, 13, 17 * gb);
    expect(decision.delta, lessThan(0));
    expect(decision.retireParked, isTrue);
    // Within the budget, but without room for another worker.
    expect(decide(20000, 9, 15 * gb), (delta: 0, retireParked: false));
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
    expect(affordable(14), 12);
    expect(affordable(6), 4);
    expect(affordable(1), 1);
  });

  test('scale-up leaves room for every worker within the memory budget', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 4, totalMemoryBytes: 16 * gb, isFlutter: true);
    final decision = scaler.decide(
      elapsedMs: 8000,
      activeWorkers: 4,
      liveWorkerCount: 4,
      remainingWorkMs: 1000000,
      samples: [
        for (final t in [7500, 8000])
          _sample(tMs: t, cpuCores: 1, rssBytes: 2 * gb, workerCount: 4, availableMemoryBytes: (4.6 * gb).round()),
      ],
    );
    // 2 GiB + 4.6 GiB - 1.6 GiB reserve = 5 GiB -> supports 5 workers at 1 GiB each.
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
    expect(decide(free: 3 * gb, peak: 2 * gb).delta, 0);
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
      samples: [_sample(tMs: 1000, cpuCores: 0.4, rssBytes: 7 * gb, workerCount: 4)],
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
    expect(decide(11000, 16, 50 * gb).delta, lessThan(0));
    // Gives the workers time to leave before the next step.
    expect(decide(12000, 16, 50 * gb).delta, 0);
    expect(decide(13000, 16, 50 * gb).delta, lessThan(0));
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
    expect(decide(cpuCores: 2, rssBytes: 50 * gb).delta, lessThan(0));
  });

  test('8-core 32 GB Mac starts at 6 workers and scales up to 8-12 even with one bloated worker', () {
    const mb = 1024 * 1024;
    // Normal desktop with 8 GiB reclaimable (free + inactive) starts at all 6 default workers.
    expect(affordableWorkers(6, totalMemoryBytes: 32 * gb, availableBytes: 8 * gb), 6);

    final scaler = AdaptiveWorkerScaler(processors: 8, baseWorkers: 6, totalMemoryBytes: 32 * gb, isFlutter: true);
    // One worker leaked to 3.2 GiB while others sit at 700-900 MiB (baseline 700 MiB).
    final perWorker = [700 * mb, 800 * mb, 850 * mb, 900 * mb, 900 * mb, 3200 * mb];
    final totalRss = perWorker.reduce((a, b) => a + b);
    final upFromSix = scaler.decide(
      elapsedMs: 8000,
      activeWorkers: 6,
      liveWorkerCount: 6,
      remainingWorkMs: 600000,
      samples: [
        for (final t in [6000, 7000, 8000])
          _sample(
            tMs: t,
            cpuCores: 3.0,
            rssBytes: totalRss,
            workerCount: 6,
            workerRssBytes: perWorker,
            availableMemoryBytes: 8 * gb,
            memoryPressure: MemoryPressure.normal,
          ),
      ],
    );
    expect(upFromSix.delta, greaterThanOrEqualTo(2));

    // Wait-bound suite at 10 workers with 6 GiB still free can reach 12 workers.
    final upToTwelve = scaler.decide(
      elapsedMs: 14000,
      activeWorkers: 10,
      liveWorkerCount: 10,
      remainingWorkMs: 600000,
      samples: [
        for (final t in [12000, 13000, 14000])
          _sample(
            tMs: t,
            cpuCores: 3.5,
            rssBytes: 10 * 700 * mb,
            workerCount: 10,
            availableMemoryBytes: 6 * gb,
            memoryPressure: MemoryPressure.normal,
          ),
      ],
    );
    expect(upToTwelve.delta, greaterThanOrEqualTo(2));

    // Heavy suite where live workers genuinely sit at 3 GiB each does not
    // underprice new spawns into 5 GiB available (3 GiB after 2 GiB reserve).
    final heavyScaler = AdaptiveWorkerScaler(processors: 8, baseWorkers: 2, totalMemoryBytes: 32 * gb, isFlutter: true);
    final heavyDecision = heavyScaler.decide(
      elapsedMs: 8000,
      activeWorkers: 2,
      liveWorkerCount: 2,
      remainingWorkMs: 600000,
      samples: [
        for (final t in [6000, 7000, 8000])
          _sample(
            tMs: t,
            cpuCores: 1.0,
            rssBytes: 6 * gb,
            workerCount: 2,
            workerRssBytes: [3 * gb, 3 * gb],
            availableMemoryBytes: 5 * gb,
            memoryPressure: MemoryPressure.normal,
          ),
      ],
    );
    expect(heavyDecision, (delta: 0, retireParked: false));
  });

  test('macOS memory pressure controls emergency retirement and blocks scale-up on warn/critical', () {
    final scaler = AdaptiveWorkerScaler(processors: 8, baseWorkers: 6, totalMemoryBytes: 32 * gb, isFlutter: true);

    // Under normal pressure, a low availableMemoryBytes reading stops scale-up
    // and retires parked workers, but does not panic-retire active workers.
    expect(
      scaler.decide(
        elapsedMs: 8000,
        activeWorkers: 4,
        liveWorkerCount: 4,
        remainingWorkMs: 600000,
        samples: [
          for (final t in [7000, 8000])
            _sample(
              tMs: t,
              cpuCores: 2.0,
              rssBytes: 8 * gb,
              workerCount: 4,
              availableMemoryBytes: 1 * gb,
              memoryPressure: MemoryPressure.normal,
            ),
        ],
      ),
      (delta: 0, retireParked: false),
    );

    // Under warn pressure, scale-up is capped to at most +1 measured worker
    // when strict headroom clearly fits, and stays 0 when strict headroom is tight.
    expect(
      scaler.decide(
        elapsedMs: 10000,
        activeWorkers: 4,
        liveWorkerCount: 4,
        remainingWorkMs: 600000,
        samples: [
          for (final t in [9000, 9500, 10000])
            _sample(
              tMs: t,
              cpuCores: 2.0,
              rssBytes: 6 * gb,
              workerCount: 4,
              availableMemoryBytes: 6 * gb,
              memoryPressure: MemoryPressure.warn,
            ),
        ],
      ),
      (delta: 1, retireParked: false),
    );
    expect(
      scaler.decide(
        elapsedMs: 15000,
        activeWorkers: 5,
        liveWorkerCount: 5,
        remainingWorkMs: 600000,
        samples: [
          for (final t in [14000, 14500, 15000])
            _sample(
              tMs: t,
              cpuCores: 2.0,
              rssBytes: 7 * gb,
              workerCount: 5,
              availableMemoryBytes: (2.5 * gb).round(),
              memoryPressure: MemoryPressure.warn,
            ),
        ],
      ),
      (delta: 0, retireParked: false),
    );

    // Warn pressure retires parked workers immediately, and retires active
    // workers once over the strict byte budget (available < 2 GiB reserve).
    expect(
      scaler.decide(
        elapsedMs: 16000,
        activeWorkers: 4,
        liveWorkerCount: 6,
        remainingWorkMs: 600000,
        samples: [
          _sample(
            tMs: 16000,
            cpuCores: 2.0,
            rssBytes: 6 * gb,
            workerCount: 6,
            availableMemoryBytes: 6 * gb,
            memoryPressure: MemoryPressure.warn,
          ),
        ],
      ),
      (delta: 0, retireParked: true),
    );
    final warnOverBudget = scaler.decide(
      elapsedMs: 18500,
      activeWorkers: 4,
      liveWorkerCount: 4,
      remainingWorkMs: 600000,
      samples: [
        _sample(
          tMs: 18500,
          cpuCores: 2.0,
          rssBytes: 6 * gb,
          workerCount: 4,
          availableMemoryBytes: 1 * gb,
          memoryPressure: MemoryPressure.warn,
        ),
      ],
    );
    expect(warnOverBudget.delta, lessThan(0));
    expect(warnOverBudget.retireParked, isTrue);

    // Critical pressure retires active workers immediately even when the
    // strict measurement still reports non-zero free/file-backed pages.
    final critical = scaler.decide(
      elapsedMs: 21000,
      activeWorkers: 4,
      liveWorkerCount: 4,
      remainingWorkMs: 600000,
      samples: [
        _sample(
          tMs: 21000,
          cpuCores: 2.0,
          rssBytes: 6 * gb,
          workerCount: 4,
          availableMemoryBytes: 4 * gb,
          memoryPressure: MemoryPressure.critical,
        ),
      ],
    );
    expect(critical.delta, lessThan(0));
    expect(critical.retireParked, isTrue);
  });

  test('covers normal-pressure total cap, non-Flutter warn cap, and single-worker critical gate', () {
    // 1. Under normal pressure, active workers still retire once their RSS
    // alone exceeds physical RAM minus the OS reserve (32 GiB - 2 GiB = 30 GiB).
    final normalCapScaler = AdaptiveWorkerScaler(
      processors: 8,
      baseWorkers: 6,
      totalMemoryBytes: 32 * gb,
      isFlutter: true,
    );
    expect(
      normalCapScaler.decide(
        elapsedMs: 8000,
        activeWorkers: 4,
        liveWorkerCount: 4,
        remainingWorkMs: 600000,
        samples: [
          for (final t in [7000, 8000])
            _sample(
              tMs: t,
              cpuCores: 2.0,
              rssBytes: 29 * gb,
              workerCount: 4,
              availableMemoryBytes: 1 * gb,
              memoryPressure: MemoryPressure.normal,
            ),
        ],
      ),
      (delta: 0, retireParked: false),
    );
    final overTotalCap = normalCapScaler.decide(
      elapsedMs: 12000,
      activeWorkers: 4,
      liveWorkerCount: 4,
      remainingWorkMs: 600000,
      samples: [
        for (final t in [11000, 12000])
          _sample(
            tMs: t,
            cpuCores: 2.0,
            rssBytes: 31 * gb,
            workerCount: 4,
            availableMemoryBytes: 1 * gb,
            memoryPressure: MemoryPressure.normal,
          ),
      ],
    );
    expect(overTotalCap.delta, lessThan(0));
    expect(overTotalCap.retireParked, isTrue);

    // 2. Non-Flutter suites add at most one worker per step under warn pressure,
    // even when CPU and RAM would fit several workers.
    final dartWarnScaler = AdaptiveWorkerScaler(
      processors: 8,
      baseWorkers: 4,
      totalMemoryBytes: 32 * gb,
      isFlutter: false,
    );
    final dartWarn = dartWarnScaler.decide(
      elapsedMs: 8000,
      activeWorkers: 4,
      liveWorkerCount: 4,
      remainingWorkMs: 600000,
      samples: [
        for (final t in [7000, 8000])
          _sample(
            tMs: t,
            cpuCores: 0.8,
            rssBytes: 512 * 1024 * 1024,
            workerCount: 4,
            availableMemoryBytes: 10 * gb,
            memoryPressure: MemoryPressure.warn,
          ),
      ],
    );
    expect(dartWarn, (delta: 1, retireParked: false));

    final dartNormal = AdaptiveWorkerScaler(processors: 8, baseWorkers: 4, totalMemoryBytes: 32 * gb, isFlutter: false)
        .decide(
          elapsedMs: 8000,
          activeWorkers: 4,
          liveWorkerCount: 4,
          remainingWorkMs: 600000,
          samples: [
            for (final t in [7000, 8000])
              _sample(
                tMs: t,
                cpuCores: 0.8,
                rssBytes: 512 * 1024 * 1024,
                workerCount: 4,
                availableMemoryBytes: 10 * gb,
                memoryPressure: MemoryPressure.normal,
              ),
          ],
        );
    expect(dartNormal.delta, greaterThan(1));

    // 3. Under critical pressure, a pool already down to 1 active worker
    // never scales up even when strict availableMemoryBytes is non-zero.
    final singleCritical =
        AdaptiveWorkerScaler(processors: 8, baseWorkers: 6, totalMemoryBytes: 32 * gb, isFlutter: true).decide(
          elapsedMs: 8000,
          activeWorkers: 1,
          liveWorkerCount: 1,
          remainingWorkMs: 600000,
          samples: [
            for (final t in [7000, 8000])
              _sample(
                tMs: t,
                cpuCores: 0.3,
                rssBytes: 600 * 1024 * 1024,
                workerCount: 1,
                availableMemoryBytes: 8 * gb,
                memoryPressure: MemoryPressure.critical,
              ),
          ],
        );
    expect(singleCritical, (delta: 0, retireParked: false));
  });

  test('WorkerPool memory helpers enforce startup cap, baseline capture, recycling, and scaler wiring', () {
    // startupWorkerCount skips affordableWorkers when not Flutter or guard is off.
    expect(
      startupWorkerCount(
        requestedWorkers: 8,
        isFlutter: false,
        memoryGuard: true,
        totalMemoryBytes: 32 * gb,
        availableBytes: 512 * 1024 * 1024,
        pressure: MemoryPressure.critical,
      ),
      8,
    );
    expect(
      startupWorkerCount(
        requestedWorkers: 8,
        isFlutter: true,
        memoryGuard: false,
        totalMemoryBytes: 32 * gb,
        availableBytes: 512 * 1024 * 1024,
        pressure: MemoryPressure.critical,
      ),
      8,
    );
    expect(
      startupWorkerCount(
        requestedWorkers: 8,
        isFlutter: true,
        memoryGuard: true,
        totalMemoryBytes: 32 * gb,
        availableBytes: 4 * gb,
        pressure: MemoryPressure.normal,
      ),
      2,
    );
    expect(
      startupWorkerCount(
        requestedWorkers: 8,
        isFlutter: true,
        memoryGuard: true,
        totalMemoryBytes: 32 * gb,
        availableBytes: 10 * gb,
        pressure: MemoryPressure.critical,
      ),
      1,
    );

    // freshResourceSample drops samples older than 5s.
    var clockMs = 10000;
    final monitor = ResourceMonitor(
      clock: Stopwatch(),
      liveWorkers: () => const [],
      processors: 8,
      nowMs: () => clockMs,
    );
    expect(freshResourceSample(null), isNull);
    expect(freshResourceSample(monitor), isNull);
    final fresh = _sample(tMs: 6000, cpuCores: 1.0, rssBytes: gb, workerCount: 1);
    monitor.samples.add(fresh);
    expect(freshResourceSample(monitor), same(fresh));
    clockMs = 11001;
    expect(freshResourceSample(monitor), isNull);

    // recordWorkerBaseline captures once on engine 1 or <= minBytesBeforeRecycle.
    expect(recordWorkerBaseline(currentBaselineBytes: null, enginesSpawned: 1, workerBytes: 2 * gb), 2 * gb);
    expect(recordWorkerBaseline(currentBaselineBytes: null, enginesSpawned: 5, workerBytes: 700 << 20), 700 << 20);
    expect(recordWorkerBaseline(currentBaselineBytes: null, enginesSpawned: 5, workerBytes: 2 * gb), isNull);
    expect(recordWorkerBaseline(currentBaselineBytes: 700 << 20, enginesSpawned: 2, workerBytes: 900 << 20), 700 << 20);

    // shouldRecycleWorker respects isFlutter, enginesSpawned, memoryGuard, and critical pressure.
    final scheduler = FileScheduler(
      {
        'a': [0],
      },
      expectedMs: (_) => 1000,
      workers: 4,
    );
    final concurrency = WorkerConcurrency(scheduler, live: 4);
    expect(
      shouldRecycleWorker(
        concurrency: concurrency,
        isFlutter: false,
        memoryGuard: true,
        enginesSpawned: 500,
        totalMemoryBytes: 16 * gb,
        workerBytes: 8 * gb,
        baselineBytes: 500 << 20,
        sample: null,
        fallbackAvailableBytes: ({pressure}) => 0,
        fallbackPressure: () => MemoryPressure.critical,
      ),
      isFalse,
    );
    expect(
      shouldRecycleWorker(
        concurrency: concurrency,
        isFlutter: true,
        memoryGuard: true,
        enginesSpawned: 0,
        totalMemoryBytes: 16 * gb,
        workerBytes: 8 * gb,
        baselineBytes: null,
        sample: null,
        fallbackAvailableBytes: ({pressure}) => 0,
        fallbackPressure: () => MemoryPressure.critical,
      ),
      isFalse,
    );
    expect(
      shouldRecycleWorker(
        concurrency: concurrency,
        isFlutter: true,
        memoryGuard: false,
        enginesSpawned: maxEnginesBeforeRecycle - 1,
        totalMemoryBytes: 16 * gb,
        workerBytes: 8 * gb,
        baselineBytes: 500 << 20,
        sample: null,
        fallbackAvailableBytes: ({pressure}) => 0,
        fallbackPressure: () => MemoryPressure.critical,
      ),
      isFalse,
    );
    expect(
      shouldRecycleWorker(
        concurrency: concurrency,
        isFlutter: true,
        memoryGuard: false,
        enginesSpawned: maxEnginesBeforeRecycle,
        totalMemoryBytes: 16 * gb,
        workerBytes: 500 << 20,
        baselineBytes: 500 << 20,
        sample: null,
        fallbackAvailableBytes: ({pressure}) => 10 * gb,
        fallbackPressure: () => MemoryPressure.normal,
      ),
      isTrue,
    );
    // Under critical pressure with non-zero availableMemoryBytes, recycling
    // still treats budget as 0 and recycles a worker that grew > 256 MiB.
    expect(
      shouldRecycleWorker(
        concurrency: concurrency,
        isFlutter: true,
        memoryGuard: true,
        enginesSpawned: 3,
        totalMemoryBytes: 32 * gb,
        workerBytes: 1100 << 20,
        baselineBytes: 700 << 20,
        sample: _sample(
          tMs: 5000,
          cpuCores: 2.0,
          rssBytes: 4 * gb,
          workerCount: 4,
          availableMemoryBytes: 10 * gb,
          memoryPressure: MemoryPressure.critical,
        ),
        fallbackAvailableBytes: ({pressure}) => 10 * gb,
        fallbackPressure: () => MemoryPressure.normal,
      ),
      isTrue,
    );

    // createWorkerScaler wiring for watch/non-watch, Flutter/Dart, and memoryGuard.
    expect(
      createWorkerScaler(
        resourceMonitor: null,
        keepsWorkers: false,
        isFlutter: true,
        options: Options.parse(const [], environment: const {}),
        totalMemoryBytes: 32 * gb,
      ),
      isNull,
    );
    expect(
      createWorkerScaler(
        resourceMonitor: monitor,
        keepsWorkers: true,
        isFlutter: false,
        options: Options.parse(const ['--watch', '--workers=4'], environment: const {}),
        totalMemoryBytes: 32 * gb,
      ),
      isNull,
    );
    expect(
      createWorkerScaler(
        resourceMonitor: monitor,
        keepsWorkers: true,
        isFlutter: true,
        options: Options.parse(const ['--watch', '--workers=4', '--no-memory-guard'], environment: const {}),
        totalMemoryBytes: 32 * gb,
      ),
      isNull,
    );
    final watchScaler = createWorkerScaler(
      resourceMonitor: monitor,
      keepsWorkers: true,
      isFlutter: false,
      options: Options.parse(const ['--watch'], environment: const {}),
      totalMemoryBytes: 32 * gb,
    );
    expect(watchScaler?.targetCpuShare, 0.80);
    final watchFlutterScaler = createWorkerScaler(
      resourceMonitor: monitor,
      keepsWorkers: true,
      isFlutter: true,
      options: Options.parse(const ['--watch', '--workers=4'], environment: const {}),
      totalMemoryBytes: 32 * gb,
    );
    expect(watchFlutterScaler, isNotNull);
    expect(watchFlutterScaler!.memoryGuard, isTrue);
    expect(watchFlutterScaler.maxWorkers, 4);

    final unguardedScaler = createWorkerScaler(
      resourceMonitor: monitor,
      keepsWorkers: false,
      isFlutter: true,
      options: Options.parse(const ['--no-memory-guard'], environment: const {}),
      totalMemoryBytes: 32 * gb,
    );
    expect(unguardedScaler, isNotNull);
    expect(unguardedScaler!.memoryGuard, isFalse);
  });

  test('memoryGuard: false disables RAM-driven retirement and spawn caps', () {
    final scaler = AdaptiveWorkerScaler(
      processors: 8,
      baseWorkers: 4,
      totalMemoryBytes: 16 * gb,
      isFlutter: true,
      memoryGuard: false,
    );
    final up = scaler.decide(
      elapsedMs: 8000,
      activeWorkers: 4,
      liveWorkerCount: 4,
      remainingWorkMs: 600000,
      samples: [
        for (final t in [7000, 8000])
          _sample(
            tMs: t,
            cpuCores: 1.5,
            rssBytes: 15 * gb,
            workerCount: 4,
            availableMemoryBytes: 0,
            memoryPressure: MemoryPressure.critical,
          ),
      ],
    );
    expect(up.delta, greaterThan(0));
    expect(up.retireParked, isFalse);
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

class _MeasuredWorker implements Worker {
  _MeasuredWorker(this.id);

  @override
  final WorkerId id;
  @override
  int get samplingPid => 100 + id.value;
  @override
  int enginesSpawned = 3;
  @override
  int? baselineBytes = 512 << 20;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
