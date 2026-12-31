import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:hottest/src/project/paths.dart';

/// Timings and previously failed test positions of earlier runs, stored in
/// `timings.json` and used only for scheduling and progress estimates.
class History {
  History({String? directory, this.projectRoot}) : _directory = directory ?? outDir {
    final loaded = _readTimings();
    timingsByFile = loaded.files;
    failedPositions = loaded.failed;
    tearingDown = loaded.tearingDown;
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

  /// Test files that registered a `tearDownAll` or an `addTearDown` in
  /// `setUpAll` when they last ran, kept on one worker under `--isolation=test`.
  Set<String> tearingDown = {};
  final Map<String, bool> _dirtyTearingDown = {};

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
    Set<String> tearingDownFiles = const {},
    Set<String> notTearingDownFiles = const {},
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
    for (final file in tearingDownFiles) {
      tearingDown.add(file);
      _dirtyTearingDown[file] = true;
    }
    for (final file in notTearingDownFiles) {
      if (!tearingDownFiles.contains(file)) {
        tearingDown.remove(file);
        _dirtyTearingDown[file] = false;
      }
    }
  }

  void save() {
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
    final mergedTearingDown = onDisk.tearingDown;
    for (final MapEntry(key: file, value: tearsDown) in _dirtyTearingDown.entries) {
      if (tearsDown) {
        mergedTearingDown.add(file);
      } else {
        mergedTearingDown.remove(file);
      }
    }
    mergedTearingDown.removeWhere((file) => !merged.containsKey(file));
    final payload = <String, Object?>{
      'version': _timingsVersion,
      'files': merged,
      if (mergedFailed.isNotEmpty)
        'failed': {for (final MapEntry(:key, :value) in mergedFailed.entries) key: (value.toList()..sort())},
      if (mergedTearingDown.isNotEmpty) 'tearingDown': (mergedTearingDown.toList()..sort()),
    };
    _writeAtomically(_timingsFile, jsonEncode(payload));
    _dirtyTimings.clear();
    _dirtyFailed.clear();
    _dirtyTearingDown.clear();
    timingsByFile = merged;
    failedPositions = mergedFailed;
    tearingDown = mergedTearingDown;
  }

  ({Map<String, List<int?>> files, Map<String, Set<int>> failed, Set<String> tearingDown}) _readTimings() {
    if (!_timingsFile.existsSync()) {
      return (files: {}, failed: {}, tearingDown: {});
    }
    try {
      final decoded = jsonDecode(_timingsFile.readAsStringSync());
      if (decoded is! Map<String, Object?> || decoded['version'] != _timingsVersion) {
        return (files: {}, failed: {}, tearingDown: {});
      }
      final files = decoded['files'];
      if (files is! Map<String, Object?>) {
        return (files: {}, failed: {}, tearingDown: {});
      }
      final result = <String, List<int?>>{};
      for (final MapEntry(key: file, value: raw) in files.entries) {
        if (raw is! List || raw.length > _maxTestsPerFile) {
          continue;
        }
        final list = <int?>[];
        bool valid = true;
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
      final tearingDown = <String>{};
      final rawTearingDown = decoded['tearingDown'];
      if (rawTearingDown is List) {
        for (final item in rawTearingDown) {
          if (item is String && result.containsKey(item)) {
            tearingDown.add(item);
          }
        }
      }
      return (files: result, failed: failed, tearingDown: tearingDown);
    } on Object {
      return (files: {}, failed: {}, tearingDown: {});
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
