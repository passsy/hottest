import 'dart:convert';
import 'dart:io';

/// Kills the processes [roots] and everything they started, like the
/// programs a test waits for. Those would run on without them, and take CPU
/// and network from the next tests.
///
/// Finds what still descends from the roots. A process whose parent exited
/// is missed, like one that was started detached on Linux and macOS.
Future<void> killTrees(Iterable<int> roots) async {
  if (Platform.isWindows) {
    for (final pid in roots) {
      var killed = false;
      try {
        killed = (await Process.run('taskkill', ['/PID', '$pid', '/T', '/F'])).exitCode == 0;
      } on ProcessException {
        // Killed below.
      }
      if (!killed) {
        Process.killPid(pid);
      }
    }
    return;
  }
  final seen = <int>{};
  final killed = roots.toSet();
  var found = roots.toSet();
  try {
    // Stopped first, a process could start another one after the look.
    while (found.isNotEmpty) {
      for (final pid in found) {
        // One that can't be stopped has exited, or belongs to another user.
        if (Process.killPid(pid, ProcessSignal.sigstop)) {
          killed.add(pid);
        }
      }
      seen.addAll(found);
      found = {
        for (final MapEntry(key: pid, value: parent) in (await _parents()).entries)
          if (seen.contains(parent) && !seen.contains(pid)) pid,
      };
    }
  } on IOException {
    // Without ps or /proc, only those known by now.
  } finally {
    for (final pid in killed) {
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
        final stat = File('/proc/$pid/stat').readAsStringSync(encoding: latin1);
        // The name before it, in parentheses, can have spaces and any bytes.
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
