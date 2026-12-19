/// "For You - AI Playlists" page displaying personalized SmartPlaylist cards
/// with prompt input, Zero-Key/BYOK empty state, and Play/Enqueue callbacks.
library;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:material_ui/material_ui.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/theme/app_tokens.dart';
import 'package:mornye/theme/mornye_theme.dart';
import 'package:mornye/ui/smart_shuffle/smart_shuffle_widgets.dart';
import 'package:mornye/widgets/app_choice_chip.dart';
import 'package:mornye/widgets/app_content_card.dart';
import 'package:mornye/widgets/app_icon.dart';
import 'package:mornye/widgets/app_icon_button.dart';
import 'package:mornye/widgets/app_loading_indicator.dart';
import 'package:mornye/widgets/app_progress_indicator.dart';
import 'package:mornye/widgets/app_sliver_header.dart';
import 'package:mornye/widgets/app_text_field.dart';
import 'package:mornye/widgets/cached_cover_image.dart';
import 'package:mornye/widgets/expressive_button.dart';
import 'package:mornye/widgets/settings_group.dart';
import 'package:mornye/widgets/track_card.dart';

const List<String> _quickPromptSuggestions = <String>[
  'Daily Mix',
  'Discover Weekly',
  'Late Night Focus',
  'Upbeat Energy',
];

const double _maxPageContentWidth = 840;
const int _collapsedTrackPreviewCount = 5;

/// "For You - AI Playlists" screen displaying generated [SmartPlaylist] cards,
/// an optional prompt box, Zero-Key/BYOK onboarding state, and playback hooks.
class AiPlaylistsPage extends StatefulWidget {
  const AiPlaylistsPage({
    super.key,
    this.playlists = const <SmartPlaylist>[],
    this.config = const SmartShuffleConfig(),
    this.tasteProfile,
    this.isGenerating = false,
    this.errorMessage,
    this.onGeneratePlaylists,
    this.onPlayPlaylist,
    this.onEnqueuePlaylist,
    this.onPlayTrack,
    this.onEnqueueTrack,
    this.onDismissTrack,
    this.onSavePlaylist,
    this.onDeletePlaylist,
    this.onClearPlaylists,
    this.onOpenSettings,
  });

  final List<SmartPlaylist> playlists;
  final SmartShuffleConfig config;
  final TasteProfileSummary? tasteProfile;
  final bool isGenerating;
  final String? errorMessage;

  /// Invoked when the user taps "Generate / Refresh" with the trimmed prompt.
  final Future<List<SmartPlaylist>> Function(String prompt)?
  onGeneratePlaylists;

  final ValueChanged<SmartPlaylist>? onPlayPlaylist;
  final ValueChanged<SmartPlaylist>? onEnqueuePlaylist;
  final void Function(
    SmartPlaylist playlist,
    SmartShuffleCandidate track,
    int index,
  )?
  onPlayTrack;
  final ValueChanged<SmartShuffleCandidate>? onEnqueueTrack;
  final ValueChanged<SmartShuffleCandidate>? onDismissTrack;
  final ValueChanged<SmartPlaylist>? onSavePlaylist;
  final ValueChanged<SmartPlaylist>? onDeletePlaylist;
  final VoidCallback? onClearPlaylists;
  final VoidCallback? onOpenSettings;

  @override
  State<AiPlaylistsPage> createState() => _AiPlaylistsPageState();
}

class _AiPlaylistsPageState extends State<AiPlaylistsPage> {
  final TextEditingController _promptController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _firstPlaylistKey = GlobalKey();
  final Set<String> _expandedPlaylistIds = <String>{};

  late List<SmartPlaylist> _playlists = widget.playlists;
  bool _localGenerating = false;
  String? _localError;

  @override
  void initState() {
    super.initState();
    if (_playlists.isNotEmpty) {
      _expandedPlaylistIds.add(_playlists.first.id);
    }
  }

