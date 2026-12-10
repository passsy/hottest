/// What hottest learns from reading the test files of a project: variables
/// the tests share, and initializers that hot reload can't apply.
///
/// hottest does not depend on the analyzer. `tool/analysis_helper.dart`
/// reads the files in a process of its own, with the analyzer the project
/// already has, so it knows the project's language. A project without one
/// gets an analyzer of its own once per Dart version.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/package_kernels.dart';

/// A variable that leaks from one test of a file into the next.
class SharedTestVariable {
  const SharedTestVariable({
    required this.path,
    required this.name,
    required this.declarationLine,
    required this.reason,
    required this.line,
  });

  factory SharedTestVariable.fromJson(String path, Map<String, Object?> json) {
    return SharedTestVariable(
      path: path,
      name: json['name']! as String,
      declarationLine: json['declarationLine']! as int,
      reason: SharedTestVariableReason.values.byName(json['reason']! as String),
      line: json['line']! as int,
    );
  }

  final String path;
  final String name;
  final int declarationLine;
  final SharedTestVariableReason reason;

  /// Where the variable is assigned or changed.
  final int line;

  String get description {
    return switch (reason) {
      SharedTestVariableReason.assignedInSetUpAll =>
        '$name is assigned in setUpAll (line $line), every test of the group shares it',
      SharedTestVariableReason.assignedInTest =>
        '$name is assigned in a test (line $line) and never reset, the next test sees the value',
      SharedTestVariableReason.mutatedWithoutReset =>
        '$name is created once and changed by a test or setUp (line $line), the change stays for the next test',
    };
  }

  @override
  String toString() => '$path:$declarationLine $description';
}

enum SharedTestVariableReason { assignedInSetUpAll, assignedInTest, mutatedWithoutReset }

/// What the tests of a file share, and where the file declares it.
class SharedSetUp {
  const SharedSetUp({required this.path, required this.line, required this.description});

  final String path;
  final int line;
  final String description;

  @override
  String toString() => '$path:$line $description';
}

/// The analyzer for hottest's questions, in a process of its own, started
/// on the first one.
///
/// It never throws: without an analyzer, or when the helper fails, each
/// question gets the answer that keeps the tests correct, see the methods.
class Analysis {
  /// Finds the analyzer for the project whose packages [packageConfig]
  /// lists, which [dart] runs. Reads only the package config, the process
  /// starts on the first question or [warmUp].
  ///
  /// [helperSource] is `tool/analysis_helper.dart`, [cacheDirectory] keeps
  /// its compiled kernels.
  factory Analysis({
    required String dart,
    required String dartVersion,
    required String packageConfig,
    required String helperSource,
    required String cacheDirectory,
  }) {
    final config = File(packageConfig);
    final packages = _packagesOf(config);
    final analyzer = packages['analyzer'];
    final helperHash = stableHash([helperSource]);
    if (analyzer == null) {
      return Analysis._(
        dart: dart,
        dartVersion: dartVersion,
        helperSource: helperSource,
        cacheDirectory: cacheDirectory,
        project: null,
        id: 'own analyzer, Dart $dartVersion, helper $helperHash',
      );
    }
    final closure = _closureOf(config, packages, 'analyzer');
    final project = (
      packageConfig: config.absolute.path,
      version: _versionOf(analyzer),
      key: stableHash([helperSource, dartVersion, for (final name in closure) '$name ${packages[name]}']),
    );
    return Analysis._(
      dart: dart,
      dartVersion: dartVersion,
      helperSource: helperSource,
      cacheDirectory: cacheDirectory,
      project: project,
      id: 'analyzer ${project.version}, Dart $dartVersion, helper $helperHash',
    );
  }

  Analysis._({
    required this._dart,
    required this._dartVersion,
    required this._helperSource,
    required String cacheDirectory,
    required this._project,
    required this.id,
  }) : _cache = Directory(cacheDirectory);

  final String _dart;
  final String _dartVersion;
  final String _helperSource;
  final Directory _cache;
  final ({String packageConfig, String version, String key})? _project;

  /// Names the analyzer and the helper the answers come from, so cached
  /// answers of another one are not taken for these.
  final String id;

  /// Which analyzer answers, once the helper runs, like `analyzer 14.4.0 of
  /// the project`.
  String? get analyzer => _analyzer;
  String? _analyzer;

  /// Why there is no analyzer, null while there is one or before the first
  /// question.
  String? get problem => _problem;
  String? _problem;

  Future<_Helper?>? _helper;
  var _closed = false;

  Future<_Helper?> _ensureHelper() => _helper ??= _closed ? Future.value() : _start();

  /// Starts the helper now, so it is ready when the first question comes.
  void warmUp() => unawaited(_ensureHelper());

