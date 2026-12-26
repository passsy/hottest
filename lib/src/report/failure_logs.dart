import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/package_kernels.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/worker_process.dart';

/// Writes per-test failure and recheck logs into `build/hottest/failures/` for
/// interactive terminal runs so failures appear as compact, clickable links
/// above the live view instead of dumping stack traces after the run, and for
/// `--watch`, where the log stays short.
///
/// Keeps the directory tidy: an empty directory means zero failing tests.
class FailureLogs {
  FailureLogs({String? directory, this.now = DateTime.now}) : directory = directory ?? '$outDir/failures';

  /// Where failure log files are written (default `build/hottest/failures`).
  final String directory;

  /// Clock used for timestamps inside log files, replaceable in tests.
  final DateTime Function() now;

  /// Empties [directory] and ensures it exists so an empty folder signals no
  /// current failures.
  void clearAll() {
    final dir = Directory(directory);
    if (dir.existsSync()) {
      for (final entity in dir.listSync()) {
        if (entity is File && entity.path.endsWith('.log')) {
          _deleteQuietly(entity);
        }
      }
    } else {
      dir.createSync(recursive: true);
    }
  }

  /// Removes any failure and recheck logs for the test [fullName].
  void clearTest(String fullName) {
    final base = _testBaseName(fullName);
    _deleteQuietly(File('$directory/$base.log'));
    _deleteQuietly(File('$directory/$base.recheck.log'));
  }

  /// Removes any `tearDownAll` failure or crash log for [testFile].
  void clearTearDown(String testFile) {
    _deleteQuietly(File('$directory/${_tearDownBaseName(testFile)}.log'));
  }

  /// Deletes log files that do not belong to any currently declared test in
  /// [names] (e.g. after a test was renamed or removed in `--watch`).
  void retainTests(Iterable<String> names) {
    final dir = Directory(directory);
    if (!dir.existsSync()) {
      return;
    }
    final keep = <String>{};
    for (final fullName in names) {
      final base = _testBaseName(fullName);
      keep
        ..add('$base.log')
        ..add('$base.recheck.log')
        ..add('${_tearDownBaseName(splitTestName(fullName).$1)}.log');
    }
    for (final entity in dir.listSync()) {
      if (entity is File && entity.path.endsWith('.log')) {
        if (!keep.contains(baseName(entity.path))) {
          _deleteQuietly(entity);
        }
      }
    }
  }

  /// Writes the primary failure log for [fullName] and removes any stale
  /// recheck log from an earlier run. Returns the display path (e.g.
  /// `build/hottest/failures/...log`).
  String writeFailure({
    required String fullName,
    required TestResult result,
    required Isolation isolation,
    required bool flutter,
  }) {
    final (file, name) = splitTestName(fullName);
    final base = _testBaseName(fullName);
    _deleteQuietly(File('$directory/$base.recheck.log'));
    final logFile = File('$directory/$base.log');
    final unit = flutter ? 'engine' : 'isolate';
    final buffer = StringBuffer()
      ..writeln('Test:      ${testLabel(fullName)}')
      ..writeln('File:      $file')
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
    _write(logFile, buffer.toString());
    return _displayPath(logFile.path);
  }

  /// Writes the separate recheck log for [fullName] after an `Isolation.file`
  /// replay in a fresh engine/isolate. Returns the display path.
  ///
  /// When it failed with the errors of the [original] run, that log says so
  /// instead, a second one would tell nothing new.
  String writeRecheck({
    required String fullName,
    required TestResult retry,
    required bool flutter,
    required bool becameFlaky,
    required bool passedAlone,
    TestResult? original,
    String? diagnosis,
    List<String> differingSettings = const [],
  }) {
    final (file, name) = splitTestName(fullName);
    final base = _testBaseName(fullName);
    final originalPath = _displayPath('$directory/$base.log');
    final log = File('$directory/$base.log');
    final isSame = retry.errors.isNotEmpty && retry.errors.join('\n') == original?.errors.join('\n');
    if (isSame && log.existsSync()) {
      const status = 'Status:    FAILED';
      _write(log, log.readAsStringSync().replaceFirst('$status\n', '$status, and failed again when run alone\n'));
      return originalPath;
    }
    final logFile = File('$directory/$base.recheck.log');
    final unit = flutter ? 'engine' : 'isolate';
    final status = becameFlaky
        ? 'FLAKY (passed on recheck)'
        : passedAlone
        ? 'PASSED ALONE (possible state leak)'
        : 'FAILED ON RECHECK';
    final buffer = StringBuffer()
      ..writeln('Test:      ${testLabel(fullName)}')
      ..writeln('File:      $file')
      ..writeln('Status:    $status')
      ..writeln('Duration:  ${formatDuration(Duration(milliseconds: retry.ms))}')
      ..writeln('Isolation: fresh $unit')
      ..writeln('Original:  $originalPath')
      ..writeln('Timestamp: ${now().toIso8601String()}')
      ..writeln('Rerun:     ${_rerunCommand(file, name)}');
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
    _write(logFile, buffer.toString());
    return _displayPath(logFile.path);
  }

