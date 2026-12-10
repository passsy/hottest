// Checks that tool/analysis_helper.dart compiles with older analyzers and
// answers like the newest one.
//
// The helper runs with the analyzer of the project under test, which can be
// any version from 6.0 on. This compiles it with each version given, from
// the pub cache, and compares its answers to the ones of this package's
// analyzer.
//
//   dart run tool/check_analyzer_versions.dart 6.4.1 10.2.0 13.3.0 14.7.0
//
// A version that is not in the pub cache is fetched. PUB_CACHE picks
// another pub cache, `--dart=<path>` another Dart to compile and run with.
// test/analysis_helper_versions_test.dart runs it for the versions whose
// API differs.
// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

import 'analysis_helper.dart' as helper;

/// Test files that touch every part of the analysis, by name.
const _samples = {
  'setUpAll': '''
void main() {
  late App app;
  setUpAll(() {
    app = App();
  });
  test('a', () => app.tap());
}
''',
  'reset': '''
void main() {
  late App app;
  var count = 0;
  final events = <String>[];
  setUp(() => app = App());
  tearDown(events.clear);
  addTearDown(() => count = 0);
  test('a', () { app = App(); count++; events.add('a'); });
}
''',
  'leaks': '''
void main() {
  var count = 0;
  final cache = <String, int>{};
  final list = [1];
  test('a', () { count++; cache['a'] = 1; list..add(2)..sort(); });
  test('b', () => expect(count, 0));
}
''',
  'named arguments': '''
void main() {
  final start = DateTime(2025);
  final events = <String>[];
  test('a', () { check(at: start.add(const Duration(seconds: 1))); events.add('a'); }, timeout: Timeout.none);
  testWidgets('b', (tester) async { await tester.pump(duration: start.add(Duration.zero)); });
}
''',
  'groups and shadowing': '''
void main() {
  group('outer', () {
    late Server server;
    setUpAll(() => server = Server());
    group('inner', () {
      final calls = <int>[];
      robotTest('a', (robot) async => calls.add(1));
      test('b', () { final calls = <int>[]; calls.add(2); });
      for (var i = 0; i < 3; i++) {
        test('\$i', () => calls.add(i));
      }
    });
  });
}
''',
  'no main': 'void helper() {}',
  'broken': 'void main() {',
};

/// Before and after a save, for the initializers hot reload keeps.
const _saves = {
  'members': (
    before: '''
const topConst = 1;
final topFinal = 1;
var topVar = 1;
class Holder { static final staticFinal = 1; static const c = 1; final instanceField = 1; }
enum Mode { a; static final fallback = a; }
mixin Mixed { static var counter = 0; }
extension Extended on int { static final zero = 0; }
extension on String { static final unnamed = 0; }
''',
    after: '''
const topConst = 2;
final topFinal = 2;
var topVar = 1;
class Holder { static final staticFinal = 2; static const c = 2; final instanceField = 2; }
enum Mode { a; static final fallback = Mode.a; }
mixin Mixed { static var counter = 1; }
extension Extended on int { static final zero = 1; }
extension on String { static final unnamed = 1; }
''',
  ),
  'extension type': (
    before: 'extension type Meters(int value) { static final one = Meters(1); }',
    after: 'extension type Meters(int value) { static final one = Meters(2); }',
  ),
  'broken': (before: 'final a = 1;', after: 'final a = ;'),
};

Future<void> main(List<String> args) async {
  final dart = args.where((it) => it.startsWith('--dart=')).map((it) => it.substring(7)).lastOrNull ?? 'dart';
  final versions = args.where((it) => !it.startsWith('--')).toList();
  if (versions.isEmpty) {
    stderr.writeln('Usage: dart run tool/check_analyzer_versions.dart [--dart=<dart>] <analyzer version>...');
    exit(64);
  }
  var failed = false;
  for (final version in versions) {
    final problem = await checkAnalyzerVersion(version, dart: dart);
    if (problem == null) {
      print('✓ analyzer $version');
    } else {
      failed = true;
      print('✗ analyzer $version $problem');
    }
  }
  exit(failed ? 1 : 0);
}

