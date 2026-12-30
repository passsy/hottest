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

  test('publishes through a partial file, cleans leftovers, and compiles again', () async {
    final directory = Directory.systemTemp.createTempSync('hottest_frontend_server_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final entry = File('${directory.path}/main.dart')..writeAsStringSync("void main() => print('v1');\n");
    final dill = File('${directory.path}/main.dill');
    final leftover = File('${dill.path}.99999.partial')..writeAsStringSync('stale');
    final leftoverDelta = File('${dill.path}.99999.partial.incremental.dill')..writeAsStringSync('stale');
    final other = File('${directory.path}/other.dill.99999.partial')..writeAsStringSync('keep');

    final compiler = await FrontendServer.start(Sdk.dart(dartSdkOfHottest()), dill, Options.parse([]));
    addTearDown(compiler.quit);
    expect(leftover.existsSync(), isFalse);
    expect(leftoverDelta.existsSync(), isFalse);
    expect(other.existsSync(), isTrue);

    expect(await compiler.compile(entry), dill.path);
    expect(dill.existsSync(), isTrue);
    expect(File('${dill.path}.$pid.partial').existsSync(), isFalse);
    expect(Process.runSync(Platform.resolvedExecutable, [dill.path]).stdout, contains('v1'));

    // A second compile on the same server works after rename moved the partial away.
    entry.writeAsStringSync("void main() => print('v2');\n");
    expect(await compiler.compile(entry), dill.path);
    expect(Process.runSync(Platform.resolvedExecutable, [dill.path]).stdout, contains('v2'));

    // Recompile still produces a delta after compile moved the partial away.
    entry.writeAsStringSync("void main() => print('v3');\n");
    final delta = await compiler.recompile(entry, [entry.uri]);
    expect(delta, isNotNull);
    expect(File(delta!).existsSync(), isTrue);

    await compiler.quit();
    expect(File(delta).existsSync(), isFalse);
  });
}
