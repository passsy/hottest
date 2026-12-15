import 'dart:io';

import 'package:hottest/src/coverage.dart';
import 'package:test/test.dart';
import 'package:vm_service/vm_service.dart';

SourceReport _report(String uri, {List<int> hits = const [], List<int> misses = const []}) {
  return SourceReport(
    ranges: [
      SourceReportRange(
        scriptIndex: 0,
        startPos: 0,
        endPos: 1,
        compiled: true,
        coverage: SourceReportCoverage(hits: hits, misses: misses),
      ),
    ],
    scripts: [ScriptRef(id: 'script', uri: uri)],
  );
}

void main() {
  group('coverage directives', () {
    Future<String> render(String source) async {
      final dir = Directory('.dart_tool').createTempSync('coverage_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path.replaceAll('\\', '/')}/source.dart';
      File(path).writeAsStringSync(source);
      final coverage = LineCoverage()
        ..add(_report(path, hits: [1, 2, 4], misses: [3, 5, 6]), (uri) => uri)
        ..add(_report(path, hits: [1, 3, 5], misses: [2, 4, 6]), (uri) => uri);
      return (await coverage.toLcov()).replaceAll(path, 'source.dart');
    }

    test('removes hits and misses including both range boundaries before computing totals', () async {
      final result = await render('''
keep();
hit(); //coverage:ignore-line
hit(); /// coverage:ignore-start
hit();
hit(); // coverage:ignore-end
miss();
''');
      expect(result, 'SF:source.dart\nDA:1,2\nDA:6,0\nLF:2\nLH:1\nend_of_record\n');
    });

    test('accepts whitespace, doc comments and word suffixes but rejects punctuation and block comments', () async {
      final result = await render('''
hit(); ///\tcoverage:ignore-line reason 123
hit(); // coverage:ignore-line_extra
hit(); // coverage:ignore-line reason!
hit(); /* coverage:ignore-line */
hit(); // coverage: ignore-line
miss(); // coverage:ignore-line
''');
      expect(result, 'SF:source.dart\nDA:3,1\nDA:4,1\nDA:5,1\nLF:3\nLH:3\nend_of_record\n');
    });

    test('ignore-file anywhere overrides even malformed ranges', () async {
      expect(
        await render('// coverage:ignore-end\n//coverage:ignore-start\n/// coverage:ignore-file generated'),
        isEmpty,
      );
    });

    for (final (source, message) in [
      ('// coverage:ignore-end', 'unmatched coverage:ignore-end'),
      ('// coverage:ignore-start', 'has no matching coverage:ignore-end'),
      ('// coverage:ignore-start\n// coverage:ignore-start', 'before previous coverage:ignore-start ended'),
    ]) {
      test('reports $message with the source location', () async {
        await expectLater(
          render(source),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              allOf(contains(message), contains('source.dart:')),
            ),
          ),
        );
      });
    }
  });

  test('a line is hit when any worker ran it', () async {
    final coverage = LineCoverage()
      ..add(_report('package:app/a.dart', hits: [1], misses: [2, 3]), (uri) => 'lib/a.dart')
      ..add(_report('package:app/a.dart', hits: [1, 2], misses: [3]), (uri) => 'lib/a.dart');
    expect(await coverage.toLcov(), 'SF:lib/a.dart\nDA:1,2\nDA:2,1\nDA:3,0\nLF:3\nLH:2\nend_of_record\n');
  });

  test('leaves out scripts without a path', () async {
    final coverage = LineCoverage()..add(_report('package:flutter/a.dart', hits: [1]), (uri) => null);
    expect(await coverage.toLcov(), isEmpty);
  });

  test('coverageDiff keeps only lines newly hit after a snapshot', () async {
    final before = _report('package:app/a.dart', hits: [1], misses: [2, 3]);
    final after = _report('package:app/a.dart', hits: [1, 2], misses: [3]);
    final coverage = LineCoverage()
      ..add(before, (uri) => 'lib/a.dart')
      ..add(coverageDiff(before, after), (uri) => 'lib/a.dart');
    expect(await coverage.toLcov(), 'SF:lib/a.dart\nDA:1,1\nDA:2,1\nDA:3,0\nLF:3\nLH:2\nend_of_record\n');
  });
}
