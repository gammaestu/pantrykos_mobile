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
  final int totalMatchedCount;
  final String searchQuery;
  final String? selectedCategory;
  final bool readyToCookOnly;
  final List<String> availableCategories;
  final Set<String> bookmarkedIds;

  const PantryState({
    this.isLoading = false,
    this.errorMessage,
    this.recipes = const <RecipeTemplate>[],
    this.liveDetections = const <DetectedClass>[],
    this.matchedRecipes = const <RecipeMatch>[],
    this.totalMatchedCount = 0,
    this.searchQuery = '',
    this.selectedCategory,
    this.readyToCookOnly = false,
    this.availableCategories = const <String>[],
    this.bookmarkedIds = const <String>{},
  });

  Set<String> get detectedLabels => liveDetections
      .map((d) => RecipeMatcher.normalizeLabel(d.label))
      .where((l) => l.isNotEmpty)
      .toSet();

  bool get hasActiveFilters =>
      searchQuery.trim().isNotEmpty ||
      (selectedCategory != null && selectedCategory!.isNotEmpty) ||
      readyToCookOnly;

  PantryState copyWith({
    bool? isLoading,
    String? errorMessage,
    bool clearError = false,
    List<RecipeTemplate>? recipes,
    List<DetectedClass>? liveDetections,
    List<RecipeMatch>? matchedRecipes,
    int? totalMatchedCount,
    String? searchQuery,
    String? selectedCategory,
    bool clearCategory = false,
    bool? readyToCookOnly,
    List<String>? availableCategories,
    Set<String>? bookmarkedIds,
  }) {
    return PantryState(
      isLoading: isLoading ?? this.isLoading,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      recipes: recipes ?? this.recipes,
      liveDetections: liveDetections ?? this.liveDetections,
      matchedRecipes: matchedRecipes ?? this.matchedRecipes,
      totalMatchedCount: totalMatchedCount ?? this.totalMatchedCount,
      searchQuery: searchQuery ?? this.searchQuery,
      selectedCategory: clearCategory
          ? null
          : (selectedCategory ?? this.selectedCategory),
      readyToCookOnly: readyToCookOnly ?? this.readyToCookOnly,
      availableCategories: availableCategories ?? this.availableCategories,
      bookmarkedIds: bookmarkedIds ?? this.bookmarkedIds,
    );
  }
}

/// Reactive state manager connecting real-time TFLite detections with
/// [RecipeMatcher] and local bookmark storage.
class PantryNotifier extends Notifier<PantryState> {
  static const int defaultRecommendationLimit = 30;

  @override
  PantryState build() {
    Future.microtask(_initialize);
    return const PantryState(isLoading: true);
  }

  RecipeQueryResult _computeQuery({
    required Set<String> detectedLabels,
    required String searchQuery,
    required String? category,
    required bool readyToCookOnly,
  }) {
    final matcher = ref.read(recipeMatcherProvider);
    final recipesArg = matcher.isInitialized ? null : state.recipes;
    return matcher.queryRecipes(
      recipes: recipesArg,
      detectedIngredients: detectedLabels,
      onlyWithMatches: detectedLabels.isNotEmpty,
      searchQuery: searchQuery,
      category: category,
      readyToCookOnly: readyToCookOnly,
      limit: defaultRecommendationLimit,
    );
  }

  Future<void> _initialize() async {
    try {
      final matcher = ref.read(recipeMatcherProvider);
      final repo = ref.read(pantryRepositoryProvider);

      final recipes = await matcher.loadRecipesFromAsset();
      final bookmarks = await repo.getBookmarkedIds();

      if (!ref.mounted) return;

      final currentLabels = state.detectedLabels;
      final queryResult = _computeQuery(
        detectedLabels: currentLabels,
        searchQuery: state.searchQuery,
        category: state.selectedCategory,
        readyToCookOnly: state.readyToCookOnly,
      );

      state = state.copyWith(
        isLoading: false,
        clearError: true,
        recipes: recipes,
        matchedRecipes: queryResult.matches,
        totalMatchedCount: queryResult.totalMatchedCount,
        availableCategories: matcher.categories,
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

  /// Updates live TFLite detections and recalculates ranked recipe matches
  /// only when the set of detected ingredient labels actually changes.
  void updateLiveDetections(List<DetectedClass> detections) {
    final nextLabels = detections
        .map((d) => RecipeMatcher.normalizeLabel(d.label))
        .where((l) => l.isNotEmpty)
        .toSet();
    final labelsChanged = !setEquals(state.detectedLabels, nextLabels);

    if (!labelsChanged &&
        listEquals(state.liveDetections, detections) &&
        state.matchedRecipes.isNotEmpty) {
      return;
    }

    final shouldRecompute =
        labelsChanged ||
        (state.matchedRecipes.isEmpty &&
            state.recipes.isNotEmpty &&
            !state.hasActiveFilters);

    final queryResult = shouldRecompute
        ? _computeQuery(
            detectedLabels: nextLabels,
            searchQuery: state.searchQuery,
            category: state.selectedCategory,
            readyToCookOnly: state.readyToCookOnly,
          )
        : null;

    state = state.copyWith(
      liveDetections: List<DetectedClass>.unmodifiable(detections),
      matchedRecipes: queryResult?.matches,
      totalMatchedCount: queryResult?.totalMatchedCount,
    );
  }

  /// Filters live recommendations by search text (recipe name or ingredient).
  void setSearchQuery(String query) {
    if (state.searchQuery == query) return;
    final queryResult = _computeQuery(
      detectedLabels: state.detectedLabels,
      searchQuery: query,
      category: state.selectedCategory,
      readyToCookOnly: state.readyToCookOnly,
    );
    state = state.copyWith(
      searchQuery: query,
      matchedRecipes: queryResult.matches,
      totalMatchedCount: queryResult.totalMatchedCount,
    );
  }

  /// Filters live recommendations by dataset category (`ayam`, `telur`, etc.).
  void setCategoryFilter(String? category) {
    final normalized = (category == null ||
            category.trim().isEmpty ||
            category.trim().toLowerCase() == 'semua')
        ? null
        : category.trim().toLowerCase();
    if (state.selectedCategory == normalized) return;

    final queryResult = _computeQuery(
      detectedLabels: state.detectedLabels,
      searchQuery: state.searchQuery,
      category: normalized,
      readyToCookOnly: state.readyToCookOnly,
    );
    state = state.copyWith(
      selectedCategory: normalized,
      clearCategory: normalized == null,
      matchedRecipes: queryResult.matches,
      totalMatchedCount: queryResult.totalMatchedCount,
    );
  }

  /// Toggles filtering down to recipes where 100% of `matchedLabels` are ready.
  void toggleReadyToCookOnly() {
    final next = !state.readyToCookOnly;
    final queryResult = _computeQuery(
      detectedLabels: state.detectedLabels,
      searchQuery: state.searchQuery,
      category: state.selectedCategory,
      readyToCookOnly: next,
    );
    state = state.copyWith(
      readyToCookOnly: next,
      matchedRecipes: queryResult.matches,
      totalMatchedCount: queryResult.totalMatchedCount,
    );
  }

  /// Resets search query, category chip, and ready-to-cook toggle.
  void clearFilters() {
    if (!state.hasActiveFilters) return;
    final queryResult = _computeQuery(
      detectedLabels: state.detectedLabels,
      searchQuery: '',
      category: null,
      readyToCookOnly: false,
    );
    state = state.copyWith(
      searchQuery: '',
      clearCategory: true,
      readyToCookOnly: false,
      matchedRecipes: queryResult.matches,
      totalMatchedCount: queryResult.totalMatchedCount,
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
