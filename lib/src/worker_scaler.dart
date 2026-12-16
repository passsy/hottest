import 'dart:math';

import 'package:hottest/src/resource_monitor.dart';

/// A scaling decision for the worker pool.
///
/// - [delta] > 0: increase active concurrency by `delta` (unparking paused
///   workers first, spawning new ones only as needed).
/// - [delta] < 0: decrease active concurrency by `-delta` (pausing excess
///   workers between files so they hold 0% CPU and keep warm JIT).
/// - [retireParked]: when true (RAM pressure), also retire (exit) paused
///   workers between files to reclaim memory.
typedef ScaleDecision = ({int delta, bool retireParked});

/// Bidirectional adaptive concurrency controller for worker pools.
///
/// Scales active concurrency up during wait-bound phases (tests spending most
/// of their wall time on timers, I/O, or subprocesses), and scales back down
/// toward [baseWorkers] when:
/// - the workers use more memory than [workerMemoryBudget] (retiring parked
///   workers first, then active ones between files, down to a single one), or
/// - observed CPU saturates [scaleDownThresholdCpu] (e.g. when a suite shifts
///   from wait-bound files to CPU-bound files, or external load arrives).
///
/// Uses total system CPU (when available in [ResourceSample.systemCpuCores]) so
/// external machine load reduces available headroom instead of triggering a
/// scale-up spiral.
class AdaptiveWorkerScaler {
  AdaptiveWorkerScaler({
    required this.processors,
    required this.baseWorkers,
    required this.totalMemoryBytes,
    required this.isFlutter,
    this.warmupMs = 5000,
    this.cooldownMs = 4000,
    this.windowMs = 2500,
    this.minRemainingWallMs = 6000,
    int? maxWorkers,
  }) : maxWorkers = maxWorkers ?? max(baseWorkers, min(baseWorkers * 3, processors.ceil() * 2)),
       maxStep = max(2, (baseWorkers + 1) ~/ 2);

  final double processors;
  final int baseWorkers;
  final int? totalMemoryBytes;
  final bool isFlutter;

  /// Wait before the first scaling decision so initial JIT warmup settles.
  final int warmupMs;

  /// Minimum time between consecutive scaling steps so newly spawned or parked
  /// workers settle and show up in CPU/RAM samples before deciding again.
  final int cooldownMs;

  /// Sliding window of recent resource samples averaged for each decision.
  final int windowMs;

  /// Do not spawn or unpark extra workers unless at least this much estimated
  /// wall time remains for the active workers.
  final int minRemainingWallMs;

  /// Upper bound on active workers regardless of CPU headroom, [baseWorkers]
  /// with `--workers`, which then only memory lowers.
  final int maxWorkers;

  /// Maximum workers to add or pause in a single scaling step.
  final int maxStep;

  int? _lastDecisionMs;
  int? _lastMemoryDecisionMs;

  /// Time between two steps under memory pressure, shorter than [cooldownMs]
  /// and not delayed by a step for the CPU.
  static const _memoryCooldownMs = 2000;

  /// Target active CPU cores (leaves ~22% headroom for GC, JIT, and OS).
  double get targetCpuCores => processors * 0.78;

  /// Only scale up when observed CPU sits clearly below [targetCpuCores].
  double get scaleUpThresholdCpu => targetCpuCores * 0.85;

  /// Scale back down toward [baseWorkers] when observed CPU reaches this level
  /// (wide deadband above [scaleUpThresholdCpu] to avoid oscillation).
  double get scaleDownThresholdCpu => processors * 0.90;

  /// Minimum assumed per-worker RSS when projecting memory for new workers.
  int get _minPerWorkerBytes => isFlutter ? 512 * 1024 * 1024 : 64 * 1024 * 1024;

  static const ScaleDecision _hold = (delta: 0, retireParked: false);

