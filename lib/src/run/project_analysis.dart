import 'dart:io';
import 'package:hottest/src/analysis.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';

/// The analyzer of the project, see [Analysis].
Analysis analysisFor(Sdk sdk) {
  return projectAnalysis ??= Analysis(
    dart: '${sdk.dartSdk}/bin/dart${Platform.isWindows ? '.exe' : ''}',
    dartVersion: File('${sdk.dartSdk}/version').readAsStringSync().trim(),
    packageConfig: packageConfigPath,
    helperSource: hottestSource('tool/analysis_helper.dart'),
    cacheDirectory: '$cacheRoot/analysis',
  );
}

Analysis? projectAnalysis;
