import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/recipe_matcher.dart';
import '../../services/tflite_detector_service.dart';
import 'repository_providers.dart';

/// Immutable UI-facing state for PantryKos live scan & recipe matching.
class PantryState {
  final bool isLoading;
  final String? errorMessage;
  final List<RecipeTemplate> recipes;
  final List<DetectedClass> liveDetections;
  final List<RecipeMatch> matchedRecipes;
  final Set<String> bookmarkedIds;

  const PantryState({
    this.isLoading = false,
    this.errorMessage,
    this.recipes = const <RecipeTemplate>[],
    this.liveDetections = const <DetectedClass>[],
    this.matchedRecipes = const <RecipeMatch>[],
    this.bookmarkedIds = const <String>{},
  });

  Set<String> get detectedLabels =>
      liveDetections.map((d) => d.label).toSet();

  PantryState copyWith({
    bool? isLoading,
    String? errorMessage,
    bool clearError = false,
    List<RecipeTemplate>? recipes,
    List<DetectedClass>? liveDetections,
    List<RecipeMatch>? matchedRecipes,
    Set<String>? bookmarkedIds,
  }) {
    return PantryState(
      isLoading: isLoading ?? this.isLoading,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      recipes: recipes ?? this.recipes,
      liveDetections: liveDetections ?? this.liveDetections,
      matchedRecipes: matchedRecipes ?? this.matchedRecipes,
      bookmarkedIds: bookmarkedIds ?? this.bookmarkedIds,
    );
  }
}

/// Reactive state manager connecting real-time TFLite detections with
/// [RecipeMatcher] and local bookmark storage.
class PantryNotifier extends Notifier<PantryState> {
  @override
  PantryState build() {
    Future.microtask(_initialize);
    return const PantryState(isLoading: true);
  }

  Future<void> _initialize() async {
    try {
      final matcher = ref.read(recipeMatcherProvider);
      final repo = ref.read(pantryRepositoryProvider);

      final recipes = await matcher.loadRecipesFromAsset();
      final bookmarks = await repo.getBookmarkedIds();

      if (!ref.mounted) return;

      final matches = matcher.matchRecipes(
        recipes: recipes,
        detectedIngredients: const <String>[],
      );

      state = state.copyWith(
        isLoading: false,
        clearError: true,
        recipes: recipes,
        matchedRecipes: matches,
        bookmarkedIds: Set<String>.unmodifiable(bookmarks.toSet()),
      );
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(
        isLoading: false,
        errorMessage: 'Gagal memuat resep: $e',
      );
    }
  }

  /// Updates live TFLite detections and recalculates ranked recipe matches.
  void updateLiveDetections(List<DetectedClass> detections) {
    if (listEquals(state.liveDetections, detections)) return;

    final matcher = ref.read(recipeMatcherProvider);
    final matches = matcher.matchRecipes(
      recipes: state.recipes,
      detectedIngredients: detections.map((d) => d.label),
    );

    state = state.copyWith(
      liveDetections: List<DetectedClass>.unmodifiable(detections),
      matchedRecipes: matches,
    );
  }

  /// Toggles a simulated ingredient chip during Mock Mode UI testing.
  void toggleMockIngredient(String rawLabel) {
    final normalized = RecipeMatcher.normalizeLabel(rawLabel);
    if (normalized.isEmpty) return;

    final next = List<DetectedClass>.from(state.liveDetections);
    final existingIdx = next.indexWhere((d) => d.label == normalized);
    if (existingIdx >= 0) {
      next.removeAt(existingIdx);
    } else {
      next.add(DetectedClass(label: normalized, confidence: 0.92));
    }

    updateLiveDetections(next);
  }

  /// Clears all currently detected ingredients.
  void clearDetections() {
    if (state.liveDetections.isEmpty) return;
    updateLiveDetections(const <DetectedClass>[]);
  }

  /// Toggles local bookmark persistence for [recipeId].
  void toggleBookmark(String recipeId) {
    final next = Set<String>.from(state.bookmarkedIds);
    if (!next.remove(recipeId)) {
      next.add(recipeId);
    }
    state = state.copyWith(
      bookmarkedIds: Set<String>.unmodifiable(next),
    );
    ref.read(pantryRepositoryProvider).toggleBookmark(recipeId);
  }
}

/// Global Riverpod provider for PantryKos live scan & recipe matching state.
final pantryProvider = NotifierProvider<PantryNotifier, PantryState>(
  PantryNotifier.new,
);
