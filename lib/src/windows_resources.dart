import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

@Native<Pointer<Void> Function(Uint32, Int32, Uint32)>(symbol: 'OpenProcess')
external Pointer<Void> _openProcess(int access, int inherit, int pid);

@Native<Int32 Function(Pointer<Void>)>(symbol: 'CloseHandle')
external int _closeHandle(Pointer<Void> handle);

@Native<Uint32 Function(Pointer<Void>, Uint32)>(symbol: 'WaitForSingleObject')
external int _waitForSingleObject(Pointer<Void> handle, int milliseconds);

@Native<Int32 Function(Pointer<Void>, Uint32)>(symbol: 'SetPriorityClass', isLeaf: true)
external int _setPriorityClass(Pointer<Void> handle, int priorityClass);

@Native<Int32 Function(Pointer<Void>, Pointer<Uint32>)>(symbol: 'GetExitCodeProcess', isLeaf: true)
external int _getExitCodeProcess(Pointer<Void> handle, Pointer<Uint32> exitCode);

typedef _FileTime = Pointer<Uint64>;

@Native<Int32 Function(_FileTime, _FileTime, _FileTime)>(symbol: 'GetSystemTimes', isLeaf: true)
external int _getSystemTimes(_FileTime idle, _FileTime kernel, _FileTime user);

@Native<Int32 Function(Pointer<Void>, _FileTime, _FileTime, _FileTime, _FileTime)>(
  symbol: 'GetProcessTimes',
  isLeaf: true,
)
external int _getProcessTimes(
  Pointer<Void> handle,
  _FileTime created,
  _FileTime exited,
  _FileTime kernel,
  _FileTime user,
);

@Native<Int32 Function(Pointer<Void>, Pointer<_ProcessMemoryCounters>, Uint32)>(
  symbol: 'K32GetProcessMemoryInfo',
  isLeaf: true,
)
external int _getProcessMemoryInfo(Pointer<Void> handle, Pointer<_ProcessMemoryCounters> counters, int size);

@Native<Pointer<Void> Function(Uint32, Uint32)>(symbol: 'CreateToolhelp32Snapshot', isLeaf: true)
external Pointer<Void> _createToolhelp32Snapshot(int flags, int processId);

@Native<Int32 Function(Pointer<Void>, Pointer<_ProcessEntry32W>)>(symbol: 'Process32FirstW', isLeaf: true)
external int _process32FirstW(Pointer<Void> snapshot, Pointer<_ProcessEntry32W> entry);

@Native<Int32 Function(Pointer<Void>, Pointer<_ProcessEntry32W>)>(symbol: 'Process32NextW', isLeaf: true)
external int _process32NextW(Pointer<Void> snapshot, Pointer<_ProcessEntry32W> entry);

@Native<Int32 Function(Pointer<_MemoryStatusEx>)>(symbol: 'GlobalMemoryStatusEx', isLeaf: true)
external int _globalMemoryStatus(Pointer<_MemoryStatusEx> status);

final class _ProcessEntry32W extends Struct {
  @Uint32()
  external int dwSize;
  @Uint32()
  external int cntUsage;
  @Uint32()
  external int th32ProcessID;
  @UintPtr()
  external int th32DefaultHeapID;
  @Uint32()
  external int th32ModuleID;
  @Uint32()
  external int cntThreads;
  @Uint32()
  external int th32ParentProcessID;
  @Int32()
  external int pcPriClassBase;
  @Uint32()
  external int dwFlags;
  @Array(260)
  external Array<Uint16> szExeFile;
}

final class _ProcessMemoryCounters extends Struct {
  @Uint32()
  external int size;
  @Uint32()
  external int pageFaultCount;
  @UintPtr()
  external int peakWorkingSetSize;
  @UintPtr()
  external int workingSetSize;
  @Array(4)
  external Array<UintPtr> quotaCounters;
  @UintPtr()
  external int pagefileUsage;
  @UintPtr()
  external int peakPagefileUsage;
}

final class _MemoryStatusEx extends Struct {
  @Uint32()
  external int length;
  @Uint32()
  external int memoryLoad;
  @Uint64()
  external int totalPhys;
  @Uint64()
  external int availPhys;
  @Array(5)
  external Array<Uint64> remainingCounters;
}

int? windowsPhysicalMemory({bool used = false}) {
  final status = Struct.create<_MemoryStatusEx>()..length = sizeOf<_MemoryStatusEx>();
  if (_globalMemoryStatus(status.address) == 0) {
    return null;
  }
  return used ? status.totalPhys - status.availPhys : status.totalPhys;
}

({int active, int total})? windowsSystemTimes() {
  final idle = Uint64List(1);
  final kernel = Uint64List(1);
  final user = Uint64List(1);
  if (_getSystemTimes(idle.address, kernel.address, user.address) == 0) {
    return null;
  }
  final total = kernel.first + user.first;
  return (active: total - idle.first, total: total);
}

