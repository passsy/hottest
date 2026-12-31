import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:hottest/src/processors.dart';
import 'package:hottest/src/windows_resources.dart';

/// System memory pressure level reported by the OS.
enum MemoryPressure { normal, warn, critical }

/// One point-in-time CPU and RAM sample across the coordinator, all live
/// worker processes, and (when available) total system CPU. Worker figures
/// include subprocesses. Coordinator figures cover only the coordinator.
class ResourceSample {
  const ResourceSample({
    required this.tMs,
    required this.cpuCores,
    required this.rssBytes,
    required this.workerOwnRssBytes,
    required this.coordinatorCpuCores,
    required this.coordinatorRssBytes,
    required this.workers,
    this.systemCpuCores,
    this.recentSystemCpuCores,
    this.systemMemoryBytes,
    this.availableMemoryBytes,
    this.memoryPressure,
  });

  /// Milliseconds since the test run started.
  final int tMs;

  /// Sum of active CPU cores across all live workers and their subprocesses
  /// during this interval.
  final double cpuCores;

  /// Sum of worker memory in bytes, including their subprocesses. Use
  /// footprint on macOS, the larger of private commit and working set on
  /// Windows, and RSS elsewhere. See [workerOwnRssBytes] for recycling.
  final int rssBytes;

  /// Combined memory of the workers alone, for recycling.
  final int workerOwnRssBytes;

  /// Active CPU cores used by the hottest coordinator process.
  final double coordinatorCpuCores;

  /// Coordinator memory measured like [rssBytes].
  final int coordinatorRssBytes;

  /// Per-worker CPU cores and memory bytes, including each worker's
  /// subprocesses, keyed by worker id.
  final Map<int, ({double cpuCores, int rssBytes})> workers;

  /// Total active CPU cores across the entire machine (or container cgroup)
  /// during this interval, including processes outside hottest, or null when
  /// unavailable (e.g. first sample).
  final double? systemCpuCores;

  /// The average [systemCpuCores] of about the last second, for display. A
  /// single sample jumps, and is missing when the OS did not count on yet.
  final double? recentSystemCpuCores;

  /// Physical memory in use, including non-free cache pages on macOS.
  final int? systemMemoryBytes;

  /// Memory the machine can still hand out without swapping.
  final int? availableMemoryBytes;

  /// OS memory pressure level, when reported (macOS `kern.memorystatus_vm_pressure_level`).
  final MemoryPressure? memoryPressure;

  Map<String, Object?> toJson() => {
    'tMs': tMs,
    'cpuCores': _round2(cpuCores),
    'rssBytes': rssBytes,
    'coordinatorCpuCores': _round2(coordinatorCpuCores),
    'coordinatorRssBytes': coordinatorRssBytes,
    if (systemCpuCores != null) 'systemCpuCores': _round2(systemCpuCores!),
    if (systemMemoryBytes != null) 'systemMemoryBytes': systemMemoryBytes,
    if (availableMemoryBytes != null) 'availableMemoryBytes': availableMemoryBytes,
    if (memoryPressure != null) 'memoryPressure': memoryPressure!.name,
    'workers': {
      for (final MapEntry(:key, :value) in workers.entries)
        '$key': {'cpuCores': _round2(value.cpuCores), 'rssBytes': value.rssBytes},
    },
  };
}

/// Execution span of one test on a worker, relative to the run clock.
class TestTimelineEntry {
  const TestTimelineEntry({
    required this.name,
    required this.file,
    required this.worker,
    this.schedule,
    this.hook = false,
    required this.startMs,
    required this.endMs,
    required this.ms,
    required this.cpuMs,
    required this.outcome,
  });

  final String name;
  final String file;
  final int worker;
  final Map<String, Object>? schedule;
  final bool hook;
  final num startMs;
  final num endMs;
  final int ms;
  final int? cpuMs;
  final String outcome;

  Map<String, Object?> toJson() => {
    'name': name,
    'file': file,
    'worker': worker,
    if (hook) 'hook': true,
    'startMs': startMs.toInt(),
    'endMs': endMs.toInt(),
    'ms': ms,
    if (cpuMs != null) 'cpuMs': cpuMs,
    'outcome': outcome,
  };
}

/// Raw OS sample of one process (or a worker and all of its descendant processes).
typedef ProcessStat = ({int pid, int rssBytes, int ownRssBytes, double pcpu, int cpuTimeMs});

/// Raw OS sample of one process within a process tree, separating its own CPU
/// time from the CPU time rolled up from reaped children. [ppid] is null where
/// the OS call does not report it (macOS).
typedef ProcessTreeEntry = ({int? ppid, int ownCpuMs, int childCpuMs, int rssBytes});

/// Abstracts OS CPU, process, and memory reads so [ResourceMonitor] can be
/// driven deterministically in unit tests and full scaling simulations.
abstract interface class ResourceSampler {
  double? systemCpuCores(int tMs);
  int? systemMemoryBytes();
  int? memoryHeadroomBytes({MemoryPressure? pressure});
  MemoryPressure? memoryPressure();

  /// Samples each PID in [pids]. For PIDs in [includeDescendantsOf], aggregates
  /// CPU time and memory across the process and all of its descendants (e.g.
  /// subprocesses spawned by tests).
  Future<List<ProcessStat>> processStats(List<int> pids, {Set<int> includeDescendantsOf = const {}});
}

class _OsResourceSampler implements ResourceSampler {
  _OsResourceSampler({required int processors}) : _systemCpu = _SystemCpuSampler(processors: processors);

  final _SystemCpuSampler _systemCpu;
  final WindowsProcessTrees _windowsTrees = WindowsProcessTrees();

  @override
  double? systemCpuCores(int tMs) => _systemCpu.sample(tMs);

  @override
  int? systemMemoryBytes() => _systemMemoryBytes();

  @override
  int? memoryHeadroomBytes({MemoryPressure? pressure}) => unusedMemoryBytes(pressure: pressure);

  @override
  MemoryPressure? memoryPressure() => currentMemoryPressure();

  @override
  Future<List<ProcessStat>> processStats(List<int> pids, {Set<int> includeDescendantsOf = const {}}) =>
      _readProcessStats(pids, includeDescendantsOf, _windowsTrees);
}

