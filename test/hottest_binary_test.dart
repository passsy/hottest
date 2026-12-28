import 'dart:io';

import 'package:test/test.dart';

import 'src/hottest_binary.dart';

void main() {
  File kernelInTemp() {
    final temp = Directory.systemTemp.createTempSync('hottest_binary_');
    addTearDown(() => temp.deleteSync(recursive: true));
    return File('${temp.path}/hottest.dill');
  }

  test('compiles once for all that ask while it compiles, and not again after', () async {
    final kernel = kernelInTemp();
    int compiles = 0;
    // One each, like the test files, which share nothing but the disk.
    HottestBinary binary() {
      return HottestBinary(
        kernel,
        abandonedAfter: const Duration(milliseconds: 250),
        compile: (output) async {
          compiles++;
          File(output).writeAsStringSync('half');
          // Longer than what counts as abandoned.
          await Future<void>.delayed(const Duration(milliseconds: 400));
          File(output).writeAsStringSync('kernel');
        },
      );
    }

    final contents = await Future.wait([
      for (var i = 0; i < 5; i++) binary().get().then((it) => it.readAsStringSync()),
    ]);
    await binary().get();

    expect(contents, everyElement('kernel'));
    expect(compiles, 1);
    expect(kernel.parent.listSync().map((it) => it.uri.pathSegments.last), ['hottest.dill']);
  });

  test('takes over from a compile that was killed', () async {
    final kernel = kernelInTemp();
    File('${kernel.path}.compiling')
      ..createSync()
      ..setLastModifiedSync(DateTime.now().subtract(const Duration(seconds: 10)));

    await HottestBinary(kernel, compile: (output) async => File(output).writeAsStringSync('kernel')).get();

    expect(kernel.readAsStringSync(), 'kernel');
  });

  test('leaves the marker and the kernel of one that took over', () async {
    final kernel = kernelInTemp();
    final marker = File('${kernel.path}.compiling');

    await HottestBinary(
      kernel,
      // Without an output, moving it to the kernel fails.
      compile: (_) async {
        marker.writeAsStringSync('another');
        kernel.writeAsStringSync('kernel of another');
      },
    ).get();

    expect(marker.readAsStringSync(), 'another');
    expect(kernel.readAsStringSync(), 'kernel of another');
  });

  test('a failed compile throws and leaves the next one free to start', () async {
    final kernel = kernelInTemp();

    await expectLater(HottestBinary(kernel, compile: (_) => throw StateError('broken')).get(), throwsStateError);
    expect(kernel.parent.listSync(), isEmpty);
  });
}
