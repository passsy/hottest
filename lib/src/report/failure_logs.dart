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
/// The sessions of a project share the directory, each leaves the logs of the
/// tests it does not cover alone.
class FailureLogs {
  FailureLogs({String? directory, this.now = DateTime.now, this.covers = _coversAll})
    : directory = directory ?? '$outDir/failures';

  /// Where failure log files are written (default `build/hottest/failures`).
  final String directory;

  /// Clock used for timestamps inside log files, replaceable in tests.
  final DateTime Function() now;

  /// Whether the logs of a test file belong to this run.
  final bool Function(String testFile) covers;

  static bool _coversAll(String testFile) => true;

  /// Deletes the logs of all test files that this run [covers], also of those
  /// that are gone, and ensures that [directory] exists.
  void clearAll() {
    try {
      Directory(directory).createSync(recursive: true);
    } on FileSystemException catch (error) {
      warn('Could not create $directory: $error');
    }
    _deleteLogs((_) => true);
  }

  /// Removes any failure and recheck logs for the test [test], the one at
  /// [occurrence] of those with that name, see [nameOccurrences].
  void clearTest(Declaration test, {int occurrence = 0}) {
    if (!covers(test.file)) {
      return;
    }
    final base = _testBaseName(test, occurrence);
    _deleteQuietly(File('$directory/$base.log'));
    _deleteQuietly(File('$directory/$base.recheck.log'));
  }

  /// Removes any `tearDownAll` failure log for [testFile].
  void clearTearDownFailure(String testFile) {
    if (!covers(testFile)) {
      return;
    }
    _deleteQuietly(File('$directory/${_tearDownBaseName(testFile)}.log'));
  }

  /// Removes any `tearDownAll` crash log for [testFile].
  void clearTearDownCrash(String testFile) {
    if (!covers(testFile)) {
      return;
    }
    _deleteQuietly(File('$directory/${_tearDownBaseName(testFile)}.crash.log'));
  }

  /// Deletes the logs of test files that this run [covers] which do not belong
  /// to any currently declared test in [declarations] (e.g. after a test was renamed or removed in `--watch`).
  void retainTests(List<Declaration> declarations) {
    final keep = <String>{};
    final occurrences = nameOccurrences([for (final test in declarations) test.name]);
    for (final (index, test) in declarations.indexed) {
      final base = _testBaseName(test, occurrences[index]);
      final tearDownBase = _tearDownBaseName(test.file);
      keep
        ..add('$base.log')
        ..add('$base.recheck.log')
        ..add('$tearDownBase.log')
        ..add('$tearDownBase.crash.log');
    }
    _deleteLogs((name) => !keep.contains(name));
  }

  void _deleteLogs(bool Function(String name) shouldDelete) {
    try {
      final dir = Directory(directory);
      if (!dir.existsSync()) {
        return;
      }
      for (final entity in dir.listSync()) {
        if (entity is File && entity.path.endsWith('.log') && shouldDelete(baseName(entity.path)) && _isOwn(entity)) {
          _deleteQuietly(entity);
        }
      }
    } on FileSystemException catch (error) {
      warn('Could not remove old logs from $directory: $error');
    }
  }