/// Periodically samples CPU core usage and memory of the coordinator,
/// all live worker processes, and total machine CPU with negligible overhead.
class ResourceMonitor {
  ResourceMonitor({
    required this.clock,
    required this.liveWorkers,
    this.interval = const Duration(milliseconds: 250),
    this.sampleMemory = false,
    this.keepHistory = true,
    num? processors,
    ResourceSampler? sampler,
    int? coordinatorPid,
    int Function()? nowMs,
  }) : cpuCapacity = processors?.toDouble() ?? availableCpuCapacity(),
       _sampler = sampler ?? _OsResourceSampler(processors: processors?.ceil() ?? availableProcessors()),
       _coordinatorPid = coordinatorPid ?? pid,
       _nowMs = nowMs ?? (() => clock.elapsedMilliseconds);

  final Stopwatch clock;
  final Iterable<({int workerId, int pid})> Function() liveWorkers;
  final Duration interval;
  final bool sampleMemory;
  final double cpuCapacity;
  final ResourceSampler _sampler;
  final int _coordinatorPid;
  final int Function() _nowMs;

  /// Current monitor clock reading in milliseconds.
  int get nowMs => _nowMs();

  double? clampSystemCpu(double? cores) => cores?.clamp(0.0, cpuCapacity);

  /// Display-only monitoring needs just the latest sample.
  final bool keepHistory;
  final List<ResourceSample> samples = [];
  final Map<int, ({int? workerId, int tMs, int cpuTimeMs, bool dropped})> _prev = {};
  final List<({int tMs, double cores})> _recentSystemCpu = [];

  Timer? _timer;
  Future<void>? _inFlight;
  bool _stopped = false;

  void start() {
    if (_timer != null) {
      return;
    }
    _stopped = false;
    _triggerSample();
    _timer = Timer.periodic(interval, (_) => _triggerSample());
  }

  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
    await _inFlight;
  }

  /// Collects a single sample immediately. Useful for deterministic tests and
  /// simulations without wall-clock timers.
  Future<void> sampleOnce() => _sample();

  void _triggerSample() {
    if (_stopped || _inFlight != null) {
      return;
    }
    _inFlight = _sample().whenComplete(() => _inFlight = null);
  }

  Future<void> _sample() async {
    final workersByPid = <int, int>{};
    for (final entry in liveWorkers()) {
      workersByPid[entry.pid] = entry.workerId;
    }
    final pids = [_coordinatorPid, ...workersByPid.keys];
    _prev.removeWhere((processId, _) => processId != _coordinatorPid && !workersByPid.containsKey(processId));
    final tMs = _nowMs();
    final systemMemory = sampleMemory ? _sampler.systemMemoryBytes() : null;
    final rawSystemCpu = _sampler.systemCpuCores(tMs);
    final workerPids = workersByPid.keys.toSet();
    final stats = await _sampler.processStats(pids, includeDescendantsOf: workerPids);
    if (stats.isEmpty) {
      return;
    }
    var totalCpu = 0.0;
    var totalRss = 0;
    var workerOwnRss = 0;
    var coordinatorCpu = 0.0;
    var coordinatorRss = 0;
    final perWorker = <int, ({double cpuCores, int rssBytes})>{};
    for (final stat in stats) {
      final bytes = stat.rssBytes;
      final workerId = workersByPid[stat.pid];
      var previous = _prev[stat.pid];
      if (previous?.workerId != workerId) {
        // The OS gave the PID of an exited worker to a new one.
        previous = null;
      }
      final dropped = previous != null && stat.cpuTimeMs < previous.cpuTimeMs;
      final double cpuCores;
      if (previous != null && tMs > previous.tMs && !dropped) {
        cpuCores = (stat.cpuTimeMs - previous.cpuTimeMs) / (tMs - previous.tMs);
      } else {
        cpuCores = max(0.0, stat.pcpu / 100.0);
      }
      // A child reaped while its tree is read is missing from that one sample.
      // Keep the old baseline once, or its whole CPU time would count as used
      // in the next interval. A second drop in a row counts as permanent (an
      // orphan left the tree), so two missed samples still spike. A child
      // smaller than the tree's growth hides the drop, so the next sample can
      // still read up to twice the real load.
      if (dropped && !previous.dropped) {
        _prev[stat.pid] = (workerId: workerId, tMs: previous.tMs, cpuTimeMs: previous.cpuTimeMs, dropped: true);
      } else {
        _prev[stat.pid] = (workerId: workerId, tMs: tMs, cpuTimeMs: stat.cpuTimeMs, dropped: false);
      }

      if (stat.pid == _coordinatorPid) {
        coordinatorCpu = cpuCores;
        coordinatorRss = bytes;
        continue;
      }
      if (workerId == null) {
        continue;
      }
      totalCpu += cpuCores;
      totalRss += bytes;
      workerOwnRss += stat.ownRssBytes;
      perWorker[workerId] = (cpuCores: cpuCores, rssBytes: bytes);
    }
    // Preserve raw system CPU without per-sample max against worker ps deltas
    // (Linux `ps time` has 1-second resolution and oscillates per 500ms sample;
    // AdaptiveWorkerScaler compares window averages instead).
    final systemCpu = clampSystemCpu(rawSystemCpu);
    if (systemCpu != null) {
      _recentSystemCpu.add((tMs: tMs, cores: systemCpu));
    }
    _recentSystemCpu.removeWhere((it) => tMs - it.tMs >= 1000);
    final pressure = _sampler.memoryPressure();
    if (!keepHistory) samples.clear();
    samples.add(
      ResourceSample(
        tMs: tMs,
        cpuCores: totalCpu,
        rssBytes: totalRss,
        workerOwnRssBytes: workerOwnRss,
        coordinatorCpuCores: coordinatorCpu,
        coordinatorRssBytes: coordinatorRss,
        workers: perWorker,
        systemCpuCores: systemCpu,
        recentSystemCpuCores: _recentSystemCpu.isEmpty
            ? null
            : _recentSystemCpu.fold<double>(0, (sum, it) => sum + it.cores) / _recentSystemCpu.length,
        systemMemoryBytes: systemMemory,
        availableMemoryBytes: _sampler.memoryHeadroomBytes(pressure: pressure),
        memoryPressure: pressure,
      ),
    );
  }

  double get avgCpuCores {
    if (samples.isEmpty) {
      return 0;
    }
    return samples.fold<double>(0, (sum, s) => sum + s.cpuCores) / samples.length;
  }

  double get peakCpuCores => samples.fold<double>(0, (best, s) => max(best, s.cpuCores));

  int get peakRssBytes => samples.fold<int>(0, (best, s) => max(best, s.rssBytes));

  int get avgRssBytes {
    if (samples.isEmpty) {
      return 0;
    }
    return samples.fold<int>(0, (sum, s) => sum + s.rssBytes) ~/ samples.length;
  }

  double? get peakSystemCpuCores => samples.fold<double?>(
    null,
    (best, s) => s.systemCpuCores == null ? best : (best == null ? s.systemCpuCores : max(best, s.systemCpuCores!)),
  );

  int? get peakSystemMemoryBytes => samples.fold<int?>(
    null,
    (best, s) =>
        s.systemMemoryBytes == null ? best : (best == null ? s.systemMemoryBytes : max(best, s.systemMemoryBytes!)),
  );

  int? get minAvailableMemoryBytes => samples.fold<int?>(
    null,
    (lowest, s) => s.availableMemoryBytes == null
        ? lowest
        : (lowest == null ? s.availableMemoryBytes : min(lowest, s.availableMemoryBytes!)),
  );

  Map<String, int> get memoryPressureCounts {
    final counts = <MemoryPressure, int>{};
    for (final sample in samples) {
      final pressure = sample.memoryPressure;
      if (pressure != null) {
        counts[pressure] = (counts[pressure] ?? 0) + 1;
      }
    }
    return {
      for (final level in MemoryPressure.values)
        if (counts[level] case final count?) level.name: count,
    };
  }

  Map<String, Object?> toJson({
    required int processors,
    required int workers,
    required int totalMs,
    required int testsMs,
    required List<TestTimelineEntry> tests,
    int? totalMemoryBytes,
  }) {
    final peakSysCpu = peakSystemCpuCores;
    final peakSysMem = peakSystemMemoryBytes;
    final minAvailMem = minAvailableMemoryBytes;
    final pressureCounts = memoryPressureCounts;
    return {
      'meta': {
        'processors': processors,
        'workers': workers,
        'totalMs': totalMs,
        'testsMs': testsMs,
        if (totalMemoryBytes != null) 'totalMemoryBytes': totalMemoryBytes,
        'avgCpuCores': _round2(avgCpuCores),
        'peakCpuCores': _round2(peakCpuCores),
        if (peakSysCpu != null) 'peakSystemCpuCores': _round2(peakSysCpu),
        'avgRssBytes': avgRssBytes,
        'peakRssBytes': peakRssBytes,
        if (peakSysMem != null) 'peakSystemMemoryBytes': peakSysMem,
        if (minAvailMem != null) 'minAvailableMemoryBytes': minAvailMem,
        if (pressureCounts.isNotEmpty) 'memoryPressureCounts': pressureCounts,
      },
      'samples': [for (final sample in samples) sample.toJson()],
      'tests': [
        for (final entry in tests)
          if (!entry.hook) entry.toJson(),
      ],
      'hooks': [
        for (final entry in tests)
          if (entry.hook) entry.toJson(),
      ],
    };
  }
}

