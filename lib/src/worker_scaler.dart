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
/// - total worker RSS exceeds [ramBudgetBytes] (retiring parked workers to
///   reclaim memory),
/// - a recent scale-up step failed to increase worker CPU meaningfully
///   (catching thermal throttling, lock contention, or hidden CPU starvation),
/// - observed CPU saturates [scaleDownThresholdCpu] (e.g. when a suite shifts
///   from wait-bound files to 100% CPU-bound files, or external load arrives).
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
    this.minMarginalGainPerWorker = 0.20,
  }) : maxWorkers = max(baseWorkers, min(baseWorkers * 3, processors * 2)),
       maxStep = max(2, (baseWorkers + 1) ~/ 2),
       _effectiveMaxWorkers = max(baseWorkers, min(baseWorkers * 3, processors * 2));

  final int processors;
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

  /// Minimum average CPU core gain per added worker expected after a scale-up
  /// step; lower gain indicates a CPU/thermal/contention wall and triggers
  /// rollback.
  final double minMarginalGainPerWorker;

  /// Initial upper bound on active workers regardless of CPU headroom.
  final int maxWorkers;

  /// Maximum workers to add or pause in a single scaling step.
  final int maxStep;

  int _effectiveMaxWorkers;
  int? _lastDecisionMs;
  ({int atMs, double beforeWorkerCpu, int beforeActive, int added})? _pendingProbe;

  /// Current effective upper bound on active workers (lowered when a scale-up
  /// probe hits a CPU/contention wall or RAM pressure forces a scale-down).
  int get effectiveMaxWorkers => _effectiveMaxWorkers;

  /// Target active CPU cores (leaves ~22% headroom for GC, JIT, and OS).
  double get targetCpuCores => processors * 0.78;

  /// Only scale up when observed CPU sits clearly below [targetCpuCores].
  double get scaleUpThresholdCpu => targetCpuCores * 0.85;

  /// Scale back down toward [baseWorkers] when observed CPU reaches this level
  /// (wide deadband above [scaleUpThresholdCpu] to avoid oscillation).
  double get scaleDownThresholdCpu => processors * 0.90;

  /// Maximum total worker RSS allowed (55% of physical/container RAM).
  int? get ramBudgetBytes => totalMemoryBytes == null ? null : (totalMemoryBytes! * 0.55).round();

  /// Minimum assumed per-worker RSS when projecting memory for new workers.
  int get _minPerWorkerBytes => isFlutter ? 512 * 1024 * 1024 : 64 * 1024 * 1024;

  static const ScaleDecision _hold = (delta: 0, retireParked: false);

  /// Evaluates recent resource samples and returns how to adjust active
  /// concurrency.
  ///
  /// [activeWorkers] is the number of currently unpaused slots claiming work;
  /// [liveWorkerCount] is the total number of live worker processes (including
  /// soft-parked warm workers holding 0% CPU).
  ScaleDecision decide({
    required int elapsedMs,
    required int activeWorkers,
    required int liveWorkerCount,
    required int remainingWorkMs,
    required List<ResourceSample> samples,
  }) {
    if (processors <= 1 || activeWorkers <= 0 || samples.isEmpty) {
      return _hold;
    }
    final latestT = samples.last.tMs;
    final cutoff = latestT - windowMs;
    final recent = [
      for (final sample in samples)
        if (sample.tMs >= cutoff && sample.workers.isNotEmpty) sample,
    ];
    // Need at least 2 samples in the window with all active workers reporting.
    if (recent.length < 2) {
      return _hold;
    }
    final minLive = recent.map((s) => s.workers.length).reduce(min);
    if (minLive < activeWorkers) {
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
    final latestRss = recent.last.rssBytes;
    final inCooldown = _lastDecisionMs != null && elapsedMs - _lastDecisionMs! < cooldownMs;

    // 1. RAM pressure: first retire any already-parked workers to free memory
    // without cutting active concurrency; if still over budget, scale down
    // active workers toward baseWorkers and retire them between files.
    final budget = ramBudgetBytes;
    if (budget != null && latestRss > budget) {
      if (liveWorkerCount > activeWorkers) {
        if (!inCooldown) {
          _lastDecisionMs = elapsedMs;
          _pendingProbe = null;
          return (delta: 0, retireParked: true);
        }
        return _hold;
      }
      if (activeWorkers > baseWorkers && !inCooldown) {
        final excessBytes = latestRss - budget;
        final perWorkerBytes = max(_minPerWorkerBytes, latestRss ~/ max(1, liveWorkerCount));
        final remove = max(1, (excessBytes / perWorkerBytes).ceil()).clamp(1, activeWorkers - baseWorkers);
        _lastDecisionMs = elapsedMs;
        _pendingProbe = null;
        _effectiveMaxWorkers = min(_effectiveMaxWorkers, activeWorkers - remove);
        return (delta: -remove, retireParked: true);
      }
    }

    if (inCooldown) {
      return _hold;
    }

    // 2. CPU saturation scale-down: handle saturation before evaluating any
    // pending scale-up probe so temporary external load scales back down
    // smoothly without permanently lowering _effectiveMaxWorkers.
    if (activeWorkers > baseWorkers && effectiveCpu >= scaleDownThresholdCpu) {
      final excess = activeWorkers - baseWorkers;
      final remove = max(1, min(maxStep, (excess + 1) ~/ 2));
      _lastDecisionMs = elapsedMs;
      _pendingProbe = null;
      return (delta: -remove, retireParked: false);
    }

    // 3. Post-scale-up marginal-gain check: if a recent scale-up step did not
    // meaningfully increase worker CPU (and neither saturation nor external
    // machine load explains it), we hit thermal throttling or a shared
    // bottleneck. Only evaluate when workers were using meaningful CPU before
    // scaling up; near-zero-CPU wait/sleep suites cannot show a CPU delta even
    // when scaling up improves throughput linearly.
    final probe = _pendingProbe;
    if (probe != null && elapsedMs - probe.atMs >= cooldownMs) {
      _pendingProbe = null;
      final externalContention = avgSystemCpu != null && avgSystemCpu >= targetCpuCores;
      final beforePerWorker = probe.beforeWorkerCpu / max(1, probe.beforeActive);
      final expectedGainFloor = min(minMarginalGainPerWorker, beforePerWorker * 0.40);
      if (!externalContention && beforePerWorker >= 0.25 && activeWorkers >= probe.beforeActive + probe.added) {
        final marginalGain = (avgWorkerCpu - probe.beforeWorkerCpu) / probe.added;
        if (marginalGain < expectedGainFloor && avgWorkerCpu < targetCpuCores * 0.95) {
          final remove = min(probe.added, activeWorkers - baseWorkers);
          if (remove > 0) {
            _lastDecisionMs = elapsedMs;
            _effectiveMaxWorkers = min(_effectiveMaxWorkers, activeWorkers - remove);
            return (delta: -remove, retireParked: false);
          }
        }
      }
    }

    // 4. Scale-up: add workers only after warmup, when CPU headroom exists,
    // enough remaining work warrants it, and RAM allows any new spawns.
    if (elapsedMs < warmupMs || activeWorkers >= _effectiveMaxWorkers) {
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
    // minRemainingWallMs/2 per worker.
    final usefulWorkers = max(activeWorkers, remainingWorkMs ~/ max(1, minRemainingWallMs ~/ 2));
    add = min(add, usefulWorkers - activeWorkers);
    add = min(add, _effectiveMaxWorkers - activeWorkers);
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
        maxNewSpawns = headroom ~/ max(1, projectedPerWorker);
      }
      add = min(add, alreadyLive + maxNewSpawns);
    }

    if (add <= 0) {
      return _hold;
    }
    _lastDecisionMs = elapsedMs;
    _pendingProbe = (atMs: elapsedMs, beforeWorkerCpu: avgWorkerCpu, beforeActive: activeWorkers, added: add);
    return (delta: add, retireParked: false);
  }
}

