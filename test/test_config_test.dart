import 'dart:convert';

import 'package:hottest/src/test_config.dart';
import 'package:test/test.dart';

void main() {
  group('testConfigJson', () {
    test('keeps timeouts, platforms and tag rules', () {
      final json = testConfigJson('''
timeout: 3m
test_on: vm
reporter: failures-only
tags:
  presubmit-only:
    skip: "Should only be run during presubmit"
  large_test:
    timeout: 2x
  flaky:
''');
      expect(jsonDecode(json!), {
        'timeout': '3m',
        'test_on': 'vm',
        'tags': {
          'presubmit-only': {'skip': 'Should only be run during presubmit'},
          'large_test': {'timeout': '2x'},
          'flaky': <String, Object?>{},
        },
      });
    });

    test('ignores an empty file', () {
      expect(testConfigJson(''), isNull);
    });
  });

  group('fileAnnotationArguments', () {
    test('copies literal annotations', () {
      const source = '''
@Timeout.factor(2)
@TestOn('vm')
@Tags(['presubmit-only'])
@Skip('broken on CI')
library;

import 'package:test/test.dart';
''';
      expect(
        fileAnnotationArguments(source),
        ", timeout: Timeout.factor(2), tags: Tags(['presubmit-only']).tags.toList(), skip: Skip('broken on CI').reason ?? true",
      );
    });

    test('copies durations and Timeout.none', () {
      expect(
        fileAnnotationArguments('@Timeout(Duration(minutes: 2))\nlibrary;\n'),
        ', timeout: Timeout(Duration(minutes: 2))',
      );
      expect(fileAnnotationArguments('@Timeout.none\nlibrary;\n'), ', timeout: Timeout.none');
    });

    test('leaves out the import prefix, which the entrypoint does not know', () {
      const source = '''
@t.Timeout(Duration(minutes: 2))
@t.Tags(['t.slow', "t.io"])
@t.Skip('see t.Skip')
library;

import 'package:test/test.dart' as t;
''';
      expect(
        fileAnnotationArguments(source),
        ", timeout: Timeout(Duration(minutes: 2)), tags: Tags(['t.slow', \"t.io\"]).tags.toList(), skip: Skip('see t.Skip').reason ?? true",
      );
      expect(fileAnnotationArguments('@t.Timeout.factor(2)\nlibrary;\n'), ', timeout: Timeout.factor(2)');
      expect(fileAnnotationArguments('@t.Timeout.none\nlibrary;\n'), ', timeout: Timeout.none');
      expect(fileAnnotationArguments(r'@$t.Skip()'), ', skip: Skip().reason ?? true');
    });

    test('leaves out annotations that name constants', () {
      expect(fileAnnotationArguments('@Timeout(kLongTimeout)\nlibrary;\n'), '');
      expect(fileAnnotationArguments('@t.Timeout(t.kLongTimeout)\nlibrary;\n'), '');
    });

    test('copies parentheses in strings', () {
      expect(fileAnnotationArguments("@Skip(':)')"), ", skip: Skip(':)').reason ?? true");
      expect(fileAnnotationArguments("@t.Skip(':)')"), ", skip: Skip(':)').reason ?? true");
      expect(fileAnnotationArguments("@Skip('broken (see 12')"), ", skip: Skip('broken (see 12').reason ?? true");
      expect(fileAnnotationArguments("@t.Skip('broken (see 12')"), ", skip: Skip('broken (see 12').reason ?? true");
    });

    test('copies triple-quoted strings', () {
      expect(fileAnnotationArguments("@Skip('''\n#1234\n''')"), ", skip: Skip('''\n#1234\n''').reason ?? true");
      expect(fileAnnotationArguments("@t.Skip('''\n#1234\n''')"), ", skip: Skip('''\n#1234\n''').reason ?? true");
      expect(fileAnnotationArguments('@Skip("""\n理由 :)\n""")'), ', skip: Skip("""\n理由 :)\n""").reason ?? true');
      expect(fileAnnotationArguments("@t.Skip('''it's (broken''')"), ", skip: Skip('''it's (broken''').reason ?? true");
    });

    test('copies empty strings', () {
      expect(fileAnnotationArguments("@Skip('')"), ", skip: Skip('').reason ?? true");
      expect(fileAnnotationArguments("@t.Skip('')"), ", skip: Skip('').reason ?? true");
    });

    test('ignores lines in a string that look like annotations', () {
      expect(
        fileAnnotationArguments("@Skip('''\nRemove this:\n@Skip()\n''')\n@Tags(['slow'])\n"),
        ", skip: Skip('''\nRemove this:\n@Skip()\n''').reason ?? true, tags: Tags(['slow']).tags.toList()",
      );
      expect(
        fileAnnotationArguments("@t.Skip('''\nRemove this:\n@t.Skip()\n''')\n@t.Tags(['slow'])\n"),
        ", skip: Skip('''\nRemove this:\n@t.Skip()\n''').reason ?? true, tags: Tags(['slow']).tags.toList()",
      );
    });

    test('leaves out unterminated strings', () {
      expect(fileAnnotationArguments("@Skip(':)"), '');
      expect(fileAnnotationArguments("@t.Skip(':)"), '');
      expect(fileAnnotationArguments('@Skip(":)'), '');
      expect(fileAnnotationArguments('@t.Skip(":)'), '');
    });

    test('leaves out strings with interpolation', () {
      expect(fileAnnotationArguments(r"@Skip('see $kIssue')"), '');
      expect(fileAnnotationArguments(r"@t.Skip('see $kIssue')"), '');
      expect(fileAnnotationArguments(r"@Tags(['${kIssue}x'])"), '');
      expect(fileAnnotationArguments(r"@t.Tags(['${kIssue}x'])"), '');
      expect(fileAnnotationArguments(r"@Skip('see \\$kIssue')"), '');
      expect(fileAnnotationArguments(r"@t.Skip('see \\$kIssue')"), '');
      expect(fileAnnotationArguments(r"@Skip('''a')$kIssue''')"), '');
      expect(fileAnnotationArguments(r"@t.Skip('''a')$kIssue''')"), '');
    });

    test('copies escaped dollars', () {
      expect(fileAnnotationArguments(r"@Skip('costs \$5')"), r", skip: Skip('costs \$5').reason ?? true");
      expect(fileAnnotationArguments(r"@t.Skip('costs \$5')"), r", skip: Skip('costs \$5').reason ?? true");
    });

    test('leaves out raw strings', () {
      expect(fileAnnotationArguments(r"@Skip(r'costs $5')"), '');
      expect(fileAnnotationArguments(r"@t.Skip(r'costs $5')"), '');
    });

    test('only reads the library annotations', () {
      expect(fileAnnotationArguments("import 'a.dart';\n\n@Timeout.factor(2)\nvoid helper() {}\n"), '');
    });
  });
}
