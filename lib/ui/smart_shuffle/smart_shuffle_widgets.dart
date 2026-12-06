/// Reusable Smart Shuffle transport, mode selector, badge, and queue actions.
library;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons;
import 'package:material_ui/material_ui.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/theme/app_tokens.dart';
import 'package:mornye/theme/mornye_theme.dart';
import 'package:mornye/widgets/app_bottom_sheet.dart';
import 'package:mornye/widgets/app_choice_chip.dart';
import 'package:mornye/widgets/app_icon.dart';
import 'package:mornye/widgets/app_icon_button.dart';
import 'package:mornye/widgets/expressive_icon_button.dart';

/// Cycles [SmartShuffleMode] in order: `off -> shuffle -> smartShuffle -> off`.
SmartShuffleMode nextSmartShuffleMode(SmartShuffleMode current) =>
    switch (current) {
      SmartShuffleMode.off => SmartShuffleMode.shuffle,
      SmartShuffleMode.shuffle => SmartShuffleMode.smartShuffle,
      SmartShuffleMode.smartShuffle => SmartShuffleMode.off,
    };

/// Human-readable short label for [mode].
String smartShuffleModeLabel(SmartShuffleMode mode) => switch (mode) {
  SmartShuffleMode.off => 'Off',
  SmartShuffleMode.shuffle => 'Shuffle',
  SmartShuffleMode.smartShuffle => 'Smart Shuffle',
};

/// Accessible tooltip for a 3-state shuffle button in [mode].
String smartShuffleModeTooltip(SmartShuffleMode mode) => switch (mode) {
  SmartShuffleMode.off => 'Shuffle off - tap for Shuffle',
  SmartShuffleMode.shuffle => 'Shuffle on - tap for Smart Shuffle',
  SmartShuffleMode.smartShuffle => 'Smart Shuffle on - tap to turn off',
};

/// Opens Mornye's adaptive bottom sheet (dialog on desktop) to pick a
/// [SmartShuffleMode] directly.
Future<void> showSmartShuffleModeSheet({
  required BuildContext context,
  required SmartShuffleMode selected,
  required ValueChanged<SmartShuffleMode> onSelected,
}) {
  return showAppChoiceSheet<SmartShuffleMode>(
    context: context,
    title: 'Shuffle Mode',
    subtitle: 'Choose playback order or adaptive Smart Shuffle curation.',
    selected: selected,
    choices: const <AppChoice<SmartShuffleMode>>[
      AppChoice(
        SmartShuffleMode.off,
        Icons.arrow_forward,
        'Off',
        subtitle: 'Play tracks in queue order',
      ),
      AppChoice(
        SmartShuffleMode.shuffle,
        Icons.shuffle,
        'Shuffle',
        subtitle: 'Randomize tracks already in your queue',
      ),
      AppChoice(
        SmartShuffleMode.smartShuffle,
        Icons.auto_awesome,
        'Smart Shuffle',
        subtitle: 'Blend personalized picks and discovery into your queue',
      ),
    ],
    onSelected: onSelected,
  );
}

/// 3-state Shuffle button (`off -> shuffle -> smartShuffle`) matching Mornye's
/// transport and queue button styles.
///
/// Tapping cycles to the next mode. Long-pressing optionally opens
/// [showSmartShuffleModeSheet] unless a custom [onLongPress] is supplied.
class SmartShuffleModeButton extends StatelessWidget {
  const SmartShuffleModeButton({
    super.key,
    required this.mode,
    required this.onChanged,
    this.onLongPress,
    this.openSheetOnLongPress = true,
    this.colorScheme,
    this.secondary = false,
    this.size = 48,
    this.iconSize = 24,
    this.mornyeIconSize = 20,
    this.dimWhenOff = false,
    this.enabled = true,
  });