  /// Writes a `tearDownAll` failure log for [testFile] and returns its display
  /// path.
  String writeTearDownFailure({required String testFile, required List<String> errors}) {
    final logFile = File('$directory/${_tearDownBaseName(testFile)}.log');
    final buffer = StringBuffer()
      ..writeln('File:      $testFile')
      ..writeln('Phase:     tearDownAll')
      ..writeln('Status:    FAILED')
      ..writeln('Timestamp: ${now().toIso8601String()}')
      ..writeln('Rerun:     hottest $testFile')
      ..writeln()
      ..writeln('--- Errors ---')
      ..writeln(errors.isEmpty ? '(none)' : errors.join('\n\n').trimRight());
    _write(logFile, buffer.toString());
    return _displayPath(logFile.path);
  }

  /// Writes a `tearDownAll` worker crash log for [testFile] and returns its
  /// display path.
  String writeTearDownCrash({required String testFile, required List<TearDownCrash> crashes}) {
    final logFile = File('$directory/${_tearDownBaseName(testFile)}.log');
    final first = crashes.first;
    final times = crashes.length == 1 ? '' : ' (${crashes.length} times)';
    final buffer = StringBuffer()
      ..writeln('File:      $testFile')
      ..writeln('Phase:     tearDownAll')
      ..writeln('Status:    WORKER CRASHED (exit code ${first.exitCode})$times')
      ..writeln('Note:      The results of its tests stand.')
      ..writeln('Timestamp: ${now().toIso8601String()}')
      ..writeln('Rerun:     hottest $testFile')
      ..writeln()
      ..writeln('--- Worker Log ---')
      ..writeln(_formatOutput(first.log));
    _write(logFile, buffer.toString());
    return _displayPath(logFile.path);
  }

  String _testBaseName(String fullName) {
    final (file, name) = splitTestName(fullName);
    final filePart = _slug(file.endsWith('.dart') ? file.substring(0, file.length - 5) : file, maxLength: 40);
    final namePart = _slug(name, maxLength: 50);
    final hash = stableHash([fullName]).substring(0, 6);
    return namePart.isEmpty ? '${filePart}_$hash' : '${filePart}__${namePart}_$hash';
  }

  String _tearDownBaseName(String testFile) {
    final filePart = _slug(
      testFile.endsWith('.dart') ? testFile.substring(0, testFile.length - 5) : testFile,
      maxLength: 50,
    );
    final hash = stableHash(['tearDownAll', testFile]).substring(0, 6);
    return '${filePart}__tearDownAll_$hash';
  }

  static String _slug(String text, {required int maxLength}) {
    final cleaned = text.replaceAll(RegExp('[^A-Za-z0-9]+'), '_').replaceAll(RegExp('^_+|_+\$'), '');
    if (cleaned.length <= maxLength) {
      return cleaned;
    }
    return cleaned.substring(0, maxLength).replaceAll(RegExp(r'_+$'), '');
  }

  static String _formatOutput(String? output) {
    final trimmed = output?.trimRight() ?? '';
    return trimmed.isEmpty ? '(none)' : trimmed;
  }

  static String _rerunCommand(String file, String name) {
    if (name.isEmpty) {
      return 'hottest $file';
    }
    final escaped = name.replaceAll("'", r"'\''");
    return "hottest $file -n '$escaped'";
  }

  static String _displayPath(String path) => path.replaceAll(r'\', '/');

  static void _write(File file, String content) {
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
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
