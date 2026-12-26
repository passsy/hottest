import 'dart:io';

/// Kills the processes [roots] and everything they started, like the
/// programs a test waits for. Those would run on without them, and take CPU
/// and network from the next tests.
///
/// A process that was started detached is not found, it is meant to stay.
Future<void> killTrees(Iterable<int> roots) async {
  if (Platform.isWindows) {
    for (final pid in roots) {
      try {
        await Process.run('taskkill', ['/PID', '$pid', '/T', '/F']);
      } on ProcessException {
        Process.killPid(pid);
      }
    }
    return;
  }
  final stopped = <int>{};
  var found = roots.toSet();
  try {
    // Stopped first, a process could start another one after the look.
    while (found.isNotEmpty) {
      for (final pid in found) {
        Process.killPid(pid, ProcessSignal.sigstop);
      }
      stopped.addAll(found);
      found = {
        for (final MapEntry(key: pid, value: parent) in (await _parents()).entries)
          if (stopped.contains(parent) && !stopped.contains(pid)) pid,
      };
    }
  } on ProcessException {
    // Without ps, only those known by now.
  } finally {
    for (final pid in stopped) {
      Process.killPid(pid, ProcessSignal.sigkill);
    }
  }
}

/// The parent of each process.
Future<Map<int, int>> _parents() async {
  if (Platform.isLinux) {
    // Slim containers have no ps.
    final parents = <int, int>{};
    for (final entry in Directory('/proc').listSync(followLinks: false)) {
      final pid = int.tryParse(entry.path.substring('/proc/'.length));
      if (pid == null) {
        continue;
      }
      try {
        final stat = File('/proc/$pid/stat').readAsStringSync();
        // The name before it, in parentheses, can have spaces.
        parents[pid] = int.parse(stat.substring(stat.lastIndexOf(')') + 2).split(' ')[1]);
      } on FileSystemException {
        // Just exited.
      }
    }
    return parents;
  }
  final result = await Process.run('ps', ['-axo', 'pid=,ppid=']);
  return {
    for (final line in (result.stdout as String).trim().split('\n'))
      if (line.trim().split(RegExp(r'\s+')) case [final pid, final parent]) int.parse(pid): int.parse(parent),
  };
}
