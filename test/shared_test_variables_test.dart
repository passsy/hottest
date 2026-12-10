import 'package:test/test.dart';

import '../tool/analysis_helper.dart' as helper;

typedef _Variable = ({String name, String reason, int declarationLine, int line});

List<_Variable> _findSharedTestVariables(String source, {required String path}) {
  return [
    for (final it in helper.sharedTestVariables(source, path: path))
      (
        name: it['name']! as String,
        reason: it['reason']! as String,
        declarationLine: it['declarationLine']! as int,
        line: it['line']! as int,
      ),
  ];
}

List<String> _find(String source) {
  return _findSharedTestVariables(source, path: 'a_test.dart').map((it) => '${it.name} ${it.reason}').toList();
}

void main() {
  test('a variable assigned in setUpAll is shared by the group', () {
    final findings = _findSharedTestVariables('''
void main() {
  late App app;
  setUpAll(() {
    app = App();
  });
  test('a', () => app.tap());
}
''', path: 'a_test.dart');
    expect(findings, hasLength(1));
    final finding = findings.single;
    expect(finding.name, 'app');
    expect(finding.reason, 'assignedInSetUpAll');
    expect(finding.declarationLine, 2);
    expect(finding.line, 4);
  });

  test('a variable assigned in setUp is fresh for every test', () {
    expect(
      _find('''
void main() {
  late App app;
  setUpAll(() => app = App());
  setUp(() => app = App());
  test('a', () => app = App());
}
'''),
      isEmpty,
    );
  });

  test('a variable assigned in a test leaks into the next', () {
    expect(
      _find('''
void main() {
  var count = 0;
  test('a', () {
    count++;
  });
  test('b', () => expect(count, 0));
}
'''),
      ['count assignedInTest'],
    );
  });

  test('a reset in tearDown or addTearDown is enough', () {
    expect(
      _find('''
void main() {
  String? user;
  final events = <String>[];
  tearDown(() => user = null);
  test('a', () {
    user = 'a';
    events.add('a');
    addTearDown(() => events.clear());
  });
}
'''),
      isEmpty,
    );
  });

  test('a cleared tear-off resets a collection', () {
    expect(
      _find('''
void main() {
  final events = <String>[];
  tearDown(events.clear);
  test('a', () => events.add('a'));
}
'''),
      isEmpty,
    );
  });

  test('a collection created once and changed by a test leaks', () {
    expect(
      _find('''
void main() {
  final events = <String>[];
  final cache = <String, int>{};
  final user = User();
  test('a', () {
    events.add('a');
    cache['a'] = 1;
    user.name = 'a';
  });
}
'''),
      ['events mutatedWithoutReset', 'cache mutatedWithoutReset', 'user mutatedWithoutReset'],
    );
  });

  test('a collection setUp adds to grows with every test', () {
    expect(
      _find('''
void main() {
  final events = <String>[];
  setUp(() => events.add('setUp'));
  test('a', () {});
}
'''),
      ['events mutatedWithoutReset'],
    );
  });

  test('cascades change the target', () {
    expect(
      _find('''
void main() {
  final events = <String>[];
  test('a', () => events..add('a')..add('b'));
}
'''),
      ['events mutatedWithoutReset'],
    );
  });

  test('a parameter or local with the same name hides the variable', () {
    expect(
      _find('''
void main() {
  var count = 0;
  final events = <String>[];
  test('a', () {
    var count = 1;
    count++;
    for (final events in [<String>[]]) {
      events.add('a');
    }
  });
  testWidgets('b', (count) async => count++);
}
'''),
      isEmpty,
    );
  });

  test('groups declare variables for their own tests', () {
    final findings = _findSharedTestVariables('''
void main() {
  group('outer', () {
    late Server server;
    setUpAll(() => server = Server());
    group('inner', () {
      final calls = <int>[];
      robotTest('a', (robot) async => calls.add(1));
    });
  });
}
''', path: 'a_test.dart');
    expect(findings.map((it) => (it.name, it.reason, it.declarationLine)), [
      ('server', 'assignedInSetUpAll', 3),
      ('calls', 'mutatedWithoutReset', 6),
    ]);
  });

  test('tests declared in a loop see the variables around it', () {
    expect(
      _find('''
void main() {
  final seen = <int>{};
  for (final i in [1, 2]) {
    test('\$i', () => seen.add(i));
  }
}
'''),
      ['seen mutatedWithoutReset'],
    );
  });

  test('tearDownAll changes nothing a test sees', () {
    expect(
      _find('''
void main() {
  final events = <String>[];
  tearDownAll(() => events.add('done'));
}
'''),
      isEmpty,
    );
  });

  test('a variable only read is not shared state', () {
    expect(
      _find('''
void main() {
  final events = <String>[];
  const name = 'a';
  test('a', () => expect(events, isEmpty));
}
'''),
      isEmpty,
    );
  });

  test('a file without main has nothing to find', () {
    expect(_find('void helper() {}'), isEmpty);
  });

  test('a file that does not parse throws', () {
    expect(() => _find('void main() {'), throwsFormatException);
  });

  group('what keeps the tests of a file in one worker', () {
    Map<String, Object?>? sharedSetUp(String source) => helper.sharedSetUp(source, path: 'a_test.dart');

    test('an object main creates and the tests change', () {
      expect(
        sharedSetUp('''
void main() {
  final events = <String>[];
  test('a', () => events.add('a'));
}
'''),
        {'line': 2, 'name': 'events'},
      );
    });

    test('a file that does not parse throws, hottest keeps its tests in one worker', () {
      expect(() => sharedSetUp('void main() {'), throwsFormatException);
    });

    test('not a value that goes to a named argument', () {
      expect(
        sharedSetUp('''
void main() {
  final start = DateTime(2025);
  test('a', () {
    check(at: start.add(const Duration(seconds: 1)));
  });
}
'''),
        isNull,
      );
    });

    test('not a variable every test assigns itself', () {
      expect(
        sharedSetUp('''
void main() {
  late Server server;
  tearDown(() => server.close());
  test('a', () async {
    server = await Server.start();
  });
}
'''),
        isNull,
      );
    });

    test('not a value main creates that the tests only read', () {
      expect(
        sharedSetUp('''
void main() {
  final start = DateTime(2025);
  test('a', () {
    final later = start.add(const Duration(seconds: 1));
    expect(later.isAfter(start.add(Duration.zero)), isTrue);
  });
}
'''),
        isNull,
      );
    });
  });
}
