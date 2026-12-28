import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:hottest/src/project/paths.dart';

/// Cooperative soft-cancellation token for a running `WorkerPool.runAll`.
///
/// Stops dispatching further queued tests while letting in-flight tests finish
/// cleanly so workers stay warm and `tearDownAll` still runs. Those that take
/// longer than `cancelGrace` are killed, as if they never ran.
class RunCancellation {
  bool _cancelled = false;
  String? _reason;
  final _completer = Completer<void>();

  /// The files whose tests ran, but whose tearDownAll was killed.
  final Set<String> incompleteFiles = {};

  /// The files whose test or tearDownAll was killed.
  final Set<String> killedFiles = {};

  /// The indexes of the tests that failed and did not get their recheck.
  final Set<int> skippedRechecks = {};

  /// Whether cancellation has been requested.
  bool get isCancelled => _cancelled;

  /// Human-readable reason for the interruption, e.g. `foo.dart changed`.
  String? get reason => _reason;

  /// Completes once [cancel] is called.
  Future<void> get future => _completer.future;

  /// Requests soft cancellation. Repeated calls are ignored.
  void cancel([String? reason]) {
    if (_cancelled) {
      return;
    }
    _cancelled = true;
    _reason = reason;
    _completer.complete();
  }
}

/// How often in a row each test file started and an interrupt kept it from
/// completing.
///
/// One that writes a file in a way nobody notices, like with another program,
/// would interrupt itself forever.
class InterruptStreaks {
  static const _limit = 5;

  final Map<String, int> _inARow = {};

  /// Whether a change can interrupt a run of [files].
  bool canInterrupt(Iterable<String> files) => files.every((it) => (_inARow[it] ?? 0) < _limit);

  /// Notes the end of a run of [files], of which an interrupt kept those
  /// [interrupted] from completing after they [started].
  void addRun(Iterable<String> files, {required Set<String> interrupted, required Set<String> started}) {
    for (final file in files) {
      if (!interrupted.contains(file)) {
        _inARow.remove(file);
      } else if (started.contains(file)) {
        _inARow.update(file, (count) => count + 1, ifAbsent: () => 1);
      }
    }
  }

  void clear() => _inARow.clear();
}

/// Tracks per-test-file execution windows (and declaration phases) so
/// `--watch` can distinguish a file written by a test from a user edit made
/// while unrelated tests were running.
class FileRunWindows {
  final Map<String, int> _active = {};
  final Map<String, List<({DateTime start, DateTime? end})>> _intervals = {};
  int _declaringActive = 0;
  final List<({DateTime start, DateTime? end})> _declaringIntervals = [];

  /// Whether any test file or declaration phase is currently active.
  bool get isAnyActive => _declaringActive > 0 || _active.values.any((count) => count > 0);

  /// Whether any of [sources] is executing right now.
  bool isAnySourceActive(Iterable<String> sources) => sources.any((source) => (_active[source] ?? 0) > 0);

  /// Clears previous run intervals while preserving any currently active
  /// declaration phase.
  void beginRun() {
    _active.clear();
    _intervals.clear();
    if (_declaringActive == 0) {
      _declaringIntervals.clear();
    }
  }

  void startFile(String file, [DateTime? now]) {
    final at = now ?? DateTime.now();
    final count = (_active[file] ?? 0) + 1;
    _active[file] = count;
    if (count == 1) {
      (_intervals[file] ??= []).add((start: at, end: null));
    }
  }

  void endFile(String file, [DateTime? now]) {
    final at = now ?? DateTime.now();
    final count = (_active[file] ?? 0) - 1;
    if (count <= 0) {
      _active.remove(file);
      final list = _intervals[file];
      if (list != null && list.isNotEmpty && list.last.end == null) {
        list[list.length - 1] = (start: list.last.start, end: at);
      }
    } else {
      _active[file] = count;
    }
  }

  void startDeclaring([DateTime? now]) {
    final at = now ?? DateTime.now();
    _declaringActive++;
    if (_declaringActive == 1) {
      _declaringIntervals.add((start: at, end: null));
    }
  }

  void endDeclaring([DateTime? now]) {
    final at = now ?? DateTime.now();
    if (_declaringActive <= 0) {
      return;
    }
    _declaringActive--;
    if (_declaringActive == 0 && _declaringIntervals.isNotEmpty && _declaringIntervals.last.end == null) {
      _declaringIntervals[_declaringIntervals.length - 1] = (start: _declaringIntervals.last.start, end: at);
    }
  }

