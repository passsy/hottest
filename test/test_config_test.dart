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
      expect(
        fileAnnotationArguments(
          r'@$t.Skip()'
          '\nlibrary;\n',
        ),
        ', skip: Skip().reason ?? true',
      );
    });

    test('leaves out annotations that name constants', () {
      expect(fileAnnotationArguments('@Timeout(kLongTimeout)\nlibrary;\n'), '');
      expect(fileAnnotationArguments('@t.Timeout(t.kLongTimeout)\nlibrary;\n'), '');
    });

    for (final prefix in ['', 't.']) {
      String arguments(String annotation) => fileAnnotationArguments('@$prefix$annotation');

      test('preserves unmatched parentheses in @${prefix}Skip reasons', () {
        expect(arguments("Skip(':)')"), ", skip: Skip(':)').reason ?? true");
        expect(arguments("Skip('broken (see 12')"), ", skip: Skip('broken (see 12').reason ?? true");
      });

      test('copies triple-quoted strings in @${prefix}Skip', () {
        for (final reason in ["'''\n#1234\n'''", '"""\n理由 :)\n"""', "'''it's (broken'''", "''"]) {
          expect(arguments('Skip($reason)'), ', skip: Skip($reason).reason ?? true');
        }
        expect(arguments(r"Skip('''a')$kIssue''')"), '');
      });

      test('ignores annotation-like lines inside @${prefix}Skip strings', () {
        const reason = "'''\nRemove this:\n@Skip()\n'''";
        expect(
          arguments("Skip($reason)\n@${prefix}Tags(['slow'])\n"),
          ", skip: Skip($reason).reason ?? true, tags: Tags(['slow']).tags.toList()",
        );
      });

      test('omits unterminated strings in @${prefix}Skip', () {
        expect(arguments("Skip(':)"), '');
        expect(arguments('Skip(":)'), '');
      });

      test('omits interpolation in @${prefix}Skip and @${prefix}Tags', () {
        expect(arguments(r"Skip('see $kIssue')"), '');
        expect(arguments(r"Tags(['${kIssue}x'])"), '');
        expect(arguments(r"Skip('see \\$kIssue')"), '');
      });

      test('preserves escaped dollars and still omits raw strings in @${prefix}Skip', () {
        expect(arguments(r"Skip('costs \$5')"), r", skip: Skip('costs \$5').reason ?? true");
        expect(arguments(r"Skip(r'costs $5')"), '');
      });
    }

    test('only reads the library annotations', () {
      expect(fileAnnotationArguments("import 'a.dart';\n\n@Timeout.factor(2)\nvoid helper() {}\n"), '');
    });
  });
}
