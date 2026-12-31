import 'dart:collection';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/package_kernels.dart';
import 'package:hottest/src/project/generated_file.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:yaml/yaml.dart';

/// The Flutter root that `flutter --version --machine` reports.
String flutterRootOfCommand(String argument, List<String> command) {
  final root = Sdk._flutterRootOf(runSdk(argument, command, ['--version', '--machine']));
  if (root == null) {
    throw UsageException('$argument printed no flutterRoot for --version --machine');
  }
  return root;
}

/// The Dart SDK of the VM that [command] runs a script on.
String dartSdkOfCommand(String argument, List<String> command) {
  final probe = File('$outDir/sdk_probe.dart')..parent.createSync(recursive: true);
  writeIfChanged(probe, "import 'dart:io';\n\nvoid main() => stdout.write(Platform.resolvedExecutable);\n");
  return File(runSdk(argument, command, [probe.path])).parent.parent.path;
}

/// The Dart SDK a Dart package runs on: the one of the VM that runs
/// hottest. A native executable is no Dart VM, its launcher says which SDK,
/// and without one, as from a release, it is the `dart` on the PATH.
String dartSdkOfHottest() {
  final fromLauncher = Platform.environment['HOTTEST_DART_SDK'];
  if (fromLauncher != null) {
    return fromLauncher;
  }
  final vm = File(Platform.resolvedExecutable).parent.parent.path;
  if (isDartSdk(vm)) {
    return vm;
  }
  final dart = onPath('dart');
  if (dart == null) {
    throw UsageException('hottest needs a dart on the PATH to run the tests of a Dart package.');
  }
  // The dart of a Dart SDK, or the one of a Flutter SDK, which is a script
  // next to its cache.
  final bin = File(dart).resolveSymbolicLinksSync();
  final candidates = [File(bin).parent.parent.path, '${File(bin).parent.path}/cache/dart-sdk'];
  for (final candidate in candidates) {
    if (isDartSdk(candidate)) {
      return candidate;
    }
  }
  // A wrapper like puro's, which only running it resolves.
  return dartSdkOfCommand('The dart on the PATH', [dart]);
}

bool isDartSdk(String path) =>
    File('$path/version').existsSync() && File('$path/bin/snapshots/frontend_server_aot.dart.snapshot').existsSync();

/// The path of [executable] on the PATH, null when it is not there.
String? onPath(String executable) {
  final separator = Platform.isWindows ? ';' : ':';
  final names = Platform.isWindows ? ['$executable.exe', '$executable.bat'] : [executable];
  for (final directory in (Platform.environment['PATH'] ?? '').split(separator)) {
    for (final name in names) {
      final file = File('$directory${Platform.pathSeparator}$name');
      if (directory.isNotEmpty && file.existsSync()) {
        return file.path;
      }
    }
  }
  return null;
}

/// The stdout of [command] with [args], or a usage error.
String runSdk(String argument, List<String> command, List<String> args) {
  final ProcessResult result;
  try {
    result = Process.runSync(command.first, [...command.skip(1), ...args]);
  } on ProcessException catch (error) {
    throw UsageException('$argument can not be run: ${error.message}');
  }
  if (result.exitCode != 0) {
    throw UsageException('$argument failed:\n${result.stderr}');
  }
  return result.stdout as String;
}

/// Which of [sdkFlags], and its value.
typedef SdkRequest = ({String flag, String value});

/// Refuses a package config that an older or newer Dart resolved than the
/// one in the Flutter SDK at [flutterRoot]. Its language versions of the
/// SDK's own packages would be stale, and the compile fails far from the
/// cause. flutter test runs pub get in that case, hottest never does.
void checkResolvedWith(Map<dynamic, dynamic> config, String flutterRoot) {
  final resolvedWith = config['generatorVersion'] as String?;
  final versionFile = File('$flutterRoot/bin/cache/dart-sdk/version');
  if (resolvedWith == null || !versionFile.existsSync()) {
    return;
  }
  final sdkVersion = versionFile.readAsStringSync().trim();
  String minor(String version) => version.split('.').take(2).join('.');
  if (minor(resolvedWith) != minor(sdkVersion)) {
    throw UsageException(
      'pub get ran with Dart $resolvedWith, the Flutter SDK at $flutterRoot has Dart $sdkVersion. '
      'Run flutter pub get.',
    );
  }
}

