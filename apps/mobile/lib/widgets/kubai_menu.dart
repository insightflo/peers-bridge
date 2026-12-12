import 'package:flutter/material.dart';
import '../theme/app_theme.dart';
import 'app_sheet.dart';
import 'kubai_icon.dart';

/// Unified sleek floating card container matching the web `.ktm-pop-card`
/// aesthetic ([AppRadius.card] `18dp` smooth corners, crisp hairline border,
/// soft surface elevation, and optional [AppSheetSafeArea] bottom protection).
///
/// Single-layer surface: one clip + one border, so the card never draws a
/// second, sharper border inside its rounded silhouette.
class KubaiMenuCard extends StatelessWidget {
  const KubaiMenuCard({
    super.key,
    required this.children,
    this.title,
    this.titleIcon,
    this.subtitle,
    this.trailing,
    this.padding = const EdgeInsets.symmetric(vertical: 6),
    this.margin = EdgeInsets.zero,
    this.borderRadius = AppRadius.card,
    this.showDividers = true,
    this.useSheetSafeArea = false,
    this.backgroundColor,
  });

  final List<Widget> children;
  final String? title;
  final KubaiIconName? titleIcon;
  final String? subtitle;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;
  final double borderRadius;
  final bool showDividers;
  final bool useSheetSafeArea;
  final Color? backgroundColor;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final surface =
        backgroundColor ?? (isDark ? AppColors.darkCard : AppColors.lightCard);
    final borderColor = isDark
        ? AppColors.darkBorder.withValues(alpha: 0.9)
        : AppColors.lightBorder;
    final dividerColor = isDark
        ? AppColors.darkBorderSubtle
        : AppColors.lightBorder.withValues(alpha: 0.75);
    final muted = isDark ? AppColors.darkMuted : AppColors.lightMuted;

    final bodyChildren = <Widget>[];
    if (title != null || titleIcon != null || trailing != null) {
      bodyChildren.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 12, 8),
          child: Row(
            children: [
              if (titleIcon != null) ...[
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: isDark ? 0.14 : 0.10),
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(
                      color: accent.withValues(alpha: isDark ? 0.28 : 0.22),
                      width: 0.8,
                    ),
                  ),
                  child: Center(
                    child: KubaiDuoIcon(
                      titleIcon!,
                      size: 17,
                      color: accent,
                      active: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (title != null)
                      Semantics(
                        header: true,
                        child: Text(
                          title!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 1),
                      Text(
                        subtitle!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: muted),
                      ),
                    ],
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 8),
                trailing!,
              ],
            ],
          ),
        ),
      );
      if (children.isNotEmpty) {
        bodyChildren.add(Divider(height: 1, thickness: 0.7, color: dividerColor));
      }
    }

    for (var i = 0; i < children.length; i++) {
      bodyChildren.add(children[i]);
      if (showDividers && i < children.length - 1) {
        bodyChildren.add(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Divider(height: 1, thickness: 0.6, color: dividerColor),
          ),
        );
      }
    }

    Widget card = Container(
      margin: margin,
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(borderRadius),
        border: Border.all(color: borderColor, width: 0.9),
        boxShadow: [
          BoxShadow(
            color: isDark
                ? Colors.black.withValues(alpha: 0.26)
                : const Color(0xFF0F172A).withValues(alpha: 0.05),
            blurRadius: isDark ? 14 : 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Material(
        type: MaterialType.transparency,
        child: Padding(
          padding: padding,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: bodyChildren,
          ),
        ),
      ),
    );

    if (useSheetSafeArea) {
      card = AppSheetSafeArea(child: card);
    }
    return card;
  }
}

/// Interactive `>= 48dp` row designed for [KubaiMenuCard] and modal sheets.
///
/// Guarantees accessible touch height (`minHeight: 48`), ellipsis-safe text at
/// `360x640 @ 1.3x` text scale, WCAG AA contrast in light & dark themes, and
/// crisp [KubaiDuoIcon] leading glyphs.
class KubaiMenuRow extends StatelessWidget {
  const KubaiMenuRow({
    super.key,
    required this.label,
    this.subtitle,
    this.icon,
    this.leading,
    this.trailing,
    this.onTap,
    this.selected = false,
    this.destructive = false,
    this.accentColor,
    this.semanticLabel,
    this.compatIcon,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
  });

