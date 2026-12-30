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
}