/// Refuses a package config that lacks a package the pubspecs or the
/// lockfile of [package] name. The compile then fails far from the cause.
/// flutter test runs pub get in that case, hottest never does.
///
/// Only a file changed after the package config is read. pub leaves an
/// unchanged package config as it is, so a newer file alone, after a branch
/// switch, does not mean pub get has to run.
///
/// shortcut: compares package names only, a changed version or path of a
/// package the config has still compiles against the old one. Compare the
/// lockfile's versions with the config's root URIs when that bites.
void checkPackageConfigCurrent({required String packageConfig, required String package}) {
  final config = File(packageConfig).absolute;
  final resolved = config.lastModifiedSync();
  // In a pub workspace the lockfile and the root pubspec sit next to
  // .dart_tool at the root, the package's own pubspec in the package.
  final root = config.parent.parent.path;
  // The platform's separator, the paths are printed.
  final separator = Platform.pathSeparator;
  final inputs = {
    '$package${separator}pubspec.yaml',
    '$package${separator}pubspec_overrides.yaml',
    '$root${separator}pubspec.yaml',
    '$root${separator}pubspec_overrides.yaml',
    '$root${separator}pubspec.lock',
  };
  final changed = inputs.where((it) => File(it).existsSync() && File(it).lastModifiedSync().isAfter(resolved));
  if (changed.isEmpty) {
    return;
  }
  final packages = ((jsonDecode(config.readAsStringSync()) as Map)['packages'] as List).cast<Map>();
  final known = packages.map((it) => it['name'] as String).toSet();
  for (final input in changed) {
    final file = File(input);
    for (final name in _packageNames(file)) {
      if (!known.contains(name)) {
        throw UsageException('$input names $name, which the package config lacks. Run pub get.');
      }
    }
  }
}

/// The packages a pubspec, a pubspec_overrides.yaml or a lockfile names.
Set<String> _packageNames(File file) {
  final yaml = loadYaml(file.readAsStringSync());
  final names = <String>{};
  if (yaml is! Map) {
    return names;
  }
  for (final section in ['dependencies', 'dev_dependencies', 'dependency_overrides', 'packages']) {
    final packages = yaml[section];
    if (packages is Map) {
      names.addAll(packages.keys.cast<String>());
    }
  }
  return names;
}

