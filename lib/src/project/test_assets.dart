import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/package_kernels.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/run/watch_rerun.dart';

const testAssetsDirectory = 'build/unit_test_assets';

/// Only packages whose assets can change without a new lockfile or SDK.
class AssetPackages {
  AssetPackages(Sdk sdk, PackageConfig config) {
    if (!sdk.isFlutter) {
      return;
    }
    final isPinned = pinnedPaths(sdk, pubCache: config.pubCache);
    final project = realPath(Directory.current.path);
    final local = config.packages.where((it) => !isPinned(it.lib)).toList();
    final root = local.where((it) => realPath(it.root) == project).firstOrNull;
    final reachable = root == null ? null : _reachable(config, root.name);
    for (final package in local) {
      if (package != root && reachable != null && !reachable.contains(package.name)) {
        continue;
      }
      _byName[package.name] = (root: package.root, lib: package.lib);
      if (package != root) {
        pubspecs.add('${withSeparator(package.root)}pubspec.yaml');
      }
    }
    pubspecs.sort();
  }

  // The config also lists unrelated workspace members. Trust the graph only
  // when it accounts for every package, including pinned intermediaries.
  static Set<String>? _reachable(PackageConfig config, String root) {
    final file = File('${File(packageConfigPath).parent.path}/package_graph.json');
    try {
      final graph = packagesByName(jsonDecode(file.readAsStringSync()) as Map);
      if (config.packages.every((it) => graph.containsKey(it.name))) {
        return dependenciesOf(graph, root).toSet();
      }
    } on Object {
      // Older pub versions write no graph, and pub may be writing it now.
    }
    return null;
  }

  final _byName = <String, ({String root, String lib})>{};
  final pubspecs = <String>[];
  late final bool _hasLocalPackages = Directory('packages').existsSync();

  static final _packageAsset = RegExp('^packages/([^/]+)/');

  /// The bundle does not say which of several matching files Flutter used.
  Iterable<String> projectAssets(String bundled) sync* {
    final path = _decodeAssetPath(bundled.replaceAll(r'\', '/'));
    final match = _packageAsset.firstMatch(path);
    if ((match == null || _hasLocalPackages) && File(path).existsSync()) {
      yield path.replaceAll('/', Platform.pathSeparator);
    }
    final package = _byName[match?[1]];
    if (match == null || package == null) {
      return;
    }
    // Declared by the package itself, or by another package under packages/.
    final relative = path.substring(match.end).replaceAll('/', Platform.pathSeparator);
    for (final base in [withSeparator(package.root), package.lib]) {
      if (File('$base$relative').existsSync()) {
        yield '$base$relative';
      }
    }
  }
}

// Flutter writes URI-encoded names, but other files may be in the bundle.
String _decodeAssetPath(String path) {
  try {
    return Uri.decodeFull(path);
  } on Object {
    return path;
  }
}

/// The files that can change under the last bundle.
List<String> assetSources(AssetPackages packages) {
  final bundle = Directory(testAssetsDirectory);
  if (!bundle.existsSync()) {
    return const [];
  }
  return bundle
      .listSync(recursive: true)
      .whereType<File>()
      .expand((file) => packages.projectAssets(file.path.substring(bundle.path.length + 1)))
      .toList()
    ..sort();
}

// Editors save Dart sources through temporary files in the same directory.
final _ignoredNeighbor = RegExp(
  r'(?:^|[/\\])\.DS_Store$|'
  r'\.dart(?:___jb_(?:tmp|old)___|\.sw[a-z]|\.tmp(?:\.[\w.-]+)?|~)$',
);

bool canBeNewAsset(String path) => !_ignoredNeighbor.hasMatch(path);

Iterable<String> assetNeighbors(String directory) {
  try {
    return Directory(directory).listSync(followLinks: false).map((it) => it.path).where(canBeNewAsset);
  } on FileSystemException {
    // The directory may have gone away after finding its assets.
    return const [];
  }
}

/// The directories of the assets cover files added next to them.
String assetFingerprint(AssetPackages packages) {
  final assets = assetSources(packages);
  return [
    for (final path in ['pubspec.yaml', lockfilePath, ...packages.pubspecs])
      '$path:${digestOfFile(realPath(path)) ?? fileStamp(File(path))}',
    for (final path in assets) '$path:${fileStamp(File(path))}',
    for (final directory in assets.map((it) => File(it).parent.path).toSet())
      ...(assetNeighbors(directory).toList()..sort()),
  ].join('\n');
}

/// The [assetFingerprint] of the last bundle, empty without one.
String bundledFingerprint() {
  final file = File(_bundledFingerprintPath);
  return file.existsSync() ? file.readAsStringSync() : '';
}

bool assetsUpToDate(AssetPackages packages) => bundledFingerprint() == assetFingerprint(packages);

const _bundledFingerprintPath = '$outDir/assets.fingerprint';

/// Bundles the assets into [testAssetsDirectory] when they changed since the last
/// bundle. True when it bundled.
///
/// A trivial `flutter test` run bundles them exactly like for the tests:
/// shaders for the tester, assets of dev dependencies included.
Future<bool> ensureTestAssets(Sdk sdk, AssetPackages packages) async {
  if (!sdk.isFlutter) {
    return false;
  }
  if (assetsUpToDate(packages)) {
    return false;
  }
  // Flutter can miss deleted or backdated assets while the manifest exists.
  // Invalidate the fingerprint first in case the rebuild fails.
  final fingerprintFile = File(_bundledFingerprintPath);
  final manifest = File('$testAssetsDirectory/AssetManifest.bin');
  for (final file in [fingerprintFile, manifest]) {
    try {
      file.deleteSync();
    } on PathNotFoundException {
      // No previous bundle.
    }
  }
  // flutter test builds the bundle and the native assets before it loads the
  // test files, so a missing one skips the compile and the tester, and fails
  // only after the bundle is written.
  const missing = '$outDir/bundle_assets_only_test.dart';
  // Every flutter command migrates analysis_options.yaml, bundling the assets
  // for hottest must not change the project's files.
  final analysisOptions = File('analysis_options.yaml');
  final options = analysisOptions.existsSync() ? analysisOptions.readAsBytesSync() : null;
  final result = await Process.run(sdk.flutter, ['test', '--no-pub', missing]);
  if (options != null) {
    final isChanged = !analysisOptions.existsSync() || !sameBytes(analysisOptions.readAsBytesSync(), options);
    if (isChanged) {
      analysisOptions.writeAsBytesSync(options);
    }
  }
  final output = '${result.stdout}\n${result.stderr}';
  if (!manifest.existsSync() || !output.contains('Does not exist')) {
    throw ProcessException(sdk.flutter, ['test', '--no-pub', missing], output, result.exitCode);
  }
  fingerprintFile.parent.createSync(recursive: true);
  fingerprintFile.writeAsStringSync(assetFingerprint(packages));
  return true;
}

bool sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}