/// Samples total active CPU cores on Windows, macOS (via Mach `host_statistics`) and
/// Linux (via the tightest quota-bearing cgroup v2 `cpu.stat`, or `/proc/stat`
/// filtered to affinity-allowed CPUs).
class _SystemCpuSampler {
  _SystemCpuSampler({required this.processors});

  final int processors;
  ({int user, int system, int idle, int nice})? _prevMac;
  ({int active, int total})? _prevProc;
  ({int tMs, int usageUsec})? _prevCgroup;
  double? sample(int tMs) {
    if (Platform.isWindows) {
      return _sampleCounters(windowsSystemTimes(), processors);
    }
    if (Platform.isMacOS) {
      return _sampleMac();
    }
    if (Platform.isLinux) {
      return _sampleLinux(tMs);
    }
    return null;
  }

  double? _sampleMac() {
    final now = _readMacHostCpuTicks();
    if (now == null) {
      return null;
    }
    final prev = _prevMac;
    _prevMac = now;
    if (prev == null) {
      return null;
    }
    return macCpuCoresFromTickDelta(prev: prev, now: now, processors: processors);
  }

  double? _sampleLinux(int tMs) {
    final dir = linuxCpuLimits.quotaDir;
    if (dir != null) {
      final usageUsec = _readCgroupCpuUsec('$dir/cpu.stat');
      if (usageUsec != null) {
        final prev = _prevCgroup;
        _prevCgroup = (tMs: tMs, usageUsec: usageUsec);
        if (prev != null && tMs > prev.tMs && usageUsec >= prev.usageUsec) {
          return (usageUsec - prev.usageUsec) / ((tMs - prev.tMs) * 1000.0);
        }
        return null;
      }
    }
    return _sampleCounters(
      _readProcStatCpu(allowedCpus: linuxCpuLimits.allowed),
      linuxCpuLimits.allowed?.length ?? processors,
    );
  }

  double? _sampleCounters(({int active, int total})? now, int capacity) {
    if (now == null) {
      return null;
    }
    final prev = _prevProc;
    _prevProc = now;
    if (prev == null) {
      return null;
    }
    return procStatCpuCoresFromDelta(prev: prev, now: now, processors: capacity);
  }
}

