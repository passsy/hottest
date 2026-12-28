import 'dart:async';
import 'dart:io';

import 'package:hottest/src/package_kernels.dart';

/// hottest compiled to a kernel, once for all test files that run it.
///
/// It starts in a tenth of a second, where bin/hottest.dart compiles for more
/// than a second on every run.
class HottestBinary {
  HottestBinary(this.kernel, {required this.compile, this.abandonedAfter = const Duration(seconds: 5)});

  static final root = Directory.current.absolute.path;
  static final packages = File('$root/.dart_tool/package_config.json').path;

  /// The path of the kernel of the current sources, compiled when it is missing.
  static final Future<String> path = _ofSources();

  /// Where the kernel finds the sources it writes into the project.
  static final environment = {'HOTTEST_ROOT': root};

  /// What `dart` runs hottest with, before the arguments of hottest.
  static Future<List<String>> get command async {
    return ['--packages=$packages', await path];
  }

  final File kernel;

  /// Writes the kernel to the path it gets.
  final Future<void> Function(String output) compile;

  /// How old the marker of a compile gets that was killed. One that still runs
  /// renews it.
  final Duration abandonedAfter;

  /// Exists while someone compiles [kernel]. Not a file lock, as `dart test`
  /// runs its test files in one process, which shares its locks.
  File get _compiling => File('${kernel.path}.compiling');

  /// Compiles [kernel], or waits for the one who already does.
  Future<File> get() async {
    kernel.parent.createSync(recursive: true);
    final waited = Stopwatch()..start();
    while (!_isCompiled()) {
      if (waited.elapsed > const Duration(minutes: 1)) {
        throw StateError('${_compiling.path} does not go away');
      }
      if (!_startCompiling()) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        continue;
      }
      try {
        // The one before can have finished just now.
        if (!_isCompiled()) {
          await _compile();
        }
      } finally {
        _deleteIfExists(_compiling);
      }
    }
    return kernel;
  }

  /// Also renews the age of [kernel], which [_deleteOld] goes by.
  bool _isCompiled() {
    try {
      kernel.setLastModifiedSync(DateTime.now());
      return true;
    } on FileSystemException {
      return false;
    }
  }

  bool _startCompiling() {
    // Unlike lastModifiedSync, not cut off to seconds.
    final marker = _compiling.statSync();
    if (marker.type == FileSystemEntityType.file && DateTime.now().difference(marker.modified) > abandonedAfter) {
      _deleteIfExists(_compiling);
    }
    try {
      _compiling.createSync(exclusive: true);
      return true;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _compile() async {
    final renew = Timer.periodic(abandonedAfter ~/ 10, (_) {
      try {
        _compiling.writeAsStringSync('$pid');
      } on FileSystemException {
        // The next time.
      }
    });
    // Nobody may run a half written file.
    final partial = File('${kernel.path}.$pid.${DateTime.now().microsecondsSinceEpoch}');
    try {
      await compile(partial.path);
      partial.renameSync(kernel.path);
    } finally {
      renew.cancel();
      _deleteIfExists(partial);
    }
  }

  static Future<String> _ofSources() async {
    final sources = [
      for (final folder in ['bin', 'lib'])
        for (final file in Directory('$root/$folder').listSync(recursive: true).whereType<File>())
          if (file.path.endsWith('.dart')) file.path,
    ]..sort();
    final key = stableHash([
      Platform.version,
      for (final path in [packages, ...sources]) ...[path, File(path).readAsStringSync()],
    ]);
    final binary = HottestBinary(File('$root/build/e2e/hottest_$key.dill'), compile: _compileHottest);
    final kernel = await binary.get();
    _deleteOld(kernel.parent);
    return kernel.path;
  }

  static Future<void> _compileHottest(String output) async {
    final result = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      '--packages=$packages',
      '$root/bin/hottest.dart',
      '-o',
      output,
    ]);
    if (result.exitCode != 0) {
      throw StateError('Compiling hottest failed:\n${result.stdout}\n${result.stderr}');
    }
  }

  /// Deletes the kernels of earlier sources, unless a run can still use them.
  static void _deleteOld(Directory directory) {
    for (final file in directory.listSync().whereType<File>()) {
      try {
        if (DateTime.now().difference(file.lastModifiedSync()) > const Duration(hours: 1)) {
          file.deleteSync();
        }
      } on FileSystemException {
        // Another test file deleted it.
      }
    }
  }

  static void _deleteIfExists(File file) {
    try {
      file.deleteSync();
    } on FileSystemException {
      // Already gone.
    }
  }
}
