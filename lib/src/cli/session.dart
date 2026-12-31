import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/project_lock.dart';
import 'package:hottest/src/project/test_files.dart';
import 'package:hottest/src/report/failure_logs.dart';

/// A run or a `--watch` in this project, with files in [outDir] that no other
/// one uses while it is there.
///
/// Two that compile the same entry to the same kernel would run each other's
/// tests, and on Windows the second can't write a kernel that the workers of
/// the first map.
class Session {
  Session._(this.files, this._lock, this.failureLogs, this.selectedFiles);

  /// Joins the sessions of this project, until [end] or the end of the process.
  ///
  /// Throws a [UsageException] for a `--watch` of tests that another one
  /// already watches. A run reserves logs only for files that are still free.
  factory Session.start(Options options, {bool needsLogs = true}) {
    final scope = TestScope.of(options);
    Directory(outDir).createSync(recursive: true);
    // Two that start at once see each other, and nobody takes the look at a
    // lock for a session.
    final starting = ProjectLock.wait(File('$outDir/sessions.lock'));
    try {
      final others = _running();
      final overlapping = others.where((it) => it.scope.overlap(scope) != null).toList();
      if (options.watch) {
        for (final other in overlapping.where((it) => it.isWatch)) {
          throw UsageException(
            '${other.scope.overlap(scope)} is already watched by another hottest (pid ${other.pid}, ${other.scope.paths.join(' ')}).\n'
            'Quit it first, or run the tests once without --watch.',
          );
        }
      }
      final taken = [
        for (final other in overlapping)
          if (other.logs == 'failures') other.scope,
      ];
      var reserved = scope;
      List<String>? selectedFiles;
      String? logs;
      if (options.watch) {
        // The run still links to its logs.
        logs = taken.isEmpty ? 'failures' : 'failures-watch';
        if (taken.isNotEmpty) {
          // Nobody else replaces the old logs of the other files.
          FailureLogs(covers: (file) => scope.covers(file) && !taken.any((other) => other.covers(file))).clearAll();
        }
      } else if (needsLogs) {
        if (taken.isNotEmpty) {
          // Claim only our files, even if the other session ends before us.
          selectedFiles = selectTestFiles(options);
          reserved = TestScope({
            for (final file in selectedFiles)
              if (!taken.any((other) => other.covers(file))) file,
          });
        }
        if (reserved.paths.isNotEmpty) {
          logs = 'failures';
        }
      }
      final base = options.watch ? 'watch' : SessionFiles.firstRun.name;
      for (int number = 1; ; number++) {
        final name = number == 1 ? base : '$base-$number';
        final lock = ProjectLock.tryTake(File('$outDir/$name.lock'));
        if (lock == null) {
          continue;
        }
        File('$outDir/$name.json').writeAsStringSync(
          jsonEncode({
            'pid': pid,
            'paths': [...reserved.paths],
            'excludes': [...reserved.excludes],
            'logs': logs,
          }),
        );
        final failureLogs = logs == null
            ? null
            : FailureLogs(
                directory: '$outDir/$logs',
                covers: selectedFiles == null ? reserved.covers : reserved.paths.contains,
              );
        return Session._(SessionFiles(name), lock, failureLogs, selectedFiles);
      }
    } finally {
      starting.release();
    }
  }

  /// `entry` or `watch` for the first of its kind, `entry-2` for the second.
  final SessionFiles files;
  final ProjectLock _lock;

  /// Where failures go, null when only the output has them.
  final FailureLogs? failureLogs;

  /// Already selected when a run had to split its logs with another session.
  final List<String>? selectedFiles;

  /// Whether the next session starts from the kernel of this one. Those of
  /// the others would only take space, a kernel has a few hundred megabytes.
  bool get isFirst => !files.name.contains('-');

  /// Lets another session have the files.
  void end() {
    // Something like flutter clean can delete the directory meanwhile.
    if (!isFirst && Directory(outDir).existsSync()) {
      final name = files.name;
      for (final file in Directory(outDir).listSync().whereType<File>()) {
        final fileName = baseName(file.path);
        if (fileName == '$name.dart' || files.kernels.hasMatch(fileName)) {
          try {
            file.deleteSync();
          } on FileSystemException {
            // A worker still maps it, the next session of this name reuses it.
          }
        }
      }
    }
    _lock.release();
  }
}

/// The files the compiler uses, also after a run when it caches packages.
extension type const SessionFiles(String name) {
  static const firstRun = SessionFiles('entry');

  File get entry => File('$outDir/$name.dart');

  /// The kernel of [entry], [suffix] tells those with other defines apart.
  File dill([String suffix = '']) => File('$outDir/$name$suffix.dill');

  /// Matches the names of the kernels with any suffix, and of the files next to
  /// them.
  RegExp get kernels => RegExp('^${RegExp.escape(name)}(_[^.]*)?\\.dill');

  File sources(String suffix) => File('${dill(suffix).path}.sources');
}

/// The test files a session covers: files and folders relative to the project,
/// without the excluded files.
class TestScope {
  const TestScope(this.paths, [this.excludes = const {}]);

  factory TestScope.of(Options options) {
    return TestScope({for (final path in options.paths) projectPath(withForwardSlashes(path))}, excludedFiles(options));
  }

  final Set<String> paths;
  final Set<String> excludes;

  bool covers(String file) => !excludes.contains(file) && paths.any((it) => _isIn(file, it));

  /// A file or folder that this scope and [other] cover, null without one.
  ///
  /// Goes by the paths, so that a test file which is added later is not in both
  /// either.
  String? overlap(TestScope other) {
    for (final path in paths) {
      for (final otherPath in other.paths) {
        // One is in the other, or they are apart.
        final inner = path.length > otherPath.length ? path : otherPath;
        final isShared = _isIn(path, otherPath) || _isIn(otherPath, path);
        if (isShared && !excludes.contains(inner) && !other.excludes.contains(inner)) {
          return inner;
        }
      }
    }
    return null;
  }
}

bool _isIn(String path, String folder) => path == folder || path.startsWith('$folder/');

/// The sessions of other processes. Those that ended have left their files.
List<_Running> _running() {
  final lockName = RegExp(r'^((?:entry|watch)(?:-\d+)?)\.lock$');
  final sessions = <_Running>[];
  for (final file in Directory(outDir).listSync().whereType<File>()) {
    final name = lockName.firstMatch(baseName(file.path))?.group(1);
    if (name == null) {
      continue;
    }
    final lock = ProjectLock.tryTake(file);
    if (lock != null) {
      lock.release();
      continue;
    }
    try {
      final json = jsonDecode(File('$outDir/$name.json').readAsStringSync()) as Map<String, dynamic>;
      sessions.add((
        isWatch: name.startsWith('watch'),
        pid: json['pid'] as int,
        scope: TestScope({...(json['paths'] as List).cast<String>()}, {...(json['excludes'] as List).cast<String>()}),
        logs: json['logs'] as String?,
      ));
    } on FileSystemException {
      // From an older hottest, which does not say what it runs.
    }
  }
  return sessions;
}

typedef _Running = ({bool isWatch, int pid, TestScope scope, String? logs});
