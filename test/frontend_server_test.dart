import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:test/test.dart';

void main() {
  test('recompiles after a recompile that failed', () async {
    final directory = Directory.systemTemp.createTempSync('hottest_frontend_server_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final entry = File('${directory.path}/main.dart')..writeAsStringSync('void main() {}\n');
    final compiler = await FrontendServer.start(
      Sdk.dart(dartSdkOfHottest()),
      File('${directory.path}/main.dill'),
      Options.parse([]),
    );
    addTearDown(compiler.quit);
    await compiler.compile(entry);

    entry.writeAsStringSync("import 'package:nope/nope.dart';\nvoid main() {}\n");
    expect(await compiler.recompile(entry, [entry.uri]), isNull);

    // The server answers the reject after the failed recompile with a shorter
    // answer, which left the next recompile waiting forever.
    entry.writeAsStringSync('void main() {}\n');
    final delta = await compiler.recompile(entry, [entry.uri]);
    expect(delta, isNotNull);
  });

  test('a recompile fails when the compiler is gone, as after Ctrl+C', () async {
    final directory = Directory.systemTemp.createTempSync('hottest_frontend_server_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final entry = File('${directory.path}/main.dart')..writeAsStringSync('void main() {}\n');
    final compiler = await FrontendServer.start(
      Sdk.dart(dartSdkOfHottest()),
      File('${directory.path}/main.dill'),
      Options.parse([]),
    );
    await compiler.compile(entry);
    await compiler.quit();

    expect(await compiler.recompile(entry, [entry.uri]), isNull);
    // The first one was rejected.
    expect(await compiler.recompile(entry, [entry.uri]), isNull);
  });
}
