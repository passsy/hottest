import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/project/generated_file.dart';
import 'package:hottest/src/project/paths.dart';

/// The project's own packages, which the compiler knows by
/// `org-dartlang-root:///<path below [root]>` instead of their files, so
/// their kernel holds no path of the checkout and every checkout of the
/// project starts from the same one.
///
/// Only the libraries of packages move: the VM names them by their
/// `package:` URI in stack traces anyway. Test files keep their real paths,
/// a test that reads its own file from a stack frame or `Platform.script`
/// finds it.
class VirtualPackages {
  VirtualPackages._(this.root, this._config, this._current);

  static const scheme = 'org-dartlang-root';
  static const _prefix = '$scheme:///';

  /// The lowest directory that holds the current directory, the package
  /// config and every package the config names by a relative path.
  /// Absolute, without a trailing slash.
  final String root;

  final Map<String, Object?> _config;
  final String _current;

  static final VirtualPackages current = VirtualPackages.of(File(packageConfigPath), Directory.current);

  /// For the package config [packageConfig] of a run in [current].
  factory VirtualPackages.of(File packageConfig, Directory current) {
    final file = packageConfig.absolute;
    final config = (jsonDecode(file.readAsStringSync())! as Map).cast<String, Object?>();
    final packages = (config['packages']! as List).cast<Map>();
    final local = [
      for (final package in packages)
        if (_isRelative(package['rootUri'] as String)) file.uri.resolve(withSlash(package['rootUri'] as String)),
    ];
    var common = _segments(current.absolute.uri);
    for (final uri in [file.parent.uri, ...local]) {
      final segments = _segments(uri);
      var shared = 0;
      while (shared < common.length && shared < segments.length && common[shared] == segments[shared]) {
        shared++;
      }
      common = common.sublist(0, shared);
    }
    final root = Uri(scheme: 'file', pathSegments: ['', ...common]).toFilePath();
    final rootUri = Uri.directory(root);
    for (final package in packages) {
      final relative = package['rootUri'] as String;
      if (_isRelative(relative)) {
        final absolute = file.uri.resolve(withSlash(relative)).toString();
        package['rootUri'] = '$_prefix${absolute.substring(rootUri.toString().length)}';
      }
    }
    return VirtualPackages._(withoutSlash(root), config, withoutSlash(current.absolute.path));
  }

  /// Writes the package config that names the project's packages by
  /// [scheme], for the compiler only. The workers resolve `package:` URIs
  /// with the real one.
  String writeConfig() {
    final file = File('$outDir/virtual_package_config.json')..parent.createSync(recursive: true);
    writeIfChanged(file, configJson);
    return file.path;
  }

  /// The package config [writeConfig] writes.
  String get configJson => jsonEncode(_config);

  /// The current directory below [root], the same in every checkout of the
  /// project.
  String get currentDirectory => _current == root ? '' : _current.substring(root.length + 1);

  /// The file of [uri], null when it is not one of [scheme].
  String? fileOf(Uri uri) {
    if (uri.scheme != scheme) {
      return null;
    }
    return Uri.directory(root).resolve(uri.path.substring(1)).toFilePath();
  }

  /// [text] with paths for the URIs of [scheme], as the compiler prints
  /// files: relative to the current directory when they are below it.
  String inPaths(String text) {
    final here = currentDirectory.isEmpty ? _prefix : '$_prefix$currentDirectory/';
    return text
        .replaceAll(here, '')
        .replaceAllMapped(RegExp('${RegExp.escape(_prefix)}[^\\s:]+'), (match) => fileOf(Uri.parse(match[0]!))!);
  }
}

bool _isRelative(String rootUri) => !Uri.parse(rootUri).hasScheme && !rootUri.startsWith('/');

List<String> _segments(Uri uri) => uri.pathSegments.where((it) => it.isNotEmpty).toList();
