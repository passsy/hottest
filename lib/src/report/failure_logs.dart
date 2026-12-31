import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/package_kernels.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/worker_process.dart';

/// Writes per-test failure and recheck logs into `build/hottest/failures/` so
/// failures appear as compact, clickable links above the live view and in the
/// short log, instead of dumping stack traces. The long log of CI has none.
///
/// Holds the tests that failed, also those that passed on a recheck. Files that
/// don't compile or load get no log.
///
/// All hottest of a project share the directory, and the last result of a test
/// decides about its log: the one that saw it fail writes it, the one that saw
/// it pass deletes it. Tests that did not run keep theirs.
class FailureLogs {
  FailureLogs({String? directory, this.now = DateTime.now, this.covers = _coversAll})
    : directory = directory ?? '$outDir/failures';

  /// Where failure log files are written (default `build/hottest/failures`).
  final String directory;

  /// Clock used for timestamps inside log files, replaceable in tests.
  final DateTime Function() now;

  /// Whether a test file is one of this run, also when it is gone.
  final bool Function(String testFile) covers;

  static bool _coversAll(String testFile) => true;

  /// Removes any failure and recheck logs for the test [test], the one at
  /// [occurrence] of those with that name, see [nameOccurrences].
  void clearTest(Declaration test, {int occurrence = 0}) {
    final base = _testBaseName(test, occurrence);
    _deleteQuietly(File('$directory/$base.log'));
    _deleteQuietly(File('$directory/$base.recheck.log'));
  }

  /// Removes the logs of all `setUpAll` and `tearDownAll` of [testFiles], also
  /// of those that are gone from the code.
  void clearHookFailures(Set<String> testFiles) {
    _deleteLogs(
      mayDelete: (name) => name.contains('__setUpAll_') || name.contains('__tearDownAll_'),
      shouldDelete: (header) => !header.isOfTest && testFiles.contains(header.file),
    );
  }

  /// Deletes the logs of tests and test files that are gone, as a rename or a
  /// deletion leaves them, of the files that this run [covers].
  ///
  /// [complete] are the files whose tests are all in [declarations]. In the
  /// others some or all were left out, or the file did not load.
  ///
  /// The code was read at [readAt], a log that is newer can be of a test that
  /// was added since.
  void retainTests(List<Declaration> declarations, {required Set<String> complete, DateTime? readAt}) {
    final declaring = {for (final test in declarations) test.file};
    final keep = <String>{};
    final occurrences = nameOccurrences([for (final test in declarations) test.name]);
    for (final (index, test) in declarations.indexed) {
      final base = _testBaseName(test, occurrences[index]);
      keep
        ..add('$base.log')
        ..add('$base.recheck.log');
    }
    _deleteLogs(
      mayDelete: (name) => !keep.contains(name),
      shouldDelete: (header) {
        final writtenAt = header.writtenAt;
        final isNewer = readAt != null && writtenAt != null && !writtenAt.isBefore(readAt);
        if (isNewer || !covers(header.file)) {
          return false;
        }
        if (complete.contains(header.file)) {
          return header.isOfTest || !declaring.contains(header.file);
        }
        return !File(header.file).existsSync();
      },
    );
  }

  /// Reads only what [mayDelete] picks by the file name. On Windows nobody can
  /// replace a log meanwhile.
  void _deleteLogs({
    required bool Function(String name) mayDelete,
    required bool Function(_Header header) shouldDelete,
  }) {
    try {
      final dir = Directory(directory);
      if (!dir.existsSync()) {
        return;
      }
      for (final log in dir.listSync().whereType<File>()) {
        if (!log.path.endsWith('.log') || !mayDelete(baseName(log.path))) {
          continue;
        }
        try {
          final header = _Header.of(log.readAsStringSync());
          if (header != null && shouldDelete(header)) {
            _deleteQuietly(log);
          }
        } on FileSystemException {
          // Another hottest just deleted or replaced it.
        }
      }
    } on FileSystemException catch (error) {
      warn('Could not remove old logs from $directory: $error');
    }
  }

  /// Writes the primary failure log for [test] and removes any stale
  /// recheck log from an earlier run. Returns the display path (e.g.
  /// `build/hottest/failures/...log`), or null when it could not be written
  /// and was printed instead.
  String? writeFailure({
    required Declaration test,
    int occurrence = 0,
    required TestResult result,
    required Isolation isolation,
    required bool flutter,
  }) {
    final (file, name) = (test.file, test.testName);
    final base = _testBaseName(test, occurrence);
    _deleteQuietly(File('$directory/$base.recheck.log'));
    final logFile = File('$directory/$base.log');
    final unit = flutter ? 'engine' : 'isolate';
    final buffer = _header(file)
      ..writeln('Test:      $file "$name"')
      ..writeln('Status:    FAILED')
      ..writeln('Duration:  ${formatDuration(Duration(milliseconds: result.ms))}')
      ..writeln('Isolation: ${isolation.name} ($unit)');
    if (result.worker case final worker?) {
      buffer.writeln('Worker:    $worker');
    }
    buffer
      ..writeln('Rerun:     ${_rerunCommand(file, name)}')
      ..writeln()
      ..writeln('--- Errors ---')
      ..writeln(result.errors.isEmpty ? '(none)' : result.errors.join('\n\n').trimRight())
      ..writeln()
      ..writeln('--- Output ---')
      ..writeln(_formatOutput(result.output));
    return _write(logFile, buffer.toString());
  }

