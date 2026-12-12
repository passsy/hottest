import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:hottest/src/package_kernels.dart';
import 'package:hottest/src/project/paths.dart';

/// The content of test file [file], relative to the project, as a stable hash.
String? hashOfTestFile(String file) {
  final source = File(file);
  return source.existsSync() ? stableHash([source.readAsStringSync()]) : null;
}

/// Timings (and for `--isolation=file`, file-sharing history) of earlier runs,
/// used only for scheduling and progress estimates.
class History {
  History({String? directory, this.projectRoot}) : _directory = directory ?? outDir {
    final loaded = _readTimings();
    timingsByFile = loaded.files;
    failedPositions = loaded.failed;
    failed = _readStringSet(_failedFile);
    tearingDown = _readStringSet(_tearingDownFile);
    setUpMs = _readIntMap(_setUpFile);
    ordered = _readOrdered();
  }

  static const _timingsVersion = 1;
  static const _maxTestsPerFile = 50000;

  final String _directory;
  final String? projectRoot;

  File _projectFile(String file) => File(projectRoot == null ? file : '$projectRoot/$file');

  /// Positional test timings per project-relative test file path.
  Map<String, List<int?>> timingsByFile = {};
  final Map<String, List<int?>> _dirtyTimings = {};
  File get _timingsFile => File('$_directory/timings.json');

  /// Positional indices of tests that failed when they last ran, per file.
  Map<String, Set<int>> failedPositions = {};
  final Map<String, Set<int>> _dirtyFailed = {};

  /// Tests that failed when they last ran (`--isolation=file` only).
  Set<String> failed = {};
  File get _failedFile => File('$_directory/failed.json');

  /// What sharing a file with another worker cost, by file (`--isolation=file` only).
  Map<String, int> setUpMs = {};
  File get _setUpFile => File('$_directory/set_up.json');

  /// Files that took down after their last test what they set up (`--isolation=file` only).
  Set<String> tearingDown = {};
  File get _tearingDownFile => File('$_directory/tearing_down.json');

  /// Files whose tests rely on the tests before them (`--isolation=file` only).
  Map<String, OrderedFile> ordered = {};
  File get _orderedFile => File('$_directory/ordered.json');

  /// Expected duration in milliseconds of test [position] in [file], or null.
  int? timingMs(String file, int position) {
    final entries = timingsByFile[file];
    if (entries == null || position < 0 || position >= entries.length) {
      return null;
    }
    return entries[position];
  }

  /// Sum of known test durations in [file], in milliseconds.
  int fileDurationMs(String file) {
    final entries = timingsByFile[file];
    if (entries == null) {
      return 0;
    }
    var sum = 0;
    for (final ms in entries) {
      if (ms != null) {
        sum += ms;
      }
    }
    return sum;
  }

  /// Whether test [position] in [file] failed when it last ran.
  bool failedAt(String file, int position) => failedPositions[file]?.contains(position) ?? false;

  /// Updates positional timings and last-failed positions for [declaredCounts].
  ///
  /// Passing measurements in [passedMs] always overwrite previous timings.
  /// Failing measurements in [failedMs] only fill slots that have never had a
  /// successful timing yet, so a failing test preserves its last passing time.
  /// Positions in [ranPositions] that did not fail are cleared from
  /// [failedPositions].
  void recordTimings(
    Map<String, int> declaredCounts,
    Map<String, Map<int, int>> passedMs, {
    Map<String, Map<int, int?>> failedMs = const {},
    Map<String, Set<int>> ranPositions = const {},
  }) {
    for (final MapEntry(key: file, value: count) in declaredCounts.entries) {
      if (count <= 0 || count > _maxTestsPerFile) {
        continue;
      }
      final existing = timingsByFile[file];
      final sameCount = existing != null && existing.length == count;
      final updated = sameCount ? List<int?>.of(existing) : List<int?>.filled(count, null);
      final ofFile = passedMs[file];
      if (ofFile != null) {
        for (final MapEntry(key: position, value: ms) in ofFile.entries) {
          if (position >= 0 && position < updated.length) {
            updated[position] = max(0, ms);
          }
        }
      }
      final failedOfFile = failedMs[file];
      if (failedOfFile != null) {
        for (final MapEntry(key: position, value: ms) in failedOfFile.entries) {
          if (ms != null && position >= 0 && position < updated.length && updated[position] == null) {
            updated[position] = max(0, ms);
          }
        }
      }
      timingsByFile[file] = updated;
      _dirtyTimings[file] = updated;

      final ran = ranPositions[file];
      if (ran != null || failedOfFile != null || !sameCount) {
        final nextFailed = sameCount ? {...?failedPositions[file]} : <int>{};
        if (ran != null) {
          nextFailed.removeAll(ran);
        }
        if (failedOfFile != null) {
          for (final position in failedOfFile.keys) {
            if (position >= 0 && position < count) {
              nextFailed.add(position);
            }
          }
        }
        if (nextFailed.isEmpty) {
          failedPositions.remove(file);
        } else {
          failedPositions[file] = nextFailed;
        }
        _dirtyFailed[file] = nextFailed;
      }
    }
  }

  void markOrdered(String file, {required String test, required String? reliesOn}) {
    ordered[file] = OrderedFile(hash: hashOfTestFile(file), test: test, reliesOn: reliesOn);
  }

