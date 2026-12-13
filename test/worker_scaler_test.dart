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
  double? systemCpuCores,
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

  test('rolls back and caps maxWorkers when a scale-up produces negligible CPU gain', () {
    // Models thermal throttling or hidden contention on a 10-core machine:
    // 7 workers get 4.5 cores, scaling up to 11 workers still gets only 4.8 cores.
    final scaler = AdaptiveWorkerScaler(processors: 10, baseWorkers: 7, totalMemoryBytes: 32 * gb, isFlutter: true);
    final up = scaler.decide(
      elapsedMs: 6000,
      activeWorkers: 7,
      liveWorkerCount: 7,
      remainingWorkMs: 500000,
      samples: [
        _sample(tMs: 5000, cpuCores: 4.5, rssBytes: 4 * gb, workerCount: 7),
        _sample(tMs: 6000, cpuCores: 4.5, rssBytes: 4 * gb, workerCount: 7),
      ],
    );
    expect(up.delta, 4); // 7 -> 11

    // After cooldown: CPU only rose +0.3 cores for +4 workers (0.075/worker < 0.20).
    final rollback = scaler.decide(
      elapsedMs: 11000,
      activeWorkers: 11,
      liveWorkerCount: 11,
      remainingWorkMs: 450000,
      samples: [
        _sample(tMs: 10000, cpuCores: 4.8, rssBytes: 6 * gb, workerCount: 11),
        _sample(tMs: 11000, cpuCores: 4.8, rssBytes: 6 * gb, workerCount: 11),
      ],
    );
    expect(rollback, (delta: -4, retireParked: false));
    expect(scaler.effectiveMaxWorkers, 7);

    // Subsequent ticks do not re-enter a scale-up spiral.
    expect(
      scaler.decide(
        elapsedMs: 16000,
        activeWorkers: 7,
        liveWorkerCount: 11,
        remainingWorkMs: 400000,
        samples: [
          _sample(tMs: 15000, cpuCores: 4.5, rssBytes: 6 * gb, workerCount: 11),
          _sample(tMs: 16000, cpuCores: 4.5, rssBytes: 6 * gb, workerCount: 11),
        ],
      ),
      (delta: 0, retireParked: false),
    );
  });

  test('does not falsely roll back near-zero-CPU I/O or sleep suites', () {
    final scaler = AdaptiveWorkerScaler(processors: 18, baseWorkers: 13, totalMemoryBytes: 64 * gb, isFlutter: false);
    // Pure sleep tests: 13 workers use only 0.15 cores total (~0.01/worker).
    final first = scaler.decide(
      elapsedMs: 7000,
      activeWorkers: 13,
      liveWorkerCount: 13,
      remainingWorkMs: 1500000,
      samples: [
        _sample(tMs: 6000, cpuCores: 0.15, systemCpuCores: 0.6, rssBytes: 1 * gb, workerCount: 13),
        _sample(tMs: 7000, cpuCores: 0.15, systemCpuCores: 0.6, rssBytes: 1 * gb, workerCount: 13),
      ],
    );
    expect(first, (delta: 7, retireParked: false));

    // After cooldown: 20 workers still use ~0.25 cores total. Must keep scaling up, NOT roll back!
    final second = scaler.decide(
      elapsedMs: 12000,
      activeWorkers: 20,
      liveWorkerCount: 20,
      remainingWorkMs: 1200000,
      samples: [
        _sample(tMs: 11000, cpuCores: 0.25, systemCpuCores: 0.7, rssBytes: 2 * gb, workerCount: 20),
        _sample(tMs: 12000, cpuCores: 0.25, systemCpuCores: 0.7, rssBytes: 2 * gb, workerCount: 20),
      ],
    );
    expect(second.delta, greaterThan(0));
    expect(scaler.effectiveMaxWorkers, scaler.maxWorkers);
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
    // Because saturation runs before probe evaluation, effectiveMaxWorkers is NOT permanently capped.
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
    expect(scaler.effectiveMaxWorkers, scaler.maxWorkers);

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
    expect(scaler.effectiveMaxWorkers, 12 + retireActive.delta);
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
}
