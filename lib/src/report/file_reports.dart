import 'dart:io';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/run/hook_result.dart';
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
    outcome: switch (hook) {
      HookResult(failed: true) => TestOutcome.failed,
      HookResult(flaky: true) => TestOutcome.flaky,
      _ => TestOutcome.passed,
    },
    duration: hook.duration,
    errors: hook.errors.toList(),
    output: hook.output.toString(),
    url: hookLocations[(hook.file, hook.name)]?.url,
    line: hookLocations[(hook.file, hook.name)]?.line,
    column: hookLocations[(hook.file, hook.name)]?.column,
  );
  // Hook events arrive in worker order. Seed suites from the declared test
  // order so a slow setup cannot move its file around in JSON or JUnit.
  final ordered = results.entries.toList()..sort((a, b) => a.key.compareTo(b.key));
  final suites = <String, List<TestRecord>>{};
  for (final entry in ordered) {
    suites[declarations[entry.key].file] ??= [];
  }
  final records = [
    for (final hook in hooks.where((h) => h.setup)) record(hook),
    for (final MapEntry(key: index, value: result) in ordered)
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
  ];
  for (final entry in records) {
    (suites[entry.file] ??= []).add(entry);
  }
  final report = TestReport(suites.values.expand((suite) => suite).toList());
  for (final (:format, :path) in options.fileReporters) {
    File(path)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(format == 'json' ? report.toJsonEvents() : report.toJUnitXml());
  }
}
