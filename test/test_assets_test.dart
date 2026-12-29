import 'dart:async';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/cli/watch.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/project/test_assets.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/saved_results.dart';
import 'package:test/test.dart';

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

  test('temporary Dart saves and Finder metadata are excluded from new assets', () {
    expect(canBeNewAsset('foo.dart.tmp.123.456'), isFalse);
    expect(canBeNewAsset('foo.dart.tmpl'), isTrue);
    expect(canBeNewAsset('foo.dart'), isTrue);
    expect(canBeNewAsset('.DS_Store'), isFalse);
    expect(canBeNewAsset('images/.DS_Store'), isFalse);
    expect(canBeNewAsset(r'images\.DS_Store'), isFalse);
    expect(canBeNewAsset('images/foo.DS_Store'), isTrue);
  });

  _assetTest('Finder metadata already in the bundle is not an asset source', (packages) {
    _write('$testAssetsDirectory/assets/.DS_Store');
    final metadata = File(_write('assets/.DS_Store'));
    expect(assetSources(packages), isEmpty);
    final before = assetFingerprint(packages);
    metadata.writeAsStringSync('changed');
    expect(assetFingerprint(packages), before);
  });

  _assetTest('a Dart save next to an asset leaves the bundle current, a new asset does not', (packages) {
    _write('$testAssetsDirectory/packages/kit/data.txt');
    _write('../kit/lib/data.txt');
    final source = _write('../kit/lib/kit.dart');
    final before = assetFingerprint(packages);
    File(source).writeAsStringSync('changed');
    expect(assetFingerprint(packages), before);
    final temporary = _write('../kit/lib/kit.dart___jb_tmp___');
    _write('../kit/lib/.kit.dart.swp');
    expect(assetFingerprint(packages), before);
    File(temporary).renameSync(source);
    expect(assetFingerprint(packages), before);

    final added = _write('../kit/lib/new.dart');
    final after = assetFingerprint(packages);
    expect(after, isNot(before));
    final renamed = File(added).renameSync('$added.renamed');
    expect(assetFingerprint(packages), isNot(after));
    renamed.deleteSync();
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

  _assetTest('only reachable workspace packages affect the bundle with a complete graph', (_) {
    final sibling = _write('../sibling/pubspec.yaml');
    final graph = File(_write('.dart_tool/package_graph.json'));
    const complete = '''
{"packages": [
  {"name":"app","dependencies":[],"devDependencies":["pub"]},
  {"name":"pub","dependencies":["kit"]},
  {"name":"kit","dependencies":[],"devDependencies":["sibling"]},
  {"name":"sibling","dependencies":[]},
  {"name":"flutter","dependencies":[]}
]}
''';
    graph.writeAsStringSync(complete);
    final packages = _packages(workspace: true);
    expect(packages.pubspecs, [Directory.current.uri.resolve('../kit/pubspec.yaml').toFilePath()]);
    final before = assetFingerprint(packages);
    File(sibling).writeAsStringSync('changed');
    expect(assetFingerprint(packages), before);

    for (final partial in [
      '{',
      complete.replaceFirst('"app"', '"other"'),
      complete.replaceFirst('"pub","dependencies"', '"other","dependencies"'),
    ]) {
      graph.writeAsStringSync(partial);
      expect(_packages(workspace: true).pubspecs, contains(sibling));
    }
    graph.deleteSync();
    expect(_packages(workspace: true).pubspecs, contains(sibling));
  });

  test('recognizes a package pubspec through another watch of the same directory', () {
    expect(changesPubspec(FileSystemCreateEvent('link/pubspec.yaml', false)), isTrue);
    expect(changesPubspec(FileSystemMoveEvent('link/tmp', false, 'link/pubspec.yaml')), isTrue);
    expect(changesPubspec(FileSystemMoveEvent('link/tmp', false, 'link/other.yaml')), isFalse);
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

  _assetTest('an edit during the first bundle leaves no fingerprint or saved pass', (packages) async {
    _write('assets/data.txt');
    final sdk = _flutter(['$testAssetsDirectory/assets/data.txt', 'assets/data.txt']);
    expect(await ensureTestAssets(sdk, packages), isTrue);
    expect(bundledFingerprint(), isEmpty);
    expect(assetsUpToDate(packages), isFalse);

    const file = 'a_test.dart';
    _write(file);
    File(_write('.dart_tool/package_config.json')).writeAsStringSync('{"packages":[]}');
    SavedResults load() => SavedResults.load(sdk, Options.parse([]), PackageConfig.load(), [file], null);
    final saved = load();
    saved.sources.settle();
    final start = DateTime.now();
    saved.record(
      names: const ['$file one'],
      results: {0: TestResult(1, [], null)},
      uncertain: {},
      reads: FileReads(saved.roots),
      runStart: start,
      declareStart: start,
    );
    expect(load().hasLoaded(file), isFalse);
    expect(load().check([file], null).files, isEmpty);
  });

  _assetTest('a just edited asset and Flutter writes next to a root asset are safe to bundle', (packages) async {
    _write('analysis_options.yaml');
    _write('$testAssetsDirectory/assets/data.txt');
    final sdk = _flutter(['$testAssetsDirectory/.env', 'analysis_options.yaml', 'build/file', '.dart_tool/file']);
    _write('.env');
    _write('assets/data.txt');
    expect(await ensureTestAssets(sdk, packages), isTrue);
    expect(File('analysis_options.yaml').readAsStringSync(), 'a');
    expect(assetsUpToDate(packages), isTrue);
    expect(await ensureTestAssets(sdk, packages), isFalse);
  });

  _assetTest('detects changes to known assets, neighbors and declarations during a rebuild', (packages) async {
    _write('$testAssetsDirectory/assets/data.txt');
    _write('assets/data.txt');
    for (final path in ['assets/data.txt', 'assets/new.txt', 'pubspec.yaml', 'pubspec.lock', '../kit/pubspec.yaml']) {
      expect(await ensureTestAssets(_flutter([path]), packages), isTrue);
      expect(bundledFingerprint(), isEmpty, reason: path);
    }
  });

  _assetTest('distinguishes a missing Flutter executable from a failed bundle', (packages) async {
    await expectLater(ensureTestAssets(_Flutter(), packages), throwsA(isA<ProcessException>()));
    for (final output in ['missing asset', '']) {
      final sdk = _flutterScript([
        if (output.isNotEmpty) 'echo $output',
        if (Platform.isWindows) 'exit /b 2' else 'exit 2',
      ]);
      final expected = output.isEmpty ? 'flutter test failed (exit 2)' : output;
      await expectLater(
        ensureTestAssets(sdk, packages),
        throwsA(isA<AssetBundleError>().having((it) => it.output, 'output', expected)),
      );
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

class _Flutter extends Sdk {
  _Flutter() : super.flutter(Directory.current.uri.resolve('../sdk').toFilePath());

  @override
  String get trackingFlag => '--track-widget-creation';
}

Sdk _flutter(List<String> writes) {
  return _flutterScript([
    for (final path in ['$testAssetsDirectory/AssetManifest.bin', ...writes])
      'echo changed > "${(File(path)..parent.createSync(recursive: true)).path}"',
    'echo Does not exist',
  ]);
}

Sdk _flutterScript(List<String> commands) {
  final sdk = _Flutter();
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
    }, _Project(app));
  });
}

// Setting Directory.current would also move tests running in other isolates.
final class _Project extends IOOverrides {
  _Project(this.app);

  final Directory app;

  @override
  Directory getCurrentDirectory() => app;

  @override
  File createFile(String path) => super.createFile(app.uri.resolveUri(Uri.file(path)).toFilePath());

  @override
  Directory createDirectory(String path) => super.createDirectory(app.uri.resolveUri(Uri.file(path)).toFilePath());
}

AssetPackages _packages({bool workspace = false}) {
  String pathOf(String path) => Directory.current.uri.resolve(path).toFilePath();
  return AssetPackages(
    Sdk.flutter(pathOf('../sdk')),
    PackageConfig([
      for (final (name, dir) in [
        ('app', '.'),
        ('kit', '../kit'),
        if (workspace) ('sibling', '../sibling'),
        ('pub', '../hosted/pub.dev/pub-1.0.0'),
        ('flutter', '../sdk/flutter'),
      ])
        (name: name, root: withoutSlash(pathOf(dir)), lib: pathOf('$dir/lib/')),
    ]),
  );
}
