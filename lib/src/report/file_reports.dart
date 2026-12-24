import 'dart:io';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/test_report.dart';

/// Writes the results to every `--file-reporter`.
void writeFileReports(
  Options options,
  List<Declaration> declarations,
  Map<int, TestResult> results,
  Map<String, String> broken, {
  required bool flutter,
  Map<String, List<String>> tearDownFailures = const {},
}) {
  if (options.fileReporters.isEmpty) {
    return;
  }
  final names = [for (final declaration in declarations) declaration.name];
  final report = TestReport([
    for (final MapEntry(key: index, value: result) in results.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
      () {
        final declaration = declarations[index];
        final [file, ...name] = declaration.name.split(' ');
        return TestRecord(
          file: file,
          name: name.join(' '),
          outcome: result.outcome,
          duration: Duration(milliseconds: result.ms),
          url: declaration.url,
          line: declaration.line,
          column: declaration.column,
          errors: result.errors,
          output: result.output,
          flakyStatement: result.outcome == TestOutcome.flaky ? flakyStatement(names, result, flutter: flutter) : null,
        );
      }(),
    for (final MapEntry(key: file, value: output) in broken.entries)
      TestRecord(
        file: file,
        name: 'loading $file',
        outcome: TestOutcome.failed,
        duration: Duration.zero,
        errors: [output],
      ),
    for (final MapEntry(key: file, value: errors) in tearDownFailures.entries)
      TestRecord(
        file: file,
        name: '(tearDownAll)',
        outcome: TestOutcome.failed,
        duration: Duration.zero,
        errors: errors,
      ),
  ]);
  for (final (:format, :path) in options.fileReporters) {
    File(path)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(format == 'json' ? report.toJsonEvents() : report.toJUnitXml());
  }
}
