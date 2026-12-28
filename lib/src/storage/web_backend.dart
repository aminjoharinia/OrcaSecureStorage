import '../codec.dart';
import '../durability.dart';

/// Where the web build keeps a container: `IndexedDbStorage` or
/// `LocalStorage`. Both hold every value in memory, in the subject they are
/// given, and change it themselves.
abstract interface class WebBackend {
  /// Loads the stored values, or stores [initialData] if there are none.
  Future<void> init(
    Map<String, dynamic>? initialData,
    StorageCodecConfig config,
    Durability durability,
  );

  void write(String key, dynamic value);
  void writeAll(Map<String, dynamic> values);
  void remove(String key);
  void clear();

  /// The next [flush] also stores values that were changed in place.
  void markAllDirty();

  /// Stores what changed. Throws if that fails; it is then still unsaved.
  Future<void> flush();

  /// Makes a [flush] that waits for more changes go on at once.
  void saveNow();

  /// Releases the container. The last flush is the caller's.
  Future<void> close();
}