  final String label;
  final String? subtitle;
  final KubaiIconName? icon;
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool selected;
  final bool destructive;
  final Color? accentColor;
  final String? semanticLabel;
  final IconData? compatIcon;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final defaultAccent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final destructiveColor = isDark ? AppColors.rose : AppColors.roseLightText;
    final fgColor = destructive
        ? destructiveColor
        : (selected
              ? (accentColor ?? defaultAccent)
              : (isDark ? AppColors.darkText : AppColors.lightText));
    final iconColor = destructive
        ? destructiveColor
        : (accentColor ??
              (selected
                  ? defaultAccent
                  : (isDark ? AppColors.darkSoft : AppColors.slateLightText)));
    final muted = isDark ? AppColors.darkMuted : AppColors.lightMuted;

    final row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: Padding(
        padding: padding,
        child: Row(
          children: [
            if (leading != null) ...[
              leading!,
              const SizedBox(width: 12),
            ] else if (icon != null) ...[
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: iconColor.withValues(alpha: selected ? 0.18 : 0.11),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
                child: Center(
                  child: KubaiDuoIcon(
                    icon!,
                    size: 18,
                    color: iconColor,
                    active: selected,
                    compatIcon: compatIcon,
                  ),
                ),
              ),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                      color: fgColor,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 10),
              trailing!,
            ] else if (selected) ...[
              const SizedBox(width: 10),
              KubaiDuoIcon(
                KubaiIconName.check,
                size: 18,
                color: accentColor ?? defaultAccent,
                active: true,
              ),
            ],
          ],
        ),
      ),
    );

    final interactive = InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: Ink(
        decoration: BoxDecoration(
          color: selected
              ? (accentColor ?? defaultAccent).withValues(
                  alpha: isDark ? 0.10 : 0.08,
                )
              : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        child: row,
      ),
    );

    if (semanticLabel != null && semanticLabel!.isNotEmpty) {
      return Semantics(
        button: onTap != null,
        selected: selected,
        label: semanticLabel,
        child: interactive,
      );
    }
    return interactive;
  }
}

/// Compact sleek row intended for [PopupMenuItem] children so overflow menus
/// across mobile screens share Kubai duotone icon alignment and ellipsis safety.
class KubaiPopupMenuRow extends StatelessWidget {
  const KubaiPopupMenuRow({
    super.key,
    required this.icon,
    required this.label,
    this.color,
    this.active = false,
    this.destructive = false,
    this.trailing,
    this.compatIcon,
  });

  final KubaiIconName icon;
  final String label;
  final Color? color;
  final bool active;
  final bool destructive;
  final Widget? trailing;
  final IconData? compatIcon;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final destructiveColor = isDark ? AppColors.rose : AppColors.roseLightText;
    final defaultAccent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final iconColor = destructive
        ? destructiveColor
        : (color ??
              (active
                  ? defaultAccent
                  : (isDark ? AppColors.darkSoft : AppColors.slateLightText)));
    final textColor = destructive
        ? destructiveColor
        : (active ? defaultAccent : null);

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 36),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          KubaiDuoIcon(
            icon,
            size: 18,
            color: iconColor,
            active: active,
            compatIcon: compatIcon,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                color: textColor,
              ),
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: 8),
            trailing!,
          ],
        ],
      ),
    );
  }
}

/// Data model for a single tab inside [KubaiTabStrip].
class KubaiTabItem<T> {
  const KubaiTabItem({
    required this.value,
    required this.label,
    this.icon,
    this.badgeCount,
    this.itemKey,
    this.semanticLabel,
    this.accentColor,
  });

  final T value;
  final String label;
  final KubaiIconName? icon;
  final int? badgeCount;
  final Key? itemKey;
  final String? semanticLabel;
  final Color? accentColor;
}

/// Sleek connected pill/folder-tab selector matching the web Kubai tab strip.
///
/// Supports light & dark surface tokens, `48dp` minimum touch height,
/// horizontal scrolling to prevent `360x640 @ 1.3x` overflow, and
/// [MediaQuery.disableAnimationsOf].
class KubaiTabStrip<T> extends StatelessWidget {
  const KubaiTabStrip({
    super.key,
    required this.items,
    required this.selectedValue,
    required this.onChanged,
    this.scrollable = true,
    this.expandTabs = false,
    this.padding = const EdgeInsets.symmetric(horizontal: 12),
    this.minHeight = 48,
  });

  final List<KubaiTabItem<T>> items;
  final T selectedValue;
  final ValueChanged<T> onChanged;
  final bool scrollable;
  final bool expandTabs;
  final EdgeInsetsGeometry padding;
  final double minHeight;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final trackBg = isDark ? AppColors.darkPanel : AppColors.lightBg;
    final trackBorder = isDark
        ? AppColors.darkBorderSubtle
        : AppColors.lightBorder;
    final activeBg = isDark ? AppColors.darkCard : AppColors.lightCard;
    final activeBorder = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    final defaultAccent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final inactiveFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;

