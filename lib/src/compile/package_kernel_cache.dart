import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:hottest/src/cli/cache.dart';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/package_kernels.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/windows_resources.dart';

/// The kernel of each package in `~/.cache/hottest/packages`, for a checkout
/// that has no kernel of its own yet: a worktree, a fresh clone, another
/// project on the same SDK.
///
/// The compile starts from the kernels of the packages it depends on and
/// compiles only the project, see package_kernels.dart for when a kernel can
/// be reused. The frontend server still checks every library against its
/// source, so a kernel that went stale costs time, not correctness.
class PackageKernels {
  PackageKernels._(this._directory, this._pinned, this._keys, this._order, this._roots, this._config);

  final Directory _directory;

  /// Packages that a version and the SDK pin, which are the same in many
  /// checkouts and projects, unlike the project's own path dependencies.
  final Set<String> _pinned;
  final Map<String, String> _keys;

  /// Every package after its dependencies, the order their kernels load in.
  final List<String> _order;
  final Set<String> _roots;
  final PackageConfig _config;

  static PackageKernels? load(Sdk sdk, Options options) {
    final graphFile = File('${File(packageConfigPath).parent.path}/package_graph.json');
    if (!graphFile.existsSync()) {
      return null;
    }
    try {
      final json = jsonDecode(graphFile.readAsStringSync()) as Map;
      final config = PackageConfig.load();
      final graph = packageGraph(json);
      final unpinned = {for (final name in graph.keys) name: unpinnedFiles(sdk, config, name)};
      final nodes = {
        for (final MapEntry(key: name, value: node) in graph.entries)
          name: PackageNode(version: node.version, dependencies: node.dependencies, files: unpinned[name] ?? ''),
      };
      final compile = [
        sdk.frontendServer,
        ...compileFlags(sdk, options),
        // Kernels cached before their lists came from the depfile can list
        // libraries they lack.
        'lists from the depfile',
      ].join(' ');
      final roots = {...(json['roots'] as List? ?? const []).cast<String>()};
      return PackageKernels._(
        Directory('$cacheRoot/packages'),
        {
          for (final MapEntry(key: name, value: files) in unpinned.entries)
            if (files == null) name,
        },
        packageKernelKeys(compile, nodes),
        dependencyOrder(nodes),
        roots,
        config,
      );
    } on Object catch (error, stackTrace) {
      warn('Package kernels are off, the package graph could not be read: $error\n$stackTrace');
      return null;
    }
  }

  /// A path dependency is left to the compile: its kernel names its files
  /// by the path of the checkout it was compiled in, and starting another
  /// checkout from it made the compile take as long as without any.
  bool _isCacheable(String name) => _pinned.contains(name) && !_roots.contains(name);

  /// The cached kernels of [name], newest first. Each holds the libraries
  /// one program reached, listed next to it.
  List<File> _variantsOf(String name) {
    final key = _keys[name];
    if (!_isCacheable(name) || !_directory.existsSync()) {
      return const [];
    }
    // By file name: on Windows a listed file joins the directory with a
    // backslash, not the slash this class builds its paths with.
    final prefix = '$name-$key-';
    return _directory.listSync().whereType<File>().where((it) {
      final fileName = it.uri.pathSegments.last;
      return fileName.startsWith(prefix) && fileName.endsWith('.dilp');
    }).toList()..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
  }

  /// Writes the newest cached kernel of every package into [dill], to start
  /// the compile from, and returns how many there were.
  ///
  /// The compile adds the libraries a kernel lacks from source.
  int seed(File dill) {
    final cached = [for (final name in _order) ..._variantsOf(name).take(1)];
    if (cached.isEmpty) {
      return 0;
    }
    try {
      dill.parent.createSync(recursive: true);
      final out = dill.openSync(mode: FileMode.write);
      try {
        for (final kernel in cached) {
          out.writeFromSync(kernel.readAsBytesSync());
          // Marks it used, so pruning keeps it.
          kernel.setLastModifiedSync(DateTime.now());
        }
      } finally {
        out.closeSync();
      }
      return cached.length;
    } on FileSystemException {
      if (dill.existsSync()) {
        dill.deleteSync();
      }
      return 0;
    }
  }

