import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/perfetto_trace.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:test/test.dart';

import 'src/hottest_binary.dart';

void main() {
  late Directory temp;
  late String dartProjectRoot;
  late String cacheRoot;

  setUpAll(() {
    temp = Directory.systemTemp.createTempSync('hottest_cpu_profile_');
    dartProjectRoot = (Directory('${temp.path}/dart_fixture')..createSync()).resolveSymbolicLinksSync();
    cacheRoot = (Directory('${temp.path}/cache')..createSync()).resolveSymbolicLinksSync();

    // Reuse hottest's already-resolved package_config.json (offline, no pub get)
    // with all relative URIs resolved against hottest's checkout, plus `fixture`.
    final sourceConfigFile = File('.dart_tool/package_config.json').absolute;
    final sourceConfigDir = sourceConfigFile.parent.uri;
    final config = jsonDecode(sourceConfigFile.readAsStringSync()) as Map<String, dynamic>;
    final packages = [
      for (final raw in (config['packages'] as List).cast<Map<String, dynamic>>())
        {...raw, 'rootUri': sourceConfigDir.resolve(raw['rootUri'] as String).toString()},
      {
        'name': 'fixture',
        'rootUri': Directory(dartProjectRoot).uri.toString(),
        'packageUri': 'lib/',
        'languageVersion': '3.5',
      },
    ];
    final past = DateTime.now().subtract(const Duration(minutes: 5));
    File('$dartProjectRoot/pubspec.yaml')
      ..writeAsStringSync('name: fixture\nenvironment:\n  sdk: ^3.5.0\ndev_dependencies:\n  test: any\n')
      ..setLastModifiedSync(past);
    File('$dartProjectRoot/.dart_tool/package_config.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode({...config, 'packages': packages}));

    File('$dartProjectRoot/lib/work.dart')
      ..createSync(recursive: true)
      ..writeAsStringSync('''
int firstFileWork(int n) => n < 2 ? n : firstFileWork(n - 1) + firstFileWork(n - 2);
int secondFileWork(int n) => n < 2 ? n : secondFileWork(n - 1) + secondFileWork(n - 2);
int spawnedIsolateWork(int n) => n < 2 ? n : spawnedIsolateWork(n - 1) + spawnedIsolateWork(n - 2);
int declareWork(int n) => n < 2 ? n : declareWork(n - 1) + declareWork(n - 2);
''');

    void writeTest(String name, String content) {
      File('$dartProjectRoot/test/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync(content);
    }

    writeTest('first_test.dart', '''
import 'package:fixture/work.dart';
import 'package:test/test.dart';

void main() {
  test('first cpu-heavy test', () {
    expect(firstFileWork(37), 24157817);
  });
}
''');

    writeTest('second_test.dart', '''
import 'dart:isolate';
import 'package:fixture/work.dart';
import 'package:test/test.dart';

void main() {
  test('second cpu-heavy test', () {
    expect(secondFileWork(37), 24157817);
  });

  test('spawned isolate cpu-heavy test', () async {
    expect(await Isolate.run(() => spawnedIsolateWork(37)), 24157817);
  });
}
''');

    writeTest('startup_only_test.dart', '''
import 'package:fixture/work.dart';
import 'package:test/test.dart';

void main() {
  final value = declareWork(37);
  test('placeholder', () {
    expect(value, 24157817);
  });
}
''');

    writeTest('kill_self_test.dart', '''
import 'dart:isolate';
import 'package:fixture/work.dart';
import 'package:test/test.dart';

void main() {
  test('kills its own isolate', () async {
    expect(firstFileWork(35), 9227465);
    Isolate.current.kill(priority: Isolate.immediate);
    await Future<void>.delayed(const Duration(seconds: 5));
  });

  test('subsequent test still runs', () {
    expect(secondFileWork(35), 9227465);
  });
}
''');
  });

  tearDownAll(() {
    if (temp.existsSync()) {
      temp.deleteSync(recursive: true);
    }
  });

  Future<({ProcessResult result, _ProfileSummary profile})> runProfiled(
    String projectRoot,
    List<String> args, {
    String period = '1000',
  }) async {
    final profileDir = Directory('${temp.path}/profile_${DateTime.now().microsecondsSinceEpoch}')
      ..createSync(recursive: true);
    final result = await Process.run(
      Platform.resolvedExecutable,
      [...await HottestBinary.command, ...args],
      workingDirectory: projectRoot,
      environment: {
        ...Platform.environment,
        ...HottestBinary.environment,
        'XDG_CACHE_HOME': cacheRoot,
        'LOCALAPPDATA': cacheRoot,
        'HOTTEST_NO_UPDATE_CHECK': '1',
        // Otherwise a detached process caches the packages after the run, and
        // Windows can't delete the project while it runs there.
        'CI': 'true',
        'HOTTEST_PROFILE': profileDir.path,
        'HOTTEST_PROFILE_PERIOD': period,
      },
    );
    return (result: result, profile: _ProfileSummary.read(profileDir));
  }

  test('pure Dart captures CPU samples from per-file isolates and child isolates', () async {
    final stopwatch = Stopwatch()..start();
    final (:result, :profile) = await runProfiled(dartProjectRoot, [
      '--workers=1',
      'test/first_test.dart',
      'test/second_test.dart',
    ]);
    stopwatch.stop();

    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 30)));
    expect(profile.workerFiles, isNotEmpty);
    expect(profile.testsJsonExists, isTrue);
    expect(profile.total, greaterThan(0));

    expect(profile.inclusiveMatching('firstFileWork (work.dart)'), greaterThan(0), reason: profile.describe());
    expect(profile.selfMatching('firstFileWork (work.dart)'), greaterThan(0), reason: profile.describe());
    expect(profile.inclusiveMatching('secondFileWork (work.dart)'), greaterThan(0), reason: profile.describe());
    expect(profile.selfMatching('secondFileWork (work.dart)'), greaterThan(0), reason: profile.describe());
    expect(profile.inclusiveMatching('spawnedIsolateWork (work.dart)'), greaterThan(0), reason: profile.describe());
    expect(profile.selfMatching('spawnedIsolateWork (work.dart)'), greaterThan(0), reason: profile.describe());

    expect(profile.workerTraceFiles, isNotEmpty);
    expect(profile.mergedTraceFile.existsSync(), isTrue);
    final mergedBytes = profile.mergedTraceFile.readAsBytesSync();
    final perfettoSamples = decodePerfettoSamples(mergedBytes);
    expect(perfettoSamples.length, profile.total);
    final sampledFunctions = {
      for (final sample in perfettoSamples)
        for (final frame in sample.stack) frame.name,
    };
    expect(sampledFunctions, containsAll(['firstFileWork', 'secondFileWork', 'spawnedIsolateWork']));
    final mergedText = utf8.decode(mergedBytes, allowMalformed: true);
    expect(mergedText, contains('Worker 0'));
    expect(mergedText, contains('test/first_test.dart'));
    expect(mergedText, contains('first cpu-heavy test'));
    expect(mergedText, contains('test/second_test.dart'));
    expect(mergedText, contains('second cpu-heavy test'));
  });

  test('pure Dart preserves startup and declaration samples before READY', () async {
    // Filtering out all tests runs only VM startup and main() declaration on the
    // main worker isolate before READY, with no per-file isolates spawned.
    final (:result, :profile) = await runProfiled(dartProjectRoot, [
      '--workers=1',
      '--name=does_not_match_any_test',
      'test/startup_only_test.dart',
    ]);

    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(profile.workerFiles, isNotEmpty);
    expect(profile.total, greaterThan(0));
    expect(profile.inclusiveMatching('declareWork (work.dart)'), greaterThan(0), reason: profile.describe());
    expect(profile.selfMatching('declareWork (work.dart)'), greaterThan(0), reason: profile.describe());
  });

  test('pure Dart captures CPU samples under --isolation=test across multiple workers', () async {
    final (:result, :profile) = await runProfiled(dartProjectRoot, [
      '--isolation=test',
      '--workers=2',
      'test/first_test.dart',
      'test/second_test.dart',
    ]);

    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(profile.workerFiles, isNotEmpty);
    expect(profile.total, greaterThan(0));
    expect(profile.inclusiveMatching('firstFileWork (work.dart)'), greaterThan(0), reason: profile.describe());
    expect(profile.inclusiveMatching('secondFileWork (work.dart)'), greaterThan(0), reason: profile.describe());
  });

  test('pure Dart exits cleanly when a test kills its own isolate under HOTTEST_PROFILE', () async {
    final stopwatch = Stopwatch()..start();
    final (:result, :profile) = await runProfiled(dartProjectRoot, ['--workers=1', 'test/kill_self_test.dart']);
    stopwatch.stop();

    expect(result.exitCode, 1, reason: '${result.stdout}\n${result.stderr}');
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 20)));
    expect(profile.workerFiles, isNotEmpty);
    expect(profile.total, greaterThan(0));
    expect(profile.inclusiveMatching('secondFileWork (work.dart)'), greaterThan(0), reason: profile.describe());
  });

  final flutterBin = _locateFlutterBinary();
  test(
    'Flutter captures CPU samples from spawned lightweight engines, child isolates, and startup',
    () async {
      final flutterProjectRoot = (Directory('${temp.path}/flutter_fixture')..createSync()).resolveSymbolicLinksSync();
      File('$flutterProjectRoot/pubspec.yaml').writeAsStringSync('''
name: flutter_fixture
environment:
  sdk: ^3.5.0
dependencies:
  flutter:
    sdk: flutter
dev_dependencies:
  flutter_test:
    sdk: flutter
''');
      File('$flutterProjectRoot/lib/work.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync('''
int flutterUnitWork(int n) => n < 2 ? n : flutterUnitWork(n - 1) + flutterUnitWork(n - 2);
int flutterWidgetWork(int n) => n < 2 ? n : flutterWidgetWork(n - 1) + flutterWidgetWork(n - 2);
int flutterSpawnedWork(int n) => n < 2 ? n : flutterSpawnedWork(n - 1) + flutterSpawnedWork(n - 2);
int flutterDeclareWork(int n) => n < 2 ? n : flutterDeclareWork(n - 1) + flutterDeclareWork(n - 2);
''');
      File('$flutterProjectRoot/test/unit_test.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync('''
import 'package:flutter_fixture/work.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('unit cpu work', () {
    expect(flutterUnitWork(37), 24157817);
  });
}
''');
      File('$flutterProjectRoot/test/widget_test.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync('''
