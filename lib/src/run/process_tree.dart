import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Kills [roots], which this process started, and everything they started,
/// like the programs a test waits for. Those would run on without them, and
/// take CPU and network from the next tests.
///
/// Finds what still descends from the roots. A process whose parent exited is
/// missed. One that was started detached is left alone with all it started,
/// except on Windows, which does not tell it apart.
///
/// When this process is killed in the middle of it, on Linux and macOS the
/// others can stay stopped.
Future<void> killTrees(Iterable<Process> roots) async {
  if (roots.isEmpty) {
    return;
  }
  if (Platform.isWindows) {
    await Future.wait(roots.map(_killWindowsTree));
    return;
  }
  // Stopped first, a process could start another one after the look, or exit
  // and leave those it started without a parent.
  //
  // What can't be stopped has exited, or belongs to another user. Another
  // process can have its pid by now, so it is not looked at any further.
  final stoppedRoots = {
    for (final root in roots)
      if (root.kill(ProcessSignal.sigstop)) root.pid,
  };
  if (stoppedRoots.isEmpty) {
    return;
  }
  final stopped = <int>{};
  final seen = <int>{};
  try {
    var processes = await _processes();
    while (true) {
      final found = descendantsOf({...stoppedRoots, ...stopped}, processes).difference(seen);
      if (found.isEmpty) {
        break;
      }
      seen.addAll(found);
      final justStopped = found.where((pid) => Process.killPid(pid, ProcessSignal.sigstop)).toList();
      stopped.addAll(justStopped);
      final before = processes;
      processes = await _processes();
      for (final pid in justStopped) {
        // It exited right after the look, another process got its pid.
        if (processes[pid]?.started != before[pid]?.started) {
          Process.killPid(pid, ProcessSignal.sigcont);
          stopped.remove(pid);
        }
      }
    }
  } on Exception {
    // Without ps or /proc, only those known by now.
  } finally {
    for (final root in roots) {
      root.kill(ProcessSignal.sigkill);
    }
    for (final pid in stopped) {
      Process.killPid(pid, ProcessSignal.sigkill);
    }
  }
}

Future<void> _killWindowsTree(Process root) async {
  try {
    await _outputOf('taskkill', ['/PID', '${root.pid}', '/T', '/F']);
  } on Exception {
    // At least the root is killed below.
  } finally {
    root.kill();
  }
}

/// Whether [exitCode] is the one of a process that Ctrl+C ended. In a
/// terminal, it interrupts hottest and all it started, in any order.
bool wasInterrupted(int exitCode) {
  if (Platform.isWindows) {
    // STATUS_CONTROL_C_EXIT, signed or not.
    return exitCode & 0xFFFFFFFF == 0xC000013A;
  }
  return exitCode == -ProcessSignal.sigint.signalNumber;
}

/// A detached process leads its own session. When it started, in the format of
/// the platform, tells it apart from a later process with the same pid.
typedef ProcessInfo = ({int parent, bool isDetached, String started});

/// The pids of all that [roots] started, also further down, without the
/// detached ones and what those started.
Set<int> descendantsOf(Set<int> roots, Map<int, ProcessInfo> processes) {
  final children = <int, List<int>>{};
  for (final MapEntry(key: pid, value: info) in processes.entries) {
    if (!info.isDetached) {
      (children[info.parent] ??= []).add(pid);
    }
  }
  final descendants = <int>{};
  final open = roots.toList();
  while (open.isNotEmpty) {
    for (final child in children[open.removeLast()] ?? const <int>[]) {
      if (!roots.contains(child) && descendants.add(child)) {
        open.add(child);
      }
    }
  }
  return descendants;
}

Future<Map<int, ProcessInfo>> _processes() async {
  if (!Platform.isLinux) {
    return parsePs(await _outputOf('ps', ['-axo', 'pid=,ppid=,stat=,lstart=']));
  }
  // Slim containers have no ps.
  final processes = <int, ProcessInfo>{};
  for (final entry in Directory('/proc').listSync(followLinks: false)) {
    final pid = int.tryParse(entry.path.substring('/proc/'.length));
    if (pid == null) {
      continue;
    }
    try {
      final info = parseProcStat(pid, File('/proc/$pid/stat').readAsStringSync(encoding: latin1));
      if (info != null) {
        processes[pid] = info;
      }
    } on FileSystemException {
      // Just exited.
    }
  }
  return processes;
}

/// Reads the lines of `ps -o pid=,ppid=,stat=,lstart=`.
Map<int, ProcessInfo> parsePs(String output) {
  final processes = <int, ProcessInfo>{};
  for (final line in output.split('\n')) {
    if (line.trim().split(RegExp(r'\s+')) case [final pidText, final parentText, final state, ...final started]) {
      final pid = int.tryParse(pidText);
      final parent = int.tryParse(parentText);
      if (pid != null && parent != null) {
        processes[pid] = (parent: parent, isDetached: state.contains('s'), started: started.join(' '));
      }
    }
  }
  return processes;
}

/// Reads /proc/[pid]/stat, null when it is cut off.
ProcessInfo? parseProcStat(int pid, String stat) {
  // The name in parentheses can have spaces, parentheses and any bytes. The
  // state, the parent, the process group and the session follow, and later the
  // start time.
  final fields = stat.substring(stat.lastIndexOf(')') + 1).trim().split(' ');
  if (fields.length < 20) {
    return null;
  }
  final parent = int.tryParse(fields[1]);
  return parent == null ? null : (parent: parent, isDetached: int.tryParse(fields[3]) == pid, started: fields[19]);
}

/// What [executable] prints. Throws when it fails or takes too long.
Future<String> _outputOf(String executable, List<String> arguments) async {
  final process = await Process.start(executable, arguments);
  final errors = process.stderr.listen(null);
  final output = StringBuffer();
  final reading = process.stdout.transform(const Utf8Decoder(allowMalformed: true)).listen(output.write);
  try {
    // Something else can keep its stdout open after it exited.
    final [_, exitCode as int] = await Future.wait([
      reading.asFuture<void>(),
      process.exitCode,
    ]).timeout(const Duration(seconds: 5));
    if (exitCode != 0) {
      throw ProcessException(executable, arguments, 'failed', exitCode);
    }
    return '$output';
  } on TimeoutException {
    process.kill(ProcessSignal.sigkill);
    rethrow;
  } finally {
    reading.cancel().ignore();
    errors.cancel().ignore();
  }
}
