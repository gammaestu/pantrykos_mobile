import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/datasources/pantry_local_datasource.dart';
import '../../data/repositories/pantry_repository_impl.dart';
import '../../domain/repositories/pantry_repository.dart';
import '../../services/recipe_matcher.dart';
import '../../services/tflite_detector_service.dart';

/// `SharedPreferences` handle provider for local bookmark persistence.
final sharedPreferencesProvider = Provider<Future<SharedPreferences>>((ref) {
  return SharedPreferences.getInstance();
});

/// Local data source provider for bookmarked recipes.
final pantryLocalDataSourceProvider = Provider<PantryLocalDataSource>((ref) {
  return PantryLocalDataSourceImpl(
    prefsFuture: ref.watch(sharedPreferencesProvider),
  );
});

/// Bookmark-only [PantryRepository] provider.
final pantryRepositoryProvider = Provider<PantryRepository>((ref) {
  return PantryRepositoryImpl(
    localDataSource: ref.watch(pantryLocalDataSourceProvider),
  );
});

/// Real-time recipe matcher loading `assets/data/recipes.json`.
final recipeMatcherProvider = Provider<RecipeMatcher>((ref) {
  return const RecipeMatcher();
});

/// Local TFLite ingredient detector reading `assets/ml/best.tflite` & `labels.txt`.
final tfliteDetectorServiceProvider = Provider<TfliteDetectorService>((ref) {
  final service = TfliteDetectorService();
  ref.onDispose(service.dispose);
  return service;
});