  /// Evaluates recent resource samples and returns how to adjust active
  /// concurrency.
  ///
  /// [activeWorkers] is the number of currently unpaused slots claiming work;
  /// [liveWorkerCount] is the total number of live worker processes (including
  /// soft-parked warm workers holding 0% CPU); [claimableWork], when provided,
  /// caps scale-up so workers are never added when no unclaimed files/tests
  /// exist for them to claim.
  ScaleDecision decide({
    required int elapsedMs,
    required int activeWorkers,
    required int liveWorkerCount,
    required int remainingWorkMs,
    required List<ResourceSample> samples,
    int? claimableWork,
    int? sampleClockMs,
  }) {
    if (activeWorkers <= 0 || samples.isEmpty) {
      return _hold;
    }
    final latestRss = samples.last.rssBytes;

    // 1. RAM pressure: first retire any already-parked workers to free memory
    // without cutting active concurrency; if still over budget, retire active
    // workers between files, also below baseWorkers: a slow run beats a
    // machine out of memory.
    final budget = workerMemoryBudget(
      totalMemoryBytes: totalMemoryBytes,
      workerBytes: latestRss,
      availableBytes: samples.last.availableMemoryBytes,
    );
    final memoryCooldown = _lastMemoryDecisionMs != null && elapsedMs - _lastMemoryDecisionMs! < _memoryCooldownMs;
    if (budget != null && latestRss > budget && !memoryCooldown) {
      if (liveWorkerCount > activeWorkers) {
        _lastDecisionMs = _lastMemoryDecisionMs = elapsedMs;
        return (delta: 0, retireParked: true);
      }
      if (activeWorkers > 1) {
        final excessBytes = latestRss - budget;
        final perWorkerBytes = max(_minPerWorkerBytes, latestRss ~/ max(1, liveWorkerCount));
        final remove = max(1, (excessBytes / perWorkerBytes).ceil()).clamp(1, activeWorkers - 1);
        _lastDecisionMs = _lastMemoryDecisionMs = elapsedMs;
        return (delta: -remove, retireParked: true);
      }
    }

    if (sampleClockMs != null && sampleClockMs - samples.last.tMs > 1500) {
      return _hold;
    }
    if (processors <= 1 || (_lastDecisionMs != null && elapsedMs - _lastDecisionMs! < cooldownMs)) {
      return _hold;
    }

    final cutoff = samples.last.tMs - windowMs;
    final recent = samples.where((sample) => sample.tMs >= cutoff).toList();
    if (recent.length < 2 || recent.any((sample) => sample.workers.length < activeWorkers)) {
      return _hold;
    }
    final avgWorkerCpu = recent.fold<double>(0, (sum, s) => sum + s.cpuCores) / recent.length;
    final systemSamples = [
      for (final s in recent)
        if (s.systemCpuCores != null) s.systemCpuCores!,
    ];
    final avgSystemCpu = systemSamples.isEmpty
        ? null
        : systemSamples.fold<double>(0, (sum, c) => sum + c) / systemSamples.length;
    final effectiveCpu = avgSystemCpu == null ? avgWorkerCpu : max(avgWorkerCpu, avgSystemCpu);

    // 2. CPU saturation scale-down: step back down toward baseWorkers when
    // total CPU reaches the saturation threshold, soft-parking warm workers.
    if (activeWorkers > baseWorkers && effectiveCpu >= scaleDownThresholdCpu) {
      final excess = activeWorkers - baseWorkers;
      final remove = max(1, min(maxStep, (excess + 1) ~/ 2));
      _lastDecisionMs = elapsedMs;
      return (delta: -remove, retireParked: false);
    }

    // 3. Scale-up: add workers only after warmup, when CPU headroom exists,
    // claimable work and remaining wall time warrant it, and RAM allows any
    // new spawns.
    if (elapsedMs < warmupMs ||
        activeWorkers >= maxWorkers ||
        recent.any((sample) => sample.workers.length < liveWorkerCount)) {
      return _hold;
    }
    if (claimableWork != null && claimableWork <= 0) {
      return _hold;
    }
    if (remainingWorkMs ~/ activeWorkers < minRemainingWallMs) {
      return _hold;
    }
    if (effectiveCpu >= scaleUpThresholdCpu) {
      return _hold;
    }

    // Estimate CPU per active worker (floored at 0.20 cores so brief dips never
    // cause an oversized burst), sized against remaining CPU headroom.
    final cpuPerWorker = max(0.20, avgWorkerCpu / activeWorkers);
    final headroomCores = targetCpuCores - effectiveCpu;
    var add = (headroomCores / cpuPerWorker).floor();
    if (add <= 0) {
      return _hold;
    }

    // Never exceed what the remaining work can actually keep busy for at least
    // minRemainingWallMs/2 per worker, nor the number of claimable work items.
    final usefulWorkers = max(activeWorkers, remainingWorkMs ~/ max(1, minRemainingWallMs ~/ 2));
    add = min(add, usefulWorkers - activeWorkers);
    if (claimableWork != null) {
      add = min(add, claimableWork);
    }
    add = min(add, maxWorkers - activeWorkers);
    add = min(add, maxStep);
    if (add <= 0) {
      return _hold;
    }

    // Enforce the RAM budget for any workers that would actually need spawning
    // (already-live parked workers can be unparked with zero additional RAM).
    if (budget != null) {
      final alreadyLive = max(0, liveWorkerCount - activeWorkers);
      final headroom = budget - latestRss;
      final int maxNewSpawns;
      if (headroom <= 0) {
        maxNewSpawns = 0;
      } else {
        final currentPerWorker = latestRss ~/ max(1, recent.last.workers.length);
        final projectedPerWorker = (max(currentPerWorker, _minPerWorkerBytes) * (isFlutter ? 1.35 : 1.15)).round();
        final fits = headroom ~/ max(1, projectedPerWorker);
        if (!isFlutter) {
          maxNewSpawns = fits;
        } else {
          final conservative = max(0, budget ~/ minBytesBeforeRecycle - liveWorkerCount);
          maxNewSpawns = conservative > 0
              ? min(fits, conservative)
              : _measuredFlutterSpawns(recent, liveWorkerCount, budget);
        }
      }
      add = min(add, alreadyLive + maxNewSpawns);
    }

    if (add <= 0) {
      return _hold;
    }
    _lastDecisionMs = elapsedMs;
    return (delta: add, retireParked: false);
  }

