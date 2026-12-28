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
  String toString() =>
      'LegacyPasswordRequiredException: container "$container" '
      'has a get_secure_storage 1.x file ($file) that can only be read with '
      'the password. Pass `password` (with `encryptionKey` to convert it), or '
      'call deleteContainer("$container") to discard it.';
}

/// Thrown by `OrcaSecureStorage.init` when a container has no file in the
/// current format yet and the file found for it from get_secure_storage 1.x
/// or get_storage was refused: the `password` is wrong (or the file was
/// changed), or the file is not encrypted and `migrateUnencrypted` is off.
///
/// Nothing is written: the old file stays as it is and the container is not
/// opened, so a later `init` with the right arguments still converts it.
///
/// To discard the old data on purpose, call
/// `OrcaSecureStorage.deleteContainer(container)` and open it again.
class LegacyFileRejectedException implements Exception {
  LegacyFileRejectedException(this.container, this.file, this.reason);

  /// The container that was being opened.
  final String container;

  /// The file that was refused (a path, or a localStorage key on the web).
  final String file;

  /// Why it was refused.
  final String reason;

  @override
  String toString() =>
      'LegacyFileRejectedException: container "$container" '
      'has a file from an earlier package ($file) that was refused: $reason. '
      'Pass the right `password`, or `migrateUnencrypted: true` for a file '
      'that is not encrypted, or call deleteContainer("$container") to '
      'discard it.';
}

/// Thrown by `OrcaSecureStorage.init` and `deleteContainer` when the
/// container's files are already in use by another opener: another process
/// (a second copy of a desktop app, an app extension), or another isolate or
/// Flutter engine of this app. Two openers would overwrite each other's
/// changes, so the second one is refused.
///
/// Close the other opener first (`close()`), or use a different container.
/// A process that ends releases its containers; so does an engine whose
/// isolate is gone (detected when the next opener asks).
class ContainerInUseException implements Exception {
  ContainerInUseException(this.container, this.path);

  /// The container that was being opened or deleted.
  final String container;

  /// Its lock file (`<container>.osslock`).
  final String path;

  @override
  String toString() =>
      'ContainerInUseException: container "$container" is '
      'open in another process, isolate or Flutter engine ($path). Close it '
      'there first.';
}
