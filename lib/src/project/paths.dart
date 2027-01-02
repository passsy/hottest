import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:hottest/src/cpu_profile.dart';
import 'package:hottest/src/embedded_sources.dart';
import 'package:package_config/package_config.dart';

const outDir = 'build/hottest';

/// The package config, here or at the root of a pub workspace.
final String packageConfigPath = findUp('.dart_tool/package_config.json');

/// Where workers write their CPU samples, see [CpuProfiler].
final String? profileDirectory = Platform.environment['HOTTEST_PROFILE'];

/// Where the coordinator writes `resources.json` (periodic worker CPU/RAM
/// samples and per-test execution spans). Enabled by `HOTTEST_RESOURCES` (with
/// zero VM-profiler slowdown) or automatically alongside `HOTTEST_PROFILE`.
final String? resourceProfileDirectory = Platform.environment['HOTTEST_RESOURCES'] ?? profileDirectory;

/// The checkout of hottest, which a snapshot or native executable runs apart
/// from, so its launcher says where it is. `dart pub global run` and `dart
/// run` start a snapshot elsewhere, their package config knows it. A native
/// executable from a release has none, see [hottestSource].
final String? hottestRoot =
    Platform.environment['HOTTEST_ROOT'] ??
    switch (Isolate.resolvePackageUriSync(Uri.parse('package:hottest/'))) {
      final lib? => Directory.fromUri(lib).parent.path,
      null => null,
    };

/// A source that hottest writes into a project, by its [path] in the
/// checkout: from the checkout when hottest runs from one, so a change takes
/// effect right away, else the copy compiled into hottest.
String hottestSource(String path) {
  final root = hottestRoot;
  if (root != null) {
    final file = File('$root/$path');
    if (file.existsSync()) {
      return file.readAsStringSync();
    }
  }
  return embeddedSources[path] ?? (throw StateError('$path is not embedded, see tool/embed_sources.dart'));
}

/// The lockfile, here or at the root of a pub workspace.
final String lockfilePath = findUp('pubspec.lock');

/// [path] in the current directory or the closest directory above that has
/// it, relative to the current directory. [path] when none has it.
String findUp(String path) {
  var directory = Directory.current;
  while (true) {
    final candidate = File('${directory.path}/$path');
    if (candidate.existsSync()) {
      return directory.path == Directory.current.path ? path : candidate.path;
    }
    final parent = directory.parent;
    if (parent.path == directory.path) {
      return path;
    }
    directory = parent;
  }
}

/// A URI, or a path of one, that ends with `/`.
String withSlash(String path) => path.endsWith('/') ? path : '$path/';

/// A file path without the separator at its end, either one on Windows.
String withoutSlash(String path) {
  final ends = path.endsWith('/') || (Platform.isWindows && path.endsWith(r'\'));
  return ends ? path.substring(0, path.length - 1) : path;
}

/// A file path that ends with the separator of the platform, `\` on
/// Windows, like the paths of the files a watcher reports there.
String withSeparator(String path) {
  final separator = Platform.pathSeparator;
  return path.endsWith(separator) ? path : '${withoutSlash(path)}$separator';
}

/// [path] without symlinks, also when the file or a directory on the way to it
/// does not exist, or a symlink leads to nothing.
String realPath(String path) => _realPath(path, 0);

String _realPath(String path, int followed) {
  try {
    return File(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    final it = _inRealDirectory(path, followed);
    // Symlinks can lead to each other in a circle.
    final target = followed < 40 ? _targetOf(it) : null;
    return target == null ? it : _realPath(target, followed + 1);
  }
}

/// [path] without symlinks on the way to it, which it can be itself.
String inRealDirectory(String path) => _inRealDirectory(path, 0);

String _inRealDirectory(String path, int followed) {
  final parent = File(path).parent.path;
  return parent == path ? path : '${withSeparator(_realPath(parent, followed))}${baseName(path)}';
}

/// Where the symlink at [path] leads, null when it is none, also by now.
String? _targetOf(String path) {
  try {
    final link = Link(path);
    return withoutSlash(link.uri.resolveUri(Uri.file(link.targetSync())).toFilePath());
  } on FileSystemException {
    return null;
    // Windows has targets that Uri does not take, like a volume without a letter.
    // ignore: avoid_catching_errors
  } on ArgumentError {
    return null;
    // ignore: avoid_catching_errors
  } on UnsupportedError {
    return null;
  }
}

/// The symlinks on the way to [path], by where they are on disk, also those
/// that another one leads to.
Set<String> linksTo(String path) {
  final links = <String>{};
  void find(String path) {
    for (String it = path; it != File(it).parent.path; it = File(it).parent.path) {
      final link = inRealDirectory(it);
      if (_targetOf(link) case final target? when links.add(link)) {
        find(target);
      }
    }
  }

  find(path);
  return links;
}

/// The last segment of a file path, after either separator on Windows.
String baseName(String path) => path.split(Platform.isWindows ? RegExp(r'[/\\]') : RegExp('/')).last;

String packageName() {
  final name = RegExp(r'^name:\s*(\S+)', multiLine: true).firstMatch(File('pubspec.yaml').readAsStringSync());
  return name!.group(1)!;
}

/// The packages `--coverage` reports, each with its folder relative to the
/// project: the project itself and, like flutter test, the packages of its
/// pub workspace.
final Map<String, String> coveredPackages = _coveredPackages();

Map<String, String> _coveredPackages() {
  final covered = {packageName(): ''};
  final config = File(packageConfigPath).absolute;
  // Pub of Dart 3.7 and older writes none.
  final graph = File('${config.parent.path}/package_graph.json');
  if (!graph.existsSync()) {
    return covered;
  }
  final workspace = ((jsonDecode(graph.readAsStringSync()) as Map)['roots'] as List).toSet();
  final project = Directory.current.uri.toString();
  for (final package in PackageConfig.parseString(config.readAsStringSync(), config.uri).packages) {
    final folder = package.root.toString();
    // From a package of the workspace, the others are no part of the project.
    if (workspace.contains(package.name) && folder.startsWith(project)) {
      covered[package.name] = Uri.decodeFull(folder.substring(project.length));
    }
  }
  return covered;
}

/// Where hottest caches kernels across checkouts.
String get cacheRoot {
  final env = Platform.environment;
  final xdg = env['XDG_CACHE_HOME'];
  // Empty counts as unset, like `${XDG_CACHE_HOME:-...}` in bin/hottest.
  if (xdg != null && xdg.isNotEmpty) {
    return '$xdg${Platform.pathSeparator}hottest';
  }
  // Only Git Bash sets HOME on Windows, and Windows cleans its temp folder.
  final localAppData = env['LOCALAPPDATA'];
  if (Platform.isWindows && localAppData != null) {
    return '$localAppData\\hottest';
  }
  return '${env['HOME'] ?? Directory.systemTemp.path}/.cache/hottest';
}
