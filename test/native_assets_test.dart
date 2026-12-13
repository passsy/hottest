import 'dart:io';

import 'package:hottest/src/native_assets.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';

void main() {
  test('hottest runs a native build hook with the SDK executable before testing', () async {
    final fixture = await Fixture.dart('hottest_build_hook_');
    addTearDown(fixture.dispose);
    fixture.write('pubspec.yaml', '''
name: fixture
environment:
  sdk: ^3.12.0
dependencies:
  hooks: ^2.0.0
dev_dependencies:
  test: any
''');
    fixture.write('hook/build.dart', '''
import 'package:hooks/hooks.dart';

Future<void> main(List<String> args) async {
  await build(args, (input, output) async {});
}
''');
    fixture.write('test/hook_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test('hook completed', () {
    expect(File('build/hottest/native_assets.json').existsSync(), isTrue);
  });
}
''');
    // Resolve a real package graph so hooks_runner compiles and launches the
    // hook. On Windows this requires an absolute path ending in dart.exe.
    final get = await Process.run(Platform.resolvedExecutable, [
      'pub',
      'get',
      '--offline',
    ], workingDirectory: fixture.root);
    expect(get.exitCode, 0, reason: get.stderr.toString());

    final run = await fixture.run(['--workers=1']);
    expect(run.exitCode, 0, reason: run.combined);
    expect(run.tests['hook completed']?.result, 'success');
  });

  test('a package without build hooks writes no native assets', () async {
    final file = File('${Directory.systemTemp.createTempSync('hottest_native_assets').path}/native_assets.json');
    final hasHooks = await buildNativeAssets(
      dartExecutable: Platform.resolvedExecutable,
      packageConfigPath: '.dart_tool/package_config.json',
      runPackage: 'hottest',
      nativeAssetsFile: file,
    );
    expect(hasHooks, isFalse);
    expect(file.existsSync(), isFalse);
  });

  test('a project resolved by a pub without a package graph writes no native assets', () async {
    final dir = Directory.systemTemp.createTempSync('hottest_native_assets');
    final config = File('.dart_tool/package_config.json').copySync('${dir.path}/package_config.json');
    final file = File('${dir.path}/native_assets.json');
    final hasHooks = await buildNativeAssets(
      dartExecutable: Platform.resolvedExecutable,
      packageConfigPath: config.path,
      runPackage: 'hottest',
      nativeAssetsFile: file,
    );
    expect(hasHooks, isFalse);
    expect(file.existsSync(), isFalse);
  });
}
