import 'dart:math';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/file_scheduler.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/worker_scaler.dart';
import 'package:test/test.dart';

const _mib = 1024 * 1024;
const _gib = 1024 * _mib;

enum _SimulatedOs { macOS, linuxCgroup, windows }

/// Snapshot of external (non-hottest) host load at virtual timestamp [tMs].
typedef _ExternalLoad = ({
  double cpuCores,
  int activeOrWiredBytes,
  int inactiveBytes,
  int fileBackedBytes,
  int purgeableBytes,
  int? pressureLevel,
  int? cgroupLimitBytes,
  int cgroupSiblingBytes,
  int cgroupInactiveFileBytes,
});

class _SimulatedWorker {
  _SimulatedWorker({
    required this.slot,
    required this.workerId,
    required this.pid,
    required this.readyAtMs,
    required this.rssBytes,
  });

  final int slot;
  int workerId;
  int pid;
  int readyAtMs;
  int rssBytes;
  int? baselineBytes;
  int enginesSpawned = 0;
  int cpuTimeMs = 0;
  int? activeFileIndex;
  int fileRemainingMs = 0;
  bool parked = false;
  bool retired = false;
}

/// Deterministic mock of all OS CPU, memory, and pressure interfaces consumed
/// by [ResourceMonitor], feeding real [macAvailableMemoryBytes],
/// [macMemoryPressureFromLevel], and [linuxMemoryHeadroom] formulas.
class _SimulatedHost implements ResourceSampler {
  _SimulatedHost({
    required this.os,
    required this.totalMemoryBytes,
    required this.processors,
    required this.workers,
    required this.externalAt,
    required this.workerCpuCoresAt,
  });

  static const coordinatorPid = 1;
  static const coordinatorRssBytes = 64 * _mib;

  final _SimulatedOs os;
  final int totalMemoryBytes;
  final double processors;
  final List<_SimulatedWorker> workers;
  final _ExternalLoad Function(int tMs) externalAt;
  final double Function(int tMs, _SimulatedWorker worker) workerCpuCoresAt;

  int nowMs = 0;
  int _coordinatorCpuMs = 0;

  Iterable<_SimulatedWorker> get readyLiveWorkers => workers.where((w) => !w.retired && w.readyAtMs <= nowMs);

  int get totalWorkerRssBytes => readyLiveWorkers.fold<int>(0, (sum, w) => sum + w.rssBytes);

  void advanceCpu(int stepMs) {
    _coordinatorCpuMs += (stepMs * 0.05).round();
    for (final w in readyLiveWorkers) {
      if (w.parked || w.activeFileIndex == null) continue;
      final cores = workerCpuCoresAt(nowMs, w);
      w.cpuTimeMs += (stepMs * cores).round();
    }
  }

  @override
  double? systemCpuCores(int tMs) {
    final ext = externalAt(tMs);
    var workerCpu = 0.0;
    for (final w in readyLiveWorkers) {
      if (!w.parked && w.activeFileIndex != null) {
        workerCpu += workerCpuCoresAt(tMs, w);
      }
    }
    return min(processors, ext.cpuCores + workerCpu + 0.05);
  }

  @override
  int? systemMemoryBytes() {
    final avail = memoryHeadroomBytes(pressure: memoryPressure());
    return avail == null ? null : max(0, totalMemoryBytes - avail);
  }

  @override
  MemoryPressure? memoryPressure() {
    if (os != _SimulatedOs.macOS) return null;
    final ext = externalAt(nowMs);
    return macMemoryPressureFromLevel(ext.pressureLevel);
  }

  @override
  int? memoryHeadroomBytes({MemoryPressure? pressure}) {
    final ext = externalAt(nowMs);
    final workerRss = totalWorkerRssBytes;
    switch (os) {
      case _SimulatedOs.macOS:
        const pageSize = 16384;
        // Workers consume free + file cache first, then macOS compresses
        // inactive anonymous pages before running out of RAM.
        final nonReclaimable = ext.activeOrWiredBytes + coordinatorRssBytes + workerRss;
        final remaining = max(0, totalMemoryBytes - nonReclaimable);
        final fileBacked = min(ext.fileBackedBytes, remaining);
        final free = max(0, remaining - fileBacked - ext.inactiveBytes);
        final inactive = min(ext.inactiveBytes, max(0, remaining - free));
        final purgeable = min(ext.purgeableBytes, remaining);
        return macAvailableMemoryBytes(
          pageSize: pageSize,
          free: free ~/ pageSize,
          purgeable: purgeable ~/ pageSize,
          fileBacked: fileBacked ~/ pageSize,
          inactive: inactive ~/ pageSize,
          pressure: pressure ?? memoryPressure() ?? MemoryPressure.warn,
        );
      case _SimulatedOs.linuxCgroup:
        final hostAvail = max(0, totalMemoryBytes - ext.activeOrWiredBytes - coordinatorRssBytes - workerRss);
        final limit = ext.cgroupLimitBytes;
        final current = ext.cgroupSiblingBytes + coordinatorRssBytes + workerRss;
        final files = <String, String>{
          '/proc/meminfo': 'MemTotal: ${totalMemoryBytes ~/ 1024} kB\nMemAvailable: ${hostAvail ~/ 1024} kB\n',
          if (limit != null) ...{
            '/sys/fs/cgroup/memory.max': '$limit\n',
            '/sys/fs/cgroup/memory.current': '$current\n',
            '/sys/fs/cgroup/memory.stat': 'inactive_file ${ext.cgroupInactiveFileBytes}\n',
          },
        };
        return linuxMemoryHeadroom(limit == null ? const <String>[] : const ['/sys/fs/cgroup'], (path) => files[path]);
      case _SimulatedOs.windows:
        return max(0, totalMemoryBytes - ext.activeOrWiredBytes - coordinatorRssBytes - workerRss);
    }
  }

