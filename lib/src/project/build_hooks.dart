import 'dart:async';
import 'dart:io';
import 'package:hottest/src/native_assets.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';

/// Where the code assets of the packages' build hooks are, see
/// [buildNativeAssets], null without build hooks.
File? nativeAssetsFile;

/// Why build hooks ran again in this run instead of using their cached output.
final hookReruns = <String>[];

/// Runs the build hooks, like `dart test` and `flutter test` before they
/// compile. Rewrites the file only when the assets moved, its time is part
/// of the fingerprint of the compiled tests.
Future<void> runBuildHooks(Sdk sdk) async {
  final file = File('$outDir/native_assets.json');
  final built = File('${file.path}.new');
  final hasHooks = await buildNativeAssets(
    dartExecutable: sdk.dart,
    packageConfigPath: packageConfigPath,
    runPackage: packageName(),
    nativeAssetsFile: built,
    onRerun: hookReruns.add,
  );
  if (!hasHooks) {
    nativeAssetsFile = null;
    return;
  }
  if (file.existsSync() && file.readAsStringSync() == built.readAsStringSync()) {
    built.deleteSync();
  } else {
    built.renameSync(file.path);
  }
  nativeAssetsFile = file.absolute;
}
