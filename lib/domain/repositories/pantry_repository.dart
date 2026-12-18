/// Repository contract for PantryKos bookmarked recipe persistence.
abstract class PantryRepository {
  /// Returns the bookmarked recipe IDs.
  Future<List<String>> getBookmarkedIds();

  /// Toggles bookmark status for [recipeId].
  Future<void> toggleBookmark(String recipeId);
}