  /// What the tests of each file in [paths] change of what `main()` creates
  /// once, null for a file without such an object.
  ///
  /// A file the analyzer can't read gets a [SharedSetUp] too, so its tests
  /// stay in one worker, in order, the way it is safe. Without an analyzer
  /// every file is null: a test that relies on the one before it then fails
  /// in another worker, passes again in order, and the file stays in one
  /// worker from then on.
  Future<Map<String, SharedSetUp?>> sharedSetUps(List<String> paths) async {
    final answer = await _ask({'op': 'sharedSetUps', 'paths': paths});
    if (answer is! Map) {
      return {for (final path in paths) path: null};
    }
    return {
      for (final path in paths)
        path: switch (answer[path]) {
          {'error': final String error} => SharedSetUp(
            path: path,
            line: 1,
            description: "$_analyzer can't read it, so its tests stay in one worker: $error",
          ),
          {'line': final int line, 'name': final String name} => SharedSetUp(
            path: path,
            line: line,
            description: '$name is created once and changed by the tests',
          ),
          _ => null,
        },
    };
  }

  /// The variables the tests of [paths] share, with the files the analyzer
  /// can't read and why, all of them when there is no analyzer.
  Future<({List<SharedTestVariable> found, Map<String, String> unread})> sharedTestVariables(List<String> paths) async {
    final answer = await _ask({'op': 'sharedTestVariables', 'paths': paths});
    if (answer is! Map) {
      return (found: const <SharedTestVariable>[], unread: {for (final path in paths) path: _problem ?? 'no analyzer'});
    }
    final found = <SharedTestVariable>[];
    final unread = <String, String>{};
    for (final path in paths) {
      switch (answer[path]) {
        case {'error': final String error}:
          unread[path] = error;
        case final List<Object?> variables:
          found.addAll(variables.cast<Map<String, Object?>>().map((it) => SharedTestVariable.fromJson(path, it)));
      }
    }
    return (found: found, unread: unread);
  }

  /// Names of the top-level and static variables whose initializer differs
  /// between [before] and [after], which hot reload keeps the old value of.
  ///
  /// [parses] is false when the analyzer can't read one of them, and null
  /// when there is no analyzer: a change may then hide in what it could not
  /// read.
  Future<({List<String> changed, bool? parses})> changedInitializers({
    required String? before,
    required String after,
  }) async {
    final answer = await _ask({'op': 'changedInitializers', 'before': before, 'after': after});
    if (answer is! Map) {
      return (changed: const <String>[], parses: null);
    }
    return (changed: (answer['changed']! as List).cast<String>(), parses: answer['parses']! as bool);
  }

  /// Stops the helper.
  Future<void> close() async {
    _closed = true;
    final pending = _helper;
    if (pending == null) {
      return;
    }
    final helper = await pending;
    await helper?.close();
  }

  Future<Object?> _ask(Map<String, Object?> request) async {
    final helper = await _ensureHelper();
    if (helper == null || _closed) {
      return null;
    }
    try {
      return await helper.ask(request);
    } on _HelperException catch (error) {
      _problem = error.message;
      return null;
    }
  }

  Future<_Helper?> _start() async {
    try {
      final helperFile = File('${_cache.path}/helper-${stableHash([_helperSource])}.dart');
      if (!helperFile.existsSync()) {
        _cache.createSync(recursive: true);
        final temporary = File('${helperFile.path}.$pid')..writeAsStringSync(_helperSource);
        temporary.renameSync(helperFile.path);
      }
      final failures = <String>[];
      final project = _project;
      if (project != null) {
        final kernel = File('${_cache.path}/${project.key}.dill');
        final failure = await _compile(helperFile, project.packageConfig, kernel);
        if (failure == null) {
          if (_closed) {
            return null;
          }
          _analyzer = 'analyzer ${project.version} of the project';
          return await _Helper.start(_dart, kernel);
        }
        failures.add('analyzer ${project.version} of the project: $failure');
      }
      if (_closed) {
        return null;
      }
      final own = await _ownPackageConfig();
      if (_closed) {
        return null;
      }
      if (own.packageConfig == null) {
        failures.add(own.problem!);
      } else {
        final config = File(own.packageConfig!);
        final packages = _packagesOf(config);
        final key = stableHash([
          _helperSource,
          _dartVersion,
          for (final name in _closureOf(config, packages, 'analyzer')) '$name ${packages[name]}',
        ]);
        final kernel = File('${_cache.path}/$key.dill');
        final failure = await _compile(helperFile, config.path, kernel);
        if (failure == null) {
          if (_closed) {
            return null;
          }
          _analyzer = 'analyzer ${_versionOf(packages['analyzer']!)}';
          return await _Helper.start(_dart, kernel);
        }
        failures.add('analyzer ${_versionOf(packages['analyzer']!)}: $failure');
      }
      _problem = failures.join('\n');
      return null;
    } catch (error) {
      _problem = '$error';
      return null;
    }
  }

  /// Compiles the helper with the packages of [packageConfig] to [kernel],
  /// once, and returns why it could not, null when it is there.
  ///
  /// A failure is kept next to the kernel, so the next run goes on to the
  /// next analyzer right away.
  Future<String?> _compile(File helper, String packageConfig, File kernel) async {
    if (kernel.existsSync()) {
      return null;
    }
    final failed = File('${kernel.path}.failed');
    if (failed.existsSync()) {
      return failed.readAsStringSync();
    }
    final temporary = File('${kernel.path}.$pid');
    final result = await Process.run(_dart, [
      'compile',
      'kernel',
      '--packages=$packageConfig',
      helper.path,
      '-o',
      temporary.path,
    ]);
    if (result.exitCode != 0) {
      if (temporary.existsSync()) {
        temporary.deleteSync();
      }
      // The first errors say which API the analyzer lacks.
      final output = '${result.stdout}${result.stderr}'.trim().split('\n').take(5).join('\n');
      failed.writeAsStringSync('the helper does not compile with it:\n$output');
      return failed.readAsStringSync();
    }
    temporary.renameSync(kernel.path);
    return null;
  }