    Widget buildTab(KubaiTabItem<T> item) {
      final isSelected = item.value == selectedValue;
      final accent = item.accentColor ?? defaultAccent;
      final fg = isSelected ? accent : inactiveFg;

      final innerHeight = (minHeight - 8).clamp(30.0, 96.0);
      final pill = AnimatedContainer(
        duration: disableAnimations
            ? Duration.zero
            : const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        constraints: BoxConstraints(minHeight: innerHeight, minWidth: 48),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? activeBg : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(
            color: isSelected ? activeBorder : Colors.transparent,
            width: 0.9,
          ),
          boxShadow: isSelected
              ? [
                  BoxShadow(
                    color: isDark
                        ? Colors.black.withValues(alpha: 0.24)
                        : const Color(0xFF0F172A).withValues(alpha: 0.06),
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  ),
                ]
              : const [],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (item.icon != null) ...[
              KubaiDuoIcon(
                item.icon!,
                size: 16,
                color: fg,
                active: isSelected,
              ),
              const SizedBox(width: 6),
            ],
            Flexible(
              child: Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: isSelected ? FontWeight.w700 : FontWeight.w600,
                  color: fg,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            if (item.badgeCount != null) ...[
              const SizedBox(width: 5),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1),
                decoration: BoxDecoration(
                  color: isSelected
                      ? accent.withValues(alpha: isDark ? 0.20 : 0.14)
                      : (isDark
                            ? Colors.white.withValues(alpha: 0.07)
                            : const Color(0xFFE2E8F0)),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
                child: Text(
                  '${item.badgeCount}',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: fg,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ],
        ),
      );

      final tappable = Semantics(
        button: true,
        selected: isSelected,
        label: item.semanticLabel ?? item.label,
        child: Material(
          key: item.itemKey,
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: () => onChanged(item.value),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: innerHeight, minWidth: 48),
              child: Center(child: pill),
            ),
          ),
        ),
      );

      return (!scrollable && expandTabs) ? Expanded(child: tappable) : tappable;
    }

    // Concentric: outer = inner (AppRadius.sm) + padding (3) + border (1).
    final trackRadius = AppRadius.concentric(AppRadius.sm, padding: 3);
    final track = Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: trackBg,
        borderRadius: BorderRadius.circular(trackRadius),
        border: Border.all(color: trackBorder, width: 0.8),
      ),
      child: Row(
        mainAxisSize: (!scrollable && expandTabs)
            ? MainAxisSize.max
            : MainAxisSize.min,
        children: [
          for (var i = 0; i < items.length; i++) ...[
            buildTab(items[i]),
            if (i < items.length - 1) const SizedBox(width: 3),
          ],
        ],
      ),
    );

    if (scrollable) {
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: padding,
        child: track,
      );
    }
    return Padding(padding: padding, child: track);
  }
}

/// Shared sleek bottom-sheet header with leading [KubaiDuoIcon] badge,
/// semantic header title, optional subtitle/actions, and a 48x48 close button.
class KubaiSheetHeader extends StatelessWidget {
  const KubaiSheetHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.accentColor,
    this.trailing,
    this.onClose,
    this.closeButtonKey,
    this.closeTooltip = 'Close',
    this.showDragPill = true,
  });

  final String title;
  final String? subtitle;
  final KubaiIconName? icon;
  final Color? accentColor;
  final Widget? trailing;
  final VoidCallback? onClose;
  final Key? closeButtonKey;
  final String closeTooltip;
  final bool showDragPill;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent =
        accentColor ?? (isDark ? AppColors.teal : AppColors.chatUnreadLight);
    final muted = isDark ? AppColors.darkMuted : AppColors.lightMuted;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showDragPill)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.16)
                      : const Color(0xFFCBD5E1),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
              ),
            ),
          ),
        Row(
          children: [
            if (icon != null) ...[
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: isDark ? 0.16 : 0.10),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: accent.withValues(alpha: isDark ? 0.30 : 0.22),
                    width: 0.8,
                  ),
                ),
                child: Center(
                  child: KubaiDuoIcon(
                    icon!,
                    size: 18,
                    color: accent,
                    active: true,
                  ),
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Semantics(
                    header: true,
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 1),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 6),
              trailing!,
            ],
            if (onClose != null)
              IconButton(
                key: closeButtonKey,
                tooltip: closeTooltip,
                style: IconButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  visualDensity: VisualDensity.standard,
                  tapTargetSize: MaterialTapTargetSize.padded,
                ),
                icon: const Icon(Icons.close_rounded),
                onPressed: onClose,
              ),
          ],
        ),
      ],
    );
  }
}
