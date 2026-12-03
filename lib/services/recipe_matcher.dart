import 'dart:convert';

import 'package:flutter/services.dart';

/// Lightweight recipe template loaded from `assets/data/recipes.json`.
class RecipeTemplate {
  const RecipeTemplate({
    required this.id,
    required this.name,
    required this.ingredients,
    required this.steps,
  });

  final String id;
  final String name;

  /// Normalized lowercase ingredient identifiers matching TFLite class labels.
  final List<String> ingredients;

  /// Ordered Indonesian cooking steps.
  final List<String> steps;

  factory RecipeTemplate.fromJson(Map<String, dynamic> json) {
    final rawIngredients = (json['ingredients'] as List<dynamic>? ?? const [])
        .map((item) => RecipeMatcher.normalizeLabel(item.toString()))
        .where((item) => item.isNotEmpty)
        .toSet()
        .toList(growable: false);

    final rawSteps = (json['steps'] as List<dynamic>? ?? const [])
        .map((item) => item.toString().trim())
        .where((item) => item.isNotEmpty)
        .toList(growable: false);

    return RecipeTemplate(
      id: (json['id'] ?? '').toString().trim(),
      name: (json['name'] ?? '').toString().trim(),
      ingredients: List<String>.unmodifiable(rawIngredients),
      steps: List<String>.unmodifiable(rawSteps),
    );
  }
}

/// Match result between live detected ingredients and a [RecipeTemplate].
class RecipeMatch {
  const RecipeMatch({
    required this.recipe,
    required this.matchedIngredients,
    required this.missingIngredients,
    required this.matchRatio,
  });

  final RecipeTemplate recipe;
  final List<String> matchedIngredients;
  final List<String> missingIngredients;

  /// Normalized ratio in `[0.0, 1.0]`.
  final double matchRatio;

  int get matchPercentage => (matchRatio * 100).round().clamp(0, 100);

  bool get isReadyToCook =>
      missingIngredients.isEmpty && matchedIngredients.isNotEmpty;
}

/// Real-time recipe matcher comparing TFLite-detected ingredients against
/// `assets/data/recipes.json` and ranking recipes by highest match percentage.
class RecipeMatcher {
  const RecipeMatcher({this.assetBundle});

  final AssetBundle? assetBundle;

  static const String defaultRecipesAssetPath = 'assets/data/recipes.json';

  /// Normalizes class/ingredient labels into lowercase snake_case so Kaggle
  /// class names with spaces, hyphens, or mixed casing match consistently.
  static String normalizeLabel(String raw) {
    return raw
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[\s\-]+'), '_')
        .replaceAll(RegExp(r'_+'), '_');
  }

  /// Formats snake_case labels like `sarden_kaleng` into `Sarden Kaleng`.
  static String formatDisplayName(String label) {
    final cleaned = label.trim().replaceAll('_', ' ');
    if (cleaned.isEmpty) return '';
    return cleaned
        .split(RegExp(r'\s+'))
        .where((word) => word.isNotEmpty)
        .map(
          (word) => word[0].toUpperCase() + word.substring(1).toLowerCase(),
        )
        .join(' ');
  }

  /// Loads and parses recipe templates from [assetPath].
  Future<List<RecipeTemplate>> loadRecipesFromAsset([
    String assetPath = defaultRecipesAssetPath,
  ]) async {
    final bundle = assetBundle ?? rootBundle;
    final rawJson = await bundle.loadString(assetPath);
    final decoded = jsonDecode(rawJson);
    if (decoded is! List<dynamic>) {
      throw const FormatException('recipes.json must contain a JSON array.');
    }
    return List<RecipeTemplate>.unmodifiable(
      decoded
          .whereType<Map<String, dynamic>>()
          .map(RecipeTemplate.fromJson)
          .where((recipe) => recipe.id.isNotEmpty && recipe.name.isNotEmpty),
    );
  }

  /// Evaluates [recipes] against [detectedIngredients] and returns them sorted
  /// from highest match percentage down to lowest.
  List<RecipeMatch> matchRecipes({
    required List<RecipeTemplate> recipes,
    required Iterable<String> detectedIngredients,
    bool onlyWithMatches = false,
  }) {
    final detectedSet = detectedIngredients
        .map(normalizeLabel)
        .where((label) => label.isNotEmpty)
        .toSet();

    final matches = <RecipeMatch>[];
    for (final recipe in recipes) {
      final matched = <String>[];
      final missing = <String>[];

      for (final ingredient in recipe.ingredients) {
        if (detectedSet.contains(ingredient)) {
          matched.add(ingredient);
        } else {
          missing.add(ingredient);
        }
      }

      if (onlyWithMatches && matched.isEmpty) {
        continue;
      }

      final total = recipe.ingredients.length;
      final ratio = total == 0 ? 0.0 : (matched.length / total).clamp(0.0, 1.0);

      matches.add(
        RecipeMatch(
          recipe: recipe,
          matchedIngredients: List<String>.unmodifiable(matched),
          missingIngredients: List<String>.unmodifiable(missing),
          matchRatio: ratio,
        ),
      );
    }

    matches.sort((a, b) {
      final pctCmp = b.matchPercentage.compareTo(a.matchPercentage);
      if (pctCmp != 0) return pctCmp;

      final matchedCmp =
          b.matchedIngredients.length.compareTo(a.matchedIngredients.length);
      if (matchedCmp != 0) return matchedCmp;

      final missingCmp =
          a.missingIngredients.length.compareTo(b.missingIngredients.length);
      if (missingCmp != 0) return missingCmp;

      return a.recipe.name.compareTo(b.recipe.name);
    });

    return List<RecipeMatch>.unmodifiable(matches);
  }
}
