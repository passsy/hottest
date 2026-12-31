import 'dart:io';

import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/project_lock.dart';

/// Keeps the modification time of unchanged files, which the compile
/// fingerprint does not cover but the frontend server does.
void writeIfChanged(File file, String content) {
  // Windows can't read a file while another hottest in this project replaces
  // it. All write the same, so the ones after the first only read it.
  final lock = ProjectLock.wait(File('$outDir/generated.lock')..parent.createSync(recursive: true));
  try {
    if (hasContent(file, content)) {
      return;
    }
    final temporary = File('${file.path}.$pid.tmp')..writeAsStringSync(content);
    try {
      temporary.renameSync(file.path);
    } on FileSystemException {
      // Windows does not replace a file that a compiler reads.
      temporary.deleteSync();
      file.writeAsStringSync(content);
    }
  } finally {
    lock.release();
  }
}

bool hasContent(File file, String content) => file.existsSync() && file.readAsStringSync() == content;
