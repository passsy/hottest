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
    final shared = write('a_test.dart', '''
void main() {
  final events = <String>[];
  test('a', () => events.add('a'));
}
''');
    final alone = write('b_test.dart', "void main() => test('b', () {});");
    final broken = write('c_test.dart', 'void main() {');

    final setUps = await analysis.sharedSetUps([shared, alone, broken]);

    expect(analysis.problem, isNull);
    expect(analysis.analyzer, matches(RegExp(r'^analyzer \d+\.\d+\.\d+.* of the project$')));
    expect(setUps[shared].toString(), '$shared:2 events is created once and changed by the tests');
    expect(setUps[alone], isNull);
    // Its tests stay in one worker.
    expect(setUps[broken]!.description, contains("can't read it"));

    final initializers = await analysis.changedInitializers(before: 'final a = 1;', after: 'final a = 2;');
    expect(initializers.changed, ['a']);
    expect(initializers.parses, isTrue);
    expect((await analysis.changedInitializers(before: null, after: 'final a = ;')).parses, isFalse);
  });

  test('compiles the helper once, the next analysis starts from its kernel', () async {
    await analysisWith('.dart_tool/package_config.json').sharedSetUps(const []);
    final kernels = Directory('${temp.path}/cache').listSync().where((it) => it.path.endsWith('.dill')).toList();
    expect(kernels, hasLength(1));
    final modified = File(kernels.single.path).lastModifiedSync();

    final again = analysisWith('.dart_tool/package_config.json');
    await again.sharedSetUps(const []);
    expect(again.problem, isNull);
    expect(File(kernels.single.path).lastModifiedSync(), modified);
  });

  test('a project without an analyzer gets one of its own', () async {
    final config = write('package_config.json', '{"configVersion": 2, "packages": []}');
    final analysis = analysisWith(config);
    final file = write('a_test.dart', "void main() { final calls = <int>[]; test('a', () => calls.add(1)); }");

    final setUps = await analysis.sharedSetUps([file]);

    expect(analysis.problem, isNull);
    expect(analysis.analyzer, startsWith('analyzer '));
    expect(analysis.analyzer, isNot(contains('of the project')));
    expect(setUps[file]!.description, 'calls is created once and changed by the tests');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('without an analyzer every answer keeps the tests correct', () async {
    final analysis = analysisWith('.dart_tool/package_config.json', dart: '${temp.path}/no_dart');
    final file = write('a_test.dart', "void main() => test('a', () {});");

    expect(await analysis.sharedSetUps([file]), {file: null});
    expect((await analysis.changedInitializers(before: 'final a = 1;', after: 'final a = 1;')).parses, isNull);
    expect(analysis.problem, isNotNull);
  });
}
