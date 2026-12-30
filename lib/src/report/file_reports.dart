import 'dart:io';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/run/hooks.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/test_report.dart';

/// Writes the results to every `--file-reporter`.
void writeFileReports(
  Options options,
  List<Declaration> declarations,
  Map<int, TestResult> results,
  Map<String, String> broken, {
  required bool flutter,
  List<HookResult> hooks = const [],
  HookLocations hookLocations = const {},
}) {
  if (options.fileReporters.isEmpty) {
    return;
  }
  final names = [for (final declaration in declarations) declaration.name];
  TestRecord record(HookResult hook) => TestRecord(
    file: hook.file,
    name: hook.name,
    hook: true,
    outcome: hook.failed
        ? TestOutcome.failed
        : hook.flaky
        ? TestOutcome.flaky
        : TestOutcome.passed,
    duration: hook.duration,
    errors: hook.errors.toList(),
    output: hook.output.toString(),
    url: hookLocations[(hook.file, hook.name)]?.url,
    line: hookLocations[(hook.file, hook.name)]?.line,
    column: hookLocations[(hook.file, hook.name)]?.column,
  );
  final report = TestReport([
    for (final hook in hooks.where((h) => h.setup)) record(hook),
    for (final MapEntry(key: index, value: result) in results.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
      () {
        final declaration = declarations[index];
        return TestRecord(
          file: declaration.file,
          name: declaration.testName,
          outcome: result.outcome,
          duration: Duration(milliseconds: result.ms),
          url: declaration.url,
          line: declaration.line,
          column: declaration.column,
          errors: result.errors,
          output: result.blockedBy == null ? result.output : 'Not run because ${result.blockedBy} failed',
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
    for (final hook in hooks.where((h) => !h.setup)) record(hook),
  ]);
  for (final (:format, :path) in options.fileReporters) {
    File(path)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(format == 'json' ? report.toJsonEvents() : report.toJUnitXml());
  }
}