  @override
  Future<List<ProcessStat>> processStats(List<int> pids, {Set<int> includeDescendantsOf = const {}}) async {
    final stats = <ProcessStat>[];
    for (final processId in pids) {
      if (processId == coordinatorPid) {
        stats.add((
          pid: coordinatorPid,
          ownRssBytes: coordinatorRssBytes,
          rssBytes: coordinatorRssBytes,
          pcpu: 5.0,
          cpuTimeMs: _coordinatorCpuMs,
        ));
        continue;
      }
      final worker = readyLiveWorkers.where((w) => w.pid == processId).firstOrNull;
      if (worker != null) {
        stats.add((
          pid: worker.pid,
          ownRssBytes: worker.rssBytes,
          rssBytes: worker.rssBytes,
          pcpu: 0.0,
          cpuTimeMs: worker.cpuTimeMs,
        ));
      }
    }
    return stats;
  }
}

class _SimulationResult {
  _SimulationResult({
    required this.elapsedMs,
    required this.startWorkers,
    required this.minActiveWorkers,
    required this.peakActiveWorkers,
    required this.peakLiveWorkers,
    required this.peakWorkerRssBytes,
    required this.peakTotalCgroupBytes,
    required this.recycles,
    required this.retiredForMemory,
    required this.decisions,
    required this.completedFiles,
    required this.samples,
  });

  final int elapsedMs;
  final int startWorkers;
  final int minActiveWorkers;
  final int peakActiveWorkers;
  final int peakLiveWorkers;
  final int peakWorkerRssBytes;
  final int peakTotalCgroupBytes;
  final int recycles;
  final int retiredForMemory;
  final List<({int tMs, ScaleDecision decision, int activeAfter, int liveAfter})> decisions;
  final int completedFiles;
  final List<ResourceSample> samples;
}

