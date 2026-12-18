import 'package:shared_preferences/shared_preferences.dart';

/// Contract for local bookmark persistence.
abstract class PantryLocalDataSource {
  Future<List<String>> getBookmarkedIds();
  Future<void> saveBookmarkedIds(List<String> ids);
  Future<void> toggleBookmark(String recipeId);
}

/// Offline-first local bookmark storage powered by [SharedPreferences].
class PantryLocalDataSourceImpl implements PantryLocalDataSource {
  PantryLocalDataSourceImpl({
    Future<SharedPreferences>? prefsFuture,
  }) : _prefsFuture = prefsFuture ?? SharedPreferences.getInstance();

  static const String bookmarkedRecipesKey = 'bookmarked_recipes';

  final Future<SharedPreferences> _prefsFuture;

  @override
  Future<List<String>> getBookmarkedIds() async {
    final prefs = await _prefsFuture;
    final stored = prefs.getStringList(bookmarkedRecipesKey);
    if (stored == null) return const <String>[];
    return List<String>.unmodifiable(stored);
  }

  @override
  Future<void> saveBookmarkedIds(List<String> ids) async {
    final prefs = await _prefsFuture;
    final sanitized = ids
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);
    await prefs.setStringList(bookmarkedRecipesKey, sanitized);
  }

  @override
  Future<void> toggleBookmark(String recipeId) async {
    final trimmed = recipeId.trim();
    if (trimmed.isEmpty) return;

    final current = List<String>.from(await getBookmarkedIds());
    if (!current.remove(trimmed)) {
      current.add(trimmed);
    }
    await saveBookmarkedIds(current);
  }
}
