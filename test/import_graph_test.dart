import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/run/import_graph.dart';
import 'package:test/test.dart';
import 'package:vm_service/vm_service_io.dart';

void main() {
  /// A graph of `entry` with tests a to c, where only c has a config.
  ImportGraph graph(Map<String, Set<String>> dependencies, {Map<String, Set<String>> parts = const {}}) {
    final graph = ImportGraph(entry: 'entry', configs: {'a_test': null, 'b_test': null, 'c_test': 'config'});
    final all = {
      'entry': {'worker', 'a_test', 'b_test', 'c_test', 'config'},
      'worker': {'test_api'},
      'test_api': <String>{},
      'a_test': <String>{},
      'b_test': <String>{},
      'c_test': <String>{},
      'config': <String>{},
      ...dependencies,
    };
    for (final MapEntry(key: path, value: imports) in all.entries) {
      graph.add('package:$path', (path: path, files: {path, ...?parts[path]}, dependencies: imports));
    }
    return graph;
  }

  test('finds the importers of a file, through cycles and diamonds', () {
    final it = graph({
      'a_test': {'left', 'right'},
      'left': {'base'},
      'right': {'base'},
      'base': {'left'},
      'b_test': {'other'},
      'other': {},
    });
    expect(it.dependentsOf(['base']), {'base', 'left', 'right', 'a_test'});
    expect(it.dependentsOf(['other']), {'other', 'b_test'});
    expect(it.dependentsOf(['a_test']), {'a_test'});
  });

  test('a part affects the importers of its library', () {
    final it = graph(
      {
        'a_test': {'lib'},
        'lib': {},
      },
      parts: {
        'lib': {'part'},
      },
    );
    expect(it.knows('part'), isTrue);
    expect(it.knows('empty part'), isFalse);
    expect(it.dependentsOf(['part']), {'part', 'lib', 'a_test'});
  });

  test('a config affects the tests it wraps', () {
    final it = graph({
      'config': {'fonts'},
      'fonts': {},
    });
    expect(it.dependentsOf(['fonts']), {'fonts', 'config', 'c_test'});
    expect(it.dependentsOf(['c_test']), {'c_test'});
  });

  test('a test that another one imports affects both', () {
    final it = graph({
      'b_test': {'a_test'},
    });
    expect(it.dependentsOf(['a_test']), {'a_test', 'b_test'});
  });

  test('what the worker imports affects every test', () {
    expect(graph({}).dependentsOf(['test_api']), isNull);
  });

  test('is complete with the entry and every test and config', () {
    expect(graph({}).isComplete, isTrue);
    expect(ImportGraph(entry: 'entry', configs: {}).isComplete, isFalse);
  });

  test('finds sources that start another Dart program', () {
    for (final source in [
      "spawnHybridUri('server.dart');",
      'Isolate.spawnUri(uri, [], null);',
      "Process.run(Platform.resolvedExecutable, ['bin/tool.dart']);",
      "Process.start('dart', ['run']);",
      "await Process\n  .runSync('/sdk/bin/flutter.bat', []);",
      "Process.run(executable, ['bin/tool.dart']);",
      r"Process.start('$sdk/bin/tool', []);",
      'final run = Process.run;',
    ]) {
      expect(startsDartProgram(source), isTrue, reason: source);
    }
    for (final source in [
      "import 'dart:io';\nProcess.run('git', ['status']);",
      'Isolate.spawn(work, 1);',
      'await compute(twice, 2);',
      'Process.runSync(\n  "git", []);',
    ]) {
      expect(startsDartProgram(source), isFalse, reason: source);
    }
  });

  test('the VM reports every import, export and part of hottest', timeout: const Timeout.factor(2), () async {
    final temp = Directory.systemTemp.createTempSync('hottest_import_graph_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final entry = File('${temp.resolveSymbolicLinksSync()}${Platform.pathSeparator}entry.dart')
      ..writeAsStringSync('''
import 'dart:io';
import 'package:hottest/src/cli/hottest.dart' as hottest;

void main() {
  hottest.hottestArguments = const [];
  print('started');
  stdin.listen(null);
}
''');
    final process = await Process.start(Platform.resolvedExecutable, [
      '--enable-vm-service=0',
      '--packages=${File(packageConfigPath).absolute.path}',
      entry.path,
    ]);
    addTearDown(() async {
      process.kill();
      await process.exitCode;
    });
    // The service listens before the program is compiled, which then prints.
    final lines = process.stdout.transform(utf8.decoder).transform(const LineSplitter()).asBroadcastStream();
    final started = lines.firstWhere((it) => it == 'started');
    final listening = await lines.firstWhere((it) => it.contains('listening on'));
    final uri = RegExp('http.*').stringMatch(listening)!;
    await started;
    final service = await vmServiceConnectUri('${uri.replaceFirst('http', 'ws')}ws');
    addTearDown(service.dispose);

    final packages = PackageConfig.load();
    // The entry imports it like a test file.
    final graph = ImportGraph(
      entry: entry.path,
      configs: {File('lib/src/cli/hottest.dart').absolute.uri.toFilePath(): null},
    );
    await graph.update(service, changed: {}, packages: packages);

    final directive = RegExp(r'''^(?:import|export|part) '([^']+)'(?: if \([^)]*\) '([^']+)')?''', multiLine: true);
    var edges = 0;
    final sources = Directory('lib').listSync(recursive: true).whereType<File>().where((it) {
      // Its strings hold sources with imports.
      final isSource = it.path.endsWith('.dart') && baseName(it.path) != 'embedded_sources.dart';
      return isSource && graph.knows(it.absolute.path);
    });
    for (final file in sources) {
      final path = file.absolute.path;
      for (final match in directive.allMatches(file.readAsStringSync())) {
        final uri = packages.importUri(path).resolve(match.group(1)!);
        final imported = packages.pathOf(uri);
        if (imported == null) {
          continue;
        }
        edges++;
        expect(graph.dependentsOf([imported]), contains(path), reason: '$path needs $uri');
      }
    }
    expect(edges, greaterThan(100));
  });
}
