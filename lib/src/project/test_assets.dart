import 'dart:async';
import 'dart:io';

import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/project_lock.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:yaml/yaml.dart';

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
      if (isPinned(package.lib)) {
        continue;
      }
      _byName[package.name] = (root: package.root, lib: package.lib);
      if (realPath(package.root) != project) {
        pubspecs.add('${withSeparator(package.root)}pubspec.yaml');
      }
    }
    pubspecs.sort();
  }

  final _byName = <String, ({String root, String lib})>{};
  final pubspecs = <String>[];

  Iterable<String> get declaredDirectories => [
    for (final path in ['pubspec.yaml', ...pubspecs]) ..._declaredDirectories(File(path)),
  ];

  late final bool _hasLocalPackages = Directory('packages').existsSync();

  static final _packageAsset = RegExp('^packages/([^/]+)/');

  /// The bundle does not say which of several matching files Flutter used.
  Iterable<String> projectAssets(String bundled, {Set<String>? directories}) sync* {
    for (final path in _candidates(bundled)) {
      final file = File(path);
      // A deleted source can leave just the bundle and its changed directory.
      directories?.add(file.absolute.parent.path);
      if (file.existsSync()) {
        yield path;
      }
    }
  }

  Iterable<String> _candidates(String bundled) sync* {
    final path = _decodeAssetPath(bundled.replaceAll(r'\', '/'));
    final match = _packageAsset.firstMatch(path);
    if (match == null || _hasLocalPackages) {
      yield path.replaceAll('/', Platform.pathSeparator);
    }
    final package = _byName[match?[1]];
    if (match == null || package == null) {
      return;
    }
    // Declared by the package itself, or by another package under packages/.
    final relative = path.substring(match.end).replaceAll('/', Platform.pathSeparator);
    for (final base in [withSeparator(package.root), package.lib]) {
      yield '$base$relative';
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
List<String> assetSources(AssetPackages packages, {Set<String>? directories}) {
  final bundle = Directory(testAssetsDirectory);
  if (!bundle.existsSync()) {
    return const [];
  }
  return bundle
      .listSync(recursive: true)
      .whereType<File>()
      .where((file) => baseName(file.path) != '.DS_Store')
      .expand((file) => packages.projectAssets(file.path.substring(bundle.path.length + 1), directories: directories))
      .toList()
    ..sort();
}

List<String> _neighbors(String directory) {
  final names = Directory(directory).listSync(followLinks: false).map((it) => it.path).toList();
  return names..sort();
}

// The same pattern as in Flutter, which also takes a name like `icons2x`.
final _variantDirectory = RegExp(r'\d+(\.\d*)?x$');

/// [directories] of assets, and the resolution folders in them such as `2.0x`.
/// One without a variant so far has no entry in the bundle.
Set<String> withVariantDirectories(Iterable<String> directories) {
  final variants = [
    for (final directory in directories)
      if (Directory(directory).existsSync())
        for (final it in Directory(directory).listSync().whereType<Directory>())
          if (_variantDirectory.hasMatch(it.path)) it.path,
  ];
  // A directory lists its entries in no particular order.
  return {...directories, ...variants..sort()};
}

// An empty asset directory has no entry in the bundle yet.
Iterable<String> _declaredDirectories(File pubspec) sync* {
  final flutter = _flutterSection(pubspec);
  final assets = flutter is Map ? flutter['assets'] : null;
  if (assets is List) {
    for (final asset in assets) {
      final path = asset is Map ? asset['path'] : asset;
      if (path is String && path.endsWith('/')) {
        yield withoutSlash(pubspec.absolute.uri.resolveUri(Uri.file(path)).toFilePath());
      }
    }
  }
}

Object? _flutterSection(File pubspec) {
  if (!pubspec.existsSync()) {
    return null;
  }
  final spec = loadYaml(pubspec.readAsStringSync());
  return spec is Map ? spec['flutter'] : null;
}

Iterable<String> _stringsIn(Object? yaml) sync* {
  if (yaml is String) {
    yield yaml;
  } else if (yaml is Iterable) {
    yield* yaml.expand(_stringsIn);
  } else if (yaml is Map) {
    yield* yaml.values.expand(_stringsIn);
  }
}

/// What can make a bundle that failed succeed: the pubspecs and what they
/// declare. Unlike [assetFingerprint] it needs no bundle, and covers files
/// that are missing.
String _declaredInputs(AssetPackages packages) {
  final lines = [_declarations(packages)];
  final variants = <String, Set<String>>{};
  for (final path in ['pubspec.yaml', ...packages.pubspecs]) {
    final pubspec = File(path);
    // Assets, fonts and shaders. Other strings name no file, now or later.
    for (final declared in _stringsIn(_flutterSection(pubspec))) {
      final relative = declared.replaceAll('/', Platform.pathSeparator);
      for (final file in {
        '${withSeparator(pubspec.absolute.parent.path)}$relative',
        ...packages._candidates(declared),
      }) {
        if (Directory(file).existsSync()) {
          for (final directory in withVariantDirectories([file])) {
            lines.add('$directory:${fileStamp(File(directory))}');
            lines.addAll([for (final it in _neighbors(directory)) '$it:${fileStamp(File(it))}']);
          }
        } else {
          // Flutter accepts a variant even when the base asset is missing.
          final parent = File(file).parent.path;
          final directories = variants.putIfAbsent(parent, () => withVariantDirectories([parent]));
          for (final directory in directories) {
            final asset = '${withSeparator(directory)}${baseName(file)}';
            if (File(asset).existsSync()) {
              lines.add('$asset:${fileStamp(File(asset))}');
            }
          }
        }
      }
    }
  }
  return lines.join('\n');
}

/// Flutter could not bundle the assets, for example as one is missing.
class AssetBundleError extends ProcessException {
  AssetBundleError(super.executable, super.arguments, super.message, super.errorCode, this._packages, this._inputs);

  final AssetPackages _packages;

  /// From before Flutter started, to notice a change while it ran.
  final String _inputs;

  /// Completes once the pubspecs or the declared assets changed and then
  /// stayed the same for a moment, as files can come back one by one. Stops
  /// looking after [cancelled].
  Future<void> inputsChanged({required Future<void> cancelled}) {
    final changed = Completer<void>();
    String? last;
    final timer = Timer.periodic(const Duration(milliseconds: 200), (timer) {
      final inputs = _inputsNow();
      final isSettled = inputs != null && inputs == last;
      if (isSettled && inputs != _inputs) {
        timer.cancel();
        changed.complete();
      }
      last = inputs;
    });
    unawaited(cancelled.whenComplete(timer.cancel));
    return changed.future;
  }

  /// Null while a file goes away, or a pubspec is only half edited.
  String? _inputsNow() {
    try {
      if (!File(packageConfigPath).existsSync()) {
        return null;
      }
      return _declaredInputs(_packages);
    } on FileSystemException {
      return null;
    } on YamlException {
      return null;
    }
  }
}

String _declarations(AssetPackages packages) => [
  for (final path in ['pubspec.yaml', lockfilePath, packageConfigPath, ...packages.pubspecs])
    '$path:${digestOfFile(realPath(path)) ?? fileStamp(File(path))}',
].join('\n');

/// The directories of the assets cover files added next to them.
String assetFingerprint(AssetPackages packages) => _fingerprint(packages, assetSources(packages));

String _fingerprint(AssetPackages packages, List<String> assets) => [
  _declarations(packages),
  for (final path in assets) '$path:${fileStamp(File(path))}',
  for (final directory in withVariantDirectories({
    ...packages.declaredDirectories,
    for (final path in assets) File(path).absolute.parent.path,
  }))
    if (Directory(directory).existsSync()) ..._neighbors(directory) else '$directory:missing',
].join('\n');

/// Check the old inputs again after Flutter finishes. Only the new bundle
/// tells us about a newly declared file. If it changed during the build we
/// cannot tell what Flutter read, so leave the bundle without a fingerprint.
String? _afterBundle(AssetPackages packages, List<String> previous, String before, DateTime cutoff, String rootStamp) {
  final directories = <String>{};
  final assets = assetSources(packages, directories: directories);
  final fingerprint = _fingerprint(packages, assets);
  if (previous.any((it) => !File(it).existsSync()) || _fingerprint(packages, previous) != before) {
    return null;
  }
  bool recent(FileSystemEntity entity) {
    final stat = entity.statSync();
    return !stat.modified.isBefore(cutoff) || !stat.changed.isBefore(cutoff);
  }

  final known = previous.toSet();
  for (final path in assets) {
    if (!known.contains(path) && recent(File(path))) {
      return null;
    }
  }
  final watched = {for (final path in previous) File(path).absolute.parent.path};
  // Creating build/ just before the first bundle makes the root recent.
  if (fileStamp(File('.')) == rootStamp) {
    watched.add(Directory.current.path);
  }
  for (final directory in withVariantDirectories(directories).difference(watched)) {
    if (recent(Directory(directory))) {
      return null;
    }
  }
  return fingerprint;
}

/// The [assetFingerprint] of the last bundle, empty without one.
String bundledFingerprint() {
  try {
    return File(_bundledFingerprintPath).readAsStringSync();
  } on FileSystemException {
    // None yet, or another hottest in this project replaces it right now.
    return '';
  }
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
  // Another hottest in this project can bundle them right now.
  final lock = await ProjectLock.waitAsync(File('$outDir/assets.lock')..parent.createSync(recursive: true));
  try {
    if (_isBundled(packages)) {
      return false;
    }
    await _bundleTestAssets(sdk, packages);
    return true;
  } finally {
    lock.release();
  }
}

bool _isBundled(AssetPackages packages) =>
    assetsUpToDate(packages) && File('$testAssetsDirectory/AssetManifest.bin').existsSync();

Future<void> _bundleTestAssets(Sdk sdk, AssetPackages packages) async {
  final previous = assetSources(packages);
  final before = _fingerprint(packages, previous);
  final inputs = _declaredInputs(packages);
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
  fingerprintFile.parent.createSync(recursive: true);
  final rootStamp = fileStamp(File('.'));
  final cutoff = DateTime.now().subtract(fileTimeLag);
  final result = await Process.run(sdk.flutter, ['test', '--no-pub', missing]);
  if (options != null) {
    final isChanged = !analysisOptions.existsSync() || !sameBytes(analysisOptions.readAsBytesSync(), options);
    if (isChanged) {
      analysisOptions.writeAsBytesSync(options);
    }
  }
  final output = '${result.stdout}\n${result.stderr}'.trim();
  if (!manifest.existsSync() || !output.contains('Does not exist')) {
    throw AssetBundleError(sdk.flutter, ['test', '--no-pub', missing], output, result.exitCode, packages, inputs);
  }
  final fingerprint = _afterBundle(packages, previous, before, cutoff, rootStamp);
  if (fingerprint != null) {
    fingerprintFile.writeAsStringSync(fingerprint);
  }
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
