import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pantrykos_mobile/presentation/screens/recipe_detail_screen.dart';
import 'package:pantrykos_mobile/services/recipe_matcher.dart';

class _StringAssetBundle extends CachingAssetBundle {
  _StringAssetBundle(this.content);

  final String content;

  @override
  Future<ByteData> load(String key) async {
    final bytes = Uint8List.fromList(utf8.encode(content));
    return ByteData.sublistView(bytes);
  }

  @override
  Future<String> loadString(String key, {bool cache = true}) async => content;
}

void main() {
  late String realRecipesJson;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    realRecipesJson = File('assets/data/recipes.json').readAsStringSync();
  });

  group('RecipeMatcher Isolate parsing & Inverted Index', () {
    test('parses real recipes.json once via compute() and builds exact inverted index', () async {
      final matcher = RecipeMatcher(
        assetBundle: _StringAssetBundle(realRecipesJson),
      );

      final firstLoad = await matcher.loadRecipesFromAsset();
      final secondLoad = await matcher.loadRecipesFromAsset();

      expect(identical(firstLoad, secondLoad), isTrue);
      expect(matcher.isInitialized, isTrue);
      expect(firstLoad.length, greaterThanOrEqualTo(500));
      expect(matcher.categories, isNotEmpty);

      final first = firstLoad.first;
      expect(first.id, isNotEmpty);
      expect(first.name, isNotEmpty);
      expect(first.category, isNotEmpty);
      expect(first.matchedLabels, isNotEmpty);
      expect(first.rawIngredients, isNotEmpty);
      expect(first.steps, isNotEmpty);
      expect(first.loves, greaterThanOrEqualTo(0));

      // Verify inverted index contains exact recipe indices for key labels.
      final telurIndices = matcher.invertedIndex['telur'] ?? const <int>{};
      expect(telurIndices, isNotEmpty);
      for (final idx in telurIndices) {
        expect(firstLoad[idx].matchedLabels, contains('telur'));
      }

      final mieIndices = matcher.invertedIndex['mie_instan'] ?? const <int>{};
      expect(mieIndices, isNotEmpty);
      for (final idx in mieIndices) {
        expect(firstLoad[idx].matchedLabels, contains('mie_instan'));
      }
    });

    test('executes real-time queries across 1,000 recipes in < 5ms', () async {
      final matcher = RecipeMatcher(
        assetBundle: _StringAssetBundle(realRecipesJson),
      );
      await matcher.loadRecipesFromAsset();

      // Warm-up query for JIT stability.
      matcher.queryRecipes(
        detectedIngredients: const ['mie_instan', 'telur', 'bawang_merah'],
        onlyWithMatches: true,
        limit: 30,
      );

      const testQueries = <List<String>>[
        ['mie_instan', 'telur', 'bawang_merah'],
        ['terong', 'bawang_merah', 'bawang_putih', 'cabai', 'tomat'],
        ['tempe', 'cabai', 'bawang_merah'],
      ];

      const iterations = 30;
      final sw = Stopwatch()..start();
      for (var i = 0; i < iterations; i++) {
        final q = testQueries[i % testQueries.length];
        final res = matcher.queryRecipes(
          detectedIngredients: q,
          onlyWithMatches: true,
          limit: 30,
        );
        expect(res.matches, isNotEmpty);
      }
      sw.stop();

      final avgMs = sw.elapsedMicroseconds / 1000.0 / iterations;
      expect(avgMs, lessThan(5.0));
    });
  });

  group('RecipeMatcher Weighted Match Scoring & Tie-breaking', () {
    test('prioritizes multi-ingredient synergy and uses loves as tie-breaker', () {
      final matcher = RecipeMatcher()
        ..buildIndex(const [
          RecipeTemplate(
            id: 'telur_crispy',
            name: 'Telur Crispy',
            category: 'telur',
            matchedLabels: ['telur'],
            steps: ['Kocok telur dan goreng'],
            loves: 300,
          ),
          RecipeTemplate(
            id: 'mie_goreng_telur_spesial',
            name: 'Mie Goreng Telur Spesial',
            category: 'mie',
            matchedLabels: ['mie_instan', 'telur', 'bawang_merah', 'cabai'],
            steps: ['Rebus mie', 'Tumis bawang dan telur'],
            loves: 50,
          ),
          RecipeTemplate(
            id: 'omelet_sosis',
            name: 'Omelet Sosis',
            category: 'telur',
            matchedLabels: ['telur', 'sosis'],
            steps: ['Kocok telur dan sosis'],
            loves: 10,
          ),
        ]);

      // Single-ingredient query: 1/1 match ranks above 1/2 and 1/4.
      final singleRes = matcher.queryRecipes(
        detectedIngredients: const ['telur'],
        onlyWithMatches: true,
      );
      expect(
        singleRes.matches.map((m) => m.recipe.id).toList(),
        ['telur_crispy', 'omelet_sosis', 'mie_goreng_telur_spesial'],
      );

      // Multi-ingredient query: 3-match synergy lifts Mie Goreng Telur Spesial to #1.
      final multiRes = matcher.queryRecipes(
        detectedIngredients: const ['mie_instan', 'telur', 'bawang_merah'],
        onlyWithMatches: true,
      );
      expect(multiRes.matches.first.recipe.id, 'mie_goreng_telur_spesial');
      expect(multiRes.matches.first.matchSummaryBadge, 'Cocok 3/4 bahan');
      expect(
        multiRes.matches.first.weightedScore,
        greaterThan(multiRes.matches[1].weightedScore),
      );
    });

    test('ranks higher loves first when weighted match scores are equal', () {
      final matcher = RecipeMatcher()
        ..buildIndex(const [
          RecipeTemplate(
            id: 'tempe_biasa',
            name: 'Tempe Orek Biasa',
            category: 'tempe',
            matchedLabels: ['tempe', 'cabai', 'bawang_merah'],
            steps: ['Goreng tempe'],
            loves: 45,
          ),
          RecipeTemplate(
            id: 'tempe_favorit',
            name: 'Tempe Melet Favorit',
            category: 'tempe',
            matchedLabels: ['tempe', 'cabai', 'bawang_merah'],
            steps: ['Goreng tempe dan sambal'],
            loves: 280,
          ),
        ]);

      final res = matcher.queryRecipes(
        detectedIngredients: const ['tempe', 'cabai', 'bawang_merah'],
        onlyWithMatches: true,
      );
      expect(res.matches.first.recipe.id, 'tempe_favorit');
      expect(res.matches.last.recipe.id, 'tempe_biasa');
    });
  });

  group('RecipeMatcher Backward Compatibility & Filtering', () {
    test('supports legacy JSON schema without category, raw_ingredients, or loves', () async {
      const legacyJson = '''
[
  {
    "id": "indomie_telor_klasik",
    "name": "Indomie Kuah Telor",
    "ingredients": ["Mie Instan", "telur", "cabai"],
    "steps": ["Rebus air", "Masukkan mie dan telur"]
  }
]
''';
      final matcher = RecipeMatcher(
        assetBundle: _StringAssetBundle(legacyJson),
      );
      final loaded = await matcher.loadRecipesFromAsset();
      expect(loaded.length, 1);

      final recipe = loaded.first;
      expect(recipe.category, '');
      expect(recipe.loves, 0);
      expect(recipe.hasDetailedIngredients, isFalse);
      expect(recipe.matchedLabels, ['mie_instan', 'telur', 'cabai']);
      expect(recipe.displayIngredients, ['Mie Instan', 'Telur', 'Cabai']);

      final res = matcher.queryRecipes(
        detectedIngredients: const ['mie_instan', 'telur'],
        onlyWithMatches: true,
      );
      expect(res.matches.length, 1);
      expect(res.matches.first.matchSummaryBadge, 'Cocok 2/3 bahan');
    });

    test('applies searchQuery, category, readyToCookOnly, and top-30 limit', () async {
      final matcher = RecipeMatcher(
        assetBundle: _StringAssetBundle(realRecipesJson),
      );
      await matcher.loadRecipesFromAsset();

      final limited = matcher.queryRecipes(
        detectedIngredients: const ['bawang_putih'],
        onlyWithMatches: true,
        limit: 30,
      );
      expect(limited.matches.length, 30);
      expect(limited.totalMatchedCount, greaterThan(30));

      final byCategory = matcher.queryRecipes(
        detectedIngredients: const <String>[],
        category: 'ayam',
        limit: 20,
      );
      expect(byCategory.matches, isNotEmpty);
      expect(
        byCategory.matches.every((m) => m.recipe.category == 'ayam'),
        isTrue,
      );

      final bySearch = matcher.queryRecipes(
        detectedIngredients: const <String>[],
        searchQuery: 'kebuli',
        limit: 20,
      );
      expect(bySearch.matches, isNotEmpty);
      expect(
        bySearch.matches.every(
          (m) => m.recipe.name.toLowerCase().contains('kebuli'),
        ),
        isTrue,
      );

      final readyOnly = matcher.queryRecipes(
        detectedIngredients: const ['telur'],
        onlyWithMatches: true,
        readyToCookOnly: true,
      );
      expect(readyOnly.matches, isNotEmpty);
      expect(readyOnly.matches.every((m) => m.isReadyToCook), isTrue);
    });
  });

  group('RecipeDetailScreen UI', () {
    testWidgets('displays scan summary chips, measured raw_ingredients, and numbered steps', (
      WidgetTester tester,
    ) async {
      const recipe = RecipeTemplate(
        id: 'mie_goreng_test',
        name: 'Mie Goreng Telur Spesial',
        category: 'telur',
        matchedLabels: ['mie_instan', 'telur', 'bawang_putih'],
        rawIngredients: [
          '1 bungkus mie instan goreng',
          '2 butir telur ayam',
          'Bumbu Halus:',
          '3 siung bawang putih, cincang',
        ],
        steps: [
          'Rebus mie instan hingga matang lalu tiriskan.',
          'Tumis bawang putih, masukkan telur, aduk bersama mie.',
        ],
        loves: 142,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: RecipeDetailScreen(
            recipe: recipe,
            detectedIngredients: const {'mie_instan', 'telur'},
            initialBookmarked: false,
            onBookmarkToggle: () {},
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Cocok 2/3 bahan (67%)'), findsOneWidget);
      expect(find.text('142 Suka'), findsOneWidget);
      expect(find.text('Bahan Tersedia (2)'), findsOneWidget);
      expect(find.text('✓ Mie Instan'), findsOneWidget);
      expect(find.text('✓ Telur'), findsOneWidget);
      expect(find.text('Bahan Tambahan Lain (1)'), findsOneWidget);
      expect(find.text('+ Bawang Putih'), findsOneWidget);

      expect(find.text('Bahan Lengkap & Takaran'), findsOneWidget);
      expect(find.text('2/3 siap'), findsOneWidget);
      expect(find.text('Bumbu Halus:'), findsOneWidget);
      expect(find.text('1 bungkus mie instan goreng'), findsOneWidget);
      expect(find.text('2 butir telur ayam'), findsOneWidget);
      expect(find.text('3 siung bawang putih, cincang'), findsOneWidget);

      expect(find.text('Langkah Memasak (2 Tahap)'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      expect(
        find.text('Rebus mie instan hingga matang lalu tiriskan.'),
        findsOneWidget,
      );
    });

    testWidgets('falls back cleanly when raw_ingredients is empty (legacy schema)', (
      WidgetTester tester,
    ) async {
      const legacyRecipe = RecipeTemplate(
        id: 'omelet_legacy',
        name: 'Omelet Sosis Sederhana',
        matchedLabels: ['telur', 'sosis'],
        steps: ['Kocok telur dan sosis lalu goreng.'],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: RecipeDetailScreen(
            recipe: legacyRecipe,
            detectedIngredients: const {'telur'},
            initialBookmarked: true,
            onBookmarkToggle: () {},
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Daftar Bahan'), findsOneWidget);
      expect(find.text('1/2 siap'), findsOneWidget);
      expect(find.text('Telur'), findsOneWidget);
      expect(find.text('Sosis'), findsOneWidget);
      expect(find.text('Tersedia'), findsOneWidget);
      expect(find.text('Belum Terdeteksi'), findsOneWidget);
    });
  });
}