/// Compiles the helper with analyzer [version] and returns how its answers
/// differ from the ones of this package's analyzer, null when they don't.
///
/// [dart] compiles and runs it, a version not in the pub cache is fetched.
Future<String?> checkAnalyzerVersion(String version, {String dart = 'dart'}) async {
  final helperFile = File('${_root.path}/tool/analysis_helper.dart');
  final temp = Directory.systemTemp.createTempSync('hottest_analyzer_$version-');
  try {
    final samples = Directory('${temp.path}/samples')..createSync();
    final paths = {
      for (final MapEntry(key: name, value: source) in _samples.entries)
        name: (File('${samples.path}/${name.replaceAll(' ', '_')}_test.dart')..writeAsStringSync(source)).path,
    };
    final requests = [
      {'op': 'sharedSetUps', 'paths': paths.values.toList()},
      for (final save in _saves.values) {'op': 'changedInitializers', 'before': save.before, 'after': save.after},
    ];
    final expected = [for (final request in requests) _normalize(helper.handle(request), temp)];

    final package = Directory('${temp.path}/package')..createSync();
    File('${package.path}/pubspec.yaml').writeAsStringSync('''
name: check
publish_to: none
environment:
  sdk: '>=3.0.0 <4.0.0'
dependencies:
  analyzer: $version
''');
    var pubGet = await Process.run(dart, ['pub', 'get', '--offline'], workingDirectory: package.path);
    if (pubGet.exitCode != 0) {
      pubGet = await Process.run(dart, ['pub', 'get'], workingDirectory: package.path);
    }
    if (pubGet.exitCode != 0) {
      return 'pub get failed:\n${pubGet.stdout}${pubGet.stderr}';
    }
    final kernel = '${package.path}/helper.dill';
    final compile = await Process.run(dart, [
      'compile',
      'kernel',
      '--packages=${package.path}/.dart_tool/package_config.json',
      helperFile.path,
      '-o',
      kernel,
    ]);
    if (compile.exitCode != 0) {
      return 'does not compile the helper:\n${compile.stdout}${compile.stderr}';
    }
    final process = await Process.start(dart, [kernel]);
    for (final (index, request) in requests.indexed) {
      process.stdin.writeln(jsonEncode({...request, 'id': index}));
    }
    await process.stdin.close();
    final lines = await process.stdout.transform(utf8.decoder).transform(const LineSplitter()).toList();
    final answers = {
      for (final line in lines)
        if (jsonDecode(line) case {'id': final int id} && final Map response) id: response,
    };
    final differences = <String>[];
    for (final (index, request) in requests.indexed) {
      final answer = answers[index];
      final actual = answer == null ? 'no answer' : _normalize(answer['result'] ?? {'error': answer['error']}, temp);
      final label = () {
        if (request['op'] == 'changedInitializers') {
          return 'changedInitializers ${_saves.keys.elementAt(index - 1)}';
        }
        return '${request['op']}';
      }();
      if (actual != expected[index]) {
        differences.add('$label\n    expected: ${expected[index]}\n    actual:   $actual');
      }
    }
    return differences.isEmpty ? null : 'answers differently:\n  ${differences.join('\n  ')}';
  } finally {
    temp.deleteSync(recursive: true);
  }
}

/// The checkout of hottest, this file is in its tool/.
final _root = Directory.fromUri(
  Platform.script.path.endsWith('tool/check_analyzer_versions.dart')
      ? Platform.script.resolve('..')
      : Directory.current.uri,
);

/// The answer as JSON, with the parse error messages left out, which differ
/// between versions.
String _normalize(Object? answer, Directory temp) {
  Object? strip(Object? value) {
    return switch (value) {
      {'error': _} => {'error': '…'},
      final Map map => {for (final MapEntry(:key, :value) in map.entries) key: strip(value)},
      final List list => [for (final it in list) strip(it)],
      _ => value,
    };
  }

  return jsonEncode(strip(answer)).replaceAll(temp.path, '');
}
