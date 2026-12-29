import 'dart:io';

import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/project/test_assets.dart';
import 'package:test/test.dart';

void main() {
  test('finds the sources of bundled assets in the project and its path packages', () {
    final packages = _project();
    for (final name in ['images/a.png', 'images/2.0x/a.png', 'fonts/a.ttf', 'shaders/a.frag', 'lib/a.txt']) {
      final source = _write('../kit/$name');
      final path = 'packages/kit/${name.replaceFirst('lib/', '')}';
      _write('$testAssetsDirectory/$path');
      expect(packages.projectAsset(path), source);
      expect(packages.projectAsset(path.replaceAll('/', r'\')), source);
      final before = assetFingerprint(packages);
      File(source).setLastModifiedSync(DateTime(2010));
      expect(assetFingerprint(packages), isNot(before));
    }
    _write('packages/kit/a.txt');
    expect(
      packages.projectAsset('packages/kit/a.txt'),
      'packages${Platform.pathSeparator}kit${Platform.pathSeparator}a.txt',
    );
    _write('$testAssetsDirectory/assets/data.txt');
    final asset = _write('assets/data.txt');
    final before = assetFingerprint(packages);
    File(asset).setLastModifiedSync(DateTime(2010));
    expect(assetFingerprint(packages), isNot(before));
    _write('../hosted/pub.dev/pub-1.0.0/a.txt');
    _write('../sdk/flutter/a.txt');
    expect(packages.projectAsset('packages/pub/a.txt'), isNull);
    expect(packages.projectAsset('packages/flutter/a.txt'), isNull);
    expect(packages.pubspecs, [Directory.current.uri.resolve('../kit/pubspec.yaml').toFilePath()]);
    expect(assetSources(packages), isNot(contains(packages.pubspecs.single)));
  });

  test('counts pubspecs and the lockfile by content', () {
    final packages = _project();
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

String _write(String path) {
  final file = File.fromUri(Directory.current.uri.resolve(path))
    ..createSync(recursive: true)
    ..writeAsStringSync('a');
  return file.path;
}

AssetPackages _project() {
  final previous = Directory.current;
  final temp = Directory.systemTemp.createTempSync('hottest_assets_');
  addTearDown(() {
    Directory.current = previous;
    temp.deleteSync(recursive: true);
  });
  Directory.current = Directory('${temp.path}/app')..createSync();
  for (final path in ['pubspec.yaml', 'pubspec.lock', '../kit/pubspec.yaml', 'packages/local/a.txt']) {
    _write(path);
  }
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