  @override
  void didUpdateWidget(AiPlaylistsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playlists != widget.playlists) {
      _playlists = widget.playlists;
      if (_playlists.isNotEmpty && _expandedPlaylistIds.isEmpty) {
        _expandedPlaylistIds.add(_playlists.first.id);
      }
    }
    if (oldWidget.errorMessage != widget.errorMessage) {
      _localError = widget.errorMessage;
    }
  }

  @override
  void dispose() {
    _promptController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  bool get _busy => widget.isGenerating || _localGenerating;

  bool get _canGenerate => !_busy && widget.onGeneratePlaylists != null;

  Future<void> _handleGenerate() async {
    final generator = widget.onGeneratePlaylists;
    if (generator == null || _busy) return;
    setState(() {
      _localGenerating = true;
      _localError = null;
    });
    final prompt = _promptController.text.trim();
    try {
      final generated = await generator(prompt);
      if (!mounted) return;
      setState(() {
        if (generated.isNotEmpty) {
          _playlists = generated;
          _expandedPlaylistIds
            ..clear()
            ..add(generated.first.id);
        }
      });
      if (prompt.isNotEmpty && generated.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final targetContext = _firstPlaylistKey.currentContext;
          if (targetContext != null) {
            Scrollable.ensureVisible(
              targetContext,
              duration: const Duration(milliseconds: 350),
              curve: Curves.easeOutCubic,
              alignment: 0.06,
            );
          } else if (_scrollController.hasClients) {
            _scrollController.animateTo(
              _scrollController.position.maxScrollExtent.clamp(0.0, 260.0),
              duration: const Duration(milliseconds: 350),
              curve: Curves.easeOutCubic,
            );
          }
        });
      }
    } catch (error) {
      if (!mounted) return;
      setState(() => _localError = '$error');
    } finally {
      if (mounted) setState(() => _localGenerating = false);
    }
  }

  void _selectPromptChip(String suggestion) {
    final current = _promptController.text.trim();
    final next = current == suggestion ? '' : suggestion;
    setState(() {
      _promptController.text = next;
      _promptController.selection = TextSelection.collapsed(
        offset: next.length,
      );
    });
  }

  void _toggleExpanded(String playlistId) {
    setState(() {
      if (_expandedPlaylistIds.contains(playlistId)) {
        _expandedPlaylistIds.remove(playlistId);
      } else {
        _expandedPlaylistIds.add(playlistId);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final error = _localError ?? widget.errorMessage;

    return Scaffold(
      body: CustomScrollView(
        controller: _scrollController,
        slivers: [
          AppSliverHeader.page(
            title: 'For You - AI Playlists',
            actions: [
              if (widget.onClearPlaylists != null && _playlists.isNotEmpty)
                AppIconButton(
                  tooltip: 'Clear saved playlists',
                  icon: const AppIcon.adaptive(Icons.delete_sweep_outlined),
                  onPressed: _busy ? null : widget.onClearPlaylists,
                ),
              AppIconButton(
                tooltip: 'Generate / Refresh playlists',
                icon: const AppIcon.adaptive(Icons.refresh),
                onPressed: _canGenerate ? _handleGenerate : null,
              ),
              if (widget.onOpenSettings != null)
                AppIconButton(
                  tooltip: 'Smart Shuffle settings',
                  icon: const AppIcon.adaptive(Icons.tune),
                  onPressed: widget.onOpenSettings,
                ),
            ],
          ),
          SliverToBoxAdapter(
            child: _CenteredBand(
              child: _PromptControlsCard(
                controller: _promptController,
                config: widget.config,
                tasteProfile: widget.tasteProfile,
                busy: _busy,
                canGenerate: _canGenerate,
                onGenerate: _handleGenerate,
                onSuggestionTap: _selectPromptChip,
                onPromptChanged: () => setState(() {}),
              ),
            ),
          ),
          if (error != null && error.trim().isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.only(top: tokens.gapSm),
                child: SettingsInfoCard(
                  icon: Icons.error_outline,
                  tone: SettingsInfoTone.error,
                  title: 'Could not generate playlists',
                  message: error,
                ),
              ),
            ),
          if (_busy && _playlists.isEmpty)
            SliverToBoxAdapter(
              child: _CenteredBand(
                child: _GeneratingCard(config: widget.config),
              ),
            )
          else if (_playlists.isEmpty)
            SliverToBoxAdapter(
              child: _CenteredBand(
                child: _EmptyPlaylistsCard(
                  config: widget.config,
                  canGenerate: _canGenerate,
                  onGenerate: _handleGenerate,
                  onOpenSettings: widget.onOpenSettings,
                ),
              ),
            )
          else ...[
            if (_busy)
              SliverToBoxAdapter(
                child: _CenteredBand(
                  padding: EdgeInsets.symmetric(
                    horizontal: tokens.gapLg,
                    vertical: tokens.gapXs,
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: const AppProgressIndicator.linear(
                      wavy: false,
                      minHeight: 4,
                      semanticsLabel: 'Refreshing AI playlists',
                    ),
                  ),
                ),
              ),
            SliverList.builder(
              itemCount: _playlists.length,
              itemBuilder: (context, index) {
                final playlist = _playlists[index];
                return _CenteredBand(
                  key: index == 0 ? _firstPlaylistKey : null,
                  child: SmartPlaylistCard(
                    playlist: playlist,
                    expanded: _expandedPlaylistIds.contains(playlist.id),
                    onToggleExpanded: () => _toggleExpanded(playlist.id),
                    onPlayPlaylist: widget.onPlayPlaylist == null
                        ? null
                        : () => widget.onPlayPlaylist!(playlist),
                    onEnqueuePlaylist: widget.onEnqueuePlaylist == null
                        ? null
                        : () => widget.onEnqueuePlaylist!(playlist),
                    onSavePlaylist: widget.onSavePlaylist == null
                        ? null
                        : () => widget.onSavePlaylist!(playlist),
                    onDeletePlaylist: widget.onDeletePlaylist == null
                        ? null
                        : () => widget.onDeletePlaylist!(playlist),
                    onPlayTrack: widget.onPlayTrack == null
                        ? null
                        : (track, trackIndex) =>
                              widget.onPlayTrack!(playlist, track, trackIndex),
                    onEnqueueTrack: widget.onEnqueueTrack,
                    onDismissTrack: widget.onDismissTrack,
                  ),
                );
              },
            ),
          ],
          SliverToBoxAdapter(
            child: SizedBox(
              height: MediaQuery.paddingOf(context).bottom + tokens.gapXl,
            ),
          ),
        ],
      ),
    );
  }
}

class _CenteredBand extends StatelessWidget {
  const _CenteredBand({super.key, required this.child, this.padding});

  final Widget child;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _maxPageContentWidth),
        child: Padding(
          padding:
              padding ??
              EdgeInsets.symmetric(
                horizontal: tokens.gapLg,
                vertical: tokens.gapSm,
              ),
          child: child,
        ),
      ),
    );
  }
}