  /// Writes the separate recheck log for [test] after an `Isolation.file`
  /// replay in a fresh engine/isolate. Returns the display path, or
  /// null when it could not be written and was printed instead.
  String? writeRecheck({
    required Declaration test,
    int occurrence = 0,
    required TestResult retry,
    required bool flutter,
    required bool becameFlaky,
    required bool passedAlone,
    String? diagnosis,
    List<String> differingSettings = const [],
  }) {
    final (file, name) = (test.file, test.testName);
    final base = _testBaseName(test, occurrence);
    final original = File('$directory/$base.log');
    final logFile = File('$directory/$base.recheck.log');
    final unit = flutter ? 'engine' : 'isolate';
    final status = becameFlaky
        ? 'FLAKY (passed on recheck)'
        : passedAlone
        ? 'PASSED ALONE (possible state leak)'
        : retry.skipped
        ? 'SKIPPED ON RECHECK'
        : 'FAILED ON RECHECK';
    final buffer = _header(file)
      ..writeln('Test:      $file "$name"')
      ..writeln('Status:    $status')
      ..writeln('Duration:  ${formatDuration(Duration(milliseconds: retry.ms))}')
      ..writeln('Isolation: fresh $unit');
    if (original.existsSync()) {
      buffer.writeln('Original:  ${_displayPath(original.path)}');
    }
    // Alone it passes, only the whole file shows the failure.
    buffer.writeln('Rerun:     ${_rerunCommand(file, passedAlone ? '' : name)}');
    if (diagnosis != null && diagnosis.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('--- Diagnosis ---')
        ..writeln(diagnosis.trimRight());
      if (differingSettings.isNotEmpty) {
        buffer.writeln('Flutter settings at its start:');
        for (final setting in differingSettings) {
          buffer.writeln('  $setting');
        }
        buffer.writeln(
          'An earlier test changes them without putting them back, as addTearDown(tester.view.reset) would.',
        );
      }
    }
    buffer
      ..writeln()
      ..writeln('--- Errors ---')
      ..writeln(retry.errors.isEmpty ? '(none)' : retry.errors.join('\n\n').trimRight())
      ..writeln()
      ..writeln('--- Output ---')
      ..writeln(_formatOutput(retry.output));
    return _write(logFile, buffer.toString());
  }

  /// Writes a hook failure log for [testFile] and returns its display
  /// path, or null when it could not be written and was printed instead.
  String? writeHookFailure({
    required String testFile,
    required String name,
    required List<String> errors,
    required bool setup,
    bool flaky = false,
  }) {
    final kind = setup ? 'setUpAll' : 'tearDownAll';
    final fileName = '${_fileSlug(testFile, maxLength: 50)}__${kind}_${stableHash([testFile, name])}.log';
    final logFile = File('$directory/$fileName');
    final buffer = _header(testFile)
      ..writeln('Phase:     $name')
      ..writeln(flaky ? 'Status:    FLAKY (passed on recheck)' : 'Status:    FAILED')
      ..writeln('Rerun:     ${_rerunCommand(testFile, '')}')
      ..writeln()
      ..writeln('--- Errors ---')
      ..writeln(errors.isEmpty ? '(none)' : errors.join('\n\n').trimRight());
    return _write(logFile, buffer.toString());
  }

  /// Writes a `tearDownAll` worker crash log for [testFile] and returns its
  /// display path, or null when it could not be written and was printed instead.
  String? writeTearDownCrash({required String testFile, required List<TearDownCrash> crashes}) {
    final logFile = File('$directory/${_tearDownBaseName(testFile)}.crash.log');
    final first = crashes.first;
    final times = crashes.length == 1 ? '' : ' (${crashes.length} times)';
    final buffer = _header(testFile)
      ..writeln('Phase:     tearDownAll')
      ..writeln('Status:    WORKER CRASHED (exit code ${first.exitCode})$times')
      ..writeln('Note:      The results of its tests stand.')
      ..writeln('Rerun:     ${_rerunCommand(testFile, '')}')
      ..writeln()
      ..writeln('--- Worker Log ---')
      ..writeln(_formatOutput(first.log));
    return _write(logFile, buffer.toString());
  }

