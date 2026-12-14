// Clones every fixture of fixtures.json at its pinned commit and runs pub get
// with the Flutter SDK the fixture runs on, see sdk.dart.
//
//   dart benchmark/prepare.dart --flutter-root=<sdk> [--fixtures=a,b] \
//     [--fixtures-file=top_packages.json]
import 'dart:convert';
import 'dart:io';

import 'sdk.dart';

Future<void> main(List<String> arguments) async {
  final args = {
    for (final argument in arguments)
      if (argument.startsWith('--')) argument.substring(2).split('=').first: argument.split('=').skip(1).join('='),
  };
  final defaultRoot = args['flutter-root'];
  if (defaultRoot == null) {
    stderr.writeln('--flutter-root=<flutter sdk> is required');
    exit(64);
  }
  final benchmarkDir = File.fromUri(Platform.script).parent.path;
  final fixturesDir = args['fixtures-dir'] ?? '$benchmarkDir/.fixtures';
  final fixturesFile = args['fixtures-file'] ?? 'fixtures.json';
  final file = File(fixturesFile).existsSync() ? File(fixturesFile) : File('$benchmarkDir/$fixturesFile');
  final all = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  final names = args['fixtures']?.split(',') ?? all.keys.toList();

  for (final name in names) {
    final fixture = all[name] as Map<String, dynamic>;
    final flutterRoot = await flutterRootOf(fixture, defaultRoot);
    final String root;
    if (fixture['sdk'] == true) {
      // The framework's own tests, at the commit of the SDK itself.
      root = '$flutterRoot/${fixture['path']}';
    } else {
      // Packages of one repository share a checkout, at one commit.
      final checkout = '$fixturesDir/${fixture['checkout'] ?? name}';
      if (!Directory('$checkout/.git').existsSync()) {
        await _run(['git', 'clone', '--filter=blob:none', fixture['url'] as String, checkout]);
      }
      await _run(['git', '-C', checkout, 'checkout', '--detach', fixture['sha'] as String]);
      if (fixture['submodules'] == true) {
        await _run(['git', '-C', checkout, 'submodule', 'update', '--init', '--recursive']);
      }
      // Apply shared fixes first. A checkout may already have the shared
      // patch from an earlier run without the platform-specific fixes.
      for (final patch in [
        File('$benchmarkDir/patches/$name.patch'),
        // Existing checkouts can already have the original isolation fixes.
        File('$benchmarkDir/patches/$name.names.patch'),
        File('$benchmarkDir/patches/$name.${Platform.operatingSystem}.patch'),
      ]) {
        if (!patch.existsSync()) continue;
        final applied = await Process.run('git', [
          '-C',
          checkout,
          'apply',
          '--reverse',
          '--check',
          patch.absolute.path,
        ]);
        if (applied.exitCode != 0) {
          await _run(['git', '-C', checkout, 'apply', patch.absolute.path]);
        }
      }
      root = '$checkout/${fixture['path']}';
    }
    final pub = fixture['dart'] == true ? '$flutterRoot/bin/dart' : '$flutterRoot/bin/flutter';
    await _run([pub, 'pub', 'get'], workingDirectory: root);
    // What the project's own CI runs before its tests, like a stub for a
    // gitignored file, with the fixture's SDK first on the PATH.
    for (final command in (fixture['setup'] as List? ?? const []).cast<String>()) {
      await _run(
        ['sh', '-c', command],
        workingDirectory: root,
        environment: {'PATH': '$flutterRoot/bin:${Platform.environment['PATH']}'},
      );
    }
    if (fixture['build_runner'] == true) {
      // The generated files are not checked in, the tests need them.
      await _run([
        '$flutterRoot/bin/dart',
        'run',
        'build_runner',
        'build',
        '--delete-conflicting-outputs',
      ], workingDirectory: root);
    }
    if (fixture['sdk'] != true && fixture['dart'] != true && _hasGoldens(root)) {
      // Goldens differ between macOS, Linux and GPUs. Rendered again on this
      // machine, both runners compare against the same images, which flutter
      // test made.
      await _run(['$flutterRoot/bin/flutter', 'test', '--update-goldens'], workingDirectory: root, mayFail: true);
    }
  }
}

bool _hasGoldens(String root) {
  final test = Directory('$root/test');
  return test.existsSync() &&
      test
          .listSync(recursive: true, followLinks: false)
          .any((it) => it is File && it.path.endsWith('.dart') && it.readAsStringSync().contains('matchesGoldenFile'));
}

Future<void> _run(
  List<String> command, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool mayFail = false,
}) async {
  stdout.writeln('\$ ${command.join(' ')}');
  final process = await Process.start(
    command.first,
    command.sublist(1),
    workingDirectory: workingDirectory,
    environment: environment,
    mode: ProcessStartMode.inheritStdio,
  );
  final exitCode = await process.exitCode;
  if (exitCode != 0) {
    stderr.writeln('failed with exit code $exitCode');
    if (!mayFail) {
      exit(exitCode);
    }
  }
}
