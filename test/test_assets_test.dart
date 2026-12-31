import 'dart:async';
import 'dart:io';

import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/project/test_assets.dart';
import 'package:test/test.dart';

import 'src/project.dart';

void main() {
  _assetTest('finds the sources of bundled assets in the project and its path packages', (packages) {
    for (final name in ['images/a.png', 'images/2.0x/a.png', 'fonts/a.ttf', 'shaders/a.frag', 'lib/a.txt']) {
      final source = _write('../kit/$name');
      final path = 'packages/kit/${name.replaceFirst('lib/', '')}';
      _write('$testAssetsDirectory/$path');
      expect(packages.projectAssets(path), [source]);
      expect(packages.projectAssets(path.replaceAll('/', r'\')), [source]);
      final before = assetFingerprint(packages);
      File(source).setLastModifiedSync(DateTime(2010));
      expect(assetFingerprint(packages), isNot(before));
    }
    _write('packages/kit/a.txt');
    expect(packages.projectAssets('packages/kit/a.txt'), [
      'packages${Platform.pathSeparator}kit${Platform.pathSeparator}a.txt',
      Directory.current.uri.resolve('../kit/lib/a.txt').toFilePath(),
    ]);
    _write('$testAssetsDirectory/assets/data.txt');
    final asset = _write('assets/data.txt');
    final before = assetFingerprint(packages);
    File(asset).setLastModifiedSync(DateTime(2010));
    expect(assetFingerprint(packages), isNot(before));
    _write('../hosted/pub.dev/pub-1.0.0/a.txt');
    _write('../sdk/flutter/a.txt');
    expect(packages.projectAssets('packages/pub/a.txt'), isEmpty);
    expect(packages.projectAssets('packages/flutter/a.txt'), isEmpty);
    expect(packages.pubspecs, [Directory.current.uri.resolve('../kit/pubspec.yaml').toFilePath()]);
    expect(assetSources(packages), isNot(contains(packages.pubspecs.single)));
  });

  _assetTest('tracks URI-encoded assets in the project and path packages', (packages) {
    const name = 'Grüße #1 100%.txt';
    final encoded = Uri.encodeComponent(name);
    for (final (source, bundled) in [
      ('assets/$name', 'assets/$encoded'),
      ('../kit/images/$name', 'packages/kit/images/$encoded'),
    ]) {
      final file = File(source)..createSync(recursive: true);
      File('$testAssetsDirectory/$bundled').createSync(recursive: true);
      expect(packages.projectAssets(bundled.replaceAll('/', r'\')), isNotEmpty);
      final before = assetFingerprint(packages);
      file.writeAsStringSync('changed');
      expect(assetFingerprint(packages), isNot(before));
    }
    for (final path in ['assets/100%.txt', 'assets/%FF.txt']) {
      File(path).createSync();
      expect(packages.projectAssets(path), [path.replaceAll('/', Platform.pathSeparator)]);
    }
  });

  _assetTest('Finder metadata already in the bundle is not an asset source', (packages) {
    _write('$testAssetsDirectory/assets/.DS_Store');
    final metadata = File(_write('assets/.DS_Store'));
    expect(assetSources(packages), isEmpty);
    final before = assetFingerprint(packages);
    metadata.writeAsStringSync('changed');
    expect(assetFingerprint(packages), before);
  });

  _assetTest('tracks both files when a package has the same asset path under its root and lib', (packages) {
    _write('$testAssetsDirectory/packages/kit/data.txt');
    final root = _write('../kit/data.txt');
    final lib = _write('../kit/lib/data.txt');
    for (final path in [lib, root]) {
      final before = assetFingerprint(packages);
      File(path).writeAsStringSync('changed');
      expect(assetFingerprint(packages), isNot(before));
    }
  });

  _assetTest('detects an addition or a pubspec edit between bundling and watching', (packages) {
    _write('$testAssetsDirectory/packages/kit/data.txt');
    _write('../kit/lib/data.txt');
    File(_write('$outDir/assets.fingerprint')).writeAsStringSync(assetFingerprint(packages));
    expect(assetsUpToDate(packages), isTrue);
    final added = _write('../kit/lib/new.txt');
    expect(assetsUpToDate(packages), isFalse);
    File(added).deleteSync();
    expect(assetsUpToDate(packages), isTrue);
    File('pubspec.yaml').writeAsStringSync('changed');
    expect(assetsUpToDate(packages), isFalse);
  });

  _assetTest('detects the first file in an empty asset directory', (packages) {
    File('pubspec.yaml').writeAsStringSync('flutter:\n  assets:\n    - images/\n');
    Directory('images').createSync();
    final before = assetFingerprint(packages);
    _write('images/new.txt');
    expect(assetFingerprint(packages), isNot(before));
  });

  for (final folder in ['2.0x', '3x']) {
    _assetTest('detects the first variant in an existing $folder folder', (packages) {
      File('pubspec.yaml').writeAsStringSync('flutter:\n  assets:\n    - images/\n    - assets/logo.png\n');
      _write('images/logo.png');
      _write('assets/logo.png');
      _write('$testAssetsDirectory/assets/logo.png');
      _write('../kit/icons/logo.png');
      _write('$testAssetsDirectory/packages/kit/icons/logo.png');
      for (final directory in ['images', 'assets', '../kit/icons']) {
        Directory('$directory/$folder').createSync();
        final before = assetFingerprint(packages);
        _write('$directory/$folder/logo.png');
        expect(assetFingerprint(packages), isNot(before), reason: directory);
      }
    });
  }

  _assetTest('ignores files in other folders next to an asset', (packages) {
    _write('assets/logo.png');
    _write('$testAssetsDirectory/assets/logo.png');
    Directory('assets/raw').createSync();
    final before = assetFingerprint(packages);
    _write('assets/raw/logo.png');
    expect(assetFingerprint(packages), before);
  });

  _assetTest('a variant added during the first bundle leaves no fingerprint', (packages) async {
    _write('assets/logo.png');
    Directory('assets/2.0x').createSync();
    await Future<void>.delayed(fileTimeLag + const Duration(milliseconds: 50));
    final sdk = _flutter(['$testAssetsDirectory/assets/logo.png', 'assets/2.0x/logo.png']);
    expect(await ensureTestAssets(sdk, packages), isTrue);
    expect(bundledFingerprint(), isEmpty);
  });

  _assetTest('a variant added and removed during a rebuild leaves no fingerprint', (packages) async {
    _write('assets/logo.png');
    _write('$testAssetsDirectory/assets/logo.png');
    Directory('assets/2.0x').createSync();
    await Future<void>.delayed(fileTimeLag + const Duration(milliseconds: 50));
    const variant = 'assets/2.0x/logo.png';
    final sdk = _flutter([variant, '$testAssetsDirectory/$variant'], delete: variant);
    expect(await ensureTestAssets(sdk, packages), isTrue);
    expect(File(variant).existsSync(), isFalse);
    expect(File('$testAssetsDirectory/$variant').existsSync(), isTrue);
    expect(bundledFingerprint(), isEmpty);
  });

  _assetTest('asks Flutter to bundle again when a path package asset is replaced by an older file', (packages) async {
    final source = File(_write('../kit/images/data.txt'));
    _write('$testAssetsDirectory/packages/kit/images/data.txt');
    final manifest = File(_write('$testAssetsDirectory/AssetManifest.bin'));
    File(_write('$outDir/assets.fingerprint')).writeAsStringSync(assetFingerprint(packages));
    final missingSdk = FakeFlutter('../sdk');
    expect(await ensureTestAssets(missingSdk, packages), isFalse);
    source
      ..writeAsStringSync('b')
      ..setLastModifiedSync(DateTime(2010));
    // Flutter would reuse the old bundle if the manifest were still there.
    await expectLater(
      ensureTestAssets(missingSdk, packages),
      throwsA(isA<ProcessException>().having((error) => error.executable, 'executable', missingSdk.flutter)),
    );
    expect(manifest.existsSync(), isFalse);
  });

  _assetTest('an edit during the first bundle leaves no fingerprint', (packages) async {
    _write('assets/data.txt');
    final sdk = _flutter(['$testAssetsDirectory/assets/data.txt', 'assets/data.txt']);
    expect(await ensureTestAssets(sdk, packages), isTrue);
    expect(bundledFingerprint(), isEmpty);
    expect(assetsUpToDate(packages), isFalse);
  });

  _assetTest('detects changes to known assets, neighbors and declarations during a rebuild', (packages) async {
    _write('$testAssetsDirectory/assets/data.txt');
    _write('assets/data.txt');
    for (final path in ['assets/data.txt', 'assets/new.txt', 'pubspec.yaml', 'pubspec.lock', '../kit/pubspec.yaml']) {
      expect(await ensureTestAssets(_flutter([path]), packages), isTrue);
      expect(bundledFingerprint(), isEmpty, reason: path);
    }
  });

  _assetTest('a failed rebuild invalidates the bundle even after undoing the edit', (packages) async {
    final manifest = File(_write('$testAssetsDirectory/AssetManifest.bin'));
    File(_write('$outDir/assets.fingerprint')).writeAsStringSync(assetFingerprint(packages));
    final pubspec = File('pubspec.yaml')..writeAsStringSync('changed');
    final missingSdk = Sdk.flutter(Directory.current.uri.resolve('../sdk').toFilePath());
    await expectLater(ensureTestAssets(missingSdk, packages), throwsA(isA<ProcessException>()));
    pubspec.writeAsStringSync('a');
    expect(assetsUpToDate(packages), isFalse);
    expect(manifest.existsSync(), isFalse);
  });

  _assetTest('a failed bundle waits until the missing asset is there', (packages) async {
    File('pubspec.yaml').writeAsStringSync('flutter:\n  assets:\n    - images/a.png\n');
    final error = await _bundleError(packages);
    var isChanged = false;
    final changed = error.inputsChanged(cancelled: Completer<void>().future).then((_) => isChanged = true);
    _write('images/other.png');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(isChanged, isFalse);
    _write('images/a.png');
    await changed;
  });

  _assetTest('a failed bundle waits for a variant without a base asset', (packages) async {
    File('pubspec.yaml').writeAsStringSync('flutter:\n  assets:\n    - images/a.png\n');
    _write('images/2.0x/other.png');
    final error = await _bundleError(packages);
    final changed = error.inputsChanged(cancelled: Completer<void>().future);
    _write('images/2.0x/a.png');
    await changed;
  });

  _assetTest('a failed bundle notices a changed variant in a declared directory', (packages) async {
    File('pubspec.yaml').writeAsStringSync('flutter:\n  assets:\n    - images/\n');
    final variant = File(_write('images/2.0x/a.png'));
    final error = await _bundleError(packages);
    final changed = error.inputsChanged(cancelled: Completer<void>().future);
    variant.writeAsStringSync('fixed');
    await changed;
  });

  _assetTest('a failed bundle waits for the package config to come back', (packages) async {
    File('pubspec.yaml').writeAsStringSync('flutter:\n  assets:\n    - images/a.png\n');
    final error = await _bundleError(packages);
    var isChanged = false;
    final changed = error.inputsChanged(cancelled: Completer<void>().future).then((_) => isChanged = true);
    File(packageConfigPath).deleteSync();
    _write('images/a.png');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(isChanged, isFalse);
    _write(packageConfigPath);
    await changed;
  });

  _assetTest('a failed bundle waits for a font of a path package', (packages) async {
    File('../kit/pubspec.yaml').writeAsStringSync('''
flutter:
  fonts:
    - family: Kit
      fonts:
        - asset: packages/kit/fonts/a.ttf
''');
    final error = await _bundleError(packages);
    final changed = error.inputsChanged(cancelled: Completer<void>().future);
    _write('../kit/lib/fonts/a.ttf');
    await changed;
  });

  _assetTest('a failed bundle waits while the pubspec is half edited', (packages) async {
    final pubspec = File('pubspec.yaml')..writeAsStringSync('flutter:\n  assets:\n    - images/a.png\n');
    final error = await _bundleError(packages);
    var isChanged = false;
    final changed = error.inputsChanged(cancelled: Completer<void>().future).then((_) => isChanged = true);
    pubspec.writeAsStringSync('flutter: [');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(isChanged, isFalse);
    pubspec.writeAsStringSync('flutter:\n');
    await changed;
  });

  _assetTest('counts pubspecs and the lockfile by content', (packages) {
    for (final path in ['pubspec.yaml', 'pubspec.lock', '../kit/pubspec.yaml']) {
      final file = File(path);
      final before = assetFingerprint(packages);
      file
        ..writeAsStringSync('a')
        ..setLastModifiedSync(DateTime(2010));
      expect(assetFingerprint(packages), before);
      file
        ..writeAsStringSync('b')
        ..setLastModifiedSync(DateTime(2010));
      expect(assetFingerprint(packages), isNot(before));
    }
  });
}

Sdk _flutter(List<String> writes, {String? delete}) {
  return _flutterScript([
    for (final path in ['$testAssetsDirectory/AssetManifest.bin', ...writes])
      'echo changed > "${(File(path)..parent.createSync(recursive: true)).path}"',
    if (delete != null) '${Platform.isWindows ? 'del' : 'rm'} "${File(delete).absolute.path}"',
    'echo Does not exist',
  ]);
}

/// Of a Flutter that writes no bundle.
Future<AssetBundleError> _bundleError(AssetPackages packages) async {
  _write('.dart_tool/package_config.json');
  try {
    await ensureTestAssets(_flutterScript(['echo No file or variants found']), packages);
  } on AssetBundleError catch (error) {
    return error;
  }
  fail('bundled the assets');
}

Sdk _flutterScript(List<String> commands) {
  final sdk = FakeFlutter('../sdk');
  final script = File(sdk.flutter)..createSync(recursive: true);
  final lines = [if (Platform.isWindows) '@echo off' else '#!/bin/sh', ...commands];
  script.writeAsStringSync(lines.join(Platform.lineTerminator));
  if (!Platform.isWindows) {
    Process.runSync('chmod', ['+x', script.path]);
  }
  return sdk;
}

String _write(String path) {
  final file = File.fromUri(Directory.current.uri.resolve(path))
    ..createSync(recursive: true)
    ..writeAsStringSync('a');
  return file.path;
}

void _assetTest(String description, FutureOr<void> Function(AssetPackages) body) {
  test(description, () {
    final temp = Directory.systemTemp.createTempSync('hottest_assets_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final app = Directory('${temp.path}/app')..createSync();
    return IOOverrides.runWithIOOverrides(() {
      for (final path in ['pubspec.yaml', 'pubspec.lock', '../kit/pubspec.yaml', 'packages/local/a.txt']) {
        _write(path);
      }
      return body(_packages());
    }, Project(app));
  });
}

AssetPackages _packages() {
  String pathOf(String path) => Directory.current.uri.resolve(path).toFilePath();
  return AssetPackages(
    Sdk.flutter(pathOf('../sdk')),
    PackageConfig([
      for (final (name, dir) in [
        ('app', '.'),
        ('kit', '../kit'),
        ('pub', '../hosted/pub.dev/pub-1.0.0'),
        ('flutter', '../sdk/flutter'),
      ])
        (name: name, root: withoutSlash(pathOf(dir)), lib: pathOf('$dir/lib/')),
    ]),
  );
}
