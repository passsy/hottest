/// Test results in the formats CI systems and IDEs read.
///
/// [TestReport.toJsonEvents] writes the event protocol of
/// `dart test --reporter json`, which `flutter test --machine` also uses.
/// [TestReport.toJUnitXml] writes JUnit XML.
library;

import 'dart:convert';

/// The results of one run, grouped by test file.
class TestReport {
  TestReport(this.tests);

  /// In the order they are reported.
  final List<TestRecord> tests;

  /// Flaky tests passed in the end, so they are no failures.
  int get failures => tests.where((it) => it.outcome == TestOutcome.failed).length;

  int get skipped => tests.where((it) => it.outcome == TestOutcome.skipped).length;

  Map<String, List<TestRecord>> get _byFile {
    final byFile = <String, List<TestRecord>>{};
    for (final test in tests) {
      byFile.putIfAbsent(test.file, () => []).add(test);
    }
    return byFile;
  }

  /// One JSON object per line, in the `dart test --reporter json` protocol.
  ///
  /// Events are written after the run, so `time` adds up test durations per
  /// file instead of being wall time.
  String toJsonEvents() {
    final lines = <String>[];
    void emit(String type, Map<String, Object?> event, int time) {
      lines.add(jsonEncode({...event, 'type': type, 'time': time}));
    }

    emit('start', {'protocolVersion': '0.1.1', 'runnerVersion': null, 'pid': 0}, 0);
    final byFile = _byFile;
    emit('allSuites', {'count': byFile.length}, 0);
    var nextId = 0;
    var time = 0;
    for (final MapEntry(key: file, value: tests) in byFile.entries) {
      final suiteId = nextId++;
      final groupId = nextId++;
      emit('suite', {
        'suite': {'id': suiteId, 'platform': 'vm', 'path': file},
      }, time);
      emit('group', {
        'group': {
          'id': groupId,
          'suiteID': suiteId,
          'parentID': null,
          'name': '',
          'metadata': _metadata(skipped: false),
          'testCount': tests.where((t) => !t.hook).length,
          'line': null,
          'column': null,
          'url': null,
        },
      }, time);
      for (final test in tests) {
        final testId = nextId++;
        emit('testStart', {
          'test': {
            'id': testId,
            'name': test.name,
            'suiteID': suiteId,
            'groupIDs': [groupId],
            'metadata': _metadata(skipped: test.outcome == TestOutcome.skipped),
            'line': test.line,
            'column': test.column,
            'url': test.url,
          },
        }, time);
        final output = test.output;
        if (output != null && output.isNotEmpty) {
          emit('print', {'testID': testId, 'messageType': 'print', 'message': output}, time);
        }
        if (test.outcome == TestOutcome.flaky) {
          // It passed, the errors of its first run are what a human looks at.
          final message = [test._flakyMessage, ...test.errors].join('\n\n');
          emit('print', {'testID': testId, 'messageType': 'print', 'message': message}, time);
        } else {
          for (final error in test.errors) {
            emit('error', {'testID': testId, 'error': error, 'stackTrace': '', 'isFailure': true}, time);
          }
        }
        time += test.duration.inMilliseconds;
        emit('testDone', {
          'testID': testId,
          'result': test.failed ? 'failure' : 'success',
          'skipped': test.outcome == TestOutcome.skipped,
          'hidden': test.hidden,
        }, time);
      }
    }
    emit('done', {'success': failures == 0}, time);
    return '${lines.join('\n')}\n';
  }

