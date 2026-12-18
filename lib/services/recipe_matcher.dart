import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Recipe template loaded from `assets/data/recipes.json`.
///
/// Supports both the Kaggle-extracted 1,000-recipe schema (`id`, `name`,
/// `category`, `matched_labels`, `raw_ingredients`, `steps`, `loves`) and the
/// legacy compact schema (`id`, `name`, `ingredients`, `steps`).
class RecipeTemplate {
  const RecipeTemplate({
    required this.id,
    required this.name,
    this.category = '',
    List<String>? matchedLabels,
    List<String>? ingredients,
    this.rawIngredients = const <String>[],
    required this.steps,
    this.loves = 0,
  }) : matchedLabels = matchedLabels ?? ingredients ?? const <String>[];

  final String id;
  final String name;
  final String category;

  /// Normalized lowercase snake_case ingredient identifiers aligned with `labels.txt`.
  final List<String> matchedLabels;

  /// Full measured ingredient lines from the dataset (e.g. `"2 butir telur"`).
  final List<String> rawIngredients;

  /// Ordered Indonesian cooking steps.
  final List<String> steps;

  /// Popularity count used as deterministic tie-breaker.
  final int loves;

  /// Backward-compatible alias for [matchedLabels].
  List<String> get ingredients => matchedLabels;

  bool get hasDetailedIngredients => rawIngredients.isNotEmpty;

  List<String> get displayIngredients => rawIngredients.isNotEmpty
      ? rawIngredients
      : matchedLabels.map(RecipeMatcher.formatDisplayName).toList(growable: false);

  factory RecipeTemplate.fromJson(Map<String, dynamic> json) {
    final dynamic labelSource =
        (json['matched_labels'] is List &&
                (json['matched_labels'] as List).isNotEmpty)
            ? json['matched_labels']
            : (json['ingredients'] is List
                ? json['ingredients']
                : json['main_ingredients']);

    final normalizedLabels = (labelSource as List<dynamic>? ?? const [])
        .map((item) => RecipeMatcher.normalizeLabel(item.toString()))
        .where((item) => item.isNotEmpty)
        .toSet()
        .toList(growable: false);

    final parsedRawIngredients =
        (json['raw_ingredients'] as List<dynamic>? ?? const [])
            .map((item) => item.toString().trim())
            .where((item) => item.isNotEmpty)
            .toList(growable: false);

    final parsedSteps = (json['steps'] as List<dynamic>? ?? const [])
        .map((item) {
          if (item is Map) {
            return (item['instruction'] ?? '').toString().trim();
          }
          return item.toString().trim();
        })
        .where((step) {
          if (step.isEmpty) return false;
          final lower = step.toLowerCase();
          return lower != 'langkah' &&
              lower != 'cara membuat' &&
              lower != 'cara membuat:';
        })
        .toList(growable: false);

    final rawLoves = json['loves'];
    final int parsedLoves;
    if (rawLoves is num) {
      parsedLoves = rawLoves.toInt();
    } else {
      parsedLoves = int.tryParse(rawLoves?.toString() ?? '') ?? 0;
    }

    return RecipeTemplate(
      id: (json['id'] ?? '').toString().trim(),
      name: (json['name'] ?? json['title'] ?? '').toString().trim(),
      category: (json['category'] ?? '').toString().trim().toLowerCase(),
      matchedLabels: List<String>.unmodifiable(normalizedLabels),
      rawIngredients: List<String>.unmodifiable(parsedRawIngredients),
      steps: List<String>.unmodifiable(parsedSteps),
      loves: parsedLoves < 0 ? 0 : parsedLoves,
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
    this.weightedScore = 0.0,
  });

  final RecipeTemplate recipe;
  final List<String> matchedIngredients;
  final List<String> missingIngredients;

  /// Normalized ratio in `[0.0, 1.0]` (`matchedCount / totalLabelCount`).
  final double matchRatio;

  /// Content-based weighted score combining recipe coverage, query synergy, and
  /// multi-ingredient bonus.
  final double weightedScore;

  int get matchedCount => matchedIngredients.length;

  int get totalLabelCount => recipe.matchedLabels.length;

  int get matchPercentage => (matchRatio * 100).round().clamp(0, 100);

  bool get isReadyToCook =>
      missingIngredients.isEmpty && matchedIngredients.isNotEmpty;

  String get matchSummaryBadge => totalLabelCount == 0
      ? '0% Cocok'
      : 'Cocok $matchedCount/$totalLabelCount bahan';
}