  final SmartShuffleMode mode;
  final ValueChanged<SmartShuffleMode> onChanged;
  final VoidCallback? onLongPress;
  final bool openSheetOnLongPress;
  final ColorScheme? colorScheme;
  final bool secondary;
  final double size;
  final double iconSize;
  final double mornyeIconSize;
  final bool dimWhenOff;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = colorScheme ?? Theme.of(context).colorScheme;
    final selected = mode != SmartShuffleMode.off;
    final smart = mode == SmartShuffleMode.smartShuffle;
    final tooltip = smartShuffleModeTooltip(mode);
    final VoidCallback? handleTap = enabled
        ? () => onChanged(nextSmartShuffleMode(mode))
        : null;
    final VoidCallback? handleLongPress = !enabled
        ? null
        : onLongPress ??
              (openSheetOnLongPress
                  ? () => showSmartShuffleModeSheet(
                      context: context,
                      selected: mode,
                      onSelected: onChanged,
                    )
                  : null);

    final Widget iconWidget = smart
        ? _SmartShuffleIcon(size: context.isMornye ? mornyeIconSize : iconSize)
        : const AppIcon(Icons.shuffle);

    final Widget button;
    if (context.isMornye) {
      final foreground = smart
          ? scheme.primary
          : dimWhenOff && !selected
          ? scheme.onSurface.withValues(alpha: 0.55)
          : scheme.onSurface;
      button = Semantics(
        toggled: selected,
        label: smartShuffleModeLabel(mode),
        child: AppIconButton(
          tooltip: tooltip,
          iconSize: mornyeIconSize,
          isSelected: selected,
          color: foreground,
          style: selected
              ? IconButton.styleFrom(
                  backgroundColor: smart
                      ? scheme.primary.withValues(alpha: 0.18)
                      : scheme.onSurface.withValues(alpha: 0.18),
                )
              : null,
          icon: iconWidget,
          onPressed: handleTap,
        ),
      );
    } else {
      final foreground = smart
          ? scheme.primary
          : selected
          ? (secondary
                ? scheme.onSecondaryContainer
                : scheme.onPrimaryContainer)
          : scheme.onSurfaceVariant;
      final background = smart
          ? scheme.primaryContainer
          : selected
          ? (secondary ? scheme.secondaryContainer : scheme.primaryContainer)
          : null;
      button = ExpressiveIconButton(
        size: size,
        iconSize: iconSize,
        selected: selected,
        tooltip: tooltip,
        icon: iconWidget,
        foregroundColor: foreground,
        backgroundColor: background,
        onPressed: handleTap,
      );
    }

    if (handleLongPress == null) return button;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onLongPress: handleLongPress,
      child: button,
    );
  }
}

/// Composite shuffle + sparkle glyph distinguishing Smart Shuffle from standard
/// shuffle.
class _SmartShuffleIcon extends StatelessWidget {
  const _SmartShuffleIcon({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) {
    final sparkleSize = (size * 0.52).clamp(10.0, 14.0);
    return SizedBox.square(
      dimension: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: Center(child: AppIcon(Icons.shuffle, size: size)),
          ),
          PositionedDirectional(
            top: -2,
            end: -3,
            child: AppIcon.adaptive(Icons.auto_awesome, size: sparkleSize),
          ),
        ],
      ),
    );
  }
}

/// Compact pill displaying the active [SmartShuffleMode] for queue headers and
/// player overlays.
class SmartShuffleModePill extends StatelessWidget {
  const SmartShuffleModePill({
    super.key,
    required this.mode,
    required this.onChanged,
    this.openSheetOnTap = true,
    this.enabled = true,
  });

  final SmartShuffleMode mode;
  final ValueChanged<SmartShuffleMode> onChanged;
  final bool openSheetOnTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final active = mode != SmartShuffleMode.off;
    final smart = mode == SmartShuffleMode.smartShuffle;
    final label = smartShuffleModeLabel(mode);
    final background = smart
        ? scheme.primaryContainer
        : active
        ? scheme.secondaryContainer
        : MornyeTheme.controlFill(context, enabled: enabled);
    final foreground = smart
        ? (context.isMornye ? scheme.primary : scheme.onPrimaryContainer)
        : active
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;