/// Parses the aggregate `cpu` line (or affinity-allowed per-CPU lines) of
/// Linux `/proc/stat` into `(active, total)` kernel jiffies.
///
/// When [allowedCpus] is provided, sums only the per-CPU lines (`cpu<id>`)
/// belonging to [allowedCpus], falling back to the aggregate `cpu` line if
/// per-CPU entries are missing.
({int active, int total})? parseProcStatCpu(String content, {Set<int>? allowedCpus}) {
  ({int active, int total})? parseLine(String line) {
    final parts = line.trim().split(RegExp(r'\s+'));
    // cpu[N] user nice system idle [iowait irq softirq steal ...]
    if (parts.length < 5) {
      return null;
    }
    final fields = [for (final p in parts.skip(1)) int.tryParse(p)];
    if (fields.take(4).any((v) => v == null)) {
      return null;
    }
    final user = fields[0]!;
    final nice = fields[1]!;
    final system = fields[2]!;
    final idle = fields[3]!;
    final iowait = fields.length > 4 ? (fields[4] ?? 0) : 0;
    final irq = fields.length > 5 ? (fields[5] ?? 0) : 0;
    final softirq = fields.length > 6 ? (fields[6] ?? 0) : 0;
    final steal = fields.length > 7 ? (fields[7] ?? 0) : 0;
    final active = user + nice + system + irq + softirq + steal;
    final total = active + idle + iowait;
    return (active: active, total: total);
  }

  if (allowedCpus != null && allowedCpus.isNotEmpty) {
    var active = 0;
    var total = 0;
    var matched = 0;
    for (final line in content.split('\n')) {
      if (!line.startsWith('cpu') || line.startsWith('cpu ')) {
        continue;
      }
      final space = line.indexOf(' ');
      if (space <= 3) {
        continue;
      }
      final id = int.tryParse(line.substring(3, space));
      if (id == null || !allowedCpus.contains(id)) {
        continue;
      }
      final parsed = parseLine(line);
      if (parsed != null) {
        active += parsed.active;
        total += parsed.total;
        matched++;
      }
    }
    if (matched > 0) {
      return (active: active, total: total);
    }
  }

  for (final line in content.split('\n')) {
    if (line.startsWith('cpu ')) {
      return parseLine(line);
    }
  }
  return null;
}

/// Parses `usage_usec <n>` from Linux cgroup v2 `/sys/fs/cgroup/cpu.stat`.
int? parseCgroupCpuUsec(String content) {
  final match = RegExp(r'^usage_usec\s+(\d+)', multiLine: true).firstMatch(content);
  return match == null ? null : int.tryParse(match.group(1)!);
}

/// Computes active CPU cores from two `/proc/stat` snapshots.
double? procStatCpuCoresFromDelta({
  required ({int active, int total}) prev,
  required ({int active, int total}) now,
  required int processors,
}) {
  final dActive = now.active - prev.active;
  final dTotal = now.total - prev.total;
  if (dTotal <= 0 || dActive < 0) {
    return null;
  }
  return (dActive / dTotal).clamp(0.0, 1.0) * processors;
}

/// Computes active CPU cores from two macOS `HOST_CPU_LOAD_INFO` tick snapshots,
/// handling unsigned 32-bit counter wraparound.
double? macCpuCoresFromTickDelta({
  required ({int user, int system, int idle, int nice}) prev,
  required ({int user, int system, int idle, int nice}) now,
  required int processors,
}) {
  final dUser = (now.user - prev.user) & 0xFFFFFFFF;
  final dSystem = (now.system - prev.system) & 0xFFFFFFFF;
  final dIdle = (now.idle - prev.idle) & 0xFFFFFFFF;
  final dNice = (now.nice - prev.nice) & 0xFFFFFFFF;
  final dActive = dUser + dSystem + dNice;
  final dTotal = dActive + dIdle;
  if (dTotal <= 0) {
    return null;
  }
  return (dActive / dTotal).clamp(0.0, 1.0) * processors;
}

String? _readFileOrNull(String path, {Encoding encoding = utf8}) {
  try {
    return File(path).readAsStringSync(encoding: encoding);
  } on FileSystemException {
    return null;
  }
}

({int active, int total})? _readProcStatCpu({Set<int>? allowedCpus}) {
  final content = _readFileOrNull('/proc/stat');
  return content == null ? null : parseProcStatCpu(content, allowedCpus: allowedCpus);
}

int? _readCgroupCpuUsec(String path) {
  final content = _readFileOrNull(path);
  return content == null ? null : parseCgroupCpuUsec(content);
}

const _macHostCpuLoadInfo = 3; // HOST_CPU_LOAD_INFO
const _macHostCpuLoadInfoCount = 4; // CPU_STATE_MAX (user, system, idle, nice)

final _macMalloc = DynamicLibrary.process().lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>(
  'malloc',
);
final _macFree = DynamicLibrary.process().lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
  'free',
);
final _machHostSelf = DynamicLibrary.process().lookupFunction<Uint32 Function(), int Function()>('mach_host_self');
final int _macTaskSelf = DynamicLibrary.process().lookup<Uint32>('mach_task_self_').value;
final _machPortDeallocate = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Uint32, Uint32), int Function(int, int)>('mach_port_deallocate');
final _hostStatistics = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Uint32, Int32, Pointer<Uint32>, Pointer<Uint32>),
      int Function(int, int, Pointer<Uint32>, Pointer<Uint32>)
    >('host_statistics');

final _procPidRusage = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Int32, Int32, Pointer<Void>), int Function(int, int, Pointer<Void>)>(
      'proc_pid_rusage',
    );
final _procListChildPids = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Int32, Pointer<Int32>, Int32), int Function(int, Pointer<Int32>, int)>(
      'proc_listchildpids',
    );
final _machTimebaseInfo = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Pointer<Uint32>), int Function(Pointer<Uint32>)>('mach_timebase_info');
final _macSysctlByName = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Pointer<Uint8>, Pointer<Void>, Pointer<IntPtr>, Pointer<Void>, IntPtr),
      int Function(Pointer<Uint8>, Pointer<Void>, Pointer<IntPtr>, Pointer<Void>, int)
    >('sysctlbyname');

/// Multiplier converting Mach absolute time ticks (used by `proc_pid_rusage`)
/// into milliseconds (`numer / (denom * 1e6)`).
final double _macTicksToMs = _readMacTicksToMs();

double _readMacTicksToMs() {
  // Apple Silicon uses a 24 MHz counter, Intel Macs count nanoseconds.
  final fallback = Abi.current() == Abi.macosArm64 ? 1 / 24000 : 1e-6;
  final buf = _macMalloc(8).cast<Uint32>();
  if (buf == nullptr) {
    return fallback;
  }
  try {
    if (_machTimebaseInfo(buf) != 0 || buf[1] == 0) {
      return fallback;
    }
    return buf[0] / (buf[1] * 1e6);
  } finally {
    _macFree(buf.cast());
  }
}

/// Maps macOS `kern.memorystatus_vm_pressure_level` (1=normal, 2=warn, 4=critical)
/// to [MemoryPressure].
MemoryPressure? macMemoryPressureFromLevel(int? level) {
  if (level == null || level <= 0) {
    return null;
  }
  if (level >= 4) {
    return MemoryPressure.critical;
  }
  if (level >= 2) {
    return MemoryPressure.warn;
  }
  return MemoryPressure.normal;
}

