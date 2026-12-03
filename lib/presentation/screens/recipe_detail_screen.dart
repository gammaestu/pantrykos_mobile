import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/app_theme.dart';
import '../../services/recipe_matcher.dart';
import '../widgets/cooking_mode_sheet.dart';

/// Recipe detail screen driven by [RecipeTemplate] and live detected ingredients.
class RecipeDetailScreen extends StatefulWidget {
  const RecipeDetailScreen({
    super.key,
    required this.recipe,
    required this.detectedIngredients,
    required this.initialBookmarked,
    required this.onBookmarkToggle,
  });

  final RecipeTemplate recipe;
  final Set<String> detectedIngredients;
  final bool initialBookmarked;
  final VoidCallback onBookmarkToggle;

  @override
  State<RecipeDetailScreen> createState() => _RecipeDetailScreenState();
}

class _RecipeDetailScreenState extends State<RecipeDetailScreen> {
  late final Set<String> _checkedPreparationIds;
  late bool _isBookmarked;

  @override
  void initState() {
    super.initState();
    _checkedPreparationIds = Set<String>.from(
      widget.recipe.ingredients.where(widget.detectedIngredients.contains),
    );
    _isBookmarked = widget.initialBookmarked;
  }

  void _togglePrepChecklist(String ingredient) {
    HapticFeedback.lightImpact();
    setState(() {
      if (!_checkedPreparationIds.remove(ingredient)) {
        _checkedPreparationIds.add(ingredient);
      }
    });
  }