  /// The first lines of every log, see [_Header]. What the user can name, like
  /// a test, comes after them.
  StringBuffer _header(String testFile) => StringBuffer()
    ..writeln('File:      $testFile')
    ..writeln('Timestamp: ${now().toUtc().toIso8601String()}');

  String _testBaseName(Declaration test, int occurrence) {
    final filePart = _fileSlug(test.file, maxLength: 40);
    final slug = _slug(test.testName);
    final namePart = slug.length <= 50 ? slug : slug.substring(0, 50);
    final hash = stableHash([test.name, if (occurrence > 0) '$occurrence']);
    return namePart.isEmpty ? '${filePart}_$hash' : '${filePart}__${namePart}_$hash';
  }

  String _tearDownBaseName(String testFile) {
    final filePart = _fileSlug(testFile, maxLength: 50);
    final hash = stableHash(['tearDownAll', testFile]);
    return '${filePart}__tearDownAll_$hash';
  }

  static String _slug(String text) => text.replaceAll(RegExp('[^A-Za-z0-9]+'), '_').replaceAll(RegExp(r'^_|_$'), '');

  /// Keeps the end of a long path, the name of the file.
  static String _fileSlug(String file, {required int maxLength}) {
    final slug = _slug(file.endsWith('.dart') ? file.substring(0, file.length - 5) : file);
    return slug.length <= maxLength ? slug : slug.substring(slug.length - maxLength);
  }

  static String _formatOutput(String? output) {
    final trimmed = output?.trimRight() ?? '';
    return trimmed.isEmpty ? '(none)' : trimmed;
  }

  static String _rerunCommand(String file, String name) {
    final path = RegExp(r'^[\w./\\-]+$').hasMatch(file) ? file : _quoted(file);
    return name.isEmpty ? 'hottest $path' : 'hottest $path -n ${_quoted(name)}';
  }

  static String _quoted(String text) => "'${text.replaceAll("'", r"'\''")}'";

  static String _displayPath(String path) => path.replaceAll(r'\', '/');

  /// Returns the display path of [file]. Prints [content] and returns null
  /// when it can't be written, so the errors in it are not lost.
  static String? _write(File file, String content) {
    // Another hottest can read it right now, see _deleteLogs.
    final temporary = File('${file.path}.$pid.tmp');
    try {
      file.parent.createSync(recursive: true);
      temporary.writeAsStringSync(content);
      try {
        temporary.renameSync(file.path);
      } on FileSystemException {
        // Windows does not replace a file that someone reads.
        file.writeAsStringSync(content);
        _deleteQuietly(temporary);
      }
      return _displayPath(file.path);
    } on FileSystemException catch (error) {
      _deleteQuietly(temporary);
      // What is there now is old.
      _deleteQuietly(file);
      warn('Could not write ${_displayPath(file.path)}: $error\n$content');
      return null;
    }
  }

  static void _deleteQuietly(File file) {
    try {
      if (file.existsSync()) {
        file.deleteSync();
      }
    } on FileSystemException {
      // Another process or OS lock; ignore.
    }
  }
}

/// What the first lines of a log say.
class _Header {
  _Header._(this.file, {required this.writtenAt, required this.isOfTest});

  static final _file = RegExp(r'^File: {6}(.+)$', multiLine: true);

  static final _timestamp = RegExp(r'^File: .*\nTimestamp: (.*)\n');

  /// Older versions had the test before the file.
  static final _test = RegExp(r'^(File: .*\n)?(Timestamp: .*\n)?Test: ');

  /// Null when [log] is none of hottest.
  static _Header? of(String log) {
    // The first such line, a test name or an error can have one too.
    final file = _file.firstMatch(log)?.group(1);
    if (file == null) {
      return null;
    }
    final timestamp = _timestamp.firstMatch(log)?.group(1) ?? '';
    return _Header._(file, writtenAt: DateTime.tryParse(timestamp), isOfTest: _test.hasMatch(log));
  }

  final String file;

  /// More precise than the time of the file, which has whole seconds only on
  /// Windows. Null in a log of an older version.
  final DateTime? writtenAt;

  /// False for a `setUpAll` or `tearDownAll`.
  final bool isOfTest;
}

/// For each of [names], how many before it are the same. A file can declare
/// several tests with one name.
List<int> nameOccurrences(List<String> names) {
  final seen = <String, int>{};
  return [for (final name in names) seen.update(name, (count) => count + 1, ifAbsent: () => 0)];
}

/// Tells tests with the same [name] apart, see [nameOccurrences]. Not to show.
String testKey(String name, int occurrence) => occurrence == 0 ? name : '$name\u0000$occurrence';
