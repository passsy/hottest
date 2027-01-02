/// Line coverage from the VM service, merged across workers and written as
/// lcov, like `flutter test --coverage`.
library;

import 'package:coverage/coverage.dart';
import 'package:vm_service/vm_service.dart';

class LineCoverage {
  /// Hits per line per file. A line no worker ran has 0.
  final Map<String, Map<int, int>> _hits = {};

  /// Adds a coverage [report] of one isolate.
  ///
  /// [pathOf] maps a script URI to the path lcov names it by, or null to
  /// leave the script out.
  void add(SourceReport report, String? Function(String scriptUri) pathOf) {
    final scripts = report.scripts ?? const [];
    for (final range in report.ranges ?? const <SourceReportRange>[]) {
      final coverage = range.coverage;
      final scriptIndex = range.scriptIndex;
      if (coverage == null || scriptIndex == null) {
        continue;
      }
      final uri = scripts[scriptIndex].uri;
      final path = uri == null ? null : pathOf(uri);
      if (path == null) {
        continue;
      }
      final lines = _hits.putIfAbsent(path, () => {});
      for (final line in coverage.hits ?? const <int>[]) {
        lines[line] = (lines[line] ?? 0) + 1;
      }
      for (final line in coverage.misses ?? const <int>[]) {
        lines.putIfAbsent(line, () => 0);
      }
    }
  }

  /// Applies the same ignore directives as Flutter once per merged source.
  ///
  /// Many reports can share one [resolver] and [ignoredLines] cache.
  Future<String> toLcov({Resolver? resolver, Map<String, List<List<int>>?>? ignoredLines}) async {
    final sources = {for (final entry in _hits.entries) Uri.base.resolve(entry.key).toString(): HitMap(entry.value)};
    final filtered = sources.filterIgnored(
      ignoredLinesInFilesCache: ignoredLines ?? {},
      resolver: resolver ?? await Resolver.create(),
    );
    final buffer = StringBuffer();
    for (final path in _hits.keys.toList()..sort()) {
      final lines = filtered[Uri.base.resolve(path).toString()]?.lineHits;
      if (lines == null) continue;
      final sorted = lines.keys.toList()..sort();
      buffer.writeln('SF:$path');
      for (final line in sorted) {
        buffer.writeln('DA:$line,${lines[line]}');
      }
      buffer
        ..writeln('LF:${lines.length}')
        ..writeln('LH:${lines.values.where((hits) => hits > 0).length}')
        ..writeln('end_of_record');
    }
    return buffer.toString();
  }
}

/// Returns a [SourceReport] containing only the line hits present in [after]
/// that were not yet hit in [before], keeping [after]'s misses intact.
///
/// Used when a warm worker runs a passing retry after its initial coverage
/// has already been collected, so earlier hits are not double-counted.
SourceReport coverageDiff(SourceReport before, SourceReport after) {
  final hitBefore = <String, Set<int>>{};
  final beforeScripts = before.scripts ?? const [];
  for (final range in before.ranges ?? const <SourceReportRange>[]) {
    final hits = range.coverage?.hits;
    final scriptIndex = range.scriptIndex;
    if (hits == null || scriptIndex == null) {
      continue;
    }
    final uri = beforeScripts[scriptIndex].uri;
    if (uri != null) {
      (hitBefore[uri] ??= {}).addAll(hits);
    }
  }
  final afterScripts = after.scripts ?? const [];
  final diffRanges = <SourceReportRange>[];
  for (final range in after.ranges ?? const <SourceReportRange>[]) {
    final coverage = range.coverage;
    final scriptIndex = range.scriptIndex;
    if (coverage == null || scriptIndex == null) {
      continue;
    }
    final uri = afterScripts[scriptIndex].uri;
    final previous = uri == null ? const <int>{} : (hitBefore[uri] ?? const <int>{});
    final newHits = [
      for (final line in coverage.hits ?? const <int>[])
        if (!previous.contains(line)) line,
    ];
    final misses = coverage.misses ?? const <int>[];
    if (newHits.isNotEmpty || misses.isNotEmpty) {
      diffRanges.add(
        SourceReportRange(
          scriptIndex: scriptIndex,
          startPos: range.startPos,
          endPos: range.endPos,
          compiled: range.compiled,
          coverage: SourceReportCoverage(hits: newHits, misses: misses),
        ),
      );
    }
  }
  return SourceReport(scripts: afterScripts, ranges: diffRanges);
}