/// Returns how many spawned Flutter lightweight engines a single worker process
/// may run before being recycled, sized from [totalMemoryBytes] and active
/// [workers].
///
/// Why recycling is necessary: `flutter_tester`'s `Spawn(entrypoint, route)`
/// (in Flutter's `shell/testing/tester_main.cc`) retains every spawned C++
/// `flutter::Shell` and its native Skia/font/surface buffers (~6–7 MB per
/// engine, observed as live `Malloc Small` allocations in `vmmap`/`heap`) for
/// the lifetime of the `flutter_tester` process. `flutter_tester` exposes no
/// exported symbol or teardown hook to destroy an individual spawned `Shell`
/// (`Isolate.current.kill()` only ends the Dart isolate). Without recycling,
/// large Flutter suites under per-test isolation grow linearly past 20 GB of
/// non-reclaimable native memory across workers.
int flutterEnginesBeforeRecycle({required int? totalMemoryBytes, required int workers}) {
  const baseWorkerBytes = 500 * 1024 * 1024;
  const bytesPerEngine = 7 * 1024 * 1024;
  const minEngines = 40;
  const maxEngines = 200;
  if (totalMemoryBytes == null) {
    return 120;
  }
  final perWorkerBudget = (totalMemoryBytes * 0.55) ~/ max(1, workers);
  final availableForLeak = perWorkerBudget - baseWorkerBytes;
  if (availableForLeak <= 0) {
    return minEngines;
  }
  return (availableForLeak ~/ bytesPerEngine).clamp(minEngines, maxEngines);
}
