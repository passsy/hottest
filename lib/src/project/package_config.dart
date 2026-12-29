import 'dart:convert';
import 'dart:io';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';

/// Where the packages of this project live, from its package config.
class PackageConfig {
  PackageConfig(this.packages, {this.pubCache});

  factory PackageConfig.load() {
    final File file = File(packageConfigPath);
    final Map<dynamic, dynamic> json = jsonDecode(file.readAsStringSync()) as Map<dynamic, dynamic>;
    final List<({String name, String root, String lib})> packages = [
      for (final Map<dynamic, dynamic> package in (json['packages'] as List).cast<Map<dynamic, dynamic>>())
        () {
          // A root URI without a trailing slash would lose its last segment
          // when resolving the library path against it.
          final Uri root = file.absolute.uri.resolve(withSlash(package['rootUri'] as String));
          final Uri lib = root.resolve(package['packageUri'] as String? ?? 'lib/');
          return (
            name: package['name'] as String,
            root: withoutSlash(root.toFilePath()),
            lib: withSeparator(lib.toFilePath()),
          );
        }(),
    ]..sort((a, b) => b.lib.length.compareTo(a.lib.length));
    final String? cache = json['pubCache'] as String?;
    return PackageConfig(
      packages,
      pubCache: cache == null || cache.isEmpty ? null : withoutSlash(file.absolute.uri.resolve(cache).toFilePath()),
    );
  }

  /// Longest library path first, so a nested package wins.
  final List<({String name, String root, String lib})> packages;

  /// The pub cache root recorded in the package config, if any.
  final String? pubCache;

  late final Map<String, String> _libs = {for (final package in packages) package.name: package.lib};

  /// The URI the compiler knows [path] by: `package:` for a library of a
  /// package, a file URI for anything else, like a test file.
  Uri importUri(String path) {
    final absolute = File(path).absolute.path;
    for (final package in packages) {
      if (absolute.startsWith(package.lib)) {
        final path = absolute.substring(package.lib.length).replaceAll(r'\', '/');
        return Uri.parse('package:${package.name}/$path');
      }
    }
    return File(absolute).uri;
  }

  /// The file that the library [uri] is, the inverse of [importUri]. Null for
  /// one without a file, like `dart:core`.
  String? pathOf(Uri uri) {
    if (uri.isScheme('file')) {
      return uri.toFilePath();
    }
    if (!uri.isScheme('package') || uri.pathSegments.length < 2) {
      return null;
    }
    final [name, ...segments] = uri.pathSegments;
    final lib = _libs[name];
    return lib == null ? null : '$lib${segments.join(Platform.pathSeparator)}';
  }

  /// The root directory of the package that contains [path].
  String? rootOf(String path) {
    for (final package in packages) {
      if (path.startsWith(package.lib)) {
        return package.root;
      }
    }
    return null;
  }
}

/// A package in the pub cache, like `hosted/pub.dev/path-1.9.0/`.
final _hostedPackage = RegExp(r'[/\\]hosted[/\\][^/\\]+[/\\][^/\\]+-\d+\.\d+\.\d[^/\\]*[/\\]');

/// Tells which paths never change: those in the pub cache or the Flutter SDK,
/// also when these are inside the project.
bool Function(String path) pinnedPaths(Sdk sdk, {String? project, String? pubCache}) {
  // The package config can name them with or without symlinks.
  Set<String> formsOf(String? root) {
    return root == null ? const {} : {withSeparator(root), withSeparator(realPath(root))};
  }

  final Set<String> projects = formsOf(project ?? Directory.current.path);
  final Set<String> sdks = formsOf(sdk.flutterRoot);
  final Set<String> caches = formsOf(pubCache);
  return (path) {
    final Iterable<String> projectsAbove = projects.where(path.startsWith);
    // Not when the project is in there, like a package of the Flutter SDK.
    bool isIn(String root) => path.startsWith(root) && !projectsAbove.any((it) => it.startsWith(root));
    if (sdks.any(isIn)) {
      return true;
    }
    if (projectsAbove.isEmpty) {
      return path.contains(_hostedPackage);
    }
    return caches.any((it) => isIn(it) && _hostedPackage.matchAsPrefix(path, it.length - 1) != null);
  };
}
