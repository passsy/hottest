import 'dart:convert';
import 'dart:io';
import 'package:hottest/src/analysis.dart';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/project/file_comments.dart';
import 'package:hottest/src/test_config.dart';
import 'package:hottest/src/test_on.dart';

/// The project's dart_test.yaml for the workers, see testConfigJson.
final Map<String, String>? testConfigEnvironment = () {
  final file = File('dart_test.yaml');
  if (!file.existsSync()) {
    return null;
  }
  final json = testConfigJson(file.readAsStringSync());
  return json == null ? null : {'HOTTEST_TEST_CONFIG': json};
}();

class TestAnnotationException extends UsageException {
  TestAnnotationException(super.message);
}

/// Test files relative to the project and their declareFile arguments, and
/// those that declare [FileComment.parallel].
/// Selection and compilation must agree on the annotations, even on a
/// retry that leaves out files that did not compile.
Future<({Map<String, String> arguments, Set<String> parallel})> selectTestFiles(
  Options options,
  Analysis analysis,
) async {
  final files = <String>{};
  for (final path in options.paths.map(withForwardSlashes)) {
    final normalized = projectPath(path);
    if (File(normalized).existsSync()) {
      files.add(normalized);
      continue;
    }
    if (!Directory(normalized).existsSync()) {
      throw UsageException('$path does not exist');
    }
    files.addAll(
      Directory(normalized)
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => withForwardSlashes(f.path))
          .where((p) => p.endsWith('_test.dart')),
    );
  }
  final selected = <String, String>{};
  final parallel = <String>{};
  for (final file in files.difference(excludedFiles(options)).toList()..sort()) {
    final source = File(file).readAsStringSync();
    if (FileComment.parallel.isIn(source)) {
      parallel.add(file);
    }
    if (!mayHaveMetadata(source)) {
      selected[file] = '';
      continue;
    }
    final metadata = await analysis.fileMetadata(source);
    if (metadata == null) {
      throw TestAnnotationException('Cannot read test annotations in $file: ${analysis.problem}');
    }
    if (runsOnThisVm(metadata['testOn'] as String?)) selected[file] = declareArguments(metadata);
  }
  return (arguments: selected, parallel: parallel);
}

/// The files of `--exclude`, named like the paths, so that
/// `--exclude ./test/a_test.dart` matches too.
Set<String> excludedFiles(Options options) {
  return {for (final exclude in options.excludes.map(withForwardSlashes)) _orAsIs(projectPath, exclude)};
}

/// Avoid starting the analyzer for ordinary files. Only the helper decides
/// whether a mention in the source is really a library annotation.
bool mayHaveMetadata(String source) {
  if (!source.contains('@')) return false;
  for (final name in const ['Tags', 'Skip', 'Timeout', 'TestOn']) {
    for (final match in name.allMatches(source)) {
      // Allow whitespace and comments before arguments or a named
      // constructor, but skip longer names like TimeoutException.
      if (match.end == source.length) continue;
      final next = source[match.end];
      if ('(./'.contains(next) || next.trim().isEmpty) return true;
    }
  }
  return false;
}

String declareArguments(Map<String, Object?> metadata) {
  final arguments = StringBuffer();
  for (final MapEntry(:key, :value) in metadata.entries) {
    // JSON literals are also Dart literals once interpolation is escaped.
    final expression = key == 'timeout' ? value : jsonEncode(value).replaceAll(r'$', r'\$');
    arguments.write(', $key: $expression');
  }
  return arguments.toString();
}

/// [path], a test file or folder given on the command line, as hottest names
/// it: relative to the project, without `.` segments or a trailing slash.
///
/// Like flutter test, any folder of the project holds tests: test/ or a
/// project's own, like e2e/. The path names the file in the queue, the
/// history and the reports, so it has to stay inside the project.
String projectPath(String path) {
  if (path.isEmpty) {
    throw UsageException('empty path, pass a test file or folder like test/');
  }
  if (path.startsWith('/') || RegExp('^[A-Za-z]:').hasMatch(path)) {
    throw UsageException('$path is not in the project, pass a path relative to it');
  }
  final segments = <String>[];
  for (final segment in path.split('/')) {
    if (segment.isEmpty || segment == '.') {
      continue;
    }
    if (segment == '..') {
      if (segments.isEmpty) {
        throw UsageException('$path is not in the project, pass a path relative to it');
      }
      segments.removeLast();
      continue;
    }
    segments.add(segment);
  }
  if (segments.isEmpty) {
    throw UsageException('$path is the whole project, pass a folder like test/');
  }
  return segments.join('/');
}

/// [path] through [name], or [path] itself when [name] refuses it: an exclude
/// outside the project excludes nothing, as before.
String _orAsIs(String Function(String) name, String path) {
  try {
    return name(path);
  } on UsageException {
    return path;
  }
}

/// [path] with the slashes of a URI on Windows: the test files are named,
/// imported and reported by it, and a backslash in a Dart string escapes.
String withForwardSlashes(String path) => Platform.isWindows ? path.replaceAll(r'\', '/') : path;