int? _macSysctlInt32(String name) {
  final nameBuf = _macMalloc(name.length + 1).cast<Uint8>();
  final valueBuf = _macMalloc(4).cast<Int32>();
  final lenBuf = _macMalloc(sizeOf<IntPtr>()).cast<IntPtr>();
  if (nameBuf == nullptr || valueBuf == nullptr || lenBuf == nullptr) {
    if (nameBuf != nullptr) {
      _macFree(nameBuf.cast());
    }
    if (valueBuf != nullptr) {
      _macFree(valueBuf.cast());
    }
    if (lenBuf != nullptr) {
      _macFree(lenBuf.cast());
    }
    return null;
  }
  try {
    for (var i = 0; i < name.length; i++) {
      nameBuf[i] = name.codeUnitAt(i);
    }
    nameBuf[name.length] = 0;
    lenBuf.value = 4;
    return _macSysctlByName(nameBuf, valueBuf.cast(), lenBuf, nullptr, 0) == 0 ? valueBuf.value : null;
  } finally {
    _macFree(nameBuf.cast());
    _macFree(valueBuf.cast());
    _macFree(lenBuf.cast());
  }
}

/// Current OS memory pressure level, or null on platforms without one.
MemoryPressure? currentMemoryPressure() =>
    Platform.isMacOS ? macMemoryPressureFromLevel(_macSysctlInt32('kern.memorystatus_vm_pressure_level')) : null;

/// Reads own CPU time, reaped-children CPU time, and physical footprint of
/// [processId] via macOS `proc_pid_rusage(..., RUSAGE_INFO_V1)`.
///
/// The footprint is the memory Activity Monitor shows. RSS leaves out
/// compressed pages, so under pressure it shrinks while the process grows.
ProcessTreeEntry? _readMacTreeStat(int processId) {
  // struct rusage_info_v1: 16 byte uuid + 16 uint64_t = 144 bytes.
  const rusageInfoV1 = 1;
  const rusageInfoV1Bytes = 144;
  final info = _macMalloc(rusageInfoV1Bytes);
  if (info == nullptr) {
    return null;
  }
  try {
    if (_procPidRusage(processId, rusageInfoV1, info) != 0) {
      return null;
    }
    final words = info.cast<Uint64>();
    final ownTicks = max(0, words[2]) + max(0, words[3]);
    final childTicks = max(0, words[12]) + max(0, words[13]);
    return (
      ppid: null,
      ownCpuMs: (ownTicks * _macTicksToMs).round(),
      childCpuMs: (childTicks * _macTicksToMs).round(),
      rssBytes: max(0, words[9]),
    );
  } finally {
    _macFree(info);
  }
}

/// Direct child PIDs of [parentPid] on macOS via `proc_listchildpids`.
List<int> _macChildPids(int parentPid) {
  var capacity = 64;
  while (true) {
    final buf = _macMalloc(capacity * 4).cast<Int32>();
    if (buf == nullptr) {
      return const [];
    }
    try {
      final count = _procListChildPids(parentPid, buf, capacity * 4);
      if (count <= 0) {
        return const [];
      }
      if (count >= capacity && capacity < 4096) {
        capacity *= 2;
        continue;
      }
      return [
        for (var i = 0; i < min(count, capacity); i++)
          if (buf[i] > 0) buf[i],
      ];
    } finally {
      _macFree(buf.cast());
    }
  }
}

/// Memory the machine, or the container hottest runs in, can still hand out.
int? unusedMemoryBytes({MemoryPressure? pressure}) {
  final total = availableMemoryBytes();
  if (total == null) {
    return null;
  }
  if (Platform.isMacOS) {
    // Fall back to the strict zero-compression estimate when kernel pressure
    // cannot be read, since counting inactive pages relies on the pressure gate.
    final macPressure = pressure ?? currentMemoryPressure() ?? MemoryPressure.warn;
    // HOST_VM_INFO64, the start of vm_statistics64_data_t.
    return _macStatistics(
      4,
      38,
      (info) => macAvailableMemoryBytes(
        pageSize: _macPageSize,
        free: info[0],
        speculative: info[23],
        inactive: info[2],
        purgeable: info[22],
        fileBacked: info[34],
        pressure: macPressure,
      ),
      statistics: _hostStatistics64,
    );
  }
  if (Platform.isLinux) {
    return linuxMemoryHeadroom(memoryCgroups, _readFileOrNull);
  }
  final used = _systemMemoryBytes();
  return used == null ? null : total - used;
}

/// Estimate reclaimable RAM on macOS without double-counting inactive
/// file-backed pages, gated on the kernel's memory pressure level.
///
/// In Mach `vm_statistics64`, `active + inactive + speculative` equals
/// `external (fileBacked) + internal (anonymous)`, so `inactive` overlaps
/// `fileBacked` (and `purgeable` can overlap `inactive`). Under `normal`
/// pressure, taking the larger of `free - speculative + purgeable + fileBacked`
/// and `free + inactive` avoids double-counting while still counting cold
/// inactive pages and excluding active apps, wired, and compressed pages.
/// Under `warn` and `critical` pressure, returns the strict zero-compression
/// estimate `free - speculative + purgeable + fileBacked` so logs and
/// `resources.json` keep real measurements while budget consumers enforce
/// `MemoryPressure.critical` directly.
int macAvailableMemoryBytes({
  required int pageSize,
  required int free,
  required int purgeable,
  required int fileBacked,
  int speculative = 0,
  int inactive = 0,
  MemoryPressure pressure = MemoryPressure.normal,
}) {
  final freeWithoutSpeculative = max<int>(0, free - speculative);
  final strict = freeWithoutSpeculative + purgeable + fileBacked;
  if (pressure != MemoryPressure.normal) {
    return strict * pageSize;
  }
  final nonActive = max<int>(0, free) + max<int>(0, inactive);
  return max<int>(strict, nonActive) * pageSize;
}

/// A parent with a higher limit can have less room because of siblings.
int? linuxMemoryHeadroom(Iterable<String> directories, String? Function(String) read) {
  var available = linuxAvailableMemoryBytes(read('/proc/meminfo') ?? '');
  for (final dir in directories) {
    final limit = read('$dir/memory.max');
    if (limit == null || limit.trim() == 'max') continue;
    final left = linuxAvailableMemoryBytes(
      '',
      memoryMax: limit,
      memoryCurrent: read('$dir/memory.current'),
      memoryStat: read('$dir/memory.stat'),
    );
    if (left != null && (available == null || left < available)) available = left;
  }
  return available;
}

