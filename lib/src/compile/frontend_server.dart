import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/compile/virtual_packages.dart';
import 'package:hottest/src/project/build_hooks.dart';
import 'package:hottest/src/project/generated_file.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/run/process_tree.dart';

class CompileError implements Exception {
  CompileError(this.output);

  final String output;

  @override
  String toString() => output;
}

/// A compiler that compiled [testFiles] without [broken], the test files
/// that don't compile, with their errors. Like `flutter test`, a broken
/// file fails on its own and the others run.
///
/// An error outside the test files, like in `lib/`, fails the compile.
///
/// Without `isEntryIntact`, another hottest in this project wrote its [entry]
/// meanwhile, and nobody knows which one compiled. That takes a file system
/// without locks.
Future<({FrontendServer compiler, File entry, Map<String, String> broken, bool isEntryIntact})> compileTestFiles(
  Sdk sdk,
  File dill,
  Options options,
  List<String> testFiles, {
  required File entry,
  Map<String, String> arguments = const {},
}) async {
  final broken = <String, String>{};
  while (true) {
    final files = testFiles.where((it) => !broken.containsKey(it)).toList();
    final (file: _, :content) = await writeEntry(files, sdk: sdk, entry: entry, arguments: arguments);
    final compiler = await FrontendServer.start(sdk, dill, options);
    try {
      await compiler.compile(entry);
      return (compiler: compiler, entry: entry, broken: broken, isEntryIntact: hasContent(entry, content));
    } on CompileError catch (error, stackTrace) {
      await compiler.quit();
      final lines = const LineSplitter().convert(error.output);
      final failing = {
        for (final file in files)
          if (lines.any((it) => it.startsWith('$file:') || it.startsWith('${File(file).absolute.path}:'))) file,
      };
      if (failing.isEmpty) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      for (final file in failing) {
        broken[file] = error.output;
      }
    }
  }
}

/// How the tests compile, the same for the incremental compile and the
/// package kernels, which are only valid for the flags they were built with.
List<String> compileFlags(Sdk sdk, Options options) {
  return [
    if (sdk.isFlutter) ...[
      '--sdk-root',
      sdk.patchedSdk,
      '--target=flutter',
      sdk.trackingFlag,
      for (final define in flutterVersionDefines(sdk.flutterRoot!)) '-D$define',
    ] else ...[
      '--sdk-root',
      '${sdk.dartSdk}/lib/_internal/',
      // A URI, the compiler takes the drive of a Windows path for a scheme.
      '--platform=${Uri.file(sdk.vmPlatform)}',
      '--target=vm',
    ],
    '-Ddart.vm.profile=false',
    '-Ddart.vm.product=false',
    '--enable-asserts',
    for (final define in options.dartDefines) '-D$define',
  ];
}

/// The defines `flutter` compiles every program with, which `FlutterVersion`
/// reads, from the SDK's `bin/cache/flutter.version.json`. Revisions are
/// short, like flutter prints them.
List<String> flutterVersionDefines(String flutterRoot) {
  final file = File('$flutterRoot/bin/cache/flutter.version.json');
  if (!file.existsSync()) {
    return const [];
  }
  final version = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  String short(Object? revision) {
    final text = '${revision ?? ''}';
    return text.length > 10 ? text.substring(0, 10) : text;
  }

  return [
    'FLUTTER_VERSION=${version['frameworkVersion'] ?? ''}',
    'FLUTTER_CHANNEL=${version['channel'] ?? ''}',
    'FLUTTER_GIT_URL=${version['repositoryUrl'] ?? ''}',
    'FLUTTER_FRAMEWORK_REVISION=${short(version['frameworkRevision'])}',
    'FLUTTER_ENGINE_REVISION=${short(version['engineRevision'])}',
    'FLUTTER_DART_VERSION=${version['dartSdkVersion'] ?? ''}',
  ];
}

/// The incremental frontend server, kept alive across recompiles.