/// Direct children of each live process on Windows, keyed by parent PID.
Map<int, List<int>> windowsProcessChildren() {
  const snapProcess = 0x00000002;
  final snapshot = _createToolhelp32Snapshot(snapProcess, 0);
  if (snapshot == nullptr || snapshot.address == -1 || snapshot.address == 0xFFFFFFFF) {
    return const {};
  }
  try {
    final entry = Struct.create<_ProcessEntry32W>()..dwSize = sizeOf<_ProcessEntry32W>();
    final children = <int, List<int>>{};
    if (_process32FirstW(snapshot, entry.address) == 0) {
      return const {};
    }
    do {
      final processId = entry.th32ProcessID;
      final parentId = entry.th32ParentProcessID;
      if (processId != 0 && processId != parentId) {
        (children[parentId] ??= []).add(processId);
      }
    } while (_process32NextW(snapshot, entry.address) != 0);
    return children;
  } finally {
    _closeHandle(snapshot);
  }
}

({int pid, int rssBytes, double pcpu, int cpuTimeMs, int createdTicks})? windowsProcessStatWithCreated(int pid) {
  const queryLimitedInformation = 0x1000;
  const synchronize = 0x100000;
  const waitTimeout = 258;
  final handle = _openProcess(queryLimitedInformation | synchronize, 0, pid);
  if (handle == nullptr) {
    return null;
  }
  try {
    final created = Uint64List(1);
    final exited = Uint64List(1);
    final kernel = Uint64List(1);
    final user = Uint64List(1);
    final memory = Struct.create<_ProcessMemoryCounters>()..size = sizeOf<_ProcessMemoryCounters>();
    if (_getProcessTimes(handle, created.address, exited.address, kernel.address, user.address) == 0 ||
        _getProcessMemoryInfo(handle, memory.address, memory.size) == 0 ||
        _waitForSingleObject(handle, 0) != waitTimeout) {
      return null;
    }
    const ticksPerMillisecond = 10000;
    return (
      pid: pid,
      // Private commit includes pages trimmed from the working set.
      rssBytes: memory.workingSetSize > memory.pagefileUsage ? memory.workingSetSize : memory.pagefileUsage,
      pcpu: 0.0,
      cpuTimeMs: (kernel.first + user.first) ~/ ticksPerMillisecond,
      createdTicks: created.first,
    );
  } finally {
    _closeHandle(handle);
  }
}

({int pid, int rssBytes, double pcpu, int cpuTimeMs})? windowsProcessStat(int pid) {
  final stat = windowsProcessStatWithCreated(pid);
  if (stat == null) {
    return null;
  }
  return (pid: stat.pid, rssBytes: stat.rssBytes, pcpu: stat.pcpu, cpuTimeMs: stat.cpuTimeMs);
}

const _processSetInformation = 0x0200;
const _queryLimitedInformation = 0x1000;
const _synchronize = 0x100000;
const _belowNormalPriorityClass = 0x00004000;
const _waitTimeout = 258;

/// Lowers [pid] to `BELOW_NORMAL_PRIORITY_CLASS` (like `nice -n 10` on Unix).
bool setWindowsProcessBelowNormalPriority(int pid) {
  final handle = _openProcess(_processSetInformation, 0, pid);
  if (handle == nullptr) {
    return false;
  }
  try {
    return _setPriorityClass(handle, _belowNormalPriorityClass) != 0;
  } finally {
    _closeHandle(handle);
  }
}

/// Waits until the Windows process with [pid] exits, holding its handle so
/// PID reuse cannot keep it waiting. Returns immediately if it already exited.
Future<void> waitForWindowsProcessExit(int pid) async {
  final handle = _openProcess(_synchronize, 0, pid);
  if (handle == nullptr) {
    return;
  }
  try {
    await _waitForHandle(handle);
  } finally {
    _closeHandle(handle);
  }
}

/// Runs [executable] with [arguments] on Windows at below-normal priority and
/// detached from any console (avoiding a console window flash when called from
/// a detached helper), returning its captured output and exit code.
Future<ProcessResult> runWindowsLowPriorityProcess(String executable, List<String> arguments) async {
  final process = await Process.start(executable, arguments, mode: ProcessStartMode.detachedWithStdio);
  final handle = _openProcess(_queryLimitedInformation | _synchronize | _processSetInformation, 0, process.pid);
  try {
    if (handle != nullptr) {
      _setPriorityClass(handle, _belowNormalPriorityClass);
    }
    unawaited(process.stdin.close());
    final stdoutFuture = const Utf8Decoder(allowMalformed: true).bind(process.stdout).join();
    final stderrFuture = const Utf8Decoder(allowMalformed: true).bind(process.stderr).join();
    if (handle != nullptr) {
      await _waitForHandle(handle);
    }
    final out = await stdoutFuture;
    final err = await stderrFuture;
    var exitCode = -1;
    if (handle != nullptr) {
      final code = Uint32List(1);
      if (_getExitCodeProcess(handle, code.address) != 0) {
        exitCode = code.first.toSigned(32);
      }
    }
    return ProcessResult(process.pid, exitCode, out, err);
  } finally {
    if (handle != nullptr) {
      _closeHandle(handle);
    }
  }
}

Future<void> _waitForHandle(Pointer<Void> handle) async {
  while (_waitForSingleObject(handle, 0) == _waitTimeout) {
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
}
