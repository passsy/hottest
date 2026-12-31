import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';

void main() {
  test('several processes write and compare one file at the same time', () async {
    final project = Directory.systemTemp.createTempSync('hottest_generated_file_');
    addTearDown(() => project.deleteSync(recursive: true));
    final script = File('${project.path}/write.dart')
      ..writeAsStringSync('''
import 'dart:io';
import 'package:hottest/src/project/generated_file.dart';

void main() {
  for (int i = 0; i < 200; i++) {
    writeIfChanged(File('build/hottest/shared.json'), 'content \${i % 2}' * 1000);
  }
}
''');
    final packages = (await Isolate.packageConfig)!.toFilePath();
    final results = await Future.wait([
      for (int i = 0; i < 4; i++)
        Process.run(Platform.resolvedExecutable, ['--packages=$packages', script.path], workingDirectory: project.path),
    ]);
    for (final result in results) {
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }
    expect(File('${project.path}/build/hottest/shared.json').readAsStringSync(), 'content 1' * 1000);
    final files = Directory('${project.path}/build/hottest').listSync().map((it) => it.uri.pathSegments.last);
    expect(files, unorderedEquals(['shared.json', 'generated.lock']));
  });
}