/// `MemAvailable` of the host, or what is left below the cgroup v2 limit when
/// that is less. The kernel drops inactive file cache before it hits the limit.
int? linuxAvailableMemoryBytes(String meminfo, {String? memoryMax, String? memoryCurrent, String? memoryStat}) {
  final match = RegExp(r'^MemAvailable:\s+(\d+)\s+kB', multiLine: true).firstMatch(meminfo);
  final host = match == null ? null : int.parse(match[1]!) * 1024;
  final limit = int.tryParse((memoryMax ?? '').trim());
  final current = int.tryParse((memoryCurrent ?? '').trim());
  if (limit == null || current == null) {
    return host;
  }
  final cache = RegExp(r'^inactive_file (\d+)', multiLine: true).firstMatch(memoryStat ?? '');
  final left = max(0, limit - current + (cache == null ? 0 : int.parse(cache[1]!)));
  return host == null ? left : min(host, left);
}

final _hostStatistics64 = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Uint32, Int32, Pointer<Uint32>, Pointer<Uint32>),
      int Function(int, int, Pointer<Uint32>, Pointer<Uint32>)
    >('host_statistics64');

int? linuxUsedMemoryBytes(String meminfo) {
  final total = RegExp(r'^MemTotal:\s+(\d+)\s+kB', multiLine: true).firstMatch(meminfo);
  final available = RegExp(r'^MemAvailable:\s+(\d+)\s+kB', multiLine: true).firstMatch(meminfo);
  if (total == null || available == null) {
    return null;
  }
  final used = int.parse(total[1]!) - int.parse(available[1]!);
  return used < 0 ? null : used * 1024;
}

/// Used memory in bytes in the same scope as [availableMemoryBytes] and
/// [linuxMemoryHeadroom]: the container's used memory when a cgroup v2 limit
/// caps this process, or host `MemTotal - MemAvailable` otherwise.
int? linuxSystemMemoryBytes(Iterable<String> directories, String? Function(String) read) {
  final meminfo = read('/proc/meminfo') ?? '';
  final limit = tightestMemoryLimit(directories, read);
  if (limit == null) {
    return linuxUsedMemoryBytes(meminfo);
  }
  final total = usableMemoryBytes(meminfo: meminfo, memoryMax: '$limit');
  final headroom = linuxMemoryHeadroom(directories, read);
  if (total == null || headroom == null) {
    return null;
  }
  return max(0, total - headroom);
}

final _macPageSize = DynamicLibrary.process().lookupFunction<Int32 Function(), int Function()>('getpagesize')();

int? _systemMemoryBytes() {
  if (Platform.isWindows) {
    return windowsPhysicalMemory(used: true);
  }
  if (Platform.isLinux) {
    return linuxSystemMemoryBytes(memoryCgroups, _readFileOrNull);
  }
  if (Platform.isMacOS) {
    final total = availableMemoryBytes();
    if (total == null) {
      return null;
    }
    // HOST_VM_INFO, vm_statistics_data_t starts with free_count.
    return _macStatistics(2, 15, (info) => total - info[0] * _macPageSize);
  }
  return null;
}

({int user, int system, int idle, int nice})? _readMacHostCpuTicks() {
  return _macStatistics(
    _macHostCpuLoadInfo,
    _macHostCpuLoadInfoCount,
    (info) => (user: info[0], system: info[1], idle: info[2], nice: info[3]),
  );
}

T? _macStatistics<T>(
  int flavor,
  int words,
  T Function(Pointer<Uint32>) read, {
  int Function(int, int, Pointer<Uint32>, Pointer<Uint32>)? statistics,
}) {
  final info = _macMalloc(words * 4).cast<Uint32>();
  final count = _macMalloc(4).cast<Uint32>();
  if (info == nullptr || count == nullptr) {
    if (info != nullptr) {
      _macFree(info.cast());
    }
    if (count != nullptr) {
      _macFree(count.cast());
    }
    return null;
  }
  final host = _machHostSelf();
  try {
    count.value = words;
    final kr = (statistics ?? _hostStatistics)(host, flavor, info, count);
    if (kr != 0 || count.value < words) {
      return null;
    }
    return read(info);
  } on Object {
    return null;
  } finally {
    if (host != 0) {
      _machPortDeallocate(_macTaskSelf, host);
    }
    _macFree(info.cast());
    _macFree(count.cast());
  }
}

/// Parses Linux `/proc/<pid>/stat` into a [ProcessTreeEntry] with 10ms tick
/// precision (`utime + stime`, `cutime + cstime`, `ppid`, and `rss`).
ProcessTreeEntry? parseProcPidTreeStat(String content, {int clockTicksPerSecond = 100, int pageSizeBytes = 4096}) {
  final closeParen = content.lastIndexOf(')');
  if (closeParen < 0 || closeParen + 2 >= content.length) {
    return null;
  }
  // Fields after ') ' start at field 3 (state = index 0):
  // field 4 = ppid (index 1),
  // field 14 = utime (index 11), field 15 = stime (index 12),
  // field 16 = cutime (index 13), field 17 = cstime (index 14),
  // field 24 = rss pages (index 21).
  final fields = content.substring(closeParen + 2).trim().split(RegExp(r'\s+'));
  if (fields.length <= 21) {
    return null;
  }
  final ppid = int.tryParse(fields[1]);
  final utime = int.tryParse(fields[11]);
  final stime = int.tryParse(fields[12]);
  final cutime = int.tryParse(fields[13]);
  final cstime = int.tryParse(fields[14]);
  final rssPages = int.tryParse(fields[21]);
  if (ppid == null ||
      utime == null ||
      stime == null ||
      cutime == null ||
      cstime == null ||
      rssPages == null ||
      clockTicksPerSecond <= 0) {
    return null;
  }
  return (
    ppid: ppid,
    ownCpuMs: ((utime + stime) * 1000) ~/ clockTicksPerSecond,
    childCpuMs: ((cutime + cstime) * 1000) ~/ clockTicksPerSecond,
    rssBytes: max(0, rssPages) * pageSizeBytes,
  );
}

