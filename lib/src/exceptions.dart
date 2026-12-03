/// Thrown by `OrcaSecureStorage.init` when a container has no file in the
/// current format yet, a get_secure_storage 1.x encrypted file was found for
/// it, and no `password` was given (for example only an `encryptionKey`).
///
/// The 1.x key is derived from the password, so the file cannot be read
/// without it. Nothing is written: the 1.x file stays as it is and the
/// container is not opened, so a later `init` with the password (and the key,
/// to convert it) still converts it. Opening it empty instead would write an
/// empty container that hides the 1.x file from every later start.
///
/// To discard the 1.x data on purpose, call
/// `OrcaSecureStorage.deleteContainer(container)` and open it again.
class LegacyPasswordRequiredException implements Exception {
  LegacyPasswordRequiredException(this.container, this.file);

  /// The container that was being opened.
  final String container;

  /// The 1.x file that needs the password (a path, or a localStorage key on
  /// the web).
  final String file;

  @override
  String toString() => 'LegacyPasswordRequiredException: container "$container" '
      'has a get_secure_storage 1.x file ($file) that can only be read with '
      'the password. Pass `password` (with `encryptionKey` to convert it), or '
      'call deleteContainer("$container") to discard it.';
}
