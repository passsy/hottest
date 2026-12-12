import 'dart:math';

import 'package:hottest/src/resource_monitor.dart';

/// Decides when to add extra workers mid-run for wait-bound test suites
/// (e.g. tests spending most of their wall time on real-time delays or I/O),
/// while staying strictly bounded by CPU headroom and available system RAM.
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
  }) : maxWorkers = max(baseWorkers, min(baseWorkers * 3, processors * 2)),
       maxStep = max(2, (baseWorkers + 1) ~/ 2);

  final int processors;
  final int baseWorkers;
  final int? totalMemoryBytes;
  final bool isFlutter;

  /// Wait before the first scaling decision so initial JIT warmup settles.
  final int warmupMs;

  /// Minimum time between consecutive scale-up steps so newly spawned workers
  /// boot, JIT-compile, and show up in CPU/RAM samples before scaling again.
  final int cooldownMs;

  /// Sliding window of recent resource samples averaged for each decision.
  final int windowMs;

  /// Do not spawn extra workers unless at least this much estimated wall time
  /// remains for the current workers.
  final int minRemainingWallMs;

  /// Upper bound on total workers regardless of CPU headroom.
  final int maxWorkers;

  /// Maximum workers to add in a single scaling step.
  final int maxStep;

  int? _lastScaleUpMs;

  /// No scale-up while less of the system's memory is free than this.
  static const minFreeMemoryPercentToScale = 50;

  /// Target active worker CPU cores (leaves ~22% headroom for GC, JIT, and OS).
  double get targetCpuCores => processors * 0.78;

  /// Only scale up when observed CPU sits clearly below [targetCpuCores].
  double get scaleUpThresholdCpu => targetCpuCores * 0.85;

  /// Maximum total worker RSS allowed (55% of physical/container RAM).
  int? get ramBudgetBytes => totalMemoryBytes == null ? null : (totalMemoryBytes! * 0.55).round();

  /// Minimum assumed per-worker RSS when projecting memory for new workers.
  int get _minPerWorkerBytes => isFlutter ? 512 * 1024 * 1024 : 64 * 1024 * 1024;

  /// Returns how many additional workers to spawn right now (0 if none).
  int workersToAdd({
    required int elapsedMs,
    required int currentWorkers,
    required int remainingWorkMs,
    required List<ResourceSample> samples,
  }) {
    if (processors <= 1 || currentWorkers >= maxWorkers) {
      return 0;
    }
    if (elapsedMs < warmupMs) {
      return 0;
    }
    if (_lastScaleUpMs != null && elapsedMs - _lastScaleUpMs! < cooldownMs) {
      return 0;
    }
    if (currentWorkers <= 0 || remainingWorkMs ~/ currentWorkers < minRemainingWallMs) {
      return 0;
    }
    if (samples.isEmpty) {
      return 0;
    }
    final latestT = samples.last.tMs;
    final cutoff = latestT - windowMs;
    final recent = [
      for (final sample in samples)
        if (sample.tMs >= cutoff && sample.workers.isNotEmpty) sample,
    ];
    // Need at least 2 samples in the window with all current workers reporting.
    if (recent.length < 2) {
      return 0;
    }
    // Each new worker needs memory; never add one once the system is short.
    final free = recent.last.freeMemoryPercent;
    if (free != null && free < minFreeMemoryPercentToScale) {
      return 0;
    }
    final minLive = recent.map((s) => s.workers.length).reduce(min);
    if (minLive < currentWorkers) {
      return 0;
    }

    final avgCpu = recent.fold<double>(0, (sum, s) => sum + s.cpuCores) / recent.length;
    if (avgCpu >= scaleUpThresholdCpu) {
      return 0;
    }

    // Estimate CPU per worker (floored at 0.20 cores so brief dips never cause
    // an oversized burst).
    final cpuPerWorker = max(0.20, avgCpu / currentWorkers);
    final desiredByCpu = (targetCpuCores / cpuPerWorker).floor();
    var add = desiredByCpu - currentWorkers;
    if (add <= 0) {
      return 0;
    }

    // Never exceed what the remaining work can actually keep busy for at least
    // minRemainingWallMs/2 per worker.
    final usefulWorkers = max(currentWorkers, remainingWorkMs ~/ max(1, minRemainingWallMs ~/ 2));
    add = min(add, usefulWorkers - currentWorkers);
    add = min(add, maxWorkers - currentWorkers);
    add = min(add, maxStep);
    if (add <= 0) {
      return 0;
    }

    // Enforce the RAM budget with a 1.35x growth margin per worker because
    // flutter_tester workers grow in RSS across spawned lightweight engines.
    final budget = ramBudgetBytes;
    if (budget != null) {
      final latestRss = recent.last.rssBytes;
      final headroom = budget - latestRss;
      if (headroom <= 0) {
        return 0;
      }
      final currentPerWorker = latestRss ~/ max(1, recent.last.workers.length);
      final projectedPerWorker = (max(currentPerWorker, _minPerWorkerBytes) * (isFlutter ? 1.35 : 1.15)).round();
      final maxByRam = headroom ~/ max(1, projectedPerWorker);
      add = min(add, maxByRam);
    }

    if (add <= 0) {
      return 0;
    }
    _lastScaleUpMs = elapsedMs;
    return add;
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

/// Whether a Flutter worker that ran [engines] engines should be recycled
/// now to give back what flutter_tester's `Spawn()` leaks, see
/// [flutterEnginesBeforeRecycle], from what it measurably holds:
///
/// - its [rssBytes] exceed its share of half the memory among [workers], or
/// - the system has less than 25% of its memory free and the worker has run
///   enough engines that recycling it gives back more than its restart costs.
///
/// The engine estimate alone undercounts suites whose engines hold more than
/// the 7 MB it assumes, and ignores what other programs use.
bool recyclesForMemory({
  required int engines,
  required int? rssBytes,
  required int workers,
  required int? totalMemoryBytes,
  required int? freeMemoryPercent,
}) {
  if (rssBytes != null && totalMemoryBytes != null) {
    if (rssBytes > totalMemoryBytes ~/ 2 ~/ max(1, workers)) {
      return true;
    }
  }
  if (freeMemoryPercent != null && freeMemoryPercent < 25) {
    return engines >= 20;
  }
  return false;
}