class FrontendServer {
  FrontendServer._(this._process, this._virtual, this._dill, this._partial) {
    // Ctrl+C in a terminal ends the compiler too, maybe right before a
    // command. Its exit code tells, the write error would crash hottest while
    // it quits.
    _process.stdin.done.ignore();
    _process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(_onLine);
    _process.stderr.transform(utf8.decoder).listen(_output.write);
    // Without this, a compiler that crashed left the compile waiting with
    // nothing else to do, and the Dart VM ended the run with exit code 0.
    _process.exitCode.then((code) {
      _exitCode = code;
      final result = _result;
      if (result != null && !result.isCompleted) {
        unawaited(_failExited(result, code));
      }
      _rejected();
    });
  }

  Future<void> _failExited(Completer<String?> result, int code) async {
    if (wasInterrupted(code)) {
      // hottest gets the same Ctrl+C, maybe a bit later. Then it quits without
      // this error.
      await Future<void>.delayed(const Duration(seconds: 1));
      if (result.isCompleted) {
        // The answer it wrote before it exited arrived meanwhile.
        return;
      }
    }
    _output.writeln('The frontend server exited with $code.');
    result.complete(null);
  }

  static Future<FrontendServer> start(Sdk sdk, File dill, Options options) async {
    _deletePartials(dill);
    final partial = File('${dill.path}.$pid.partial');
    final nativeAssets = nativeAssetsFile;
    // Hot reload and the watcher go by the real paths of the files.
    final realPaths = options.watch || Platform.environment.containsKey('HOTTEST_REAL_PATHS');
    final virtual = realPaths ? null : VirtualPackages.current;
    final process = await Process.start(sdk.aotRuntime, [
      sdk.frontendServer,
      ...compileFlags(sdk, options),
      '--incremental',
      // Lists every source it reads, so the runner can watch them.
      '--print-incremental-dependencies',
      if (nativeAssets != null) ...['--native-assets', nativeAssets.uri.toString()],
      if (virtual != null) ...['--filesystem-root', virtual.root, '--filesystem-scheme', VirtualPackages.scheme],
      '--packages',
      virtual?.writeConfig() ?? packageConfigPath,
      '--output-dill',
      partial.path,
      if (dill.existsSync()) ...['--initialize-from-dill', dill.path],
    ]);
    return FrontendServer._(process, virtual, dill, partial);
  }

  /// Deletes leftover partial outputs of killed runs for [dill], including
  /// watch deltas.
  static void _deletePartials(File dill) {
    final parent = dill.parent;
    if (!parent.existsSync()) {
      return;
    }
    final pattern = RegExp('^${RegExp.escape(baseName(dill.path))}\\.\\d+\\.partial');
    for (final file in parent.listSync().whereType<File>()) {
      if (pattern.hasMatch(baseName(file.path))) {
        _deleteIfExists(file);
      }
    }
  }

  static void _deleteIfExists(File file) {
    try {
      file.deleteSync();
    } on FileSystemException {
      // Still open on Windows by a killed run's compiler, or gone meanwhile.
    }
  }

  /// Null when the compiler knows the files by their real paths.
  final VirtualPackages? _virtual;

  /// Final kernel path; the compiler writes to [_partial] first so a killed
  /// run's compiler cannot replace a newer run's kernel.
  final File _dill;
  final File _partial;

  final Process _process;
  final _output = StringBuffer();
  int? _exitCode;
  String? _boundary;
  Completer<String?>? _result;

  /// Completes when the answer to the reject sent last has arrived. The
  /// server answers a reject with only `result <boundary>` and the bare
  /// boundary, without the line a compile ends with.
  ///
  /// The server reads the next command while it still handles a reject, so
  /// a recompile sent right after one answered in between, and its answer
  /// was taken for the reject's: the recompile waited forever. Commands
  /// wait for this.
  Completer<void>? _rejecting;
  var _inReject = false;

  void _rejected() {
    final rejecting = _rejecting;
    if (rejecting != null && !rejecting.isCompleted) {
      rejecting.complete();
    }
  }

