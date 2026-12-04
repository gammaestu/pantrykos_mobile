import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_theme.dart';
import '../../services/recipe_matcher.dart';
import '../providers/pantry_provider.dart';
import '../providers/repository_providers.dart';
import 'recipe_detail_screen.dart';

/// Saved recipes screen ("Tersimpan") pushed from the live camera scanner.
class BookmarkScreen extends ConsumerWidget {
  const BookmarkScreen({super.key});

  void _openDetail(
    BuildContext context,
    WidgetRef ref,
    RecipeTemplate recipe,
    PantryState pantryState,
  ) {
    final notifier = ref.read(pantryProvider.notifier);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RecipeDetailScreen(
          recipe: recipe,
          detectedIngredients: pantryState.detectedLabels,
          initialBookmarked: pantryState.bookmarkedIds.contains(recipe.id),
          onBookmarkToggle: () => notifier.toggleBookmark(recipe.id),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pantryState = ref.watch(pantryProvider);
    final matcher = ref.read(recipeMatcherProvider);
    final notifier = ref.read(pantryProvider.notifier);

    final savedRecipes = pantryState.recipes
        .where((r) => pantryState.bookmarkedIds.contains(r.id))
        .toList(growable: false);

    final matchedSaved = matcher.matchRecipes(
      recipes: savedRecipes,
      detectedIngredients: pantryState.detectedLabels,
    );

    return Scaffold(
      backgroundColor: AppTheme.scaffoldMintWhite,
      appBar: AppBar(
        backgroundColor: AppTheme.scaffoldMintWhite,
        surfaceTintColor: Colors.transparent,
        title: const Text(
          'Resep Tersimpan',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: AppTheme.textForestCharcoal,
          ),
        ),
      ),
      body: matchedSaved.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: AppTheme.sageMint,
                        shape: BoxShape.circle,
                        border: Border.all(color: AppTheme.borderMint),
                      ),
                      child: const Icon(
                        Icons.bookmark_border_rounded,
                        size: 32,
                        color: AppTheme.forestEmerald,
                      ),
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      'Belum Ada Resep Tersimpan',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        color: AppTheme.textForestCharcoal,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Ketuk ikon bookmark pada rekomendasi resep untuk menyimpannya di sini.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        color: AppTheme.textSageGrey,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 18),
                    ElevatedButton.icon(
                      onPressed: () => Navigator.of(context).pop(),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppTheme.forestEmerald,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                      label: const Text('Kembali ke Kamera'),
                    ),
                  ],
                ),
              ),
            )
          : ListView.separated(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
              itemCount: matchedSaved.length,
              separatorBuilder: (_, _) => const SizedBox(height: 12),
              itemBuilder: (context, index) {
                final match = matchedSaved[index];
                final recipe = match.recipe;
                final pct = match.matchPercentage;

                return Dismissible(
                  key: ValueKey('bm_${recipe.id}'),
                  direction: DismissDirection.endToStart,
                  background: Container(
                    alignment: Alignment.centerRight,
                    padding: const EdgeInsets.only(right: 20),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEE2E2),
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: const Icon(
                      Icons.delete_outline_rounded,
                      color: Color(0xFFB91C1C),
                    ),
                  ),
                  onDismissed: (_) {
                    HapticFeedback.lightImpact();
                    notifier.toggleBookmark(recipe.id);
                  },
                  child: InkWell(
                    onTap: () => _openDetail(context, ref, recipe, pantryState),
                    borderRadius: BorderRadius.circular(18),
                    child: Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: AppTheme.pureWhite,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: AppTheme.borderMint),
                        boxShadow: AppTheme.softShadow(context),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 46,
                            height: 46,
                            decoration: BoxDecoration(
                              color: AppTheme.sageMint,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            alignment: Alignment.center,
                            child: Text(
                              '$pct%',
                              style: const TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w800,
                                color: AppTheme.forestEmerald,
                              ),
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  recipe.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w800,
                                    color: AppTheme.textForestCharcoal,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  [
                                    'Cocok ${match.matchedCount}/${match.totalLabelCount}',
                                    if (recipe.category.isNotEmpty)
                                      RecipeMatcher.formatDisplayName(
                                        recipe.category,
                                      ),
                                    if (recipe.loves > 0) '${recipe.loves} suka',
                                    '${recipe.displayIngredients.length} bahan • ${recipe.steps.length} langkah',
                                  ].join(' • '),
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: AppTheme.textSageGrey,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            onPressed: () {
                              HapticFeedback.lightImpact();
                              notifier.toggleBookmark(recipe.id);
                            },
                            icon: const Icon(
                              Icons.bookmark_rounded,
                              color: AppTheme.forestEmerald,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
    );
  }
}