/// Samples each of [pids] with [read].
///
/// For PIDs in [includeDescendantsOf], sums CPU time and memory across the
/// process and its live descendants, stopping at any other requested PID.
/// Reads parents before their children: a child reaped in between is missing
/// from this sample, but never counted twice.
List<ProcessStat> sampleProcessTrees(
  List<int> pids, {
  required Set<int> includeDescendantsOf,
  required ProcessTreeEntry? Function(int pid) read,
  required Iterable<int> Function(int pid) childrenOf,
}) {
  final roots = pids.toSet();
  final stats = <ProcessStat>[];
  for (final rootPid in pids) {
    final root = read(rootPid);
    if (root == null) {
      continue;
    }
    if (!includeDescendantsOf.contains(rootPid)) {
      stats.add((
        pid: rootPid,
        ownRssBytes: root.rssBytes,
        rssBytes: root.rssBytes,
        pcpu: 0.0,
        cpuTimeMs: root.ownCpuMs,
      ));
      continue;
    }
    var cpuTimeMs = root.ownCpuMs + root.childCpuMs;
    var rssBytes = root.rssBytes;
    final visited = <int>{rootPid};
    final queue = <int>[rootPid];
    for (var i = 0; i < queue.length; i++) {
      for (final childPid in childrenOf(queue[i])) {
        if (roots.contains(childPid) || !visited.add(childPid)) {
          continue;
        }
        final child = read(childPid);
        // Another parent means the PID was reused since the children were listed.
        if (child == null || (child.ppid ?? queue[i]) != queue[i]) {
          continue;
        }
        cpuTimeMs += child.ownCpuMs + child.childCpuMs;
        rssBytes += child.rssBytes;
        queue.add(childPid);
      }
    }
    stats.add((pid: rootPid, ownRssBytes: root.rssBytes, rssBytes: rssBytes, pcpu: 0.0, cpuTimeMs: cpuTimeMs));
  }
  return stats;
}

Map<int, List<int>> _childrenByParent(Map<int, int> parentByPid) {
  final children = <int, List<int>>{};
  for (final MapEntry(key: pid, value: parentPid) in parentByPid.entries) {
    (children[parentPid] ??= []).add(pid);
  }
  return children;
}

/// Samples process trees on Windows, which does not add the CPU time of exited
/// children to their parent. Keeps a running total per root instead.
class WindowsProcessTrees {
  final Map<int, int> _descendantCpuMs = {};
  final Map<int, Map<int, ({int createdTicks, int cpuTimeMs})>> _counted = {};

  /// Like [sampleProcessTrees], with [parentByPid] listing every live process.
  List<ProcessStat> sample(
    List<int> pids, {
    required Set<int> includeDescendantsOf,
    required Map<int, int> parentByPid,
    required WindowsProcessStat? Function(int pid) read,
  }) {
    _descendantCpuMs.removeWhere((rootPid, _) => !includeDescendantsOf.contains(rootPid));
    _counted.removeWhere((rootPid, _) => !includeDescendantsOf.contains(rootPid));
    final childrenByParent = _childrenByParent(parentByPid);
    final roots = pids.toSet();
    final stats = <ProcessStat>[];
    for (final rootPid in pids) {
      final root = read(rootPid);
      if (root == null) {
        continue;
      }
      if (!includeDescendantsOf.contains(rootPid)) {
        stats.add((
          pid: rootPid,
          ownRssBytes: root.rssBytes,
          rssBytes: root.rssBytes,
          pcpu: 0.0,
          cpuTimeMs: root.cpuTimeMs,
        ));
        continue;
      }
      var descendantCpuMs = _descendantCpuMs[rootPid] ?? 0;
      var rssBytes = root.rssBytes;
      // Forget only processes that are gone. One that can't be read right now
      // must not count from zero again once it can.
      final counted = (_counted[rootPid] ??= {})..removeWhere((pid, _) => !parentByPid.containsKey(pid));
      final visited = <int>{rootPid};
      final queue = <({int pid, int createdTicks})>[(pid: rootPid, createdTicks: root.createdTicks)];
      for (var i = 0; i < queue.length; i++) {
        final parent = queue[i];
        for (final childPid in childrenByParent[parent.pid] ?? const <int>[]) {
          if (roots.contains(childPid) || !visited.add(childPid)) {
            continue;
          }
          final child = read(childPid);
          // Windows keeps the parent PID after the parent exits. A child older
          // than its parent belonged to an earlier process with that PID.
          if (child == null || child.createdTicks < parent.createdTicks) {
            continue;
          }
          final last = counted[childPid];
          final lastCpuMs = last != null && last.createdTicks == child.createdTicks ? last.cpuTimeMs : 0;
          descendantCpuMs += max(0, child.cpuTimeMs - lastCpuMs);
          counted[childPid] = (createdTicks: child.createdTicks, cpuTimeMs: child.cpuTimeMs);
          rssBytes += child.rssBytes;
          queue.add((pid: childPid, createdTicks: child.createdTicks));
        }
      }
      _descendantCpuMs[rootPid] = descendantCpuMs;
      stats.add((
        pid: rootPid,
        ownRssBytes: root.rssBytes,
        rssBytes: rssBytes,
        pcpu: 0.0,
        cpuTimeMs: root.cpuTimeMs + descendantCpuMs,
      ));
    }
    return stats;
  }
}

/// Memory of [processId] alone, without its subprocesses, or null when it
/// can't be read.
int? processMemoryBytes(int processId) {
  if (Platform.isMacOS) {
    return _readMacTreeStat(processId)?.rssBytes;
  }
  if (Platform.isWindows) {
    return windowsProcessStat(processId)?.rssBytes;
  }
  _initLinuxSysconf();
  return _readLinuxTreeStat(processId)?.rssBytes;
}

int? _linuxClockTicks;
int? _linuxPageSize;
final _linuxHasTaskChildren = File('/proc/$pid/task/$pid/children').existsSync();

void _initLinuxSysconf() {
  if (_linuxClockTicks != null && _linuxPageSize != null) {
    return;
  }
  int query(String name, int fallback) {
    try {
      final result = Process.runSync('getconf', [name]);
      if (result.exitCode == 0) {
        final parsed = int.tryParse((result.stdout as String).trim());
        if (parsed != null && parsed > 0) {
          return parsed;
        }
      }
    } on ProcessException {
      // Fall back to Linux defaults.
    }
    return fallback;
  }

  _linuxClockTicks ??= query('CLK_TCK', 100);
  _linuxPageSize ??= query('PAGESIZE', 4096);
}

