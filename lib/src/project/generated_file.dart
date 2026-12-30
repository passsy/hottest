import 'dart:io';

/// Keeps the modification time of unchanged files, which the compile
/// fingerprint does not cover but the frontend server does.
void writeIfChanged(File file, String content) {
  if (hasContent(file, content)) {
    return;
  }
  // Another hottest in this project can read it right now.
  final temporary = File('${file.path}.$pid.tmp')..writeAsStringSync(content);
  try {
    temporary.renameSync(file.path);
  } on FileSystemException {
    // Windows does not replace a file that someone reads.
    temporary.deleteSync();
    if (!hasContent(file, content)) {
      file.writeAsStringSync(content);
    }
  }
}

bool hasContent(File file, String content) => file.existsSync() && file.readAsStringSync() == content;
