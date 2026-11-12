import 'dart:developer' as developer;

/// Logs a storage error (replaces `Get.log(..., isError: true)`).
void logError(String message) =>
    developer.log(message, name: 'OrcaSecureStorage', level: 1000);
