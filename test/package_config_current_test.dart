import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:test/test.dart';

final _resolved = DateTime(2026, 1, 1, 12);
final _before = _resolved.subtract(const Duration(minutes: 1));
final _after = _resolved.add(const Duration(seconds: 1));

void main() {
  test('accepts a package config written after its inputs', () {
    final project = _givenProject(['meta']);
    project.write('pubspec.yaml', 'dependencies:\n  meta: any\n', _before);
    project.write('pubspec.lock', 'packages:\n  meta: {}\n', _resolved);

    checkPackageConfigCurrent(packageConfig: project.config, package: project.root);
  });

  test('accepts a newer pubspec whose packages the config has', () {
    // A branch switch touches the pubspec, and pub get leaves an unchanged
    // package config as it is.
    final project = _givenProject(['meta', 'test']);
    project.write('pubspec.yaml', 'dependencies:\n  meta: any\ndev_dependencies:\n  test: any\n', _after);

    checkPackageConfigCurrent(packageConfig: project.config, package: project.root);
  });

  test('refuses a newer pubspec that names a package the config lacks', () {
    final project = _givenProject(['meta']);
    project.write('pubspec.yaml', 'dependencies:\n  meta: any\n  equatable: any\n', _after);

    expect(
      () => checkPackageConfigCurrent(packageConfig: project.config, package: project.root),
      throwsA(
        isA<UsageException>().having(
          (it) => it.message,
          'message',
          '${project.root}${Platform.pathSeparator}pubspec.yaml names equatable, which the package config lacks. Run pub get.',
        ),
      ),
    );
  });

  test('refuses a newer lockfile that names a package the config lacks', () {
    final project = _givenProject(['meta']);
    project.write('pubspec.lock', 'packages:\n  meta: {}\n  equatable: {}\n', _after);

    expect(
      () => checkPackageConfigCurrent(packageConfig: project.config, package: project.root),
      throwsA(isA<UsageException>().having((it) => it.message, 'message', contains('names equatable'))),
    );
  });

  test('refuses a newer pubspec_overrides.yaml of the package in a workspace', () {
    final project = _givenProject(['member', 'meta']);
    final member = '${project.root}/packages/member';
    project.write('packages/member/pubspec_overrides.yaml', 'dependency_overrides:\n  equatable: any\n', _after);

    expect(
      () => checkPackageConfigCurrent(packageConfig: project.config, package: member),
      throwsA(
        isA<UsageException>().having(
          (it) => it.message,
          'message',
          startsWith('$member${Platform.pathSeparator}pubspec_overrides.yaml'),
        ),
      ),
    );
  });

  test('refuses a newer pubspec_overrides.yaml at the root of a workspace', () {
    final project = _givenProject(['member', 'meta']);
    final member = '${project.root}/packages/member';
    project.write('packages/member/pubspec.yaml', 'dependencies:\n  meta: any\n', _before);
    project.write('pubspec_overrides.yaml', 'dependency_overrides:\n  equatable: any\n', _after);

    expect(
      () => checkPackageConfigCurrent(packageConfig: project.config, package: member),
      throwsA(
        isA<UsageException>().having(
          (it) => it.message,
          'message',
          startsWith('${project.root}${Platform.pathSeparator}pubspec_overrides.yaml'),
        ),
      ),
    );
  });
}

/// A project whose package config, written at [_resolved], has [packages].
_Project _givenProject(List<String> packages) {
  final directory = Directory.systemTemp.createTempSync('hottest_package_config_');
  addTearDown(() => directory.deleteSync(recursive: true));
  final root = directory.resolveSymbolicLinksSync();
  final config = File('$root/.dart_tool/package_config.json')
    ..createSync(recursive: true)
    ..writeAsStringSync(
      jsonEncode({
        'packages': [
          for (final name in packages) {'name': name, 'rootUri': '../$name'},
        ],
      }),
    )
    ..setLastModifiedSync(_resolved);
  return _Project(root, config.path);
}

class _Project {
  _Project(this.root, this.config);

  final String root;
  final String config;

  void write(String path, String content, DateTime modified) {
    File('$root/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(content)
      ..setLastModifiedSync(modified);
  }
}