/// Result envelope returned by [RecipeMatcher.queryRecipes].
class RecipeQueryResult {
  const RecipeQueryResult({
    required this.matches,
    required this.totalMatchedCount,
  });

  final List<RecipeMatch> matches;
  final int totalMatchedCount;
}

class _ParsedRecipeDataset {
  const _ParsedRecipeDataset({
    required this.recipes,
    required this.invertedIndex,
    required this.popularIndices,
    required this.categories,
    required this.searchableTexts,
  });

  final List<RecipeTemplate> recipes;
  final Map<String, Set<int>> invertedIndex;
  final List<int> popularIndices;
  final List<String> categories;
  final List<String> searchableTexts;
}

/// Top-level Isolate entry point for `compute()` so JSON decoding and inverted
/// index construction happen completely off the UI thread.
_ParsedRecipeDataset _parseAndIndexRecipes(String rawJson) {
  final decoded = jsonDecode(rawJson);
  if (decoded is! List<dynamic>) {
    throw const FormatException('recipes.json must contain a JSON array.');
  }

  final recipes = decoded
      .whereType<Map<String, dynamic>>()
      .map(RecipeTemplate.fromJson)
      .where((recipe) => recipe.id.isNotEmpty && recipe.name.isNotEmpty)
      .toList(growable: false);

  return _buildDataset(recipes);
}

_ParsedRecipeDataset _buildDataset(List<RecipeTemplate> recipes) {
  final invertedIndex = <String, Set<int>>{};
  final categorySet = <String>{};
  final searchableTexts = List<String>.filled(recipes.length, '');

  for (var i = 0; i < recipes.length; i++) {
    final recipe = recipes[i];
    if (recipe.category.isNotEmpty) {
      categorySet.add(recipe.category);
    }

    for (final label in recipe.matchedLabels) {
      final bucket = invertedIndex.putIfAbsent(label, () => <int>{});
      bucket.add(i);
    }

    searchableTexts[i] =
        '${recipe.name} ${recipe.category} ${recipe.matchedLabels.join(' ')}'
            .toLowerCase();
  }

  final unmodifiableIndex = <String, Set<int>>{
    for (final entry in invertedIndex.entries)
      entry.key: Set<int>.unmodifiable(entry.value),
  };

  final popularIndices = List<int>.generate(recipes.length, (i) => i)
    ..sort((a, b) {
      final lovesCmp = recipes[b].loves.compareTo(recipes[a].loves);
      if (lovesCmp != 0) return lovesCmp;
      return recipes[a].name.compareTo(recipes[b].name);
    });

  final sortedCategories = categorySet.toList()..sort();

  return _ParsedRecipeDataset(
    recipes: List<RecipeTemplate>.unmodifiable(recipes),
    invertedIndex: Map<String, Set<int>>.unmodifiable(unmodifiableIndex),
    popularIndices: List<int>.unmodifiable(popularIndices),
    categories: List<String>.unmodifiable(sortedCategories),
    searchableTexts: List<String>.unmodifiable(searchableTexts),
  );
}

/// Real-time recipe matching engine powered by Isolate JSON parsing, an
/// Inverted Index (`Map<String, Set<int>>`), and Content-Based Weighted Match
/// Scoring with `loves` tie-breaking.
class RecipeMatcher {
  RecipeMatcher({this.assetBundle});

  final AssetBundle? assetBundle;

  static const String defaultRecipesAssetPath = 'assets/data/recipes.json';
  static const double _scoreTieEpsilon = 1e-6;

  static final RegExp _ingredientHeaderPrefixRegExp = RegExp(
    r'^(bumbu|bahan|pelengkap|topping|toping|sambal|sambel|saus|saos|kuah|isian|taburan|celupan|pencelup)\b',
    caseSensitive: false,
  );
  static final RegExp _leadingMeasureRegExp = RegExp(r'^[\d¼½¾⅓⅔⅛]');