    return Tooltip(
      message: smartShuffleModeTooltip(mode),
      child: Semantics(
        button: true,
        enabled: enabled,
        selected: active,
        label: 'Shuffle mode: $label',
        child: Material(
          color: background,
          borderRadius: BorderRadius.circular(tokens.radiusControl),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: !enabled
                ? null
                : openSheetOnTap
                ? () => showSmartShuffleModeSheet(
                    context: context,
                    selected: mode,
                    onSelected: onChanged,
                  )
                : () => onChanged(nextSmartShuffleMode(mode)),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: tokens.minTouchTarget),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: tokens.gapMd,
                  vertical: tokens.gapSm,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AppIcon.adaptive(
                      smart ? Icons.auto_awesome : Icons.shuffle,
                      size: 16,
                      color: foreground,
                    ),
                    SizedBox(width: tokens.gapXs + 2),
                    Text(
                      label,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: foreground,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    SizedBox(width: tokens.gapXs),
                    AppIcon.adaptive(
                      Icons.expand_more,
                      size: 16,
                      color: foreground,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact Smart Shuffle sparkle badge for queue rows and recommendation cards.
class SmartShuffleBadge extends StatelessWidget {
  const SmartShuffleBadge({
    super.key,
    this.label,
    this.tooltip,
    this.reason,
    this.foregroundColor,
    this.backgroundColor,
    this.showLabel = false,
    this.isCached = false,
    this.isBuffering = false,
  });

  /// Optional custom label when [showLabel] is true (defaults to `'Smart'`).
  final String? label;

  /// Explicit tooltip override. Falls back to [reason] or a default label.
  final String? tooltip;

  /// Optional explanation from [SmartShuffleCandidate.reason].
  final String? reason;

  final Color? foregroundColor;
  final Color? backgroundColor;
  final bool showLabel;

  /// Shows a subtle ready checkmark when this suggested track is temp-cached.
  final bool isCached;

  /// Shows a compact loading indicator while pre-fetching/buffering.
  final bool isBuffering;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fg =
        foregroundColor ??
        (context.isMornye ? scheme.primary : scheme.onPrimaryContainer);
    final bg =
        backgroundColor ??
        (context.isMornye
            ? scheme.primary.withValues(alpha: 0.14)
            : scheme.primaryContainer);
    final cacheNote = isBuffering
        ? 'Buffering into temp cache'
        : isCached
        ? 'Cached and ready'
        : null;
    final baseTooltip =
        (tooltip?.trim().isNotEmpty == true ? tooltip : null) ??
        (reason?.trim().isNotEmpty == true ? reason : null) ??
        'Suggested by Smart Shuffle';
    final effectiveTooltip = cacheNote == null
        ? baseTooltip
        : '$baseTooltip ($cacheNote)';
    final text = label ?? 'Smart';

    return Tooltip(
      message: effectiveTooltip,
      child: Container(
        padding: tokens.badgePadding,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: tokens.borderRadiusBadge,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppIcon.adaptive(Icons.auto_awesome, size: 13, color: fg),
            if (isBuffering) ...[
              const SizedBox(width: 3),
              SizedBox.square(
                dimension: 10,
                child: CircularProgressIndicator(
                  strokeWidth: 1.6,
                  color: fg,
                ),
              ),
            ] else if (isCached) ...[
              const SizedBox(width: 2),
              AppIcon.adaptive(Icons.check_circle_outline, size: 11, color: fg),
            ],
            if (showLabel) ...[
              SizedBox(width: tokens.gapXs),
              Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: tokens.badgeFontSize,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Quick-blacklist button for queue items so listeners can dismiss unwanted
/// suggestions in a single tap.
class SmartShuffleNotInterestedButton extends StatelessWidget {
  const SmartShuffleNotInterestedButton({
    super.key,
    required this.onPressed,
    this.tooltip = 'Not interested',
    this.color,
    this.iconSize = 18,
    this.compact = false,
  });

  final VoidCallback? onPressed;
  final String tooltip;
  final Color? color;
  final double iconSize;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final iconColor = color ?? scheme.onSurfaceVariant;
    final glyph = context.isMornye
        ? CupertinoIcons.minus_circle
        : Icons.remove_circle_outline;
    return AppIconButton(
      tooltip: tooltip,
      iconSize: iconSize,
      color: iconColor,
      visualDensity: compact ? VisualDensity.compact : null,
      padding: compact ? EdgeInsets.zero : null,
      constraints: compact
          ? BoxConstraints.tightFor(
              width: context.tokens.minTouchTarget,
              height: context.tokens.minTouchTarget,
            )
          : null,
      icon: AppIcon.adaptive(glyph, size: iconSize, color: iconColor),
      onPressed: onPressed,
    );
  }
}

/// Combined trailing accessory for a queue item showing the Smart Shuffle
/// sparkle badge alongside the quick "Not interested" blacklist button.
class SmartShuffleQueueAccessory extends StatelessWidget {
  const SmartShuffleQueueAccessory({
    super.key,
    this.isSmartSuggested = true,
    this.reason,
    this.onNotInterested,
    this.notInterestedTooltip = 'Not interested',
    this.foregroundColor,
    this.badgeBackgroundColor,
    this.showBadgeLabel = false,
    this.isCached = false,
    this.isBuffering = false,
  });

  final bool isSmartSuggested;
  final String? reason;
  final VoidCallback? onNotInterested;
  final String notInterestedTooltip;
  final Color? foregroundColor;
  final Color? badgeBackgroundColor;
  final bool showBadgeLabel;
  final bool isCached;
  final bool isBuffering;

  @override
  Widget build(BuildContext context) {
    if (!isSmartSuggested && onNotInterested == null) {
      return const SizedBox.shrink();
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (isSmartSuggested)
          SmartShuffleBadge(
            reason: reason,
            foregroundColor: foregroundColor,
            backgroundColor: badgeBackgroundColor,
            showLabel: showBadgeLabel,
            isCached: isCached,
            isBuffering: isBuffering,
          ),
        if (onNotInterested != null) ...[
          if (isSmartSuggested) SizedBox(width: context.tokens.gapXs),
          SmartShuffleNotInterestedButton(
            onPressed: onNotInterested,
            tooltip: notInterestedTooltip,
            color: foregroundColor,
            compact: true,
          ),
        ],
      ],
    );
  }
}

/// Compact horizontal bar of live session vibe steering chips rendered inside
/// queue views when Smart Shuffle is active.
class SmartShuffleVibeBar extends StatelessWidget {
  const SmartShuffleVibeBar({
    super.key,
    required this.activeVibe,
    required this.onSelectVibe,
    this.padding = const EdgeInsets.fromLTRB(16, 4, 16, 8),
  });

  final String activeVibe;
  final ValueChanged<String> onSelectVibe;
  final EdgeInsetsGeometry padding;

  static const List<({String id, String label})> _chips = [
    (id: 'moreLikeThis', label: 'More Like This'),
    (id: 'moreChill', label: 'More Chill'),
    (id: 'higherEnergy', label: 'Higher Energy'),
    (id: 'newArtists', label: 'New Artists Only'),
  ];

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: padding,
      child: Row(
        children: [
          for (var i = 0; i < _chips.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            AppChoiceChip(
              label: Text(_chips[i].label),
              selected: activeVibe == _chips[i].id,
              onSelected: (_) => onSelectVibe(_chips[i].id),
            ),
          ],
        ],
      ),
    );
  }
}