  /// JUnit XML with one `testsuite` per test file.
  String toJUnitXml() {
    // JUnit has no hidden test cases. Keep successful hooks in suite time.
    final visible = tests.where((t) => !t.hidden);
    final buffer = StringBuffer('<?xml version="1.0" encoding="UTF-8"?>\n');
    final total = tests.fold(Duration.zero, (sum, it) => sum + it.duration);
    buffer.writeln(
      '<testsuites tests="${visible.length}" failures="$failures" skipped="$skipped" time="${_seconds(total)}">',
    );
    for (final MapEntry(key: file, value: tests) in _byFile.entries) {
      final report = TestReport(tests);
      final time = tests.fold(Duration.zero, (sum, it) => sum + it.duration);
      buffer.writeln(
        '  <testsuite name="${_xml(file)}" tests="${tests.where((t) => !t.hidden).length}" failures="${report.failures}" '
        'skipped="${report.skipped}" time="${_seconds(time)}">',
      );
      final className = file.replaceAll(RegExp(r'\.dart$'), '').replaceAll('/', '.');
      for (final test in tests) {
        if (test.hidden) continue;
        final location = test.line == null ? '' : ' file="${_xml(file)}" line="${test.line}"';
        buffer.write(
          '    <testcase classname="${_xml(className)}" name="${_xml(test.name)}" '
          'time="${_seconds(test.duration)}"$location',
        );
        final output = test.output;
        final hasBody = test.outcome != TestOutcome.passed || (output != null && output.isNotEmpty);
        if (!hasBody) {
          buffer.writeln('/>');
          continue;
        }
        buffer.writeln('>');
        switch (test.outcome) {
          case TestOutcome.failed:
            final message = test.errors.isEmpty ? 'failed' : test.errors.first.split('\n').first;
            buffer.writeln('      <failure message="${_xml(message)}">${_xml(test.errors.join('\n\n'))}</failure>');
          case TestOutcome.flaky:
            // A pass, with the failure of its first run as Maven Surefire
            // reports a test that passed on a rerun. Other readers skip it.
            buffer.writeln(
              '      <flakyFailure message="${_xml(test._flakyMessage)}">${_xml(test.errors.join('\n\n'))}</flakyFailure>',
            );
          case TestOutcome.skipped:
            buffer.writeln('      <skipped/>');
          case TestOutcome.passed:
            break;
        }
        if (output != null && output.isNotEmpty) {
          buffer.writeln('      <system-out>${_xml(output)}</system-out>');
        }
        buffer.writeln('    </testcase>');
      }
      buffer.writeln('  </testsuite>');
    }
    buffer.writeln('</testsuites>');
    return buffer.toString();
  }
}

enum TestOutcome {
  passed,
  failed,
  skipped,

  /// Failed after other tests in a shared worker and passed alone: it
  /// depends on what earlier tests left behind, or is flaky itself.
  flaky,
}

/// One test and how it ended.
class TestRecord {
  const TestRecord({
    required this.file,
    required this.name,
    required this.outcome,
    required this.duration,
    this.hook = false,
    this.url,
    this.line,
    this.column,
    this.errors = const [],
    this.output,
    this.flakyStatement,
  });

  /// The test file relative to the project, like `test/a_test.dart`.
  final String file;

  /// The full name without the file, groups and test joined by spaces.
  final String name;

  final bool hook;
  final TestOutcome outcome;
  final Duration duration;

  /// Where the file declares the test, when known.
  final String? url;
  final int? line;
  final int? column;

  final List<String> errors;

  /// What the test printed, only kept for failures.
  final String? output;

  /// For a flaky test, what happened: the test it failed after.
  final String? flakyStatement;

  String get _flakyMessage => ['flaky', ?flakyStatement].join(': ');

  bool get hidden => hook && outcome == TestOutcome.passed;

  bool get failed => outcome == TestOutcome.failed;
}

Map<String, Object?> _metadata({required bool skipped}) => {'skip': skipped, 'skipReason': null};

String _seconds(Duration duration) => (duration.inMicroseconds / Duration.microsecondsPerSecond).toStringAsFixed(3);

String _xml(String text) {
  // XML 1.0 can't contain most control characters, even escaped.
  final printable = text.replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '');
  return const HtmlEscape(HtmlEscapeMode(escapeLtGt: true, escapeQuot: true, escapeApos: true)).convert(printable);
}
