import 'dart:convert';

import 'package:yaml/yaml.dart';

/// The parts of a dart_test.yaml that change which tests run and how long
/// they may take, as JSON for the workers: `timeout`, `test_on`, `skip` and
/// per tag `skip` and `timeout`. Other keys like `retry`, `concurrency` and
/// `paths` are not supported.
String? testConfigJson(String yaml) {
  final config = loadYaml(yaml);
  if (config is! Map) {
    return null;
  }
  Map<String, Object?> section(Map<dynamic, dynamic> source) {
    return {
      if (source['timeout'] != null) 'timeout': '${source['timeout']}',
      if (source['test_on'] != null) 'test_on': '${source['test_on']}',
      if (source['skip'] != null) 'skip': source['skip'],
    };
  }

  final tags = config['tags'];
  return jsonEncode({
    ...section(config),
    if (tags is Map)
      'tags': {
        for (final MapEntry(:key, :value) in tags.entries)
          '$key': value is Map ? section(value) : const <String, Object?>{},
      },
  });
}