  /// Marks that the program, though its sources list [libraries] of [name],
  /// does not reach them, so no kernel of them can be split off.
  File _unreachedMarker(String name, Set<String> libraries) {
    return File('${_directory.path}/$name-${_keys[name]}-${stableHash(libraries.toList()..sort())}.unreached');
  }

  /// Marks that a fill found a cached kernel holding all the program reaches
  /// of [name], though its sources list [libraries]: those of the kernel it
  /// started from too. Holds the name of that kernel, and counts only while
  /// it is cached.
  File _coveredMarker(String name, Set<String> libraries) {
    return File('${_directory.path}/$name-${_keys[name]}-${stableHash(libraries.toList()..sort())}.covered');
  }

  bool _isCoveredByMarker(String name, Set<String> libraries) {
    try {
      final kernel = _coveredMarker(name, libraries).readAsStringSync();
      return File('${_directory.path}/$kernel').existsSync();
    } on FileSystemException {
      return false;
    }
  }

  /// Caches the kernels of the packages in [sources] that no cached kernel
  /// covers, from a compile of the whole program split by package.
  ///
  /// A split kernel holds the libraries of its package that its program
  /// reached, so one covers this program when it has all of those.
  /// Compiling only the packages that lack one, against the kernels of the
  /// others, crashes the frontend server of Flutter 3.47.
  ///
  /// Runs at a low priority while the tests run, it repeats the compile that
  /// just ran, which only pays off for the next checkout.
  /// Whether [fill] would cache a kernel for [sources].
  bool lacksKernels(Iterable<String> sources) => _missing(_used(sources)).isNotEmpty;

  /// The libraries of each cacheable package in [sources].
  Map<String, Set<String>> _used(Iterable<String> sources) {
    final used = <String, Set<String>>{};
    for (final uri in sources.map(_config.importUri)) {
      if (uri.isScheme('package')) {
        final name = uri.pathSegments.first;
        // The project itself compiles anyway, it changes all the time.
        if (_isCacheable(name)) {
          (used[name] ??= {}).add('$uri');
        }
      }
    }
    return used;
  }

  /// The packages of [used] that no cached kernel holds.
  ///
  /// The sources of a compile seeded from another program's kernel name that
  /// program's libraries too, so a program can look uncovered when one
  /// kernel holds all it reaches. A fill then finds out, see
  /// [_coveredMarker], and the next run with the same sources skips it.
  Set<String> _missing(Map<String, Set<String>> used) {
    return {
      for (final MapEntry(key: name, value: libraries) in used.entries)
        if (!_variantsOf(name).any((kernel) => librariesOf(kernel).containsAll(libraries)) &&
            !_isCoveredByMarker(name, libraries) &&
            !_unreachedMarker(name, libraries).existsSync())
          name,
    };
  }

