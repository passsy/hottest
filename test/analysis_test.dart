import 'dart:io';

import 'package:hottest/src/analysis.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  final dartSdk = File(Platform.resolvedExecutable).parent.parent.path;
  final dartVersion = File('$dartSdk/version').readAsStringSync().trim();
  final helperSource = File('tool/analysis_helper.dart').readAsStringSync();

  setUp(() => temp = Directory.systemTemp.createTempSync('hottest_analysis_'));
  tearDown(() => temp.deleteSync(recursive: true));

  Analysis analysisWith(String packageConfig, {String? dart}) {
    final analysis = Analysis(
      dart: dart ?? Platform.resolvedExecutable,
      dartVersion: dartVersion,
      packageConfig: packageConfig,
      helperSource: helperSource,
      cacheDirectory: '${temp.path}/cache',
    );
    addTearDown(analysis.close);
    return analysis;
  }

  String write(String name, String content) => (File('${temp.path}/$name')..writeAsStringSync(content)).path;

  test('answers with the analyzer of the project', () async {
    final analysis = analysisWith('.dart_tool/package_config.json');

    final initializers = await analysis.changedInitializers(before: 'final a = 1;', after: 'final a = 2;');
    expect(analysis.problem, isNull);
    expect(analysis.analyzer, matches(RegExp(r'^analyzer \d+\.\d+\.\d+.* of the project$')));
    expect(await analysis.fileMetadata("@t.Tags(['slow']) library; import 'test.dart' as t;"), {
      'tags': ['slow'],
    });
    expect(initializers.changed, ['a']);
    expect(initializers.parses, isTrue);
    expect((await analysis.changedInitializers(before: null, after: 'final a = ;')).parses, isFalse);
  });

  test('compiles the helper once, the next analysis starts from its kernel', () async {
    await analysisWith(
      '.dart_tool/package_config.json',
    ).changedInitializers(before: 'final a = 1;', after: 'final a = 1;');
    final kernels = Directory('${temp.path}/cache').listSync().where((it) => it.path.endsWith('.dill')).toList();
    expect(kernels, hasLength(1));
    final modified = File(kernels.single.path).lastModifiedSync();

    final again = analysisWith('.dart_tool/package_config.json');
    await again.changedInitializers(before: 'final a = 1;', after: 'final a = 1;');
    expect(again.problem, isNull);
    expect(File(kernels.single.path).lastModifiedSync(), modified);
  });

  test('a project without an analyzer gets one of its own', () async {
    final config = write('package_config.json', '{"configVersion": 2, "packages": []}');
    final analysis = analysisWith(config);

    final initializers = await analysis.changedInitializers(before: 'final a = 1;', after: 'final a = 2;');

    expect(analysis.problem, isNull);
    expect(analysis.analyzer, startsWith('analyzer '));
    expect(analysis.analyzer, isNot(contains('of the project')));
    expect(initializers.changed, ['a']);
    expect(initializers.parses, isTrue);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('without an analyzer every answer keeps the tests correct', () async {
    final analysis = analysisWith('.dart_tool/package_config.json', dart: '${temp.path}/no_dart');

    expect((await analysis.changedInitializers(before: 'final a = 1;', after: 'final a = 1;')).parses, isNull);
    expect(await analysis.fileMetadata('@Skip() library;'), isNull);
    expect(analysis.problem, isNotNull);
  });

  test('a helper that Ctrl+C ended gives no answer, instead of an error that ends hottest', () async {
    // Reads no more, but has not exited yet.
    final dart = write('dart', '''
#!/bin/sh
[ "\$1" = compile ] && exec "${Platform.resolvedExecutable}" "\$@"
exec 0<&-
touch "${temp.path}/closed"
sleep 0.5
exit 130
''');
    Process.runSync('chmod', ['+x', dart]);
    final analysis = analysisWith('.dart_tool/package_config.json', dart: dart)..warmUp();
    while (!File('${temp.path}/closed').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    expect((await analysis.changedInitializers(before: 'final a = 1;', after: 'final a = 2;')).parses, isNull);
    expect(analysis.problem, contains('exited with 130'));
  }, testOn: 'posix');
}