/// [path] with the separators of the platform. flutter test hands the tests
/// a `Platform.executable` with backslashes only on Windows, and tests take
/// it apart to find the SDK.
String _native(String path) => Platform.isWindows ? path.replaceAll('/', r'\') : path;

/// The SDK the tests run on: Flutter's `flutter_tester` for a project that
/// depends on `flutter_test`, the Dart VM otherwise.
class Sdk {
  Sdk.flutter(String root) : flutterRoot = _native(root), dartSdk = _native('$root/bin/cache/dart-sdk');

  Sdk.dart(String dartSdk) : dartSdk = _native(dartSdk), flutterRoot = null;

  /// For Flutter, the SDK the project's packages were resolved with, which
  /// `flutter pub get` records in the package config, whether it came from
  /// puro, fvm or the PATH. The `dart` on the PATH may belong to another
  /// SDK. A Dart package runs on the SDK that runs hottest.
  ///
  /// [requested] overrides it, see [Options.sdk].
  factory Sdk.locate(SdkRequest? requested) {
    final file = File(packageConfigPath);
    if (!file.existsSync()) {
      throw UsageException('No .dart_tool/package_config.json here or above, run pub get in the project first.');
    }
    final config = jsonDecode(file.readAsStringSync()) as Map;
    final packages = (config['packages'] as List).cast<Map>();
    // Pub of Flutter 3.19 and older records no flutterRoot, the flutter
    // package then tells, it sits in packages/flutter of the SDK.
    final flutterPackage = packages.where((it) => it['name'] == 'flutter').firstOrNull;
    final flutterRoot =
        config['flutterRoot'] as String? ??
        (flutterPackage == null ? null : file.absolute.uri.resolve('${flutterPackage['rootUri']}/../../').toString());
    final graphFile = File('${file.parent.path}/package_graph.json');
    final bool isFlutterProject;
    if (graphFile.existsSync()) {
      isFlutterProject = reaches(jsonDecode(graphFile.readAsStringSync()) as Map, packageName(), 'flutter_test');
    } else {
      isFlutterProject = packages.any((it) => it['name'] == 'flutter_test');
    }
    if (requested != null) {
      final sdk = Sdk._resolve(requested);
      if (isFlutterProject && !sdk.isFlutter) {
        throw UsageException('--${requested.flag}=${requested.value} is a Dart SDK, the project needs Flutter');
      }
      if (!isFlutterProject) {
        return Sdk.dart(sdk.dartSdk);
      }
      // The packages are resolved for the SDK pub get ran with, another
      // Flutter fails to compile them with errors far from the cause.
      if (flutterRoot != null) {
        final resolvedRoot = Directory(Uri.parse(flutterRoot).toFilePath()).resolveSymbolicLinksSync();
        if (resolvedRoot != Directory(sdk.flutterRoot!).resolveSymbolicLinksSync()) {
          throw UsageException(
            '--${requested.flag}=${requested.value} is the Flutter SDK at ${sdk.flutterRoot}, '
            'but pub get ran with $resolvedRoot. Run pub get with that SDK first.',
          );
        }
      }
      return sdk;
    }
    if (!isFlutterProject) {
      return Sdk.dart(dartSdkOfHottest());
    }
    if (flutterRoot != null) {
      final root = withoutSlash(Uri.parse(flutterRoot).toFilePath());
      checkResolvedWith(config, root);
      // A package config from another machine, or an SDK that was removed.
      if (!File('$root/bin/flutter').existsSync()) {
        throw UsageException('pub get ran with the Flutter SDK at $root, which does not exist. Run flutter pub get.');
      }
      return Sdk.flutter(root);
    }
    final environmentRoot = Platform.environment['FLUTTER_ROOT'];
    if (environmentRoot != null) {
      return Sdk.flutter(environmentRoot);
    }
    throw UsageException('No Flutter SDK, run flutter pub get in the project first.');
  }

  /// The SDK [requested] names: a Flutter or Dart SDK directory, a
  /// `flutter` or `dart` executable, or a command like `puro flutter`.
  static String? _flutterRootOf(String versionOutput) {
    final Object? machine;
    try {
      machine = jsonDecode(versionOutput);
    } on FormatException {
      return null;
    }
    if (machine is! Map) {
      return null;
    }
    return machine['flutterRoot'] as String?;
  }

  factory Sdk._resolve(SdkRequest requested) {
    final argument = '--${requested.flag}=${requested.value}';
    switch (requested.flag) {
      case 'flutter-sdk':
        return Sdk.flutter(withoutSlash(Directory(requested.value).absolute.path));
      case 'dart-sdk':
        return Sdk.dart(withoutSlash(Directory(requested.value).absolute.path));
      case 'flutter-binary':
        return Sdk.flutter(flutterRootOfCommand(argument, [requested.value]));
      case 'flutter-command':
        return Sdk.flutter(flutterRootOfCommand(argument, requested.value.split(' ')));
      case 'dart-binary':
        return Sdk.dart(dartSdkOfCommand(argument, [requested.value]));
      case 'dart-command':
        return Sdk.dart(dartSdkOfCommand(argument, requested.value.split(' ')));
    }
    throw StateError('Unknown SDK flag ${requested.flag}');
  }

  /// Null for a Dart package.
  final String? flutterRoot;
  final String dartSdk;

  bool get isFlutter => flutterRoot != null;

  /// Like `3.12`, from the SDK's version file.
  String get languageVersion {
    final version = File('$dartSdk/version').readAsStringSync().trim();
    return version.split('.').take(2).join('.');
  }

  static final _exe = Platform.isWindows ? '.exe' : '';

  /// The engine artifacts of the host, where flutter_tester lives.
  ///
  /// The darwin-x64 artifacts are universal binaries that also run on
  /// Apple silicon.
  static String get _host => switch (Abi.current()) {
    Abi.macosArm64 || Abi.macosX64 => 'darwin-x64',
    Abi.linuxX64 => 'linux-x64',
    Abi.linuxArm64 => 'linux-arm64',
    Abi.windowsX64 => 'windows-x64',
    Abi.windowsArm64 => 'windows-arm64',
    final abi => throw UnsupportedError('flutter_tester does not run on $abi'),
  };

  String get _flutter => flutterRoot ?? (throw StateError('Not a Flutter project'));

  String get flutter => _native('$_flutter/bin/flutter${Platform.isWindows ? '.bat' : ''}');
  String get engine => _native('$_flutter/bin/cache/artifacts/engine/$_host');
  String get tester => _native('$engine/flutter_tester$_exe');
  String get icu => _native('$engine/icudtl.dat');
  String get patchedSdk => '$_flutter/bin/cache/artifacts/engine/common/flutter_patched_sdk/';
  String get dart => _native('$dartSdk/bin/dart$_exe');
  String get aotRuntime => _native('$dartSdk/bin/dartaotruntime$_exe');
  String get frontendServer => '$dartSdk/bin/snapshots/frontend_server_aot.dart.snapshot';
  String get vmPlatform => '$dartSdk/lib/_internal/vm_platform_strong.dill';

  /// Tracks where widgets are created, for the inspector and error messages.
  /// Flutter 3.50 renamed it, the old name compiles some constants wrong.
  late final String trackingFlag = () {
    final help = Process.runSync(aotRuntime, [frontendServer, '--help']).stdout as String;
    return help.contains('--[no-]track-creation-locations') ? '--track-creation-locations' : '--track-widget-creation';
  }();
}
