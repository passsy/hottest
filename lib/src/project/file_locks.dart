import 'dart:io';

/// A file that only one process has at a time. The system releases it when the
/// process ends, also when it is killed.
///
/// Within a process it excludes nobody, and there closing any handle of the
/// file releases it. Where the file system has no locks, everyone gets it.
class ProjectLock {
  ProjectLock._(this._file);

  final RandomAccessFile _file;

  /// Keeps the files open, a collected one would release its lock.
  static final _held = <RandomAccessFile>{};

  /// Null while another process has [file].
  static ProjectLock? tryTake(File file) {
    final handle = file.openSync(mode: FileMode.append);
    try {
      handle.lockSync();
    } on FileSystemException catch (error) {
      if (_isTaken(error)) {
        handle.closeSync();
        return null;
      }
    }
    _held.add(handle);
    return ProjectLock._(handle);
  }

  /// Waits, without a break for this isolate, until no other process has
  /// [file]. For those that are held for a moment only.
  factory ProjectLock.wait(File file) {
    final handle = file.openSync(mode: FileMode.append);
    try {
      handle.lockSync(FileLock.blockingExclusive);
    } on FileSystemException {
      // The file system has none.
    }
    _held.add(handle);
    return ProjectLock._(handle);
  }

  /// Waits until no other process has [file].
  static Future<ProjectLock> waitAsync(File file) async {
    while (true) {
      final lock = tryTake(file);
      if (lock != null) {
        return lock;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  void release() {
    _held.remove(_file);
    _file.closeSync();
  }

  static bool _isTaken(FileSystemException error) {
    final code = error.osError?.errorCode;
    if (Platform.isWindows) {
      // ERROR_SHARING_VIOLATION and ERROR_LOCK_VIOLATION.
      return code == 32 || code == 33;
    }
    // EACCES, and EAGAIN of Linux and macOS.
    return code == 13 || code == (Platform.isMacOS ? 35 : 11);
  }
}
