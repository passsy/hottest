import 'dart:ffi';
import 'dart:typed_data';

@Native<Pointer<Void> Function(Uint32, Int32, Uint32)>(symbol: 'OpenProcess')
external Pointer<Void> _openProcess(int access, int inherit, int pid);

@Native<Int32 Function(Pointer<Void>)>(symbol: 'CloseHandle')
external int _closeHandle(Pointer<Void> handle);

@Native<Uint32 Function(Pointer<Void>, Uint32)>(symbol: 'WaitForSingleObject')
external int _waitForSingleObject(Pointer<Void> handle, int milliseconds);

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

@Native<Int32 Function(Pointer<_MemoryStatusEx>)>(symbol: 'GlobalMemoryStatusEx', isLeaf: true)
external int _globalMemoryStatus(Pointer<_MemoryStatusEx> status);

final class _ProcessMemoryCounters extends Struct {
  @Uint32()
  external int size;
  @Uint32()
  external int pageFaultCount;
  @UintPtr()
  external int peakWorkingSetSize;
  @UintPtr()
  external int workingSetSize;
  @Array(6)
  external Array<UintPtr> quotaAndPagefileCounters;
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

({int pid, int rssBytes, double pcpu, int cpuTimeMs})? windowsProcessStat(int pid) {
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
      rssBytes: memory.workingSetSize,
      pcpu: 0.0,
      cpuTimeMs: (kernel.first + user.first) ~/ ticksPerMillisecond,
    );
  } finally {
    _closeHandle(handle);
  }
}