import 'dart:isolate';
import 'package:flutter/widgets.dart';
import 'package:flutter_fixture/work.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('widget cpu work', (tester) async {
    await tester.pumpWidget(const Directionality(textDirection: TextDirection.ltr, child: Text('hi')));
    expect(flutterWidgetWork(37), 24157817);
  });

  test('spawned isolate cpu work', () async {
    expect(await Isolate.run(() => flutterSpawnedWork(37)), 24157817);
  });
}
''');
      File('$flutterProjectRoot/test/startup_only_test.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync('''
import 'package:flutter_fixture/work.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final value = flutterDeclareWork(37);
  test('placeholder', () {
    expect(value, 24157817);
  });
}
''');

      var pubGet = await Process.run(flutterBin!, ['pub', 'get', '--offline'], workingDirectory: flutterProjectRoot);
      if (pubGet.exitCode != 0) {
        pubGet = await Process.run(flutterBin, ['pub', 'get'], workingDirectory: flutterProjectRoot);
      }
      expect(pubGet.exitCode, 0, reason: '${pubGet.stdout}\n${pubGet.stderr}');

      // Also pass --dart-flags to verify comma-merging with --profile_period.
      final (:result, :profile) = await runProfiled(flutterProjectRoot, [
        '--workers=1',
        '--dart-flags=--enable-asserts',
        'test/unit_test.dart',
        'test/widget_test.dart',
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(profile.workerFiles, isNotEmpty);
      expect(profile.testsJsonExists, isTrue);
      expect(profile.total, greaterThan(0));
      expect(profile.inclusiveMatching('flutterUnitWork (work.dart)'), greaterThan(0), reason: profile.describe());
      expect(profile.selfMatching('flutterUnitWork (work.dart)'), greaterThan(0), reason: profile.describe());
      expect(profile.inclusiveMatching('flutterWidgetWork (work.dart)'), greaterThan(0), reason: profile.describe());
      expect(profile.selfMatching('flutterWidgetWork (work.dart)'), greaterThan(0), reason: profile.describe());
      expect(profile.inclusiveMatching('flutterSpawnedWork (work.dart)'), greaterThan(0), reason: profile.describe());
      expect(profile.selfMatching('flutterSpawnedWork (work.dart)'), greaterThan(0), reason: profile.describe());
      expect(profile.mergedTraceFile.existsSync(), isTrue);
      final flutterSamples = decodePerfettoSamples(profile.mergedTraceFile.readAsBytesSync());
      expect(flutterSamples.length, profile.total);
      final flutterFunctions = {
        for (final sample in flutterSamples)
          for (final frame in sample.stack) frame.name,
      };
      expect(flutterFunctions, containsAll(['flutterUnitWork', 'flutterWidgetWork', 'flutterSpawnedWork']));

      // Verify startup/declaration samples before READY are preserved on Flutter too.
      final startup = await runProfiled(flutterProjectRoot, [
        '--workers=1',
        '--name=does_not_match_any_test',
        'test/startup_only_test.dart',
      ]);
      expect(startup.result.exitCode, 0, reason: '${startup.result.stdout}\n${startup.result.stderr}');
      expect(startup.profile.total, greaterThan(0));
      expect(
        startup.profile.inclusiveMatching('flutterDeclareWork (work.dart)'),
        greaterThan(0),
        reason: startup.profile.describe(),
      );
    },
    skip: flutterBin == null ? 'No Flutter SDK found on this machine' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

String? _locateFlutterBinary() {
  final ext = Platform.isWindows ? '.bat' : '';
  // Prefer the Flutter SDK owning the Dart VM running this test.
  final dartBinDir = File(Platform.resolvedExecutable).resolveSymbolicLinksSync();
  final flutterFromDart = File('${File(dartBinDir).parent.parent.parent.parent.parent.path}/bin/flutter$ext');
  if (flutterFromDart.existsSync()) {
    return flutterFromDart.path;
  }
  return onPath('flutter');
}

class _ProfileSummary {
  _ProfileSummary({
    required this.workerFiles,
    required this.workerTraceFiles,
    required this.mergedTraceFile,
    required this.testsJsonExists,
    required this.total,
    required this.self,
    required this.inclusive,
  });

  factory _ProfileSummary.read(Directory dir) {
    final workerFiles = [
      for (final entity in dir.listSync().whereType<File>())
        if (entity.uri.pathSegments.last.startsWith('worker_') && entity.path.endsWith('.json')) entity,
    ];
    final workerTraceFiles = [
      for (final entity in dir.listSync().whereType<File>())
        if (entity.uri.pathSegments.last.startsWith('worker_') && entity.path.endsWith('.perfetto-trace')) entity,
    ];
    final mergedTraceFile = File('${dir.path}/profile.perfetto-trace');
    final testsJsonExists = File('${dir.path}/tests.json').existsSync();
    var total = 0;
    final self = <String, int>{};
    final inclusive = <String, int>{};
    for (final file in workerFiles) {
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(json.keys, unorderedEquals(['total', 'self', 'inclusive', 'callers']));
      total += json['total'] as int;
      for (final MapEntry(:key, :value) in (json['self'] as Map<String, dynamic>).entries) {
        self.update(key, (v) => v + (value as int), ifAbsent: () => value as int);
      }
      for (final MapEntry(:key, :value) in (json['inclusive'] as Map<String, dynamic>).entries) {
        inclusive.update(key, (v) => v + (value as int), ifAbsent: () => value as int);
      }
      expect(json['callers'], isA<Map<String, dynamic>>());
    }
    return _ProfileSummary(
      workerFiles: workerFiles,
      workerTraceFiles: workerTraceFiles,
      mergedTraceFile: mergedTraceFile,
      testsJsonExists: testsJsonExists,
      total: total,
      self: self,
      inclusive: inclusive,
    );
  }

  final List<File> workerFiles;
  final List<File> workerTraceFiles;
  final File mergedTraceFile;
  final bool testsJsonExists;
  final int total;
  final Map<String, int> self;
  final Map<String, int> inclusive;

  int inclusiveMatching(String needle) =>
      inclusive.entries.where((e) => e.key.contains(needle)).fold(0, (sum, e) => sum + e.value);

  int selfMatching(String needle) =>
      self.entries.where((e) => e.key.contains(needle)).fold(0, (sum, e) => sum + e.value);

  String describe() {
    final top = (inclusive.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).take(15);
    return 'workers=${workerFiles.length} total=$total top=$top';
  }
}
