import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'package:hottest/src/compile/fingerprint.dart';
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
    for (final package in config.packages) {
      if (!isPinned(package.lib)) {
        _byName[package.name] = (root: package.root, lib: package.lib);
        if (realPath(package.root) != project) {
          pubspecs.add('${withSeparator(package.root)}pubspec.yaml');
        }
      }
    }
    pubspecs.sort();
  }

  final _byName = <String, ({String root, String lib})>{};
  final pubspecs = <String>[];
  late final bool _hasLocalPackages = Directory('packages').existsSync();

  static final _packageAsset = RegExp('^packages/([^/]+)/');

  /// Flutter looks in the project first, even under packages/.
  String? projectAsset(String bundled) {
    final path = bundled.replaceAll(r'\', '/');
    final match = _packageAsset.firstMatch(path);
    if ((match == null || _hasLocalPackages) && File(path).existsSync()) {
      return path.replaceAll('/', Platform.pathSeparator);
    }
    final package = _byName[match?[1]];
    if (match == null || package == null) {
      return null;
    }
    // Declared by the package itself, or by another package under packages/.
    final relative = path.substring(match.end).replaceAll('/', Platform.pathSeparator);
    for (final base in [withSeparator(package.root), package.lib]) {
      if (File('$base$relative').existsSync()) {
        return '$base$relative';
      }
    }
    return null;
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
      .map((file) => packages.projectAsset(file.path.substring(bundle.path.length + 1)))
      .nonNulls
      .toList()
    ..sort();
}

/// The directories of the assets cover files added next to them.
String assetFingerprint(AssetPackages packages) {
  final assets = assetSources(packages);
  return [
    for (final path in ['pubspec.yaml', lockfilePath, ...packages.pubspecs])
      '$path:${digestOfFile(realPath(path)) ?? fileStamp(File(path))}',
    for (final path in assets) '$path:${fileStamp(File(path))}',
    for (final directory in assets.map((it) => File(it).parent.path).toSet())
      '$directory/:${Directory(directory).statSync().modified.microsecondsSinceEpoch}',
  ].join('\n');
}

/// The [assetFingerprint] of the last bundle, empty without one.
String bundledFingerprint() {
  final file = File(_bundledFingerprintPath);
  return file.existsSync() ? file.readAsStringSync() : '';
}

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
  final fingerprintFile = File(_bundledFingerprintPath);
  final isUpToDate = bundledFingerprint() == assetFingerprint(packages);
  if (isUpToDate) {
    return false;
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
  // flutter leaves a bundle that is up to date untouched.
  final bundled = File('$testAssetsDirectory/AssetManifest.bin').existsSync();
  final output = '${result.stdout}\n${result.stderr}';
  if (!bundled || !output.contains('Does not exist')) {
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