  /// Whether any of [sources] (or a declaration phase when [includeDeclaring]
  /// is true) was running when a file change occurred.
  ///
  /// [changedAt] is the file's stat timestamp when it still exists; [eventAt]
  /// is when the watcher observed the event.
  bool wasActive(
    Iterable<String> sources, {
    required DateTime eventAt,
    DateTime? changedAt,
    bool includeDeclaring = false,
    Duration lateTolerance = const Duration(seconds: 1),
  }) {
    bool overlaps(List<({DateTime start, DateTime? end})> intervals) {
      for (final (:start, :end) in intervals) {
        if (changedAt != null) {
          if (end != null && changedAt.isAfter(end)) {
            continue;
          }
          if (!changedAt.isBefore(start)) {
            return true;
          }
          // Windows truncates stat timestamps to whole seconds, and Linux
          // file times can lag by a few milliseconds. Fall back to the event
          // time when changedAt is within one second before start.
          if (!changedAt.isBefore(start.subtract(const Duration(seconds: 1))) &&
              !eventAt.isBefore(start) &&
              (end == null || eventAt.difference(end) < lateTolerance)) {
            return true;
          }
        } else {
          // Deleted file or symlink: fall back to event arrival time.
          if (!eventAt.isBefore(start) && (end == null || eventAt.difference(end) < lateTolerance)) {
            return true;
          }
        }
      }
      return false;
    }

    if (includeDeclaring && overlaps(_declaringIntervals)) {
      return true;
    }
    for (final source in sources) {
      final intervals = _intervals[source];
      if (intervals != null && overlaps(intervals)) {
        return true;
      }
    }
    return false;
  }
}

/// Content fingerprint for a non-Dart file read by tests, so no-op rewrites
/// with identical bytes do not trigger needless reruns.
typedef FileDigest = ({int length, int hash});

/// Cap in-memory hashing so huge binary fixtures fall back to stat timestamps.
const _maxDigestBytes = 16 * 1024 * 1024;

/// Returns a fast 64-bit FNV-1a fingerprint of the regular file at [path], or
/// null when it is missing, a symlink, a directory, unreadable, or larger than
/// 16 MiB.
FileDigest? digestOfFile(String path) {
  if (FileSystemEntity.isLinkSync(path)) {
    return null;
  }
  final file = File(path);
  final FileStat stat;
  try {
    stat = file.statSync();
  } on FileSystemException {
    return null;
  }
  if (stat.type != FileSystemEntityType.file || stat.size > _maxDigestBytes) {
    return null;
  }
  final Uint8List bytes;
  try {
    bytes = file.readAsBytesSync();
  } on FileSystemException {
    return null;
  }
  int hash = 0x14650fb0739d0383;
  for (int i = 0; i < bytes.length; i++) {
    hash ^= bytes[i];
    hash = (hash * 0x100000001b3) & 0x7fffffffffffffff;
  }
  return (length: bytes.length, hash: hash);
}

/// Key for a file that a test file wrote during its own run, scoped so writing
/// one output file never suppresses user edits to other files read by that
/// test.
///
/// For newly created files (like `out_<timestamp>`), the key is the parent
/// directory with [isCreated] = true so repeated unique filenames are caught
/// without blocking edits to existing files in the same directory.
typedef WriterKey = ({String source, String target, bool isCreated});

/// Formats a compact list of up to 2 relative file names for status notes like
/// `(outdated: a.json, b.json and 2 more changed during run)`.
String formatChangedNames(Iterable<String> names) {
  final unique = names.toSet().toList();
  if (unique.length <= 2) {
    return unique.join(', ');
  }
  return '${unique.take(2).join(', ')} and ${unique.length - 2} more';
}

/// The file names of [paths], but the whole path of those that share a name, or
/// have one of the [taken] names.
Set<String> shortNames(Set<String> paths, {Set<String> taken = const {}}) {
  final counts = <String, int>{};
  for (final path in paths) {
    counts.update(baseName(path), (count) => count + 1, ifAbsent: () => 1);
  }
  return {
    for (final path in paths)
      if (counts[baseName(path)] == 1 && !taken.contains(baseName(path))) baseName(path) else path,
  };
}

/// How to name a changed file that tests read, by its [path] as shown to the
/// user. With [isInDirectory] that is the directory they list: the name of the
/// file would say nothing, the tests nowhere mention it.
///
/// [capitalize] is for the start of a sentence, and leaves file names alone.
String formatChangedRead(String path, {required bool isInDirectory, bool capitalize = false, bool? isWindows}) {
  if (!isInDirectory) {
    return path;
  }
  // Only paths outside the project still have the separators of Windows.
  final separator = (isWindows ?? Platform.isWindows) && path.contains(r'\') ? r'\' : '/';
  return '${capitalize ? 'File' : 'file'} in $path${path.endsWith(separator) ? '' : separator}';
}