  // Once startup reservations are exhausted, charge only new processes
  // for a padded peak. The live ones already count against the budget.
  int _measuredFlutterSpawns(List<ResourceSample> recent, int live, int budget) {
    final last = recent.last;
    final span = last.tMs - recent.first.tMs;
    if (span <= 0 || live == 0) return 0;
    var peak = 0;
    final total = totalMemoryBytes;
    if (total == null) return 0;
    var leastAvailable = total;
    // Leave room for live processes to reach the recycling threshold.
    var peakTotal = live * measuredWorkerFloor;
    for (final sample in recent) {
      final available = sample.availableMemoryBytes;
      if (available == null || sample.workers.length != live) return 0;
      leastAvailable = min(leastAvailable, available);
      peakTotal = max(peakTotal, sample.rssBytes);
      for (final entry in sample.workers.entries) {
        if (!last.workers.containsKey(entry.key) || entry.value.rssBytes <= 0) return 0;
        peak = max(peak, entry.value.rssBytes);
      }
    }

    // Allow for another cooldown of growth. A shrinking worker must not
    // mask a different worker retaining memory as engines turn over.
    var growth = 0;
    for (final entry in last.workers.entries) {
      growth += max(0, entry.value.rssBytes - recent.first.workers[entry.key]!.rssBytes);
    }
    final projectedGrowth = (growth * cooldownMs / span).ceil();
    final spare = min(budget - peakTotal, leastAvailable - total ~/ 10);
    // Give each new process at least 25% above the recycling floor and
    // leave another 128 MiB for fluctuations between memory samples.
    final reservation = max(measuredWorkerFloor * 5 ~/ 4, (peak * 1.35).ceil());
    final fits = (spare - projectedGrowth - (128 << 20)) ~/ reservation;
    // A small pool has less evidence. Add at most two before measuring again.
    return fits.clamp(0, live < 4 ? 1 : 2);
  }
}

/// The memory all workers together may use: 55% of [totalMemoryBytes], and no
/// more than what they use now plus what the machine has left, less a reserve
/// of 10%. Other processes, like a VM or a local model, shrink it.
int? workerMemoryBudget({required int? totalMemoryBytes, required int workerBytes, required int? availableBytes}) {
  if (totalMemoryBytes == null) {
    return null;
  }
  final share = (totalMemoryBytes * 0.55).round();
  if (availableBytes == null) {
    return share;
  }
  return min(share, max(0, workerBytes + availableBytes - totalMemoryBytes ~/ 10));
}

/// How many Flutter workers fit if each grows to the recycling floor.
/// Keep at least one so the suite can make progress.
int affordableWorkers(int workers, {required int? totalMemoryBytes, required int? availableBytes}) {
  final budget = workerMemoryBudget(totalMemoryBytes: totalMemoryBytes, workerBytes: 0, availableBytes: availableBytes);
  return budget == null ? workers : min(workers, max(1, budget ~/ minBytesBeforeRecycle));
}

/// Initial reservation until the pool has measured its workers.
const minBytesBeforeRecycle = 1536 * 1024 * 1024;

/// After startup, recycle smaller workers as soon as they exceed their
/// share. A light suite can then fit 12 workers in less than 9 GiB.
const measuredWorkerFloor = 512 << 20;

/// Growth above a worker's first-engine baseline before recycling under tight
/// memory. Recycling sooner only replaces the worker with another of the same
/// size.
const minRecycleGrowthBytes = 256 << 20;

/// Engines after which a worker is recycled in any case.
const maxEnginesBeforeRecycle = 200;

/// Returns how many spawned Flutter lightweight engines a single worker process
/// may run before being recycled, sized from [totalMemoryBytes] and active
/// [workers], while its memory is not measured.
///
/// Why recycling is necessary: `flutter_tester`'s `Spawn(entrypoint, route)`
/// (in Flutter's `shell/testing/tester_main.cc`) retains every spawned C++
/// `flutter::Shell` and its native Skia/font/surface buffers (6–7 MB per
/// engine of a small suite, about 20 MB on lotti and 230 MB in some of its
/// files) for the lifetime of the `flutter_tester` process. `flutter_tester` exposes no
/// exported symbol or teardown hook to destroy an individual spawned `Shell`
/// (`Isolate.current.kill()` only ends the Dart isolate). Without recycling,
/// large Flutter suites under per-test isolation grow linearly past 20 GB of
/// non-reclaimable native memory across workers.
int flutterEnginesBeforeRecycle({required int? totalMemoryBytes, required int workers}) {
  const baseWorkerBytes = 500 * 1024 * 1024;
  const bytesPerEngine = 20 * 1024 * 1024;
  const minEngines = 40;
  if (totalMemoryBytes == null) {
    return 120;
  }
  final perWorkerBudget = (totalMemoryBytes * 0.55) ~/ max(1, workers);
  final availableForLeak = perWorkerBudget - baseWorkerBytes;
  if (availableForLeak <= 0) {
    return minEngines;
  }
  return (availableForLeak ~/ bytesPerEngine).clamp(minEngines, maxEnginesBeforeRecycle);
}
