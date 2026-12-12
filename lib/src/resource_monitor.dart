import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:hottest/src/processors.dart';

/// One point-in-time CPU and RAM sample across the coordinator and all live
/// worker processes.
class ResourceSample {
  const ResourceSample({
    required this.tMs,
    required this.cpuCores,
    required this.rssBytes,
    required this.coordinatorCpuCores,
    required this.coordinatorRssBytes,
    required this.workers,
    this.freeMemoryPercent,
  });

  /// Milliseconds since the test run started.
  final int tMs;

  /// Sum of active CPU cores across all live workers during this interval.
  final double cpuCores;

  /// Sum of resident memory (RSS) in bytes across all live workers.
  final int rssBytes;

  /// Active CPU cores used by the hottest coordinator process.
  final double coordinatorCpuCores;

  /// Resident memory (RSS) in bytes of the hottest coordinator process.
  final int coordinatorRssBytes;

  /// Per-worker CPU cores and RSS bytes, keyed by worker id.
  final Map<int, ({double cpuCores, int rssBytes})> workers;

  /// The share of the system's memory still free, see [freeMemoryPercent].
  final int? freeMemoryPercent;

  Map<String, Object?> toJson() => {
    'tMs': tMs,
    'cpuCores': _round2(cpuCores),
    'rssBytes': rssBytes,
    'coordinatorCpuCores': _round2(coordinatorCpuCores),
    'coordinatorRssBytes': coordinatorRssBytes,
    if (freeMemoryPercent != null) 'freeMemoryPercent': freeMemoryPercent,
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
    required this.startMs,
    required this.endMs,
    required this.ms,
    required this.cpuMs,
    required this.outcome,
  });

  final String name;
  final String file;
  final int worker;
  final int startMs;
  final int endMs;
  final int ms;
  final int? cpuMs;
  final String outcome;

  Map<String, Object?> toJson() => {
    'name': name,
    'file': file,
    'worker': worker,
    'startMs': startMs,
    'endMs': endMs,
    'ms': ms,
    if (cpuMs != null) 'cpuMs': cpuMs,
    'outcome': outcome,
  };
}

/// Raw OS sample of one process from `ps`.
typedef ProcessStat = ({int pid, int rssBytes, double pcpu, int cpuTimeMs});

/// Periodically samples CPU core usage and RSS memory of the coordinator and
/// all live worker processes with negligible overhead.
class ResourceMonitor {
  ResourceMonitor({required this.clock, required this.liveWorkers, this.interval = const Duration(milliseconds: 250)});

  final Stopwatch clock;
  final Iterable<({int workerId, int pid})> Function() liveWorkers;
  final Duration interval;

  final List<ResourceSample> samples = [];
  final Map<int, ({int tMs, int cpuTimeMs})> _prev = {};

  Timer? _timer;
  Future<void>? _inFlight;
  bool _stopped = false;

  void start() {
    if (Platform.isWindows || _timer != null) {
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
    final pids = [pid, ...workersByPid.keys];
    final tMs = clock.elapsedMilliseconds;
    final (stats, free) = await (_readProcessStats(pids), freeMemoryPercent()).wait;
    if (stats.isEmpty) {
      return;
    }
    var totalCpu = 0.0;
    var totalRss = 0;
    var coordinatorCpu = 0.0;
    var coordinatorRss = 0;
    final perWorker = <int, ({double cpuCores, int rssBytes})>{};
    for (final stat in stats) {
      final previous = _prev[stat.pid];
      final double cpuCores;
      if (previous != null && tMs > previous.tMs && stat.cpuTimeMs >= previous.cpuTimeMs) {
        cpuCores = (stat.cpuTimeMs - previous.cpuTimeMs) / (tMs - previous.tMs);
      } else {
        cpuCores = max(0.0, stat.pcpu / 100.0);
      }
      _prev[stat.pid] = (tMs: tMs, cpuTimeMs: stat.cpuTimeMs);

      if (stat.pid == pid) {
        coordinatorCpu = cpuCores;
        coordinatorRss = stat.rssBytes;
        continue;
      }
      final workerId = workersByPid[stat.pid];
      if (workerId == null) {
        continue;
      }
      totalCpu += cpuCores;
      totalRss += stat.rssBytes;
      perWorker[workerId] = (cpuCores: cpuCores, rssBytes: stat.rssBytes);
    }
    samples.add(
      ResourceSample(
        tMs: tMs,
        cpuCores: totalCpu,
        rssBytes: totalRss,
        coordinatorCpuCores: coordinatorCpu,
        coordinatorRssBytes: coordinatorRss,
        workers: perWorker,
        freeMemoryPercent: free,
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

  Map<String, Object?> toJson({
    required int processors,
    required int workers,
    required int totalMs,
    required int testsMs,
    required List<TestTimelineEntry> tests,
  }) => {
    'meta': {
      'processors': processors,
      'workers': workers,
      'totalMs': totalMs,
      'testsMs': testsMs,
      'avgCpuCores': _round2(avgCpuCores),
      'peakCpuCores': _round2(peakCpuCores),
      'avgRssBytes': avgRssBytes,
      'peakRssBytes': peakRssBytes,
    },
    'samples': [for (final sample in samples) sample.toJson()],
    'tests': [for (final entry in tests) entry.toJson()],
  };
}

Future<List<ProcessStat>> _readProcessStats(List<int> pids) async {
  if (pids.isEmpty) {
    return const [];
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
    stats.add((pid: processId, rssBytes: rssKb * 1024, pcpu: pcpu, cpuTimeMs: cpuTimeMs));
  }
  return stats;
}

/// Parses a `ps` `time=` value (`MM:SS.cc`, `HH:MM:SS`, or `D-HH:MM:SS`) into
/// milliseconds.
int? parsePsTimeMs(String raw) {
  var text = raw.trim();
  if (text.isEmpty) {
    return null;
  }
  var days = 0;
  final dash = text.indexOf('-');
  if (dash >= 0) {
    final parsedDays = int.tryParse(text.substring(0, dash));
    if (parsedDays == null) {
      return null;
    }
    days = parsedDays;
    text = text.substring(dash + 1);
  }
  final parts = text.split(':');
  if (parts.length < 2 || parts.length > 3) {
    return null;
  }
  final double? seconds = double.tryParse(parts.last.replaceAll(',', '.'));
  if (seconds == null) {
    return null;
  }
  final int hours;
  final int minutes;
  if (parts.length == 3) {
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null) {
      return null;
    }
    hours = h;
    minutes = m;
  } else {
    final m = int.tryParse(parts[0]);
    if (m == null) {
      return null;
    }
    hours = 0;
    minutes = m;
  }
  final totalSeconds = ((days * 24 + hours) * 60 + minutes) * 60 + seconds;
  return (totalSeconds * 1000).round();
}

double _round2(double value) => (value * 100).round() / 100;
