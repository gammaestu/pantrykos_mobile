import '../../domain/repositories/pantry_repository.dart';
import '../datasources/pantry_local_datasource.dart';

/// Local-only implementation of [PantryRepository] for bookmarked recipes.
class PantryRepositoryImpl implements PantryRepository {
  PantryRepositoryImpl({
    required this.localDataSource,
  });

  final PantryLocalDataSource localDataSource;

  @override
  Future<List<String>> getBookmarkedIds() {
    return localDataSource.getBookmarkedIds();
  }

  @override
  Future<void> toggleBookmark(String recipeId) {
    return localDataSource.toggleBookmark(recipeId);
  }
}