  /// A package with only the newest analyzer for this Dart, for a project
  /// without one, resolved once per Dart version.
  Future<({String? packageConfig, String? problem})> _ownPackageConfig() async {
    final directory = Directory('${_cache.path}/dart-$_dartVersion');
    final config = File('${directory.path}/.dart_tool/package_config.json');
    if (config.existsSync()) {
      return (packageConfig: config.path, problem: null);
    }
    directory.createSync(recursive: true);
    File('${directory.path}/pubspec.yaml').writeAsStringSync('''
name: hottest_analysis
publish_to: none
environment:
  sdk: '>=3.0.0 <4.0.0'
dependencies:
  analyzer: '>=6.0.0 <1000.0.0'
''');
    // Offline first, a pub cache usually has an analyzer.
    var result = await Process.run(_dart, ['pub', 'get', '--offline'], workingDirectory: directory.path);
    if (result.exitCode != 0) {
      result = await Process.run(_dart, ['pub', 'get'], workingDirectory: directory.path);
    }
    if (result.exitCode != 0 || !config.existsSync()) {
      return (packageConfig: null, problem: 'no analyzer for Dart $_dartVersion: ${result.stderr}'.trim());
    }
    return (packageConfig: config.path, problem: null);
  }
}

/// The packages of a package config, by name, to their root.
Map<String, String> _packagesOf(File config) {
  final json = jsonDecode(config.readAsStringSync()) as Map;
  return {
    for (final package in (json['packages'] as List).cast<Map>())
      package['name'] as String: package['rootUri'] as String,
  };
}

/// [root] and the packages it depends on, by `package_graph.json` next to
/// [config]. Without one, all packages, which then all decide when the
/// helper compiles again.
List<String> _closureOf(File config, Map<String, String> packages, String root) {
  final graphFile = File('${config.parent.path}/package_graph.json');
  if (!graphFile.existsSync()) {
    return packages.keys.toList()..sort();
  }
  final graph = packageGraph(jsonDecode(graphFile.readAsStringSync()) as Map);
  final seen = <String>{};
  final pending = [root];
  while (pending.isNotEmpty) {
    final name = pending.removeLast();
    if (seen.add(name)) {
      // Only its dependencies, not the dev dependencies of a root package.
      pending.addAll(graph[name]?.dependencies.where(packages.containsKey) ?? const []);
    }
  }
  return seen.toList()..sort();
}

/// The version in a package root like `…/analyzer-14.4.0`, else the root.
String _versionOf(String rootUri) {
  final match = RegExp(r'analyzer-([^/]+)/?$').firstMatch(rootUri);
  return match?.group(1) ?? rootUri;
}

class _HelperException implements Exception {
  _HelperException(this.message);

  final String message;
}

/// The running helper, which answers one request after the other.
class _Helper {
  _Helper._(this._process) {
    _process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(_onLine);
    _process.stderr.transform(utf8.decoder).listen(_errors.write);
    unawaited(
      _process.exitCode.then((code) {
        _exited = true;
        final error = _HelperException('the analysis helper exited with $code: ${_errors.toString().trim()}');
        for (final pending in _pending.values) {
          pending.completeError(error);
        }
        _pending.clear();
      }),
    );
  }

  static Future<_Helper> start(String dart, File kernel) async {
    return _Helper._(await Process.start(dart, [kernel.path]));
  }

  final Process _process;
  final _pending = <int, Completer<Object?>>{};
  final _errors = StringBuffer();
  var _nextId = 0;
  var _exited = false;

  Future<Object?> ask(Map<String, Object?> request) {
    if (_exited) {
      throw _HelperException('the analysis helper exited: ${_errors.toString().trim()}');
    }
    final id = _nextId++;
    final completer = _pending[id] = Completer<Object?>();
    _process.stdin.writeln(jsonEncode({...request, 'id': id}));
    return completer.future;
  }

  void _onLine(String line) {
    final Map<String, Object?> response;
    try {
      response = jsonDecode(line) as Map<String, Object?>;
    } on FormatException {
      // Something the helper printed besides an answer.
      return;
    }
    final pending = _pending.remove(response['id']);
    if (pending == null) {
      return;
    }
    if (response.containsKey('error')) {
      pending.completeError(_HelperException('${response['error']}'));
    } else {
      pending.complete(response['result']);
    }
  }

  Future<void> close() async {
    if (_exited) {
      return;
    }
    await _process.stdin.close();
    await _process.exitCode.timeout(
      const Duration(seconds: 2),
      onTimeout: () {
        _process.kill();
        return _process.exitCode;
      },
    );
  }
}