  void _openCookingMode() {
    HapticFeedback.mediumImpact();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => CookingModeSheet.fromTemplate(widget.recipe),
    );
  }

  @override
  Widget build(BuildContext context) {
    final recipe = widget.recipe;
    final matchedCount = recipe.ingredients
        .where(widget.detectedIngredients.contains)
        .length;
    final totalCount = recipe.ingredients.length;
    final matchPercentage = totalCount == 0
        ? 0
        : ((matchedCount / totalCount) * 100).round().clamp(0, 100);
    final isReady = totalCount > 0 && matchedCount == totalCount;

    return Scaffold(
      backgroundColor: AppTheme.scaffoldMintWhite,
      body: Stack(
        children: [
          CustomScrollView(
            physics: const BouncingScrollPhysics(),
            slivers: [
              SliverAppBar(
                expandedHeight: 170,
                pinned: true,
                backgroundColor: AppTheme.forestEmerald,
                surfaceTintColor: Colors.transparent,
                leadingWidth: 62,
                leading: Padding(
                  padding: const EdgeInsets.only(left: 14, top: 6, bottom: 6),
                  child: _GlassCircleButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    onTap: () => Navigator.of(context).pop(),
                  ),
                ),
                actions: [
                  Padding(
                    padding: const EdgeInsets.only(
                      right: 14,
                      top: 6,
                      bottom: 6,
                    ),
                    child: _GlassCircleButton(
                      icon: _isBookmarked
                          ? Icons.bookmark_rounded
                          : Icons.bookmark_border_rounded,
                      iconColor: _isBookmarked
                          ? AppTheme.forestEmerald
                          : AppTheme.textForestCharcoal,
                      onTap: () {
                        HapticFeedback.mediumImpact();
                        setState(() => _isBookmarked = !_isBookmarked);
                        widget.onBookmarkToggle();
                      },
                    ),
                  ),
                ],
                flexibleSpace: FlexibleSpaceBar(
                  background: Container(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          AppTheme.forestEmerald,
                          AppTheme.botanicalGreen,
                        ],
                      ),
                    ),
                    child: SafeArea(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 56, 20, 20),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: isReady
                                    ? AppTheme.sageMint
                                    : Colors.white.withValues(alpha: 0.92),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                isReady
                                    ? 'Siap Masak ($matchPercentage%)'
                                    : '$matchPercentage% Bahan Cocok ($matchedCount/$totalCount)',
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w800,
                                  color: AppTheme.forestEmerald,
                                ),
                              ),
                            ),
                            const SizedBox(height: 10),
                            Text(
                              recipe.name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 22,
                                fontWeight: FontWeight.w800,
                                color: Colors.white,
                                letterSpacing: -0.4,
                                height: 1.2,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 120),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Summary chips
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          _InfoPill(
                            icon: Icons.eco_rounded,
                            label: '$totalCount Bahan Utama',
                          ),
                          _InfoPill(
                            icon: Icons.format_list_numbered_rounded,
                            label: '${recipe.steps.length} Langkah Masak',
                          ),
                        ],
                      ),
                      const SizedBox(height: 22),

                      // Ingredient checklist header
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'Daftar Bahan',
                              style: TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w800,
                                color: AppTheme.textForestCharcoal,
                              ),
                            ),
                          ),
                          Text(
                            '${_checkedPreparationIds.length}/$totalCount siap',
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: AppTheme.forestEmerald,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),

                      // Ingredient checklist container
                      Container(
                        decoration: BoxDecoration(
                          color: AppTheme.pureWhite,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: AppTheme.borderNeutral),
                          boxShadow: AppTheme.softShadow(context),
                        ),
                        child: Column(
                          children: List<Widget>.generate(totalCount, (index) {
                            final ingredient = recipe.ingredients[index];
                            final isDetected = widget.detectedIngredients
                                .contains(ingredient);
                            final isChecked = _checkedPreparationIds.contains(
                              ingredient,
                            );

                            return Column(
                              children: [
                                if (index > 0)
                                  const Divider(
                                    height: 1,
                                    color: AppTheme.borderNeutral,
                                  ),
                                InkWell(
                                  onTap: () =>
                                      _togglePrepChecklist(ingredient),
                                  borderRadius: BorderRadius.vertical(
                                    top: index == 0
                                        ? const Radius.circular(18)
                                        : Radius.zero,
                                    bottom: index == totalCount - 1
                                        ? const Radius.circular(18)
                                        : Radius.zero,
                                  ),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 12,
                                    ),
                                    decoration: BoxDecoration(
                                      color: isChecked
                                          ? AppTheme.sageMint
                                              .withValues(alpha: 0.45)
                                          : Colors.transparent,
                                      borderRadius: BorderRadius.vertical(
                                        top: index == 0
                                            ? const Radius.circular(18)
                                            : Radius.zero,
                                        bottom: index == totalCount - 1
                                            ? const Radius.circular(18)
                                            : Radius.zero,
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        AnimatedContainer(
                                          duration: const Duration(
                                            milliseconds: 180,
                                          ),
                                          width: 22,
                                          height: 22,
                                          decoration: BoxDecoration(
                                            color: isChecked
                                                ? AppTheme.forestEmerald
                                                : AppTheme.pureWhite,
                                            borderRadius:
                                                BorderRadius.circular(7),
                                            border: Border.all(
                                              color: isChecked
                                                  ? AppTheme.forestEmerald
                                                  : AppTheme.borderSlateLight,
                                              width: 1.5,
                                            ),
                                          ),
                                          child: isChecked
                                              ? const Icon(
                                                  Icons.check_rounded,
                                                  size: 15,
                                                  color: Colors.white,
                                                )
                                              : null,
                                        ),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: Text(
                                            RecipeMatcher.formatDisplayName(
                                              ingredient,
                                            ),
                                            style: TextStyle(
                                              fontSize: 14,
                                              fontWeight: FontWeight.w700,
                                              color: isChecked
                                                  ? AppTheme.textSageGrey
                                                  : AppTheme.textForestCharcoal,
                                              decoration: isChecked
                                                  ? TextDecoration.lineThrough
                                                  : TextDecoration.none,
                                            ),
                                          ),
                                        ),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 4,
                                          ),
                                          decoration: BoxDecoration(
                                            color: isDetected
                                                ? AppTheme.sageMint
                                                : const Color(0xFFFEF3C7),
                                            borderRadius:
                                                BorderRadius.circular(8),
                                            border: Border.all(
                                              color: isDetected
                                                  ? AppTheme.mintLeaf
                                                  : const Color(0xFFFCD34D),
                                            ),
                                          ),
                                          child: Text(
                                            isDetected
                                                ? 'Terdeteksi'
                                                : 'Belum Terdeteksi',
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w700,
                                              color: isDetected
                                                  ? AppTheme.forestEmerald
                                                  : const Color(0xFFB45309),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            );
                          }),
                        ),
                      ),
                      const SizedBox(height: 24),

                      Text(
                        'Langkah Memasak (${recipe.steps.length} Tahap)',
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                          color: AppTheme.textForestCharcoal,
                        ),
                      ),
                      const SizedBox(height: 12),

                      ...List<Widget>.generate(recipe.steps.length, (index) {
                        return Container(
                          margin: const EdgeInsets.only(bottom: 12),
                          padding: const EdgeInsets.all(15),
                          decoration: BoxDecoration(
                            color: AppTheme.pureWhite,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: AppTheme.borderNeutral),
                            boxShadow: AppTheme.softShadow(context),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                width: 30,
                                height: 30,
                                decoration: BoxDecoration(
                                  color: AppTheme.sageMint,
                                  borderRadius: BorderRadius.circular(9),
                                  border: Border.all(color: AppTheme.mintLeaf),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  '${index + 1}',
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w800,
                                    color: AppTheme.forestEmerald,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  recipe.steps[index],
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    color: AppTheme.textForestCharcoal,
                                    height: 1.5,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      }),
                    ],
                  ),
                ),
              ),
            ],
          ),

          // Sticky "Mulai Mode Masak" bar
          Align(
            alignment: Alignment.bottomCenter,
            child: ClipRect(
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 18),
                  decoration: BoxDecoration(
                    color: AppTheme.pureWhite.withValues(alpha: 0.92),
                    border: const Border(
                      top: BorderSide(color: AppTheme.borderMint, width: 1.2),
                    ),
                  ),
                  child: SafeArea(
                    top: false,
                    child: SizedBox(
                      width: double.infinity,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: AppTheme.primaryGradient,
                          borderRadius: BorderRadius.circular(16),
                          boxShadow: AppTheme.glowShadow(
                            AppTheme.forestEmerald,
                            alpha: 0.25,
                          ),
                        ),
                        child: ElevatedButton.icon(
                          onPressed: _openCookingMode,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.transparent,
                            shadowColor: Colors.transparent,
                            padding: const EdgeInsets.symmetric(vertical: 15),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                          icon: const Icon(
                            Icons.play_circle_fill_rounded,
                            size: 21,
                            color: Colors.white,
                          ),
                          label: const Text(
                            'Mulai Mode Masak',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoPill extends StatelessWidget {
  const _InfoPill({
    required this.icon,
    required this.label,
  });

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      decoration: BoxDecoration(
        color: AppTheme.pureWhite,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppTheme.borderMint),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: AppTheme.forestEmerald),
          const SizedBox(width: 6),
          Text(
            label,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: AppTheme.textForestCharcoal,
            ),
          ),
        ],
      ),
    );
  }
}

class _GlassCircleButton extends StatelessWidget {
  const _GlassCircleButton({
    required this.icon,
    this.iconColor = AppTheme.textForestCharcoal,
    required this.onTap,
  });

  final IconData icon;
  final Color iconColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: ClipOval(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
          child: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.90),
              shape: BoxShape.circle,
              border: Border.all(color: AppTheme.borderMint, width: 1.2),
            ),
            alignment: Alignment.center,
            child: Icon(icon, size: 18, color: iconColor),
          ),
        ),
      ),
    );
  }
}