ProcessTreeEntry? _readLinuxTreeStat(int processId, {String procRoot = '/proc'}) {
  // Process names can contain arbitrary bytes.
  final raw = _readFileOrNull('$procRoot/$processId/stat', encoding: latin1);
  if (raw == null) {
    return null;
  }
  return parseProcPidTreeStat(raw, clockTicksPerSecond: _linuxClockTicks!, pageSizeBytes: _linuxPageSize!);
}

List<int> _linuxTaskChildren(int processId, String procRoot) {
  try {
    return Directory('$procRoot/$processId/task')
        .listSync(followLinks: false)
        .map((entry) => _readFileOrNull('${entry.path}/children'))
        .nonNulls
        .expand((raw) => raw.split(RegExp(r'\s+')))
        .map(int.tryParse)
        .nonNulls
        .where((child) => child > 0)
        .toList();
  } on FileSystemException {
    // Process exited mid-walk.
    return const [];
  }
}

/// Parent PID of every process, for kernels without CONFIG_PROC_CHILDREN.
Map<int, int> _scanLinuxParents(String procRoot) {
  final parentByPid = <int, int>{};
  try {
    for (final entry in Directory(procRoot).listSync(followLinks: false)) {
      final processId = int.tryParse(entry.path.substring(procRoot.length + 1));
      final parentPid = processId == null ? null : _readLinuxTreeStat(processId, procRoot: procRoot)?.ppid;
      if (processId != null && parentPid != null) {
        parentByPid[processId] = parentPid;
      }
    }
  } on FileSystemException {
    // Without the list only the workers themselves are counted.
  }
  return parentByPid;
}

/// Samples Linux workers using the task children files or a full procfs scan.
List<ProcessStat> sampleLinuxProcessTrees(
  List<int> pids, {
  required Set<int> includeDescendantsOf,
  required bool hasTaskChildren,
  String procRoot = '/proc',
}) {
  _initLinuxSysconf();
  Iterable<int> Function(int pid) childrenOf = (pid) => _linuxTaskChildren(pid, procRoot);
  if (includeDescendantsOf.isNotEmpty && !hasTaskChildren) {
    final scanned = _childrenByParent(_scanLinuxParents(procRoot));
    childrenOf = (pid) => scanned[pid] ?? const [];
  }
  return sampleProcessTrees(
    pids,
    includeDescendantsOf: includeDescendantsOf,
    read: (pid) => _readLinuxTreeStat(pid, procRoot: procRoot),
    childrenOf: childrenOf,
  );
}

Future<List<ProcessStat>> _readProcessStats(
  List<int> pids,
  Set<int> includeDescendantsOf,
  WindowsProcessTrees windowsTrees,
) async {
  if (Platform.isWindows) {
    final parentByPid = includeDescendantsOf.isEmpty ? const <int, int>{} : windowsProcessParents();
    if (parentByPid == null) {
      // Skip this sample: one without subprocesses would look like they exited.
      return const [];
    }
    return windowsTrees.sample(
      pids,
      includeDescendantsOf: includeDescendantsOf,
      parentByPid: parentByPid,
      read: windowsProcessStat,
    );
  }
  if (Platform.isMacOS) {
    return sampleProcessTrees(
      pids,
      includeDescendantsOf: includeDescendantsOf,
      read: _readMacTreeStat,
      childrenOf: _macChildPids,
    );
  }
  if (Platform.isLinux) {
    final stats = sampleLinuxProcessTrees(
      pids,
      includeDescendantsOf: includeDescendantsOf,
      hasTaskChildren: _linuxHasTaskChildren,
    );
    if (stats.isNotEmpty) {
      return stats;
    }
  }
  try {
    final result = await Process.run('ps', ['-o', 'pid=,rss=,pcpu=,time=', '-p', pids.join(',')]);
    if (result.exitCode != 0 && (result.stdout as String).trim().isEmpty) {
      return const [];
    }
    return parsePsOutput(result.stdout as String);
  } on ProcessException {
    return const [];
  }
}

/// Parses `ps -o pid=,rss=,pcpu=,time=` output lines.
List<ProcessStat> parsePsOutput(String output) {
  final stats = <ProcessStat>[];
  for (final rawLine in output.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      continue;
    }
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length < 4) {
      continue;
    }
    final processId = int.tryParse(parts[0]);
    final rssKb = int.tryParse(parts[1]);
    final pcpu = double.tryParse(parts[2].replaceAll(',', '.'));
    final cpuTimeMs = parsePsTimeMs(parts[3]);
    if (processId == null || rssKb == null || pcpu == null || cpuTimeMs == null) {
      continue;
    }
    stats.add((pid: processId, ownRssBytes: rssKb * 1024, rssBytes: rssKb * 1024, pcpu: pcpu, cpuTimeMs: cpuTimeMs));
  }
  return stats;
}

/// Parses `ps` cumulative CPU time (`MM:SS.cc`, `HH:MM:SS`, `D-HH:MM:SS`)
/// into milliseconds.
int? parsePsTimeMs(String raw) {
  final normalized = raw.trim().replaceAll(',', '.');
  if (normalized.isEmpty) {
    return null;
  }
  var days = 0;
  var rest = normalized;
  final dash = rest.indexOf('-');
  if (dash >= 0) {
    final parsedDays = int.tryParse(rest.substring(0, dash));
    if (parsedDays == null) {
      return null;
    }
    days = parsedDays;
    rest = rest.substring(dash + 1);
  }
  final parts = rest.split(':');
  final double? seconds;
  final int? minutes;
  final int? hours;
  if (parts.length == 2) {
    hours = 0;
    minutes = int.tryParse(parts[0]);
    seconds = double.tryParse(parts[1]);
  } else if (parts.length == 3) {
    hours = int.tryParse(parts[0]);
    minutes = int.tryParse(parts[1]);
    seconds = double.tryParse(parts[2]);
  } else {
    return null;
  }
  if (hours == null || minutes == null || seconds == null) {
    return null;
  }
  return (((days * 24 + hours) * 60 + minutes) * 60 * 1000 + (seconds * 1000)).round();
}

double _round2(double value) => (value * 100).roundToDouble() / 100;