/// Runs a complete, deterministic end-to-end simulation of [FileScheduler],
/// [WorkerConcurrency], [ResourceMonitor], [AdaptiveWorkerScaler],
/// [affordableWorkers], [workerMemoryBudget], and `shouldRecycleFlutterWorker`.
Future<_SimulationResult> _runSimulation({
  required _SimulatedOs os,
  required double processors,
  required int totalMemoryBytes,
  required int fileCount,
  required int fileDurationMs,
  required int baseWorkerRssBytes,
  required int leakPerFileBytes,
  required _ExternalLoad Function(int tMs) externalAt,
  required double Function(int tMs, _SimulatedWorker worker) workerCpuCoresAt,
  int? explicitWorkers,
  bool isFlutter = true,
  bool memoryGuard = true,
  int spawnLatencyMs = 500,
  int Function(int fileIndex)? extraFileBytes,
  int maxElapsedMs = 300000,
}) async {
  final requestedWorkers = explicitWorkers ?? initialWorkerCount(processors.ceil());
  final autoScale = explicitWorkers == null;

  final workers = <_SimulatedWorker>[];
  final host = _SimulatedHost(
    os: os,
    totalMemoryBytes: totalMemoryBytes,
    processors: processors,
    workers: workers,
    externalAt: externalAt,
    workerCpuCoresAt: workerCpuCoresAt,
  );

  final effectiveTotalMemory = os == _SimulatedOs.linuxCgroup
      ? min(totalMemoryBytes, externalAt(0).cgroupLimitBytes ?? totalMemoryBytes)
      : totalMemoryBytes;

  final startupPressure = host.memoryPressure();
  final startWorkers = startupWorkerCount(
    requestedWorkers: requestedWorkers,
    isFlutter: isFlutter,
    memoryGuard: memoryGuard,
    totalMemoryBytes: effectiveTotalMemory,
    availableBytes: host.memoryHeadroomBytes(pressure: startupPressure),
    pressure: startupPressure,
  );

  final files = <String, List<int>>{
    for (var i = 0; i < fileCount; i++) 'test/file_${i.toString().padLeft(3, '0')}_test.dart': [i],
  };
  final scheduler = FileScheduler(files, expectedMs: (_) => fileDurationMs, workers: startWorkers);
  final concurrency = WorkerConcurrency(scheduler, live: startWorkers);
  final monitor = ResourceMonitor(
    clock: Stopwatch(),
    liveWorkers: () => [for (final w in host.readyLiveWorkers) (workerId: w.workerId, pid: w.pid)],
    sampleMemory: true,
    processors: processors,
    sampler: host,
    coordinatorPid: _SimulatedHost.coordinatorPid,
    nowMs: () => host.nowMs,
  );
  final options = Options.parse([
    if (explicitWorkers != null) '--workers=$explicitWorkers',
    if (!memoryGuard) '--no-memory-guard',
  ], environment: const {});
  final scaler = createWorkerScaler(
    resourceMonitor: monitor,
    keepsWorkers: false,
    isFlutter: isFlutter,
    options: Options(
      workers: requestedWorkers,
      autoScaleWorkers: autoScale,
      memoryGuard: options.memoryGuard,
      dartFlags: null,
      name: null,
      forceCompile: false,
      watch: false,
      excludes: const {},
      paths: const ['test'],
      isolation: Isolation.file,
      verbose: false,
      totalShards: 1,
      shardIndex: 0,
      seed: null,
      fileReporters: const [],
      coveragePath: null,
      allowNetwork: false,
      sdk: null,
    ),
    totalMemoryBytes: effectiveTotalMemory,
  )!;

  var nextId = 10;
  _SimulatedWorker spawnWorker(int slot, {required bool immediate}) {
    final id = nextId++;
    return _SimulatedWorker(
      slot: slot,
      workerId: id,
      pid: 1000 + id,
      readyAtMs: immediate ? host.nowMs : host.nowMs + spawnLatencyMs,
      rssBytes: baseWorkerRssBytes,
    );
  }

  for (var slot = 0; slot < startWorkers; slot++) {
    workers.add(spawnWorker(slot, immediate: true));
  }

  var recycles = 0;
  var retiredForMemory = 0;
  var completedFiles = 0;
  var minActive = startWorkers;
  var peakActive = startWorkers;
  var peakLive = startWorkers;
  var peakWorkerRss = 0;
  var peakTotalCgroup = 0;
  final decisions = <({int tMs, ScaleDecision decision, int activeAfter, int liveAfter})>[];

  void assignWork() {
    for (final w in workers) {
      if (w.retired || w.readyAtMs > host.nowMs) continue;

      // Resume parked worker if concurrency target rose.
      if (w.parked) {
        if (concurrency.tryResume(w.slot)) {
          w.parked = false;
        } else if (concurrency.retireParked) {
          w.retired = true;
          w.parked = false;
          concurrency.finished(w.slot);
          retiredForMemory++;
          continue;
        } else {
          continue;
        }
      }

      if (w.activeFileIndex != null) continue;

      // Park excess workers between files.
      final readyCount = workers
          .where((other) => !other.retired && !other.parked && other.readyAtMs <= host.nowMs)
          .length;
      if (concurrency.active > scheduler.workers && readyCount > 1 && concurrency.tryPark(w.slot)) {
        w.parked = true;
        if (concurrency.retireParked) {
          w.retired = true;
          w.parked = false;
          concurrency.finished(w.slot);
          retiredForMemory++;
        }
        continue;
      }

      final next = scheduler.next(w.slot);
      if (next == null) {
        if (scheduler.claimableWork == 0) {
          w.retired = true;
          concurrency.finished(w.slot);
        }
        continue;
      }

      // Check recycling before starting the next isolated file via the real
      // WorkerPool helper functions.
      final latest = freshResourceSample(monitor);
      if (isFlutter && w.enginesSpawned > 0 && memoryGuard) {
        w.baselineBytes = recordWorkerBaseline(
          currentBaselineBytes: w.baselineBytes,
          enginesSpawned: w.enginesSpawned,
          workerBytes: w.rssBytes,
        );
      }
      final recycle = shouldRecycleWorker(
        concurrency: concurrency,
        isFlutter: isFlutter,
        memoryGuard: memoryGuard,
        enginesSpawned: w.enginesSpawned,
        totalMemoryBytes: effectiveTotalMemory,
        workerBytes: w.rssBytes,
        baselineBytes: w.baselineBytes,
        sample: latest,
        fallbackAvailableBytes: host.memoryHeadroomBytes,
        fallbackPressure: host.memoryPressure,
      );
      if (recycle) {
        recycles++;
        final id = nextId++;
        w
          ..workerId = id
          ..pid = 1000 + id
          ..rssBytes = baseWorkerRssBytes
          ..baselineBytes = null
          ..enginesSpawned = 0
          ..cpuTimeMs = 0
          ..readyAtMs = host.nowMs + spawnLatencyMs;
        scheduler.giveBack([next]);
        continue;
      }

      w.activeFileIndex = next;
      w.fileRemainingMs = fileDurationMs;
      w.enginesSpawned++;
      final extra = extraFileBytes == null ? 0 : extraFileBytes(next);
      w.rssBytes += (w.enginesSpawned == 1 ? 0 : leakPerFileBytes) + extra;
    }
  }

  const stepMs = 250;
  assignWork();
  await monitor.sampleOnce();

  while ((!scheduler.isDrained || workers.any((w) => !w.retired && w.activeFileIndex != null)) &&
      host.nowMs < maxElapsedMs) {
    host.advanceCpu(stepMs);
    host.nowMs += stepMs;

    for (final w in workers) {
      if (w.retired || w.parked || w.activeFileIndex == null) continue;
      w.fileRemainingMs -= stepMs;
      if (w.fileRemainingMs <= 0) {
        final finishedIndex = w.activeFileIndex!;
        w.activeFileIndex = null;
        scheduler.finished(finishedIndex, ms: fileDurationMs);
        completedFiles++;
      }
    }

    assignWork();
    await monitor.sampleOnce();

    final ext = externalAt(host.nowMs);
    peakWorkerRss = max(peakWorkerRss, host.totalWorkerRssBytes);
    peakTotalCgroup = max(
      peakTotalCgroup,
      ext.cgroupSiblingBytes + _SimulatedHost.coordinatorRssBytes + host.totalWorkerRssBytes,
    );
    if (concurrency.active > 0) {
      if (scheduler.claimableWork > 0) {
        minActive = min(minActive, concurrency.active);
      }
      peakActive = max(peakActive, concurrency.active);
      peakLive = max(peakLive, concurrency.live);
    }

    if (host.nowMs % 1000 == 0 && !scheduler.isDrained) {
      final decision = scaler.decide(
        elapsedMs: host.nowMs,
        activeWorkers: concurrency.active,
        liveWorkerCount: concurrency.live,
        remainingWorkMs: scheduler.remainingMs,
        claimableWork: scheduler.claimableWork,
        samples: monitor.samples,
        sampleClockMs: host.nowMs,
      );
      if (decision.delta != 0 || decision.retireParked) {
        final extra = concurrency.apply(decision);
        for (var i = 0; i < extra; i++) {
          final slot = workers.length;
          concurrency.started();
          workers.add(spawnWorker(slot, immediate: false));
        }
        decisions.add((
          tMs: host.nowMs,
          decision: decision,
          activeAfter: concurrency.active,
          liveAfter: concurrency.live,
        ));
      }
      assignWork();
    }
  }

  return _SimulationResult(
    elapsedMs: host.nowMs,
    startWorkers: startWorkers,
    minActiveWorkers: minActive,
    peakActiveWorkers: peakActive,
    peakLiveWorkers: peakLive,
    peakWorkerRssBytes: peakWorkerRss,
    peakTotalCgroupBytes: peakTotalCgroup,
    recycles: recycles,
    retiredForMemory: retiredForMemory,
    decisions: decisions,
    completedFiles: completedFiles,
    samples: monitor.samples,
  );
}