  bool _isOwn(File log) {
    if (identical(covers, _coversAll)) {
      return true;
    }
    try {
      // The first such line, a test name or an error can have one too.
      final file = RegExp('^File: +(.+)\$', multiLine: true).firstMatch(log.readAsStringSync())?.group(1);
      return file == null || covers(file);
    } on FileSystemException {
      // Another session just deleted it.
      return false;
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
    if (!covers(test.file)) {
      return null;
    }
    final (file, name) = (test.file, test.testName);
    final base = _testBaseName(test, occurrence);
    _deleteQuietly(File('$directory/$base.recheck.log'));
    final logFile = File('$directory/$base.log');
    final unit = flutter ? 'engine' : 'isolate';
    final buffer = StringBuffer()
      ..writeln('File:      $file')
      ..writeln('Test:      $file "$name"')
      ..writeln('Status:    FAILED')
      ..writeln('Duration:  ${formatDuration(Duration(milliseconds: result.ms))}')
      ..writeln('Isolation: ${isolation.name} ($unit)');
    if (result.worker case final worker?) {
      buffer.writeln('Worker:    $worker');
    }
    buffer
      ..writeln('Timestamp: ${now().toIso8601String()}')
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
    if (!covers(test.file)) {
      return null;
    }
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
    final buffer = StringBuffer()
      ..writeln('File:      $file')
      ..writeln('Test:      $file "$name"')
      ..writeln('Status:    $status')
      ..writeln('Duration:  ${formatDuration(Duration(milliseconds: retry.ms))}')
      ..writeln('Isolation: fresh $unit');
    if (original.existsSync()) {
      buffer.writeln('Original:  ${_displayPath(original.path)}');
    }
    buffer
      ..writeln('Timestamp: ${now().toIso8601String()}')
      // Alone it passes, only the whole file shows the failure.
      ..writeln('Rerun:     ${_rerunCommand(file, passedAlone ? '' : name)}');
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

  /// Writes a `tearDownAll` failure log for [testFile] and returns its display
  /// path, or null when it could not be written and was printed instead.
  String? writeTearDownFailure({required String testFile, required List<String> errors}) {
    if (!covers(testFile)) {
      return null;
    }
    final logFile = File('$directory/${_tearDownBaseName(testFile)}.log');
    final buffer = StringBuffer()
      ..writeln('File:      $testFile')
      ..writeln('Phase:     tearDownAll')
      ..writeln('Status:    FAILED')
      ..writeln('Timestamp: ${now().toIso8601String()}')
      ..writeln('Rerun:     ${_rerunCommand(testFile, '')}')
      ..writeln()
      ..writeln('--- Errors ---')
      ..writeln(errors.isEmpty ? '(none)' : errors.join('\n\n').trimRight());
    return _write(logFile, buffer.toString());
  }

  /// Writes a `tearDownAll` worker crash log for [testFile] and returns its
  /// display path, or null when it could not be written and was printed instead.
  String? writeTearDownCrash({required String testFile, required List<TearDownCrash> crashes}) {
    if (!covers(testFile)) {
      return null;
    }
    final logFile = File('$directory/${_tearDownBaseName(testFile)}.crash.log');
    final first = crashes.first;
    final times = crashes.length == 1 ? '' : ' (${crashes.length} times)';
    final buffer = StringBuffer()
      ..writeln('File:      $testFile')
      ..writeln('Phase:     tearDownAll')
      ..writeln('Status:    WORKER CRASHED (exit code ${first.exitCode})$times')
      ..writeln('Note:      The results of its tests stand.')
      ..writeln('Timestamp: ${now().toIso8601String()}')
      ..writeln('Rerun:     ${_rerunCommand(testFile, '')}')
      ..writeln()
      ..writeln('--- Worker Log ---')
      ..writeln(_formatOutput(first.log));
    return _write(logFile, buffer.toString());
  }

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
    // Another session looks for the File: line before it deletes a log.
    final temporary = File('${file.path}.$pid.tmp');
    try {
      file.parent.createSync(recursive: true);
      temporary.writeAsStringSync(content);
      temporary.renameSync(file.path);
      return _displayPath(file.path);
    } on FileSystemException catch (error) {
      _deleteQuietly(temporary);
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

/// For each of [names], how many before it are the same. A file can declare
/// several tests with one name.
List<int> nameOccurrences(List<String> names) {
  final seen = <String, int>{};
  return [for (final name in names) seen.update(name, (count) => count + 1, ifAbsent: () => 0)];
}

/// Tells tests with the same [name] apart, see [nameOccurrences]. Not to show.
String testKey(String name, int occurrence) => occurrence == 0 ? name : '$name\u0000$occurrence';
