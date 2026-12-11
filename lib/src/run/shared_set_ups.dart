import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:hottest/src/analysis.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/run/history.dart';

/// The analyzer of the project, see [Analysis].
Analysis analysisFor(Sdk sdk) {
  return projectAnalysis ??= Analysis(
    dart: '${sdk.dartSdk}/bin/dart${Platform.isWindows ? '.exe' : ''}',
    dartVersion: File('${sdk.dartSdk}/version').readAsStringSync().trim(),
    packageConfig: packageConfigPath,
    helperSource: hottestSource('tool/analysis_helper.dart'),
    cacheDirectory: '$cacheRoot/analysis',
  );
}

Analysis? projectAnalysis;

SharedSetUps sharedSetUpsFor(Sdk sdk) => sharedSetUpsCache ??= SharedSetUps(analysisFor(sdk));
SharedSetUps? sharedSetUpsCache;

/// Which test files share what `main()` sets up once, see
/// [Analysis.sharedSetUps], kept by the content of each file in
/// `build/hottest`, so a run only reads the files that changed.
class SharedSetUps {
  SharedSetUps(this._analysis) {
    try {
      final json = jsonDecode(_file.readAsStringSync()) as Map<String, Object?>;
      if (json['analysis'] == _analysis.id) {
        for (final MapEntry(key: file, value: known) in (json['files']! as Map<String, Object?>).entries) {
          // Gone, or kept by a version that named files relative to test/.
          if (!File(file).existsSync()) {
            continue;
          }
          final entry = known! as Map<String, Object?>;
          final line = entry['line'] as int?;
          _known[file] = _KnownFile(
            hash: entry['hash']! as String,
            setUp: line == null
                ? null
                : SharedSetUp(path: file, line: line, description: entry['description']! as String),
          );
        }
      }
    } on Object {
      // Read again.
    }
  }

  static File get _file => File('$outDir/shared_set_ups.json');

  final Analysis _analysis;
  final _known = <String, _KnownFile>{};
  var _reading = Future<void>.value();
  var _reportedProblem = false;

  /// What test [files] share, for those that share something.
  ///
  /// [report] gets the warning when no analyzer reads the tests, once.
  Future<List<SharedSetUp>> of(List<String> files, {required void Function(String line) report}) async {
    await read(files);
    final problem = _analysis.problem;
    if (problem != null && !_reportedProblem) {
      _reportedProblem = true;
      report('hottest found no analyzer to read the tests with, so it splits every file across the workers:\n$problem');
    }
    return [
      for (final file in files)
        if (_known[file]?.setUp case final setUp?) setUp,
    ];
  }

  /// Reads the files of [files] that changed since they were last read, one
  /// call after the other.
  Future<void> read(List<String> files) => _reading = _reading.then((_) => _read(files));

  Future<void> _read(List<String> files) async {
    final stale = <String, String>{
      for (final file in files)
        if (hashOfTestFile(file) case final hash? when _known[file]?.hash != hash) file: hash,
    };
    if (stale.isEmpty) {
      return;
    }
    final answers = await _analysis.sharedSetUps(stale.keys.toList());
    if (_analysis.problem != null) {
      // Not kept, a later run with an analyzer reads them.
      return;
    }
    for (final MapEntry(key: file, value: hash) in stale.entries) {
      _known[file] = _KnownFile(hash: hash, setUp: answers[file]);
    }
    try {
      _file
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'analysis': _analysis.id,
            'files': {
              for (final MapEntry(key: file, value: known) in _known.entries)
                file: {
                  'hash': known.hash,
                  if (known.setUp case final setUp?) ...{'line': setUp.line, 'description': setUp.description},
                },
            },
          }),
        );
    } on FileSystemException {
      // Read again next time.
    }
  }
}

/// What [SharedSetUps] read from a test file, by the content it read.
class _KnownFile {
  const _KnownFile({required this.hash, required this.setUp});

  /// The content of the file, see [hashOfTestFile].
  final String hash;

  /// What the file sets up once, null when nothing.
  final SharedSetUp? setUp;
}

/// Where test [file] takes down what its tests share.
SharedSetUp tearDownOf(String file) {
  final path = file;
  final source = File(path);
  final lines = source.existsSync() ? source.readAsLinesSync() : const <String>[];
  // The line of a helper is not known, the file then counts from its top.
  final line = lines.indexWhere((it) => it.contains('tearDownAll(') || it.contains('addTearDown('));
  return SharedSetUp(path: path, line: line + 1, description: 'takes down after its last test what it set up');
}
