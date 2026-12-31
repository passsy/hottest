import 'package:hottest/src/project/test_files.dart';
import 'package:test/test.dart';

import '../tool/analysis_helper.dart' show fileMetadata;

void main() {
  test('reads library annotations with an import prefix', () {
    const source = """
@t.Timeout(Duration(minutes: 2))
@t.Tags(['slow', /* ) */ 't.io'])
@t.Skip('see t.Skip :)')
@t.TestOn('vm')
library;
import 'package:test/test.dart' as t;
""";
    expect(mayHaveMetadata(source), isTrue);
    expect(
      declareArguments(fileMetadata(source)),
      ', timeout: Timeout(Duration(minutes: 2)), tags: ["slow","t.io"], skip: "see t.Skip :)", testOn: "vm"',
    );
  });

  test('reads annotations without an import prefix', () {
    expect(fileMetadata("@Tags(['slow']) @Skip() @TestOn('browser') @Timeout.factor(2) library;"), {
      'tags': ['slow'],
      'skip': true,
      'testOn': 'browser',
      'timeout': 'Timeout.factor(2)',
    });
    expect(fileMetadata('@Timeout(Duration(seconds: 1, milliseconds: 2)) library;'), {
      'timeout': 'Timeout(Duration(seconds: 1, milliseconds: 2))',
    });
    expect(fileMetadata('@Timeout.none // (\nlibrary;'), {'timeout': 'Timeout.none'});
  });

  test('reads hex and digit-separated Duration timeout literals', () {
    expect(fileMetadata('@Timeout(Duration(milliseconds: 60_000)) library;'), {
      'timeout': 'Timeout(Duration(milliseconds: 60_000))',
    });
    expect(fileMetadata("@t.Timeout(Duration(milliseconds: 60_000)) library; import 'test.dart' as t;"), {
      'timeout': 'Timeout(Duration(milliseconds: 60_000))',
    });
    expect(fileMetadata('@Timeout(Duration(milliseconds: 0xEA60)) library;'), {
      'timeout': 'Timeout(Duration(milliseconds: 0xEA60))',
    });
    expect(fileMetadata("@t.Timeout(Duration(milliseconds: 0xEA60)) library; import 'test.dart' as t;"), {
      'timeout': 'Timeout(Duration(milliseconds: 0xEA60))',
    });
    expect(fileMetadata('@Timeout(Duration(milliseconds: _5)) library;'), isEmpty);
    expect(fileMetadata("@t.Timeout(Duration(milliseconds: _5)) library; import 'test.dart' as t;"), isEmpty);
  });

  test('reads set literals in Tags and ignores maps and non-literal elements', () {
    expect(fileMetadata("@Tags({'slow'}) library;"), {
      'tags': ['slow'],
    });
    expect(fileMetadata("@t.Tags({'slow', 'io'}) library; import 'test.dart' as t;"), {
      'tags': ['slow', 'io'],
    });
    expect(fileMetadata("@Tags({'a': 'b'}) library;"), isEmpty);
    expect(fileMetadata("@t.Tags({'a': 'b'}) library; import 'test.dart' as t;"), isEmpty);
    expect(fileMetadata("@Tags({'slow', other}) library;"), isEmpty);
    expect(fileMetadata("@t.Tags({'slow', other}) library; import 'test.dart' as t;"), isEmpty);
  });

  test('distinguishes prefixes from named constructors', () {
    expect(fileMetadata("@t.Timeout.factor(1.5) library; import 'test.dart' as t;"), {
      'timeout': 'Timeout.factor(1.5)',
    });
    expect(fileMetadata("@t.Timeout.none library; import 'test.dart' as t;"), {'timeout': 'Timeout.none'});
    expect(fileMetadata(r"@$t.Skip() library; import 'test.dart' as $t;"), {'skip': true});
  });

  test('keeps multiline skip reasons and ignores annotations inside them', () {
    expect(fileMetadata("@Skip('''\n#1234\n@TestOn('browser')\n@Skip()\n''') library;"), {
      'skip': "#1234\n@TestOn('browser')\n@Skip()\n",
    });
    expect(fileMetadata('@Skip("""\n理由 :)\n""") library;'), {'skip': '理由 :)\n'});
    expect(fileMetadata("@Skip('') library;"), {'skip': ''});
  });

  test('escapes interpolation when generating Dart literals', () {
    expect(declareArguments(fileMetadata(r"@Skip(r'costs $5') library;")), r', skip: "costs \$5"');
    expect(declareArguments(fileMetadata(r"@Skip('see \$issue') library;")), r', skip: "see \$issue"');
  });

  test('leaves out references to constants and interpolated strings', () {
    expect(
      fileMetadata(r"""
@Skip('see $issue')
@Tags(['slow', other])
@Timeout(t.kLongTimeout)
@TestOn('$platform')
library;
import 'test.dart' as t;
"""),
      isEmpty,
    );
    expect(fileMetadata('@Timeout(Duration(seconds: count)) library;'), isEmpty);
    expect(fileMetadata('@Timeout.factor(scale) library;'), isEmpty);
  });

  test('ignores comments, declarations and strings in a test body', () {
    expect(
      fileMetadata("""
/*
@Tags(['slow'])
*/
import 'test.dart';
@Skip()
void main() {
  print('''
  @TestOn('browser')
  ''');
}
"""),
      isEmpty,
    );
  });

  test('ordinary tests need no helper', () {
    expect(mayHaveMetadata('@override void run() => throw TimeoutException("late");'), isFalse);
    expect(mayHaveMetadata('@t.Timeout /* comment */ .none library;'), isTrue);
    expect(mayHaveMetadata('@Skip/**/() library;'), isTrue);
    expect(mayHaveMetadata("void main() => test('test', () {});"), isFalse);
  });
}
