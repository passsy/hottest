// Fetches about ten analyzers, CI runs it on Linux only.
@Tags(['analyzer-versions'])
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:hottest/src/analysis.dart';
import 'package:test/test.dart';

import '../tool/check_analyzer_versions.dart';

/// The analyzer the project under test brings is the one the helper compiles
/// with, so it has to compile with each, and answer like the newest.
///
/// Each major version, their AST differs: 8 and 9 have a `namePart` that
/// throws, 10 moved the names of classes there, 11 and 12 keep the name of
/// an extension type in its `primaryConstructor`, 12 is the last with
/// `NamedExpression`, 13 brought `NamedArgument`.
const _versions = ['^6.4.0', '^7.0.0', '^8.0.0', '^9.0.0', '^10.0.0', '^11.0.0', '^12.0.0', '^13.0.0', '^14.0.0'];

void main() {
  for (final version in _versions) {
    test('the helper compiles with analyzer $version and answers like the newest', () async {
      expect(await checkAnalyzerVersion(version, dart: Platform.resolvedExecutable), isNull);
    });
  }

  test('analyzer 5 can not read an extension type and says so, so watch restarts', () async {
    expect(
      await checkAnalyzerVersion('^5.0.0', dart: Platform.resolvedExecutable),
      allOf(contains('changedInitializers extension type'), contains('"parses":false'), isNot(contains('members'))),
    );
  });

  test('with analyzer 4, whose names are no tokens, the helper does not compile', () async {
    expect(await checkAnalyzerVersion('^4.0.0', dart: Platform.resolvedExecutable), startsWith('does not compile'));
  });

  test('a project with an analyzer the helper does not compile with gets one of its own', () async {
    final temp = Directory.systemTemp.createTempSync('hottest_old_analyzer_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final project = Directory('${temp.path}/project')..createSync();
    File('${project.path}/pubspec.yaml').writeAsStringSync('''
name: old
publish_to: none
environment:
  sdk: '>=3.0.0 <4.0.0'
dependencies:
  analyzer: ^4.0.0
''');
    var pubGet = await Process.run(Platform.resolvedExecutable, [
      'pub',
      'get',
      '--offline',
    ], workingDirectory: project.path);
    if (pubGet.exitCode != 0) {
      pubGet = await Process.run(Platform.resolvedExecutable, ['pub', 'get'], workingDirectory: project.path);
    }
    expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');
    final dartSdk = File(Platform.resolvedExecutable).parent.parent.path;
    final analysis = Analysis(
      dart: Platform.resolvedExecutable,
      dartVersion: File('$dartSdk/version').readAsStringSync().trim(),
      packageConfig: '${project.path}/.dart_tool/package_config.json',
      helperSource: File('tool/analysis_helper.dart').readAsStringSync(),
      cacheDirectory: '${temp.path}/cache',
    );
    addTearDown(analysis.close);
    final file = File('${temp.path}/a_test.dart')
      ..writeAsStringSync("void main() { final calls = <int>[]; test('a', () => calls.add(1)); }");

    final setUps = await analysis.sharedSetUps([file.path]);

    expect(analysis.problem, isNull);
    expect(analysis.analyzer, isNot(startsWith('analyzer 4.')));
    expect(setUps[file.path]!.description, startsWith('calls '));
    // The next run goes to its own analyzer right away.
    expect(Directory('${temp.path}/cache').listSync().where((it) => it.path.endsWith('.failed')), hasLength(1));
  });
}
