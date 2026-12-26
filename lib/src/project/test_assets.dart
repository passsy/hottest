import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';

const testAssetsDirectory = 'build/unit_test_assets';

/// The project files bundled into [testAssetsDirectory], from the last bundle.
///
/// A bundled file is the project file at the same path. Dependencies'
/// assets under `packages/` change with the lockfile, the fonts and shaders
/// of the SDK with the SDK.
List<String> assetSources() {
  final bundle = Directory(testAssetsDirectory);
  if (!bundle.existsSync()) {
    return const [];
  }
  return bundle
      .listSync(recursive: true)
      .whereType<File>()
      .map((file) => projectAsset(file.path.substring(bundle.path.length + 1)))
      .nonNulls
      .toList()
    ..sort();
}

String? projectAsset(String bundled) {
  if (bundled.startsWith('packages/')) {
    return null;
  }
  return File(bundled).existsSync() ? bundled : null;
}

/// Stamps of everything that goes into the bundle. The directories of the
/// assets cover files added next to them.
String assetFingerprint() {
  final assets = assetSources();
  return [
    for (final path in ['pubspec.yaml', lockfilePath, ...assets]) '$path:${fileStamp(File(path))}',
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
Future<bool> ensureTestAssets(Sdk sdk) async {
  if (!sdk.isFlutter) {
    return false;
  }
  final fingerprintFile = File(_bundledFingerprintPath);
  final isUpToDate = bundledFingerprint() == assetFingerprint();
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
  fingerprintFile.writeAsStringSync(assetFingerprint());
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
