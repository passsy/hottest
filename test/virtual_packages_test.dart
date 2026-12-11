import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/compile/virtual_packages.dart';
import 'package:test/test.dart';

void main() {
  /// An app in `app/` with a path dependency in `packages/core/` and a
  /// hosted package, like a monorepo checkout in [repository].
  VirtualPackages appWithPathDependency(Directory repository) {
    final config = File('${repository.path}/app/.dart_tool/package_config.json')..createSync(recursive: true);
    config.writeAsStringSync(
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {'name': 'app', 'rootUri': '../', 'packageUri': 'lib/'},
          {'name': 'core', 'rootUri': '../../packages/core/', 'packageUri': 'lib/'},
          {'name': 'path', 'rootUri': 'file:///pub-cache/hosted/pub.dev/path-1.9.1/', 'packageUri': 'lib/'},
        ],
      }),
    );
    Directory('${repository.path}/packages/core').createSync(recursive: true);
    return VirtualPackages.of(config, Directory('${repository.path}/app'));
  }

  Directory temporaryRepository() {
    final repository = Directory.systemTemp.createTempSync('virtual_packages').absolute;
    addTearDown(() => repository.deleteSync(recursive: true));
    return repository;
  }

  test('the root holds the project and its relative path dependencies', () {
    final repository = temporaryRepository();
    final virtual = appWithPathDependency(repository);
    final root = Directory(virtual.root).resolveSymbolicLinksSync();
    expect(root, repository.resolveSymbolicLinksSync());
    expect(virtual.currentDirectory, 'app');
  });

  test('relative packages move below the virtual root, others keep their URI', () {
    final config = jsonDecode(appWithPathDependency(temporaryRepository()).configJson) as Map<String, Object?>;
    final packages = {
      for (final package in (config['packages']! as List).cast<Map<String, Object?>>())
        package['name']: package['rootUri'],
    };
    expect(packages, {
      'app': 'org-dartlang-root:///app/',
      'core': 'org-dartlang-root:///packages/core/',
      'path': 'file:///pub-cache/hosted/pub.dev/path-1.9.1/',
    });
  });

  test('a virtual URI maps back to its file, and printed URIs to paths', () {
    final virtual = appWithPathDependency(temporaryRepository());
    expect(
      virtual.fileOf(Uri.parse('org-dartlang-root:///packages/core/lib/core.dart')),
      Uri.directory(virtual.root).resolve('packages/core/lib/core.dart').toFilePath(),
    );
    expect(virtual.fileOf(Uri.parse('package:core/core.dart')), isNull);
    expect(
      virtual.inPaths('org-dartlang-root:///app/lib/a.dart:3:7: Error\norg-dartlang-root:///packages/core/lib/b.dart'),
      'lib/a.dart:3:7: Error\n${virtual.fileOf(Uri.parse('org-dartlang-root:///packages/core/lib/b.dart'))}',
    );
  });
}