  static const Map<String, List<String>> _labelSynonyms = <String, List<String>>{
    'bawang_bombai': ['bawang bombai', 'bawang bombay', 'bombai', 'bombay'],
    'bawang_merah': ['bawang merah', 'bamer', 'brambang'],
    'bawang_putih': ['bawang putih', 'baput'],
    'bayam': ['bayam', 'bayem'],
    'cabai': ['cabai', 'cabe', 'rawit', 'cengek', 'lombok', 'chili'],
    'cengkeh': ['cengkeh', 'cengkih'],
    'daun_jeruk': ['daun jeruk'],
    'daun_salam': ['daun salam'],
    'jagung': ['jagung', 'putren'],
    'jahe': ['jahe'],
    'kacang_polong': ['kacang polong', 'polong', 'kapri', 'ercis'],
    'kapulaga': ['kapulaga', 'kapolaga'],
    'kayu_manis': ['kayu manis', 'kayumanis'],
    'kembang_kol': ['kembang kol', 'bunga kol'],
    'kemiri': ['kemiri'],
    'kencur': ['kencur', 'cikur'],
    'kentang': ['kentang'],
    'ketumbar': ['ketumbar', 'tumbar'],
    'kornet_kaleng': ['kornet'],
    'kubis': ['kubis', 'kol'],
    'kunyit': ['kunyit', 'kunir'],
    'labu': ['labu'],
    'labu_air': ['labu air'],
    'lada': ['lada', 'merica'],
    'lengkuas': ['lengkuas', 'laos'],
    'mie_instan': ['mie instan', 'mi instan', 'indomie', 'mie', 'mi'],
    'paprika': ['paprika'],
    'pare': ['pare', 'paria'],
    'saus_sambal': ['saus sambal', 'saos sambal', 'sambal botol'],
    'serai': ['serai', 'sereh'],
    'sosis': ['sosis'],
    'telur': ['telur', 'telor'],
    'tempe': ['tempe'],
    'terong': ['terong', 'terung'],
    'timun': ['timun', 'mentimun', 'ketimun'],
    'tomat': ['tomat'],
    'wortel': ['wortel'],
  };

  List<RecipeTemplate> _recipes = const <RecipeTemplate>[];
  Map<String, Set<int>> _invertedIndex = const <String, Set<int>>{};
  List<int> _popularIndices = const <int>[];
  List<String> _categories = const <String>[];
  List<String> _searchableTexts = const <String>[];
  bool _isInitialized = false;
  String? _loadedAssetPath;
  Future<List<RecipeTemplate>>? _initFuture;

  bool get isInitialized => _isInitialized;

  List<RecipeTemplate> get recipes => _recipes;

  Map<String, Set<int>> get invertedIndex => _invertedIndex;

  List<String> get categories => _categories;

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

