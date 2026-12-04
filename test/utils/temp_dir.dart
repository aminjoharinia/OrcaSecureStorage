import 'dart:io';

/// Deletes a test's temporary folder. Containers opened by the tests stay
/// open until the process ends, and a container that folds its log into a
/// snapshot right after opening may still be writing, so this retries. On
/// Windows an open file cannot be deleted, so the folder is left in the
/// system temp folder if the containers still hold their files.
Future<void> deleteTempDir(Directory dir) async {
  for (var attempt = 0;; attempt++) {
    try {
      dir.deleteSync(recursive: true);
      return;
    } on FileSystemException {
      if (attempt == 20) {
        if (Platform.isWindows) return;
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}