void main() {
  test('ResourceMonitor uses injected ResourceSampler and virtual clock deterministically', () async {
    var virtualMs = 0;
    final workers = [
      _SimulatedWorker(slot: 0, workerId: 1, pid: 1001, readyAtMs: 0, rssBytes: 600 * _mib),
      _SimulatedWorker(slot: 1, workerId: 2, pid: 1002, readyAtMs: 0, rssBytes: 900 * _mib),
    ];
    final host = _SimulatedHost(
      os: _SimulatedOs.macOS,
      totalMemoryBytes: 32 * _gib,
      processors: 8,
      workers: workers,
      externalAt: (_) => (
        cpuCores: 0.5,
        activeOrWiredBytes: 12 * _gib,
        inactiveBytes: 8 * _gib,
        fileBackedBytes: 5 * _gib,
        purgeableBytes: 256 * _mib,
        pressureLevel: 1,
        cgroupLimitBytes: null,
        cgroupSiblingBytes: 0,
        cgroupInactiveFileBytes: 0,
      ),
      workerCpuCoresAt: (_, _) => 0.75,
    );
    workers[0].activeFileIndex = 0;
    workers[1].activeFileIndex = 1;

    final monitor = ResourceMonitor(
      clock: Stopwatch(),
      liveWorkers: () => [for (final w in workers) (workerId: w.workerId, pid: w.pid)],
      sampleMemory: true,
      processors: 8,
      sampler: host,
      coordinatorPid: _SimulatedHost.coordinatorPid,
      nowMs: () => virtualMs,
    );

    await monitor.sampleOnce();
    virtualMs = 500;
    host
      ..nowMs = virtualMs
      ..advanceCpu(500);
    await monitor.sampleOnce();

    expect(monitor.samples, hasLength(2));
    expect(monitor.samples.last.cpuCores, closeTo(1.5, 0.05));
    expect(monitor.samples.last.rssBytes, 1500 * _mib);
    expect(monitor.samples.last.memoryPressure, MemoryPressure.normal);
    expect(monitor.samples.last.availableMemoryBytes, greaterThan(10 * _gib));
    final json = monitor.samples.last.toJson();
    expect(json['memoryPressure'], 'normal');
    expect(json['availableMemoryBytes'], monitor.samples.last.availableMemoryBytes);
  });

  test('Issue #62 replay: 8-core 32 GiB macOS busy desktop with -j 4 keeps all 4 heavy workers busy', () async {
    // Mirrors issue #62: 32 GiB Mac with 17 GiB active/wired, 11 GiB cold
    // inactive pages, and only 2 GiB file-backed cache under NORMAL pressure.
    // Without counting inactive pages, strict headroom (~4.1 GiB - 2 GiB reserve)
    // would cap startup at 2 workers; with inactive pages counted, all 4 start
    // and stay active while running heavy leaking widget test files.
    final result = await _runSimulation(
      os: _SimulatedOs.macOS,
      processors: 8,
      totalMemoryBytes: 32 * _gib,
      explicitWorkers: 4,
      fileCount: 80,
      fileDurationMs: 2000,
      baseWorkerRssBytes: 1200 * _mib,
      leakPerFileBytes: 150 * _mib,
      externalAt: (_) => (
        cpuCores: 1.0,
        activeOrWiredBytes: 17 * _gib,
        inactiveBytes: 11 * _gib,
        fileBackedBytes: 2 * _gib,
        purgeableBytes: 200 * _mib,
        pressureLevel: 1,
        cgroupLimitBytes: null,
        cgroupSiblingBytes: 0,
        cgroupInactiveFileBytes: 0,
      ),
      workerCpuCoresAt: (_, _) => 0.85,
    );

    expect(result.completedFiles, 80);
    expect(result.startWorkers, 4);
    expect(result.minActiveWorkers, 4);
    expect(result.retiredForMemory, 0);
  });

  test('8-core 32 GiB macOS default auto-scale reaches 6 -> 8 -> 12 workers on wait-bound suites', () async {
    final result = await _runSimulation(
      os: _SimulatedOs.macOS,
      processors: 8,
      totalMemoryBytes: 32 * _gib,
      fileCount: 160,
      fileDurationMs: 2000,
      baseWorkerRssBytes: 550 * _mib,
      leakPerFileBytes: 25 * _mib,
      externalAt: (_) => (
        cpuCores: 0.4,
        activeOrWiredBytes: 10 * _gib,
        inactiveBytes: 9 * _gib,
        fileBackedBytes: 6 * _gib,
        purgeableBytes: 256 * _mib,
        pressureLevel: 1,
        cgroupLimitBytes: null,
        cgroupSiblingBytes: 0,
        cgroupInactiveFileBytes: 0,
      ),
      workerCpuCoresAt: (_, _) => 0.35,
    );

    expect(result.completedFiles, 160);
    expect(result.startWorkers, 6);
    expect(result.peakActiveWorkers, greaterThanOrEqualTo(12));
    expect(result.retiredForMemory, 0);
  });

  test('sticky macOS WARN with strict headroom climbs safely (+1/step) without draining to 1 worker', () async {
    // Mirrors Benchmark 3: 32 GiB M1 Max with 23 GiB held in compressor,
    // sticky WARN (level 2) from t=0, ~6 GiB strict file-backed free.
    final result = await _runSimulation(
      os: _SimulatedOs.macOS,
      processors: 10,
      totalMemoryBytes: 32 * _gib,
      fileCount: 100,
      fileDurationMs: 2000,
      baseWorkerRssBytes: 500 * _mib,
      leakPerFileBytes: 20 * _mib,
      externalAt: (_) => (
        cpuCores: 0.3,
        activeOrWiredBytes: 20 * _gib,
        inactiveBytes: 5 * _gib,
        fileBackedBytes: 6 * _gib,
        purgeableBytes: 100 * _mib,
        pressureLevel: 2, // sticky WARN
        cgroupLimitBytes: null,
        cgroupSiblingBytes: 0,
        cgroupInactiveFileBytes: 0,
      ),
      workerCpuCoresAt: (_, _) => 0.5,
    );

    expect(result.completedFiles, 100);
    expect(result.startWorkers, greaterThanOrEqualTo(4));
    expect(result.minActiveWorkers, greaterThanOrEqualTo(result.startWorkers));
    expect(result.peakActiveWorkers, greaterThan(result.startWorkers));
    // Every scale-up step under WARN is capped to +1 worker.
    for (final step in result.decisions) {
      if (step.decision.delta > 0) {
        expect(step.decision.delta, 1);
      }
    }
  });

  test('macOS NORMAL -> WARN -> CRITICAL -> NORMAL sheds load under pressure and recovers afterward', () async {
    // External app spikes RAM at t=15..25s (WARN at 15..19s, CRITICAL at 19..25s),
    // then exits at t=25s so the pool can recover.
    final result = await _runSimulation(
      os: _SimulatedOs.macOS,
      processors: 8,
      totalMemoryBytes: 32 * _gib,
      fileCount: 140,
      fileDurationMs: 2000,
      baseWorkerRssBytes: 600 * _mib,
      leakPerFileBytes: 30 * _mib,
      externalAt: (tMs) {
        if (tMs >= 19000 && tMs < 25000) {
          return (
            cpuCores: 0.5,
            activeOrWiredBytes: 28 * _gib,
            inactiveBytes: 1 * _gib,
            fileBackedBytes: 500 * _mib,
            purgeableBytes: 0,
            pressureLevel: 4, // CRITICAL
            cgroupLimitBytes: null,
            cgroupSiblingBytes: 0,
            cgroupInactiveFileBytes: 0,
          );
        }
        if (tMs >= 15000 && tMs < 19000) {
          return (
            cpuCores: 0.5,
            activeOrWiredBytes: 25 * _gib,
            inactiveBytes: 2 * _gib,
            fileBackedBytes: 1 * _gib,
            purgeableBytes: 0,
            pressureLevel: 2, // WARN + tight strict RAM
            cgroupLimitBytes: null,
            cgroupSiblingBytes: 0,
            cgroupInactiveFileBytes: 0,
          );
        }
        return (
          cpuCores: 0.3,
          activeOrWiredBytes: 10 * _gib,
          inactiveBytes: 8 * _gib,
          fileBackedBytes: 6 * _gib,
          purgeableBytes: 256 * _mib,
          pressureLevel: 1, // NORMAL
          cgroupLimitBytes: null,
          cgroupSiblingBytes: 0,
          cgroupInactiveFileBytes: 0,
        );
      },
      workerCpuCoresAt: (_, _) => 0.45,
    );

    expect(result.completedFiles, 140);
    expect(result.retiredForMemory, greaterThan(0));
    expect(result.minActiveWorkers, greaterThanOrEqualTo(1));
    // Critical samples keep the real strict availableMemoryBytes measurement
    // instead of reporting fake 0.00 GB free.
    final criticalSamples = result.samples.where((s) => s.memoryPressure == MemoryPressure.critical).toList();
    expect(criticalSamples, isNotEmpty);
    expect(criticalSamples.any((s) => (s.availableMemoryBytes ?? 0) > 0), isTrue);
    // Must shed workers during the spike and scale back up after t=25s.
    expect(result.decisions.any((d) => d.tMs >= 15000 && d.tMs < 26000 && d.decision.delta < 0), isTrue);
    expect(result.decisions.any((d) => d.tMs >= 26000 && d.decision.delta > 0), isTrue);
  });

  test('32 GiB macOS with a 28 GiB active/wired LLM starts at 1 worker and never OOMs', () async {
    final result = await _runSimulation(
      os: _SimulatedOs.macOS,
      processors: 8,
      totalMemoryBytes: 32 * _gib,
      fileCount: 25,
      fileDurationMs: 1000,
      baseWorkerRssBytes: 600 * _mib,
      leakPerFileBytes: 40 * _mib,
      externalAt: (_) => (
        cpuCores: 1.0,
        activeOrWiredBytes: 28 * _gib,
        inactiveBytes: 1 * _gib,
        fileBackedBytes: 1 * _gib,
        purgeableBytes: 0,
        pressureLevel: 1,
        cgroupLimitBytes: null,
        cgroupSiblingBytes: 0,
        cgroupInactiveFileBytes: 0,
      ),
      workerCpuCoresAt: (_, _) => 0.7,
    );

    expect(result.completedFiles, 25);
    expect(result.startWorkers, 1);
    expect(result.peakActiveWorkers, 1);
  });

  test('asymmetric heavy files recycle bloated outlier without stalling the rest of the pool', () async {
    // Occasional heavy files spike a worker by +2.5 GiB while normal files stay ~650 MiB.
    final result = await _runSimulation(
      os: _SimulatedOs.macOS,
      processors: 8,
      totalMemoryBytes: 32 * _gib,
      fileCount: 120,
      fileDurationMs: 2000,
      baseWorkerRssBytes: 650 * _mib,
      leakPerFileBytes: 40 * _mib,
      extraFileBytes: (fileIndex) => (fileIndex == 2 || fileIndex == 30) ? 2500 * _mib : 0,
      externalAt: (_) => (
        cpuCores: 0.4,
        activeOrWiredBytes: 12 * _gib,
        inactiveBytes: 8 * _gib,
        fileBackedBytes: 5 * _gib,
        purgeableBytes: 200 * _mib,
        pressureLevel: 1,
        cgroupLimitBytes: null,
        cgroupSiblingBytes: 0,
        cgroupInactiveFileBytes: 0,
      ),
      workerCpuCoresAt: (_, _) => 0.4,
    );

    expect(result.completedFiles, 120);
    expect(result.startWorkers, 6);
    expect(result.peakActiveWorkers, greaterThanOrEqualTo(8));
    expect(result.recycles, greaterThan(0));
  });

  test('failed macOS pressure read (null) falls back cleanly to byte-budget scaling', () async {
    final result = await _runSimulation(
      os: _SimulatedOs.macOS,
      processors: 8,
      totalMemoryBytes: 32 * _gib,
      fileCount: 80,
      fileDurationMs: 1500,
      baseWorkerRssBytes: 550 * _mib,
      leakPerFileBytes: 20 * _mib,
      externalAt: (_) => (
        cpuCores: 0.3,
        activeOrWiredBytes: 12 * _gib,
        inactiveBytes: 8 * _gib,
        fileBackedBytes: 5 * _gib,
        purgeableBytes: 100 * _mib,
        pressureLevel: null, // sysctlbyname failed
        cgroupLimitBytes: null,
        cgroupSiblingBytes: 0,
        cgroupInactiveFileBytes: 0,
      ),
      workerCpuCoresAt: (_, _) => 0.4,
    );

    expect(result.completedFiles, 80);
    expect(result.startWorkers, 6);
    expect(result.peakActiveWorkers, greaterThanOrEqualTo(8));
    expect(result.samples.every((s) => s.memoryPressure == null), isTrue);
  });

  test('pending spawns with slow startup latency never trigger double-spawning', () async {
    final result = await _runSimulation(
      os: _SimulatedOs.macOS,
      processors: 8,
      totalMemoryBytes: 32 * _gib,
      fileCount: 100,
      fileDurationMs: 2000,
      baseWorkerRssBytes: 550 * _mib,
      leakPerFileBytes: 10 * _mib,
      spawnLatencyMs: 3000,
      externalAt: (_) => (
        cpuCores: 0.2,
        activeOrWiredBytes: 8 * _gib,
        inactiveBytes: 8 * _gib,
        fileBackedBytes: 8 * _gib,
        purgeableBytes: 200 * _mib,
        pressureLevel: 1,
        cgroupLimitBytes: null,
        cgroupSiblingBytes: 0,
        cgroupInactiveFileBytes: 0,
      ),
      workerCpuCoresAt: (_, _) => 0.35,
    );

    expect(result.completedFiles, 100);
    // No two positive scale decisions may occur faster than cooldownMs (4000ms).
    final ups = [
      for (final d in result.decisions)
        if (d.decision.delta > 0) d.tMs,
    ];
    expect(ups, isNotEmpty);
    for (var i = 1; i < ups.length; i++) {
      expect(ups[i] - ups[i - 1], greaterThanOrEqualTo(4000));
    }
  });

  test('wait-bound -> CPU-bound -> wait-bound phase shifts park warm workers and unpark without spawning', () async {
    final result = await _runSimulation(
      os: _SimulatedOs.macOS,
      processors: 8,
      totalMemoryBytes: 32 * _gib,
      fileCount: 140,
      fileDurationMs: 2000,
      baseWorkerRssBytes: 500 * _mib,
      leakPerFileBytes: 5 * _mib,
      externalAt: (_) => (
        cpuCores: 0.2,
        activeOrWiredBytes: 8 * _gib,
        inactiveBytes: 6 * _gib,
        fileBackedBytes: 6 * _gib,
        purgeableBytes: 100 * _mib,
        pressureLevel: 1,
        cgroupLimitBytes: null,
        cgroupSiblingBytes: 0,
        cgroupInactiveFileBytes: 0,
      ),
      workerCpuCoresAt: (tMs, _) => (tMs >= 14000 && tMs < 24000) ? 1.0 : 0.35,
    );

    expect(result.completedFiles, 140);
    expect(result.peakActiveWorkers, greaterThan(6));
    // Soft-parks on CPU saturation (retireParked: false) during 14..24s.
    expect(
      result.decisions.any((d) => d.tMs >= 14000 && d.tMs <= 26000 && d.decision.delta < 0 && !d.decision.retireParked),
      isTrue,
    );
    expect(result.retiredForMemory, 0);
  });

  test('Linux cgroup v2 tight container enforces cgroup memory.max even when host has 50 GiB free', () async {
    // 64 GiB host, 4 GiB cgroup limit; sibling process spikes at t=10s.
    final result = await _runSimulation(
      os: _SimulatedOs.linuxCgroup,
      processors: 8,
      totalMemoryBytes: 64 * _gib,
      fileCount: 60,
      fileDurationMs: 1500,
      baseWorkerRssBytes: 550 * _mib,
      leakPerFileBytes: 40 * _mib,
      externalAt: (tMs) => (
        cpuCores: 0.2,
        activeOrWiredBytes: 12 * _gib,
        inactiveBytes: 0,
        fileBackedBytes: 0,
        purgeableBytes: 0,
        pressureLevel: null,
        cgroupLimitBytes: 4 * _gib,
        cgroupSiblingBytes: (tMs >= 10000 && tMs < 18000) ? 2200 * _mib : 400 * _mib,
        cgroupInactiveFileBytes: 100 * _mib,
      ),
      workerCpuCoresAt: (_, _) => 0.6,
    );

    expect(result.completedFiles, 60);
    // Startup honors 4 GiB cgroup (4 GiB - 400 MiB sibling - 400 MiB reserve ~= 3.2 GiB -> <= 3 workers).
    expect(result.startWorkers, lessThanOrEqualTo(3));
    // Sibling spike at t=10s immediately retires workers to protect against OOM-kill.
    expect(result.retiredForMemory, greaterThan(0));
    expect(result.decisions.any((d) => d.tMs >= 10000 && d.tMs <= 12000 && d.decision.delta < 0), isTrue);
  });

  test('Windows 16 GiB host scales safely within availPhys and retires when another app grabs RAM', () async {
    final result = await _runSimulation(
      os: _SimulatedOs.windows,
      processors: 12,
      totalMemoryBytes: 16 * _gib,
      fileCount: 100,
      fileDurationMs: 1500,
      baseWorkerRssBytes: 500 * _mib,
      leakPerFileBytes: 30 * _mib,
      externalAt: (tMs) => (
        cpuCores: 0.5,
        activeOrWiredBytes: (tMs >= 12000 && tMs < 20000) ? 12 * _gib : 5 * _gib,
        inactiveBytes: 0,
        fileBackedBytes: 0,
        purgeableBytes: 0,
        pressureLevel: null,
        cgroupLimitBytes: null,
        cgroupSiblingBytes: 0,
        cgroupInactiveFileBytes: 0,
      ),
      workerCpuCoresAt: (_, _) => 0.5,
    );

    expect(result.completedFiles, 100);
    expect(result.startWorkers, greaterThanOrEqualTo(6));
    expect(result.retiredForMemory, greaterThan(0));
    expect(result.minActiveWorkers, greaterThanOrEqualTo(1));
  });

  test(
    'memoryGuard: false honors explicit -j 8 under WARN/CRITICAL and recycles only at maxEnginesBeforeRecycle',
    () async {
      final result = await _runSimulation(
        os: _SimulatedOs.macOS,
        processors: 8,
        totalMemoryBytes: 32 * _gib,
        explicitWorkers: 8,
        memoryGuard: false,
        fileCount: 80,
        fileDurationMs: 1000,
        baseWorkerRssBytes: 600 * _mib,
        leakPerFileBytes: 100 * _mib,
        externalAt: (_) => (
          cpuCores: 0.5,
          activeOrWiredBytes: 28 * _gib,
          inactiveBytes: 0,
          fileBackedBytes: 0,
          purgeableBytes: 0,
          pressureLevel: 4, // CRITICAL
          cgroupLimitBytes: null,
          cgroupSiblingBytes: 0,
          cgroupInactiveFileBytes: 0,
        ),
        workerCpuCoresAt: (_, _) => 0.8,
      );

      expect(result.completedFiles, 80);
      expect(result.startWorkers, 8);
      expect(result.minActiveWorkers, 8);
      expect(result.retiredForMemory, 0);
      // 80 files across 8 workers = 10 engines/worker (< maxEnginesBeforeRecycle = 200) -> 0 recycles.
      expect(result.recycles, 0);

      // With >200 engines on one worker, --no-memory-guard still recycles at
      // maxEnginesBeforeRecycle (200) rather than growing forever.
      final capped = await _runSimulation(
        os: _SimulatedOs.macOS,
        processors: 8,
        totalMemoryBytes: 32 * _gib,
        explicitWorkers: 1,
        memoryGuard: false,
        fileCount: maxEnginesBeforeRecycle + 5,
        fileDurationMs: 250,
        baseWorkerRssBytes: 600 * _mib,
        leakPerFileBytes: 50 * _mib,
        externalAt: (_) => (
          cpuCores: 0.5,
          activeOrWiredBytes: 28 * _gib,
          inactiveBytes: 0,
          fileBackedBytes: 0,
          purgeableBytes: 0,
          pressureLevel: 4,
          cgroupLimitBytes: null,
          cgroupSiblingBytes: 0,
          cgroupInactiveFileBytes: 0,
        ),
        workerCpuCoresAt: (_, _) => 0.8,
      );
      expect(capped.completedFiles, maxEnginesBeforeRecycle + 5);
      expect(capped.recycles, 1);
    },
  );
}