  /// Detects section headers inside Kaggle `raw_ingredients` lists
  /// (e.g. `"Bumbu halus:"`, `"Bahan Isian"`, `"Pelengkap👇"`).
  static bool isIngredientSectionHeader(String rawLine) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty) return false;
    if (trimmed.endsWith(':') || trimmed.endsWith('👇')) return true;
    if (_leadingMeasureRegExp.hasMatch(trimmed)) return false;
    return trimmed.length <= 42 &&
        _ingredientHeaderPrefixRegExp.hasMatch(trimmed) &&
        !trimmed.contains(',');
  }

  /// Checks whether a measured `raw_ingredients` line corresponds to any
  /// label in [normalizedDetectedLabels].
  static bool rawIngredientMatchesAnyLabel(
    String rawLine,
    Set<String> normalizedDetectedLabels,
  ) {
    if (normalizedDetectedLabels.isEmpty || isIngredientSectionHeader(rawLine)) {
      return false;
    }

    final lowerLine = rawLine.toLowerCase();
    for (final label in normalizedDetectedLabels) {
      final synonyms = _labelSynonyms[label];
      if (synonyms != null) {
        for (final term in synonyms) {
          if (_containsWord(lowerLine, term)) {
            return true;
          }
        }
      } else {
        final fallbackTerm = label.replaceAll('_', ' ');
        if (fallbackTerm.isNotEmpty && _containsWord(lowerLine, fallbackTerm)) {
          return true;
        }
      }
    }
    return false;
  }

  static bool _containsWord(String text, String term) {
    final pattern = RegExp(
      '(?<![a-z0-9])${RegExp.escape(term)}(?![a-z0-9])',
      caseSensitive: false,
    );
    return pattern.hasMatch(text);
  }

  /// Loads and parses recipe templates from [assetPath] once using [compute]
  /// (Isolate), then caches both the parsed list and the inverted index.
  Future<List<RecipeTemplate>> loadRecipesFromAsset([
    String assetPath = defaultRecipesAssetPath,
    bool forceReload = false,
  ]) async {
    if (!forceReload && _isInitialized && _loadedAssetPath == assetPath) {
      return _recipes;
    }

    if (!forceReload && _initFuture != null && _loadedAssetPath == assetPath) {
      return _initFuture!;
    }

    _loadedAssetPath = assetPath;
    final future = _loadAndBuildIndex(assetPath);
    _initFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_initFuture, future)) {
        _initFuture = null;
      }
    }
  }

  Future<List<RecipeTemplate>> _loadAndBuildIndex(String assetPath) async {
    final bundle = assetBundle ?? rootBundle;
    final rawJson = await bundle.loadString(assetPath);
    final dataset = await compute(_parseAndIndexRecipes, rawJson);
    _applyDataset(dataset);
    return _recipes;
  }

  /// Synchronously populates and indexes an in-memory list of recipes.
  void buildIndex(List<RecipeTemplate> recipes) {
    _applyDataset(_buildDataset(recipes));
  }

  void _applyDataset(_ParsedRecipeDataset dataset) {
    _recipes = dataset.recipes;
    _invertedIndex = dataset.invertedIndex;
    _popularIndices = dataset.popularIndices;
    _categories = dataset.categories;
    _searchableTexts = dataset.searchableTexts;
    _isInitialized = true;
  }

  /// Fast O(|detected| * avg_postings) query using the Inverted Index and
  /// Weighted Match Scoring (Content-Based Filtering).
  RecipeQueryResult queryRecipes({
    List<RecipeTemplate>? recipes,
    required Iterable<String> detectedIngredients,
    bool onlyWithMatches = false,
    String searchQuery = '',
    String? category,
    bool readyToCookOnly = false,
    int? limit,
  }) {
    final _ParsedRecipeDataset dataset;
    if (recipes == null) {
      dataset = _ParsedRecipeDataset(
        recipes: _recipes,
        invertedIndex: _invertedIndex,
        popularIndices: _popularIndices,
        categories: _categories,
        searchableTexts: _searchableTexts,
      );
    } else if (_isInitialized && identical(recipes, _recipes)) {
      dataset = _ParsedRecipeDataset(
        recipes: _recipes,
        invertedIndex: _invertedIndex,
        popularIndices: _popularIndices,
        categories: _categories,
        searchableTexts: _searchableTexts,
      );
    } else {
      dataset = _buildDataset(recipes);
    }

    final normalizedQuery = searchQuery.trim().toLowerCase();
    final normalizedCategory = category?.trim().toLowerCase() ?? '';
    final applyCategoryFilter =
        normalizedCategory.isNotEmpty && normalizedCategory != 'semua';

    final detectedSet = detectedIngredients
        .map(normalizeLabel)
        .where((label) => label.isNotEmpty)
        .toSet();

    // Fast path when no ingredients are detected yet.
    if (detectedSet.isEmpty) {
      if (onlyWithMatches || readyToCookOnly) {
        return const RecipeQueryResult(
          matches: <RecipeMatch>[],
          totalMatchedCount: 0,
        );
      }

      final collected = <RecipeMatch>[];
      var totalCount = 0;

      for (final idx in dataset.popularIndices) {
        final recipe = dataset.recipes[idx];
        if (!_passesFilters(
          recipe: recipe,
          searchableText: dataset.searchableTexts[idx],
          applyCategoryFilter: applyCategoryFilter,
          normalizedCategory: normalizedCategory,
          normalizedQuery: normalizedQuery,
        )) {
          continue;
        }

        totalCount++;
        if (limit == null || collected.length < limit) {
          collected.add(
            RecipeMatch(
              recipe: recipe,
              matchedIngredients: const <String>[],
              missingIngredients: recipe.matchedLabels,
              matchRatio: 0.0,
              weightedScore: 0.0,
            ),
          );
        }
      }

      return RecipeQueryResult(
        matches: List<RecipeMatch>.unmodifiable(collected),
        totalMatchedCount: totalCount,
      );
    }

    // Inverted index lookup: accumulate candidate hit counts only for recipes
    // sharing at least one detected ingredient label.
    final hitCounts = <int, int>{};
    for (final label in detectedSet) {
      final postings = dataset.invertedIndex[label];
      if (postings == null) continue;
      for (final idx in postings) {
        hitCounts[idx] = (hitCounts[idx] ?? 0) + 1;
      }
    }

    final scoredMatches = <RecipeMatch>[];
    for (final idx in hitCounts.keys) {
      final recipe = dataset.recipes[idx];
      if (!_passesFilters(
        recipe: recipe,
        searchableText: dataset.searchableTexts[idx],
        applyCategoryFilter: applyCategoryFilter,
        normalizedCategory: normalizedCategory,
        normalizedQuery: normalizedQuery,
      )) {
        continue;
      }

      final match = _evaluateCandidate(recipe, detectedSet);
      if (readyToCookOnly && !match.isReadyToCook) {
        continue;
      }
      scoredMatches.add(match);
    }

    scoredMatches.sort(_compareRecipeMatches);

    var totalMatchedCount = scoredMatches.length;

    if (!onlyWithMatches && !readyToCookOnly) {
      final neededTail = limit == null
          ? dataset.recipes.length
          : (limit - scoredMatches.length).clamp(0, dataset.recipes.length);

      for (final idx in dataset.popularIndices) {
        if (hitCounts.containsKey(idx)) continue;
        final recipe = dataset.recipes[idx];
        if (!_passesFilters(
          recipe: recipe,
          searchableText: dataset.searchableTexts[idx],
          applyCategoryFilter: applyCategoryFilter,
          normalizedCategory: normalizedCategory,
          normalizedQuery: normalizedQuery,
        )) {
          continue;
        }
        totalMatchedCount++;
        if (limit == null || scoredMatches.length < limit && neededTail > 0) {
          scoredMatches.add(
            RecipeMatch(
              recipe: recipe,
              matchedIngredients: const <String>[],
              missingIngredients: recipe.matchedLabels,
              matchRatio: 0.0,
              weightedScore: 0.0,
            ),
          );
        }
      }
    }

    final finalList = (limit != null && scoredMatches.length > limit)
        ? scoredMatches.take(limit).toList(growable: false)
        : scoredMatches;

    return RecipeQueryResult(
      matches: List<RecipeMatch>.unmodifiable(finalList),
      totalMatchedCount: totalMatchedCount,
    );
  }

  bool _passesFilters({
    required RecipeTemplate recipe,
    required String searchableText,
    required bool applyCategoryFilter,
    required String normalizedCategory,
    required String normalizedQuery,
  }) {
    if (applyCategoryFilter && recipe.category != normalizedCategory) {
      return false;
    }
    if (normalizedQuery.isNotEmpty) {
      if (searchableText.contains(normalizedQuery)) {
        return true;
      }
      for (final line in recipe.rawIngredients) {
        if (line.toLowerCase().contains(normalizedQuery)) {
          return true;
        }
      }
      return false;
    }
    return true;
  }

  RecipeMatch _evaluateCandidate(
    RecipeTemplate recipe,
    Set<String> detectedSet,
  ) {
    final labels = recipe.matchedLabels;
    final matched = <String>[];
    final missing = <String>[];

    for (final label in labels) {
      if (detectedSet.contains(label)) {
        matched.add(label);
      } else {
        missing.add(label);
      }
    }

    final totalLabels = labels.length;
    final matchedCount = matched.length;
    final matchRatio =
        totalLabels == 0 ? 0.0 : (matchedCount / totalLabels).clamp(0.0, 1.0);

    final double weightedScore;
    if (matchedCount > 0 && totalLabels > 0) {
      final queryRatio = (matchedCount / detectedSet.length).clamp(0.0, 1.0);
      final multiMatchBonus = matchedCount > 1 ? 0.25 * (matchedCount - 1) : 0.0;
      weightedScore =
          (0.55 * matchRatio) + (0.45 * queryRatio) + multiMatchBonus;
    } else {
      weightedScore = 0.0;
    }

    return RecipeMatch(
      recipe: recipe,
      matchedIngredients: List<String>.unmodifiable(matched),
      missingIngredients: List<String>.unmodifiable(missing),
      matchRatio: matchRatio,
      weightedScore: weightedScore,
    );
  }

  int _compareRecipeMatches(RecipeMatch a, RecipeMatch b) {
    final scoreDiff = b.weightedScore - a.weightedScore;
    if (scoreDiff.abs() > _scoreTieEpsilon) {
      return scoreDiff > 0 ? 1 : -1;
    }

    final lovesCmp = b.recipe.loves.compareTo(a.recipe.loves);
    if (lovesCmp != 0) return lovesCmp;

    final ratioCmp = b.matchRatio.compareTo(a.matchRatio);
    if (ratioCmp != 0) return ratioCmp;

    final matchedCmp = b.matchedCount.compareTo(a.matchedCount);
    if (matchedCmp != 0) return matchedCmp;

    final missingCmp =
        a.missingIngredients.length.compareTo(b.missingIngredients.length);
    if (missingCmp != 0) return missingCmp;

    return a.recipe.name.compareTo(b.recipe.name);
  }

  /// Backward-compatible wrapper around [queryRecipes].
  List<RecipeMatch> matchRecipes({
    required List<RecipeTemplate> recipes,
    required Iterable<String> detectedIngredients,
    bool onlyWithMatches = false,
  }) {
    return queryRecipes(
      recipes: recipes,
      detectedIngredients: detectedIngredients,
      onlyWithMatches: onlyWithMatches,
    ).matches;
  }
}