  void save({required bool isolatePerTest}) {
    final onDisk = _readTimings();
    final merged = onDisk.files..addAll(_dirtyTimings);
    merged.removeWhere((file, _) => !_projectFile(file).existsSync());
    final mergedFailed = onDisk.failed;
    for (final MapEntry(key: file, value: positions) in _dirtyFailed.entries) {
      if (positions.isEmpty) {
        mergedFailed.remove(file);
      } else {
        mergedFailed[file] = positions;
      }
    }
    mergedFailed.removeWhere((file, _) => !merged.containsKey(file));
    final payload = <String, Object?>{
      'version': _timingsVersion,
      'files': merged,
      if (mergedFailed.isNotEmpty)
        'failed': {for (final MapEntry(:key, :value) in mergedFailed.entries) key: (value.toList()..sort())},
    };
    _writeAtomically(_timingsFile, jsonEncode(payload));
    _dirtyTimings.clear();
    _dirtyFailed.clear();
    timingsByFile = merged;
    failedPositions = mergedFailed;

    if (isolatePerTest) {
      return;
    }
    _writeAtomically(_failedFile, jsonEncode(failed.toList()..sort()));
    _writeAtomically(
      _orderedFile,
      jsonEncode({for (final MapEntry(key: file, value: entry) in ordered.entries) file: entry.toJson()}),
    );
    _writeAtomically(_setUpFile, jsonEncode(setUpMs));
    _writeAtomically(_tearingDownFile, jsonEncode(tearingDown.toList()..sort()));
  }

  ({Map<String, List<int?>> files, Map<String, Set<int>> failed}) _readTimings() {
    if (!_timingsFile.existsSync()) {
      return (files: {}, failed: {});
    }
    try {
      final decoded = jsonDecode(_timingsFile.readAsStringSync());
      if (decoded is! Map<String, Object?> || decoded['version'] != _timingsVersion) {
        return (files: {}, failed: {});
      }
      final files = decoded['files'];
      if (files is! Map<String, Object?>) {
        return (files: {}, failed: {});
      }
      final result = <String, List<int?>>{};
      for (final MapEntry(key: file, value: raw) in files.entries) {
        if (raw is! List || raw.length > _maxTestsPerFile) {
          continue;
        }
        final list = <int?>[];
        var valid = true;
        for (final item in raw) {
          if (item == null) {
            list.add(null);
          } else if (item is int && item >= 0) {
            list.add(item);
          } else {
            valid = false;
            break;
          }
        }
        if (valid) {
          result[file] = list;
        }
      }
      final failed = <String, Set<int>>{};
      final rawFailed = decoded['failed'];
      if (rawFailed is Map<String, Object?>) {
        for (final MapEntry(key: file, value: raw) in rawFailed.entries) {
          final count = result[file]?.length;
          if (count == null || raw is! List) {
            continue;
          }
          final positions = <int>{};
          for (final item in raw) {
            if (item is int && item >= 0 && item < count) {
              positions.add(item);
            }
          }
          if (positions.isNotEmpty) {
            failed[file] = positions;
          }
        }
      }
      return (files: result, failed: failed);
    } on Object {
      return (files: {}, failed: {});
    }
  }

  static Set<String> _readStringSet(File file) {
    if (!file.existsSync()) {
      return {};
    }
    try {
      return (jsonDecode(file.readAsStringSync()) as List).cast<String>().toSet();
    } on Object {
      return {};
    }
  }

  static Map<String, int> _readIntMap(File file) {
    if (!file.existsSync()) {
      return {};
    }
    try {
      return (jsonDecode(file.readAsStringSync()) as Map).cast<String, int>();
    } on Object {
      return {};
    }
  }

  Map<String, OrderedFile> _readOrdered() {
    if (!_orderedFile.existsSync()) {
      return {};
    }
    try {
      final all = (jsonDecode(_orderedFile.readAsStringSync()) as Map).cast<String, Map<String, dynamic>>();
      return {
        for (final MapEntry(key: file, value: entry) in all.entries)
          if (entry['hash'] == hashOfTestFile(file)) file: OrderedFile.fromJson(entry),
      };
    } on Object {
      return {};
    }
  }

  static void _writeAtomically(File target, String content) {
    try {
      target.parent.createSync(recursive: true);
      final temporary = File('${target.path}.$pid.tmp')..writeAsStringSync(content);
      temporary.renameSync(target.path);
    } on FileSystemException {
      // Scheduling hints are best-effort; never fail a run on cache I/O.
    }
  }
}

/// Why a test file runs in one worker in order, see [History.ordered].
class OrderedFile {
  const OrderedFile({required this.hash, required this.test, required this.reliesOn});

  factory OrderedFile.fromJson(Map<String, dynamic> json) {
    return OrderedFile(
      hash: json['hash'] as String?,
      test: json['test'] as String,
      reliesOn: json['reliesOn'] as String?,
    );
  }

  /// The content of the file when it showed it, see [hashOfTestFile].
  final String? hash;

  /// The test that failed without the tests before it.
  final String test;

  /// The test it relies on, null when not known.
  final String? reliesOn;

  Map<String, Object?> toJson() => {'hash': hash, 'test': test, 'reliesOn': reliesOn};
}