  /// Every source the accepted program compiles from, as the compiler knows
  /// them.
  final Set<Uri> sources = {};

  /// What the compiles since the last accepted one add to [sources] and
  /// remove. The server lists a source once, also when that compile fails and
  /// is rejected.
  final Set<Uri> _added = {};
  final Set<Uri> _removed = {};

  /// [sources] that are files, without the SDK the compiler ships.
  List<String> get sourcePaths {
    return [
      for (final uri in sources)
        if (uri.scheme == 'file') uri.toFilePath() else ?_virtual?.fileOf(uri),
    ]..sort();
  }

  void _onLine(String line) {
    if (_boundary == null && line.startsWith('result ')) {
      _boundary = line.substring('result '.length);
      // Answers come in the order of the commands, a reject is sent only
      // after the compile before it answered, and the next command only
      // after the reject answered.
      final rejecting = _rejecting;
      _inReject = rejecting != null && !rejecting.isCompleted;
      return;
    }
    final boundary = _boundary;
    if (boundary != null && line == boundary) {
      // Ends the diagnostics of a compile, or the whole answer to a reject.
      if (_inReject) {
        _boundary = null;
        _inReject = false;
        _rejected();
      }
      return;
    }
    if (boundary != null) {
      // Between "result <boundary>" and the boundary line, "+<uri>" and
      // "-<uri>" list sources the compile added and removed.
      if (line.startsWith('+')) {
        final uri = Uri.parse(line.substring(1));
        _added.add(uri);
        _removed.remove(uri);
        return;
      }
      if (line.startsWith('-')) {
        final uri = Uri.parse(line.substring(1));
        _removed.add(uri);
        _added.remove(uri);
        return;
      }
    }
    if (boundary != null && line.startsWith('$boundary ')) {
      // "<boundary> <output dill> <error count>"
      final parts = line.split(' ');
      final errors = int.tryParse(parts.last) ?? 1;
      _boundary = null;
      final result = _result;
      if (result != null && !result.isCompleted) {
        result.complete(errors == 0 ? parts[1] : null);
      }
      return;
    }
    _output.writeln(_virtual?.inPaths(line) ?? line);
  }

  /// The answer to the next compile, null already when the server is gone.
  Completer<String?> _startResult() {
    _output.clear();
    final result = _result = Completer();
    if (_exitCode case final code?) {
      unawaited(_failExited(result, code));
    }
    return result;
  }

  /// Full compile, returns the written dill.
  Future<String> compile(File entry) async {
    await _rejecting?.future;
    final result = _startResult();
    _process.stdin.writeln('compile ${entry.path}');
    final dill = await result.future;
    if (dill == null) {
      throw CompileError(_output.toString());
    }
    _partial.renameSync(_dill.path);
    accept();
    return _dill.path;
  }

  /// Compiles only [invalidated], returns the delta dill or null on errors.
  Future<String?> recompile(File entry, List<Uri> invalidated) async {
    await _rejecting?.future;
    final result = _startResult();
    const key = 'hottest-recompile';
    _process.stdin
      ..writeln('recompile ${entry.absolute.uri} $key')
      ..writeAll(invalidated.map((u) => '$u\n'))
      ..writeln(key);
    final dill = await result.future;
    if (dill == null) {
      stdout.writeln(_output);
      reject();
    }
    return dill;
  }

  void accept() {
    sources
      ..removeAll(_removed)
      ..addAll(_added);
    _added.clear();
    _removed.clear();
    _process.stdin.writeln('accept');
  }

  void reject() {
    if (_exitCode != null) {
      // Nobody answers.
      return;
    }
    _rejecting = Completer();
    _process.stdin.writeln('reject');
  }

  Future<void> quit() async {
    _process.stdin.writeln('quit');
    await _process.exitCode;
    _deleteIfExists(_partial);
    _deleteIfExists(File('${_partial.path}.incremental.dill'));
  }
}