  Future<void> fill(Sdk sdk, Options options, {required File entry, required Iterable<String> sources}) async {
    final used = _used(sources);
    final missing = _missing(used);
    if (missing.isEmpty) {
      return;
    }
    final temporary = Directory('${_directory.path}/compiling-$pid');
    try {
      temporary.createSync(recursive: true);
      final arguments = [
        sdk.frontendServer,
        ...compileFlags(sdk, options),
        '--split-output-by-packages',
        '--packages',
        packageConfigPath,
        '--output-dill',
        '${temporary.path}/program.dill',
        '--depfile',
        '${temporary.path}/program.dill.d',
        entry.path,
      ];
      final ProcessResult result;
      if (Platform.isWindows) {
        result = await runWindowsLowPriorityProcess(sdk.aotRuntime, arguments);
      } else {
        result = await Process.run('nice', ['-n', '10', sdk.aotRuntime, ...arguments]);
      }
      if (result.exitCode != 0) {
        // The compile of the tests reports its own errors, these kernels are
        // only for the next checkout.
        final output = '${result.stdout}${result.stderr}'.trim().split('\n').take(5).join('\n');
        warn('Could not cache the kernels of ${missing.length} packages:\n$output');
        return;
      }
      // What this compile reached, which its kernels hold. The sources of the
      // tests' compile can list more: it keeps the libraries of the kernels
      // it started from, which this compile does not.
      final reached = _used(depfileInputs(File('${temporary.path}/program.dill.d')));
      for (final name in missing) {
        final kernel = File('${temporary.path}/program.dill-$name.dilp');
        if (!kernel.existsSync()) {
          // The incremental compile keeps the libraries of every kernel it
          // started from, also those of a package the program no longer
          // reaches. Without the marker every compile would repeat this one.
          _unreachedMarker(name, used[name]!).createSync();
          continue;
        }
        final reachedLibraries = reached[name];
        if (reachedLibraries == null) {
          // A kernel whose libraries the depfile does not name, a list could
          // claim what it lacks.
          continue;
        }
        final covering = _variantsOf(name).where((it) => librariesOf(it).containsAll(reachedLibraries)).firstOrNull;
        if (covering != null) {
          // Cached already, the sources named more than the program reaches.
          // The newest is the one the next checkout starts from.
          covering.setLastModifiedSync(DateTime.now());
          _coveredMarker(name, used[name]!).writeAsStringSync(covering.uri.pathSegments.last);
          continue;
        }
        final libraries = reachedLibraries.toList()..sort();
        final target = '${_directory.path}/$name-${_keys[name]}-${stableHash(libraries)}.dilp';
        // The list first, a kernel without one would count as empty.
        File('${kernel.path}.libraries').writeAsStringSync(libraries.join('\n'));
        File('${kernel.path}.libraries').renameSync('$target.libraries');
        kernel.renameSync(target);
      }
      keepRecentPackageKernels(_directory, maxBytes: packageKernelBudget());
    } on Object catch (error, stackTrace) {
      warn('Could not cache the kernels of ${missing.length} packages: $error\n$stackTrace');
    } finally {
      try {
        if (temporary.existsSync()) {
          temporary.deleteSync(recursive: true);
        }
      } on FileSystemException catch (error) {
        warn('Could not delete ${temporary.path}: $error');
      }
    }
  }
}

/// What a version does not pin, the files of a path or git dependency, by
/// their content and their path in the package, so another checkout of it
/// shares the kernel. Null for a package that its version and the SDK pin.
String? unpinnedFiles(Sdk sdk, PackageConfig config, String name) {
  final package = config.packages.where((it) => it.name == name).firstOrNull;
  if (package == null) {
    return null;
  }
  // shortcut: a hosted package is recognized by its pub cache folder, which
  // is how pub lays it out today.
  if (package.root.contains('${Platform.pathSeparator}hosted${Platform.pathSeparator}')) {
    return null;
  }
  // The SDK is part of every key already.
  final isInSdk = sdk.flutterRoot != null && package.root.startsWith(sdk.flutterRoot!);
  if (isInSdk) {
    return null;
  }
  final lib = Directory(package.lib);
  if (!lib.existsSync()) {
    return null;
  }
  final files = [
    for (final file in lib.listSync(recursive: true).whereType<File>())
      if (file.path.endsWith('.dart'))
        stableHash([file.path.substring(lib.path.length), String.fromCharCodes(file.readAsBytesSync())]),
  ]..sort();
  return stableHash(files);
}

/// The files a compile read, from its depfile `<output>: <input> <input>`,
/// which escapes a space in a path with a backslash.
List<String> depfileInputs(File depfile) {
  final content = depfile.readAsStringSync();
  final inputs = content.substring(content.indexOf(': ') + 2).trimRight();
  final paths = <String>[];
  final path = StringBuffer();
  for (var i = 0; i < inputs.length; i++) {
    final char = inputs[i];
    if (char == r'\' && i + 1 < inputs.length && (inputs[i + 1] == ' ' || inputs[i + 1] == r'\')) {
      path.write(inputs[++i]);
    } else if (char == ' ') {
      if (path.isNotEmpty) {
        paths.add(path.toString());
        path.clear();
      }
    } else {
      path.write(char);
    }
  }
  if (path.isNotEmpty) {
    paths.add(path.toString());
  }
  return paths;
}

/// The libraries a cached package kernel holds.
Set<String> librariesOf(File kernel) {
  try {
    return File('${kernel.path}.libraries').readAsLinesSync().toSet();
  } on FileSystemException {
    // Missing, or trimmed by another run meanwhile: it covers nothing.
    return const {};
  }
}