class _PromptControlsCard extends StatelessWidget {
  const _PromptControlsCard({
    required this.controller,
    required this.config,
    required this.tasteProfile,
    required this.busy,
    required this.canGenerate,
    required this.onGenerate,
    required this.onSuggestionTap,
    required this.onPromptChanged,
  });

  final TextEditingController controller;
  final SmartShuffleConfig config;
  final TasteProfileSummary? tasteProfile;
  final bool busy;
  final bool canGenerate;
  final VoidCallback onGenerate;
  final ValueChanged<String> onSuggestionTap;
  final VoidCallback onPromptChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mornye = context.isMornye;
    final currentPrompt = controller.text.trim();
    final modeBadge = _providerBadgeLabel(config);

    final clearButton = currentPrompt.isEmpty
        ? null
        : AppIconButton(
            tooltip: 'Clear prompt',
            icon: const AppIcon.adaptive(Icons.clear, size: 18),
            onPressed: busy
                ? null
                : () {
                    controller.clear();
                    onPromptChanged();
                  },
          );

    final Widget promptField;
    if (mornye) {
      promptField = CupertinoTextField(
        key: const ValueKey('ai-playlists-prompt-field'),
        controller: controller,
        enabled: !busy,
        placeholder: 'Optional prompt: mood, genre, tempo, or activity',
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: MornyeTheme.controlFill(context, enabled: !busy),
          borderRadius: BorderRadius.circular(tokens.radiusControl),
        ),
        style: theme.textTheme.bodyLarge,
        suffix: clearButton,
        textInputAction: TextInputAction.search,
        onChanged: (_) => onPromptChanged(),
        onSubmitted: (_) => onGenerate(),
      );
    } else {
      promptField = AppTextField(
        key: const ValueKey('ai-playlists-prompt-field'),
        controller: controller,
        hint: 'Optional prompt: mood, genre, tempo, or activity',
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: 'Optional prompt: mood, genre, tempo, or activity',
          suffixIcon: clearButton,
        ),
        onChanged: (_) => onPromptChanged(),
        onSubmitted: (_) => onGenerate(),
      );
    }

    final topArtists = tasteProfile?.topArtists ?? const <String>[];

    return AppContentCard(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: EdgeInsets.all(tokens.gapLg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                AppIcon.adaptive(
                  Icons.auto_awesome,
                  size: 20,
                  color: colors.primary,
                ),
                SizedBox(width: tokens.gapSm),
                Expanded(
                  child: Text(
                    'Curate Personalized Mixes',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                _ProviderModeBadge(label: modeBadge),
              ],
            ),
            if (topArtists.isNotEmpty) ...[
              SizedBox(height: tokens.gapXs),
              Text(
                'Tuned to ${topArtists.take(3).join(', ')}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
            SizedBox(height: tokens.gapMd),
            promptField,
            SizedBox(height: tokens.gapSm),
            Wrap(
              spacing: tokens.gapSm,
              runSpacing: tokens.gapXs,
              children: [
                for (final suggestion in _quickPromptSuggestions)
                  AppChoiceChip(
                    label: Text(suggestion),
                    singleChoice: true,
                    selected: currentPrompt == suggestion,
                    onSelected: busy
                        ? null
                        : (_) => onSuggestionTap(suggestion),
                  ),
              ],
            ),
            SizedBox(height: tokens.gapMd),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: ExpressiveButton(
                key: const ValueKey('ai-playlists-generate-button'),
                onPressed: canGenerate ? onGenerate : null,
                icon: busy
                    ? const AppLoadingIndicator(size: 16, strokeWidth: 2)
                    : const AppIcon.adaptive(Icons.auto_awesome, size: 18),
                child: Text(busy ? 'Generating...' : 'Generate / Refresh'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GeneratingCard extends StatelessWidget {
  const _GeneratingCard({required this.config});

  final SmartShuffleConfig config;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final usingByok =
        config.aiProvider != AiProviderType.none &&
        (config.hasActiveApiKey ||
            config.aiProvider == AiProviderType.openaiCompatible);

    return AppContentCard(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: tokens.gapXl,
          vertical: tokens.gapXl,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const AppLoadingIndicator(
              size: 36,
              semanticLabel: 'Generating AI playlists',
            ),
            SizedBox(height: tokens.gapMd),
            Text(
              'Building your playlists...',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            SizedBox(height: tokens.gapXs),
            Text(
              usingByok
                  ? 'Blending your listening taste with ${_providerBadgeLabel(config)} curation.'
                  : 'Running local taste scoring and public Deezer/ListenBrainz discovery.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyPlaylistsCard extends StatelessWidget {
  const _EmptyPlaylistsCard({
    required this.config,
    required this.canGenerate,
    required this.onGenerate,
    required this.onOpenSettings,
  });

  final SmartShuffleConfig config;
  final bool canGenerate;
  final VoidCallback onGenerate;
  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final provider = config.aiProvider;
    final hasKey = config.hasActiveApiKey;

    final String title;
    final String body;
    if (provider == AiProviderType.none) {
      title = 'Ready for Zero-Key Curation';
      body =
          'No API key is required. Tap Generate / Refresh to create local Daily Mix and discovery playlists from your listening stats and public metadata. You can also connect a free Gemini or Groq BYOK key in settings.';
    } else if (!hasKey && provider != AiProviderType.openaiCompatible) {
      title = '${_providerBadgeLabel(config)} Needs an API Key';
      body =
          'Add your free API key in Smart Shuffle settings for AI-curated prompts, or tap Generate / Refresh now to fall back cleanly to local Zero-Key mixes.';
    } else {
      title = 'Ready to Curate with ${_providerBadgeLabel(config)}';
      body =
          'Enter an optional vibe or activity prompt above, or tap Generate / Refresh to build fresh playlists tailored to your library and listening history.';
    }

    return AppContentCard(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: EdgeInsets.all(tokens.gapXl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(
                color: colors.primaryContainer,
                shape: BoxShape.circle,
              ),
              child: Center(
                child: AppIcon.adaptive(
                  Icons.auto_awesome,
                  size: 28,
                  color: context.isMornye
                      ? colors.primary
                      : colors.onPrimaryContainer,
                ),
              ),
            ),
            SizedBox(height: tokens.gapMd),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            SizedBox(height: tokens.gapSm),
            Text(
              body,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            SizedBox(height: tokens.gapLg),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: tokens.gapMd,
              runSpacing: tokens.gapSm,
              children: [
                ExpressiveButton(
                  onPressed: canGenerate ? onGenerate : null,
                  icon: const AppIcon.adaptive(Icons.auto_awesome, size: 18),
                  child: const Text('Generate / Refresh'),
                ),
                if (onOpenSettings != null)
                  ExpressiveButton(
                    outlined: true,
                    onPressed: onOpenSettings,
                    icon: const AppIcon.adaptive(Icons.tune, size: 18),
                    child: const Text('AI & Cache Settings'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Card rendering a generated [SmartPlaylist], its metadata, Play/Enqueue
/// actions, and track list.
class SmartPlaylistCard extends StatelessWidget {
  const SmartPlaylistCard({
    super.key,
    required this.playlist,
    this.expanded = false,
    this.onToggleExpanded,
    this.onPlayPlaylist,
    this.onEnqueuePlaylist,
    this.onSavePlaylist,
    this.onDeletePlaylist,
    this.onPlayTrack,
    this.onEnqueueTrack,
    this.onDismissTrack,
  });

  final SmartPlaylist playlist;
  final bool expanded;
  final VoidCallback? onToggleExpanded;
  final VoidCallback? onPlayPlaylist;
  final VoidCallback? onEnqueuePlaylist;
  final VoidCallback? onSavePlaylist;
  final VoidCallback? onDeletePlaylist;
  final void Function(SmartShuffleCandidate track, int index)? onPlayTrack;
  final ValueChanged<SmartShuffleCandidate>? onEnqueueTrack;
  final ValueChanged<SmartShuffleCandidate>? onDismissTrack;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final tracks = playlist.tracks;
    final visibleTracks =
        expanded || tracks.length <= _collapsedTrackPreviewCount
        ? tracks
        : tracks.take(_collapsedTrackPreviewCount).toList(growable: false);
    final hasHiddenTracks = tracks.length > _collapsedTrackPreviewCount;
    final trackCountLabel =
        '${tracks.length} ${tracks.length == 1 ? 'track' : 'tracks'}';
    final descriptionText = playlist.description.trim().isNotEmpty
        ? playlist.description.trim()
        : playlist.prompt.trim().isNotEmpty
        ? 'Prompt: ${playlist.prompt.trim()}'
        : '';

    return AppContentCard(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: tokens.gapMd),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: EdgeInsets.symmetric(horizontal: tokens.gapLg),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _PlaylistArtworkMosaic(tracks: tracks),
                  SizedBox(width: tokens.gapMd),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          playlist.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (descriptionText.isNotEmpty) ...[
                          SizedBox(height: tokens.gapXs),
                          Text(
                            descriptionText,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                        SizedBox(height: tokens.gapSm),
                        Wrap(
                          spacing: tokens.gapSm,
                          runSpacing: tokens.gapXs,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              trackCountLabel,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                            _ProviderModeBadge(
                              label: _providerEnumLabel(playlist.providerUsed),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (onSavePlaylist != null)
                    AppIconButton(
                      tooltip: playlist.isSavedToLibrary
                          ? 'Saved to library'
                          : 'Save playlist to library',
                      icon: AppIcon.adaptive(
                        playlist.isSavedToLibrary
                            ? Icons.bookmark
                            : Icons.bookmark_outline,
                        color: playlist.isSavedToLibrary
                            ? colors.primary
                            : colors.onSurfaceVariant,
                      ),
                      onPressed: onSavePlaylist,
                    ),
                  if (onDeletePlaylist != null)
                    AppIconButton(
                      tooltip: 'Delete playlist',
                      icon: AppIcon.adaptive(
                        Icons.delete_outline,
                        color: colors.onSurfaceVariant,
                      ),
                      onPressed: onDeletePlaylist,
                    ),
                ],
              ),
            ),
            SizedBox(height: tokens.gapMd),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: tokens.gapLg),
              child: Wrap(
                spacing: tokens.gapSm,
                runSpacing: tokens.gapSm,
                children: [
                  ExpressiveButton(
                    onPressed: onPlayPlaylist,
                    icon: const AppIcon.adaptive(Icons.play_arrow, size: 18),
                    child: const Text('Play'),
                  ),
                  ExpressiveButton(
                    tonal: true,
                    onPressed: onEnqueuePlaylist,
                    icon: const AppIcon.adaptive(Icons.playlist_add, size: 18),
                    child: const Text('Enqueue'),
                  ),
                ],
              ),
            ),
            if (tracks.isEmpty)
              Padding(
                padding: EdgeInsets.fromLTRB(
                  tokens.gapLg,
                  tokens.gapMd,
                  tokens.gapLg,
                  tokens.gapXs,
                ),
                child: Text(
                  'No playable tracks matched yet.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              )
            else ...[
              SizedBox(height: tokens.gapSm),
              for (final (index, track) in visibleTracks.indexed)
                _PlaylistTrackRow(
                  track: track,
                  onPlay: onPlayTrack == null
                      ? null
                      : () => onPlayTrack!(track, index),
                  onEnqueue: onEnqueueTrack == null
                      ? null
                      : () => onEnqueueTrack!(track),
                  onDismiss: onDismissTrack == null
                      ? null
                      : () => onDismissTrack!(track),
                ),
              if (hasHiddenTracks && onToggleExpanded != null)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: tokens.gapMd),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: ExpressiveButton(
                      text: true,
                      onPressed: onToggleExpanded,
                      icon: AppIcon.adaptive(
                        expanded ? Icons.expand_less : Icons.expand_more,
                        size: 18,
                      ),
                      child: Text(
                        expanded
                            ? 'Show fewer tracks'
                            : 'Show all ${tracks.length} tracks',
                      ),
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PlaylistTrackRow extends StatelessWidget {
  const _PlaylistTrackRow({
    required this.track,
    required this.onPlay,
    required this.onEnqueue,
    required this.onDismiss,
  });

  final SmartShuffleCandidate track;
  final VoidCallback? onPlay;
  final VoidCallback? onEnqueue;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final subtitleParts = <String>[
      if (track.artist.trim().isNotEmpty) track.artist.trim(),
      if (track.album.trim().isNotEmpty) track.album.trim(),
    ];
    final subtitleText = subtitleParts.join(' - ');

    return TrackCard(
      style: TrackCardStyle.flat,
      leadingArtwork: true,
      leadingWidth: tokens.coverCompact,
      leading: _CandidateCover(
        coverUrl: track.coverUrl,
        size: tokens.coverCompact,
      ),
      title: track.title,
      titleBadges: [
        if (track.reason != null && track.reason!.trim().isNotEmpty)
          SmartShuffleBadge(reason: track.reason),
      ],
      durationLabel: _formatDurationMs(track.durationMs),
      subtitle: subtitleText.isEmpty ? null : Text(subtitleText),
      onTap: onPlay,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppIconButton(
            tooltip: 'Play ${track.title}',
            iconSize: 20,
            visualDensity: VisualDensity.compact,
            icon: const AppIcon.adaptive(Icons.play_arrow, size: 20),
            onPressed: onPlay,
          ),
          AppIconButton(
            tooltip: 'Enqueue ${track.title}',
            iconSize: 20,
            visualDensity: VisualDensity.compact,
            icon: const AppIcon.adaptive(Icons.playlist_add, size: 20),
            onPressed: onEnqueue,
          ),
          if (onDismiss != null)
            SmartShuffleNotInterestedButton(
              tooltip: 'Not interested in ${track.title}',
              onPressed: onDismiss,
              compact: true,
            ),
        ],
      ),
    );
  }
}

class _CandidateCover extends StatelessWidget {
  const _CandidateCover({required this.coverUrl, required this.size});

  final String? coverUrl;
  final double size;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final url = coverUrl?.trim();
    if (url == null || url.isEmpty) {
      return TrackCoverPlaceholder(
        size: size,
        borderRadius: tokens.borderRadiusThumb,
      );
    }
    return LocalOrNetworkCoverImage(
      url: url,
      width: size,
      height: size,
      borderRadius: tokens.borderRadiusThumb,
      placeholder: (_) => TrackCoverPlaceholder(
        size: size,
        borderRadius: tokens.borderRadiusThumb,
      ),
    );
  }
}

class _PlaylistArtworkMosaic extends StatelessWidget {
  const _PlaylistArtworkMosaic({required this.tracks});

  final List<SmartShuffleCandidate> tracks;

  static const double _size = 64;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final colors = Theme.of(context).colorScheme;
    final urls = <String>[];
    for (final track in tracks) {
      final url = track.coverUrl?.trim();
      if (url != null && url.isNotEmpty && !urls.contains(url)) {
        urls.add(url);
        if (urls.length == 4) break;
      }
    }

    if (urls.isEmpty) {
      return Container(
        width: _size,
        height: _size,
        decoration: BoxDecoration(
          color: colors.primaryContainer,
          borderRadius: tokens.borderRadiusCover,
        ),
        child: Center(
          child: AppIcon.adaptive(
            Icons.auto_awesome,
            size: 28,
            color: context.isMornye
                ? colors.primary
                : colors.onPrimaryContainer,
          ),
        ),
      );
    }

    if (urls.length < 4) {
      return LocalOrNetworkCoverImage(
        url: urls.first,
        width: _size,
        height: _size,
        borderRadius: tokens.borderRadiusCover,
        placeholder: (_) => TrackCoverPlaceholder(
          size: _size,
          borderRadius: tokens.borderRadiusCover,
        ),
      );
    }

    const tileSize = _size / 2;
    return ClipRRect(
      borderRadius: tokens.borderRadiusCover,
      child: SizedBox(
        width: _size,
        height: _size,
        child: Column(
          children: [
            Row(
              children: [
                _mosaicTile(urls[0], tileSize),
                _mosaicTile(urls[1], tileSize),
              ],
            ),
            Row(
              children: [
                _mosaicTile(urls[2], tileSize),
                _mosaicTile(urls[3], tileSize),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _mosaicTile(String url, double tileSize) => LocalOrNetworkCoverImage(
    url: url,
    width: tileSize,
    height: tileSize,
    placeholder: (_) =>
        TrackCoverPlaceholder(size: tileSize, borderRadius: BorderRadius.zero),
  );
}

class _ProviderModeBadge extends StatelessWidget {
  const _ProviderModeBadge({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final bg = context.isMornye
        ? colors.primary.withValues(alpha: 0.14)
        : colors.secondaryContainer;
    final fg = context.isMornye ? colors.primary : colors.onSecondaryContainer;
    return Container(
      padding: tokens.badgePadding,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: tokens.borderRadiusBadge,
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.labelSmall?.copyWith(
          fontSize: tokens.badgeFontSize,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
  }
}

String _providerBadgeLabel(SmartShuffleConfig config) {
  if (config.aiProvider == AiProviderType.none) return 'Zero-Key Local';
  if (!config.hasActiveApiKey &&
      config.aiProvider != AiProviderType.openaiCompatible) {
    return '${_providerEnumLabel(config.aiProvider)} (Key Needed)';
  }
  return _providerEnumLabel(config.aiProvider);
}

String _providerEnumLabel(AiProviderType provider) => switch (provider) {
  AiProviderType.none => 'Zero-Key Local',
  AiProviderType.gemini => 'Gemini BYOK',
  AiProviderType.groq => 'Groq BYOK',
  AiProviderType.openaiCompatible => 'Custom AI',
};

String? _formatDurationMs(int? durationMs) {
  if (durationMs == null || durationMs <= 0) return null;
  final totalSeconds = (durationMs / 1000).round();
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}
