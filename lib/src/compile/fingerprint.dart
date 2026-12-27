import 'dart:io';
import 'package:hottest/src/project/build_hooks.dart';
import 'package:hottest/src/project/paths.dart';

/// Sizes and modification times of every file the last compile read, or
/// null before the first compile.
///
/// Covers path dependencies, the pub cache and the Flutter SDK, as the
/// compiler lists every source it read. A new test file changes the
/// generated entrypoint, which is one of them.
String? compileFingerprint(File sourcesFile, List<String> compileFlags) {
  if (!sourcesFile.existsSync()) {
    return null;
  }
  final paths = [...sourcesFile.readAsLinesSync(), lockfilePath, packageConfigPath, ?nativeAssetsFile?.path];
  final inputs = [
    // A hottest that compiles another way, or other defines.
    compileFlags.join(' '),
    for (final path in paths)
      if (path.isNotEmpty) '$path:${fileStamp(File(path))}',
  ];
  return inputs.join('\n');
}

/// How much the time of a changed file can lag behind the clock. Windows tells
/// whole seconds only.
final fileTimeLag = Duration(milliseconds: Platform.isWindows ? 1000 : 20);

/// Whether a source or the packages changed since the compile started at
/// [compileStart]. The compiler can have read them before, which their stamps
/// do not show.
bool changedWhileCompiling(File sourcesFile, DateTime compileStart) {
  final generated = Directory.current.uri.resolve('$outDir/').toFilePath();
  final sources = sourcesFile.readAsLinesSync().where((it) => it.isNotEmpty && !it.startsWith(generated));
  bool isRecent(String path) => !File(path).statSync().modified.isBefore(compileStart.subtract(fileTimeLag));
  return sources.any((it) => !File(it).existsSync() || isRecent(it)) || [lockfilePath, packageConfigPath].any(isRecent);
}

/// Size and modification time, or `missing` for a deleted file.
String fileStamp(File file) {
  final stat = file.statSync();
  if (stat.type == FileSystemEntityType.notFound) {
    return 'missing';
  }
  return '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
}
