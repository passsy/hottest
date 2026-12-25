import 'dart:convert';
import 'dart:io';
import 'package:hottest/src/project/paths.dart';

/// Where the packages of this project live, from its package config.
class PackageConfig {
  PackageConfig(this.packages);

  factory PackageConfig.load() {
    final file = File(packageConfigPath);
    final json = jsonDecode(file.readAsStringSync()) as Map;
    final packages = [
      for (final package in (json['packages'] as List).cast<Map>())
        () {
          // A root URI without a trailing slash would lose its last segment
          // when resolving the library path against it.
          final root = file.absolute.uri.resolve(withSlash(package['rootUri'] as String));
          final lib = root.resolve(package['packageUri'] as String? ?? 'lib/');
          return (
            name: package['name'] as String,
            root: withoutSlash(root.toFilePath()),
            lib: withSeparator(lib.toFilePath()),
          );
        }(),
    ]..sort((a, b) => b.lib.length.compareTo(a.lib.length));
    return PackageConfig(packages);
  }

  /// Longest library path first, so a nested package wins.
  final List<({String name, String root, String lib})> packages;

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
