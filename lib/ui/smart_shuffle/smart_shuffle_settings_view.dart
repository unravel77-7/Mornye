/// Smart Shuffle, Rolling Temp Cache, and BYOK AI Curator settings UI.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart'
    show CupertinoColors, CupertinoIcons, CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mornye/controllers/extension_auth_launcher.dart';
import 'package:mornye/services/smart_shuffle/brain/byok_ai_curator.dart';
import 'package:mornye/services/smart_shuffle/cache/mornye_track_resolver.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/smart_shuffle/smart_shuffle_debug_log.dart';
import 'package:mornye/theme/app_tokens.dart';
import 'package:mornye/theme/mornye_theme.dart';
import 'package:mornye/widgets/app_bottom_sheet.dart';
import 'package:mornye/widgets/app_icon.dart';
import 'package:mornye/widgets/app_icon_button.dart';
import 'package:mornye/widgets/app_loading_indicator.dart';
import 'package:mornye/widgets/app_progress_indicator.dart';
import 'package:mornye/widgets/app_slider.dart';
import 'package:mornye/widgets/app_sliver_header.dart';
import 'package:mornye/widgets/app_text_field.dart';
import 'package:mornye/widgets/expressive_button.dart';
import 'package:mornye/widgets/settings_choice_item.dart';
import 'package:mornye/widgets/settings_form.dart';
import 'package:mornye/widgets/settings_form_choice.dart';
import 'package:mornye/widgets/settings_group.dart';
import 'package:mornye/widgets/slider_value_header.dart';

/// Preset free-tier models for Google Gemini BYOK curation.
const List<String> smartShuffleGeminiModels = ByokAiCurator.geminiPresetModels;

/// Preset free-tier models for Groq BYOK curation.
const List<String> smartShuffleGroqModels = ByokAiCurator.groqPresetModels;

const int _minCacheMb = 200;
const int _maxCacheMb = 2048;
const int _cacheStepMb = 8;
const int _bytesPerMb = 1024 * 1024;
const String _customModelValue = '__custom__';

/// Result returned by a BYOK AI connection verification attempt.
@immutable
class SmartShuffleKeyTestResult {
  const SmartShuffleKeyTestResult({
    required this.success,
    required this.message,
  });

  final bool success;
  final String message;
}

/// Human-readable display label for an [AiProviderType].
String aiProviderDisplayName(AiProviderType provider) => switch (provider) {
  AiProviderType.none => 'None - Zero-Key Mode',
  AiProviderType.gemini => 'Google Gemini (Free)',
  AiProviderType.groq => 'Groq (Free)',
  AiProviderType.openaiCompatible => 'Custom OpenAI-Compatible',
};

/// Embeddable Settings sections for Smart Shuffle, the Rolling Temp Cache, and
/// optional BYOK AI curation.
class SmartShuffleSettingsView extends StatefulWidget {
  const SmartShuffleSettingsView({
    super.key,
    required this.config,
    required this.onConfigChanged,
    this.cacheStats,
    this.cacheStatsStream,
    this.onClearCache,
    this.onTestConnection,
    this.availableProviders = const <({String id, String name})>[],
    this.verificationBrowserMode = 'in_app_first',
    this.enabled = true,
  });

  final SmartShuffleConfig config;
  final ValueChanged<SmartShuffleConfig> onConfigChanged;
  final TempCacheStats? cacheStats;
  final Stream<TempCacheStats>? cacheStatsStream;
  final Future<void> Function()? onClearCache;
  final Future<SmartShuffleKeyTestResult> Function(SmartShuffleConfig config)?
  onTestConnection;
  final List<({String id, String name})> availableProviders;
  final String verificationBrowserMode;
  final bool enabled;

  @override
  State<SmartShuffleSettingsView> createState() =>
      _SmartShuffleSettingsViewState();
}

class _SmartShuffleSettingsViewState extends State<SmartShuffleSettingsView> {
  late final TextEditingController _apiKeyController = TextEditingController(
    text: widget.config.activeApiKey,
  );
  late final TextEditingController _baseUrlController = TextEditingController(
    text: widget.config.aiBaseUrl,
  );
  late final TextEditingController _customModelController =
      TextEditingController(text: widget.config.aiModel);
  late final TextEditingController _preferredSeedController =
      TextEditingController();
  late final TextEditingController _blockedArtistController =
      TextEditingController();

  double? _draftCacheMb;
  bool _clearingCache = false;
  String? _cacheStatusMessage;
  bool _obscureApiKey = true;
  bool _testingKey = false;
  SmartShuffleKeyTestResult? _testResult;
  bool _customModelSelected = false;

  @override
  void initState() {
    super.initState();
    _customModelSelected = _shouldShowCustomModelField(widget.config);
    unawaited(
      MornyeTrackResolver.instance.ensureMutedLoaded().then((_) {
        if (mounted) setState(() {});
      }),
    );
  }

  @override
  void didUpdateWidget(SmartShuffleSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldConfig = oldWidget.config;
    final newConfig = widget.config;

    if (oldConfig.aiProvider != newConfig.aiProvider ||
        oldConfig.activeApiKey != newConfig.activeApiKey) {
      if (_apiKeyController.text != newConfig.activeApiKey) {
        _apiKeyController.text = newConfig.activeApiKey;
      }
      _testResult = null;
    }
    if (oldConfig.aiBaseUrl != newConfig.aiBaseUrl) {
      if (_baseUrlController.text != newConfig.aiBaseUrl) {
        _baseUrlController.text = newConfig.aiBaseUrl;
      }
      _testResult = null;
    }
    if (oldConfig.aiProvider != newConfig.aiProvider ||
        oldConfig.aiModel != newConfig.aiModel) {
      if (_customModelController.text != newConfig.aiModel) {
        _customModelController.text = newConfig.aiModel;
      }
      _customModelSelected = _shouldShowCustomModelField(newConfig);
      _testResult = null;
    }
  }

  @override
  void dispose() {
    _apiKeyController.dispose();
    _baseUrlController.dispose();
    _customModelController.dispose();
    _preferredSeedController.dispose();
    _blockedArtistController.dispose();
    super.dispose();
  }

  List<String> _presetsFor(AiProviderType provider) =>
      ByokAiCurator.presetModelsFor(provider);

  bool _shouldShowCustomModelField(SmartShuffleConfig config) {
    if (config.aiProvider == AiProviderType.openaiCompatible) return true;
    final presets = _presetsFor(config.aiProvider);
    if (presets.isEmpty) return false;
    return config.aiModel.trim().isNotEmpty &&
        !presets.contains(config.aiModel.trim());
  }

  int _configuredCacheMb() => (widget.config.maxCacheBytes / _bytesPerMb)
      .round()
      .clamp(_minCacheMb, _maxCacheMb);

  int _snapCacheMb(double raw) => ((raw / _cacheStepMb).round() * _cacheStepMb)
      .clamp(_minCacheMb, _maxCacheMb);

  void _handleProviderSelected(AiProviderType nextProvider) {
    if (nextProvider == widget.config.aiProvider) return;
    final presets = _presetsFor(nextProvider);
    final currentModel = widget.config.aiModel.trim();
    final String nextModel;
    if (presets.isNotEmpty) {
      nextModel = presets.contains(currentModel) ? currentModel : presets.first;
    } else if (nextProvider == AiProviderType.openaiCompatible) {
      final isPreset =
          smartShuffleGeminiModels.contains(currentModel) ||
          smartShuffleGroqModels.contains(currentModel);
      nextModel = isPreset ? '' : currentModel;
    } else {
      nextModel = currentModel;
    }

    final updated = widget.config.copyWith(
      aiProvider: nextProvider,
      aiModel: nextModel,
    );
    _customModelSelected = _shouldShowCustomModelField(updated);
    _customModelController.text = nextModel;
    _apiKeyController.text = updated.activeApiKey;
    setState(() => _testResult = null);
    widget.onConfigChanged(updated);
  }

  void _handlePresetModelSelected(String selected) {
    if (selected == _customModelValue) {
      setState(() {
        _customModelSelected = true;
        _testResult = null;
      });
      return;
    }
    setState(() {
      _customModelSelected = false;
      _testResult = null;
      _customModelController.text = selected;
    });
    widget.onConfigChanged(widget.config.copyWith(aiModel: selected));
  }

  void _updateApiKey(String rawValue) {
    final key = rawValue.trim();
    final updated = switch (widget.config.aiProvider) {
      AiProviderType.gemini => widget.config.copyWith(geminiApiKey: key),
      AiProviderType.groq => widget.config.copyWith(groqApiKey: key),
      AiProviderType.openaiCompatible => widget.config.copyWith(
        openAiCompatibleApiKey: key,
      ),
      AiProviderType.none => widget.config,
    };
    setState(() => _testResult = null);
    widget.onConfigChanged(updated);
  }

  Future<void> _pasteApiKey() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty || !mounted) return;
    _apiKeyController.text = text;
    _apiKeyController.selection = TextSelection.collapsed(offset: text.length);
    _updateApiKey(text);
  }

  Future<void> _clearCache() async {
    final onClear = widget.onClearCache;
    if (onClear == null || _clearingCache) return;
    setState(() {
      _clearingCache = true;
      _cacheStatusMessage = null;
    });
    try {
      await onClear();
      if (!mounted) return;
      setState(() => _cacheStatusMessage = 'Temp cache cleared');
    } catch (error) {
      if (!mounted) return;
      setState(() => _cacheStatusMessage = 'Failed to clear cache: $error');
    } finally {
      if (mounted) setState(() => _clearingCache = false);
    }
  }

  bool get _canTestConnection {
    if (!widget.enabled || _testingKey || widget.onTestConnection == null) {
      return false;
    }
    final config = widget.config;
    return switch (config.aiProvider) {
      AiProviderType.none => false,
      AiProviderType.gemini || AiProviderType.groq => config.hasActiveApiKey,
      AiProviderType.openaiCompatible =>
        config.aiBaseUrl.trim().isNotEmpty && config.aiModel.trim().isNotEmpty,
    };
  }

  Future<void> _runKeyTest() async {
    final tester = widget.onTestConnection;
    if (tester == null || !_canTestConnection) return;
    setState(() {
      _testingKey = true;
      _testResult = null;
    });
    try {
      final result = await tester(widget.config);
      if (mounted) setState(() => _testResult = result);
    } catch (error) {
      if (mounted) {
        setState(
          () => _testResult = SmartShuffleKeyTestResult(
            success: false,
            message: '$error',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _testingKey = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    final provider = config.aiProvider;
    final presets = _presetsFor(provider);
    final showCustomModel =
        provider == AiProviderType.openaiCompatible || _customModelSelected;

    return ValueListenableBuilder<List<String>>(
      valueListenable:
          MornyeTrackResolver.instance.verificationBlockedNotifier,
      builder: (context, blockedList, _) {
        final visibleBlockedExts = blockedList
            .where((id) => !config.ignoredVerificationExtensions.contains(id))
            .toList(growable: false);
        return _buildSettingsColumn(
          context,
          config: config,
          provider: provider,
          presets: presets,
          showCustomModel: showCustomModel,
          visibleBlockedExts: visibleBlockedExts,
        );
      },
    );
  }

  Widget _buildSettingsColumn(
    BuildContext context, {
    required SmartShuffleConfig config,
    required AiProviderType provider,
    required List<String> presets,
    required bool showCustomModel,
    required List<String> visibleBlockedExts,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader(title: 'Smart Shuffle'),
        SettingsGroup(
          connected: true,
          children: [
            SettingsSwitchItem(
              icon: Icons.auto_awesome_outlined,
              title: 'Smart Shuffle',
              subtitle:
                  'Blend taste-matched recommendations and discovery into your queue.',
              value: config.mode == SmartShuffleMode.smartShuffle,
              enabled: widget.enabled,
              onChanged: (value) => widget.onConfigChanged(
                config.copyWith(
                  mode: value
                      ? SmartShuffleMode.smartShuffle
                      : SmartShuffleMode.off,
                ),
              ),
            ),
            SettingsSwitchItem(
              icon: Icons.favorite_outline,
              title: 'Prioritize Loved songs',
              subtitle:
                  'Blend matching hearted tracks and starred artists into similar sessions.',
              value: config.prioritizeLovedTracks,
              enabled: widget.enabled,
              onChanged: (value) => widget.onConfigChanged(
                config.copyWith(prioritizeLovedTracks: value),
              ),
              showDivider: true,
            ),
            SettingsSwitchItem(
              icon: Icons.travel_explore,
              title: 'Remote track discovery',
              subtitle:
                  'Resolve playable tracks from configured servers and enabled extensions.',
              value: config.allowRemoteDiscovery,
              enabled: widget.enabled,
              onChanged: (value) => widget.onConfigChanged(
                config.copyWith(allowRemoteDiscovery: value),
              ),
              showDivider: true,
            ),
            SettingsChoiceItem<int>(
              icon: Icons.fast_forward_outlined,
              title: 'Skip-ahead buffer',
              description:
                  'Songs downloaded ahead so skipping feels instant (2-by-2 background refill).',
              selected: config.prefetchAheadCount.clamp(4, 8),
              enabled: widget.enabled,
              showDivider: true,
              choices: const [
                AppChoice<int>(
                  4,
                  Icons.speed_outlined,
                  'Balanced (4 ahead)',
                  subtitle: 'Lower data usage',
                ),
                AppChoice<int>(
                  6,
                  Icons.bolt_outlined,
                  'Fast Skip (6 ahead, Default)',
                  subtitle: 'Instant skips with 2-by-2 background prefetch',
                ),
                AppChoice<int>(
                  8,
                  Icons.rocket_launch_outlined,
                  'Deep Buffer (8 ahead)',
                  subtitle: 'Best for rapid skipping sessions',
                ),
              ],
              onSelected: (next) => widget.onConfigChanged(
                config.copyWith(prefetchAheadCount: next),
              ),
            ),
            _buildDiscoverySliderRow(context),
          ],
        ),
        const SettingsSectionHeader(title: 'Custom Taste & Filters'),
        SettingsGroup(
          connected: true,
          children: [
            _TagPreferenceRow(
              icon: Icons.bookmark_add_outlined,
              title: 'Preferred artists & songs',
              subtitle:
                  'Boost these artists or tracks whenever the session mood matches.',
              hintText: 'Add artist or track (e.g. Shubh, in the sea)',
              addTooltip: 'Add preferred artist or song',
              items: config.customSeedPreferences,
              controller: _preferredSeedController,
              enabled: widget.enabled,
              showDivider: true,
              onChanged: (next) => widget.onConfigChanged(
                config.copyWith(customSeedPreferences: next),
              ),
            ),
            _TagPreferenceRow(
              icon: Icons.block_outlined,
              title: 'Never play artists',
              subtitle:
                  'Exclude these artists from Smart Shuffle suggestions and AI picks.',
              hintText: 'Add artist to block',
              addTooltip: 'Block artist from Smart Shuffle',
              items: config.blockedArtists,
              controller: _blockedArtistController,
              enabled: widget.enabled,
              onChanged: (next) => widget.onConfigChanged(
                config.copyWith(blockedArtists: next),
              ),
            ),
          ],
        ),
        const SettingsSectionHeader(title: 'Rolling Temp Cache'),
        SettingsGroup(
          connected: true,
          children: [
            _buildCacheUsageRow(context),
            _buildCacheLimitSliderRow(context),
          ],
        ),
        const SettingsSectionHeader(title: 'Network & Audio Quality'),
        SettingsGroup(
          connected: true,
          children: [
            SettingsChoiceItem<String>(
              icon: Icons.extension_outlined,
              title: 'Preferred Source',
              description:
                  'Prioritize a specific provider or fall back automatically across all enabled extensions.',
              selected: config.preferredProvider,
              enabled: widget.enabled,
              showDivider: true,
              choices: [
                const AppChoice<String>(
                  '',
                  Icons.auto_fix_high_outlined,
                  'Auto (All enabled providers)',
                  subtitle: 'Try matched extension first, then fall back cleanly',
                ),
                for (final item in widget.availableProviders)
                  AppChoice<String>(
                    item.id,
                    Icons.dns_outlined,
                    item.name,
                    subtitle: 'Fallback to other enabled providers if unavailable',
                  ),
              ],
              onSelected: (next) => widget.onConfigChanged(
                config.copyWith(preferredProvider: next),
              ),
            ),
            if (visibleBlockedExts.isNotEmpty ||
                config.ignoredVerificationExtensions.isNotEmpty)
              _buildVerificationPromptRow(context, config, visibleBlockedExts),
            SettingsChoiceItem<String>(
              icon: Icons.wifi,
              title: 'Wi-Fi Audio Quality',
              description:
                  'Preferred quality when caching or playing over Wi-Fi (falls back automatically if unavailable).',
              selected: config.wifiQuality,
              enabled: widget.enabled,
              showDivider: true,
              choices: const [
                AppChoice<String>(
                  'HI_RES_LOSSLESS',
                  Icons.four_k,
                  'Hi-Res Lossless FLAC',
                  subtitle: 'Up to 24-bit / 192 kHz when available',
                ),
                AppChoice<String>(
                  'HI_RES',
                  Icons.high_quality,
                  'Hi-Res FLAC',
                  subtitle: 'Up to 24-bit / 96 kHz',
                ),
                AppChoice<String>(
                  'LOSSLESS',
                  Icons.music_note,
                  'FLAC Lossless (Default)',
                  subtitle: 'CD-quality lossless audio',
                ),
                AppChoice<String>(
                  'OPUS_320',
                  Icons.graphic_eq,
                  'Opus 320 kbps',
                  subtitle: 'Compact transparent compressed audio',
                ),
                AppChoice<String>(
                  'MP3_320',
                  Icons.audiotrack,
                  'MP3 320 kbps',
                  subtitle: 'Wide compatibility compressed audio',
                ),
              ],
              onSelected: (next) =>
                  widget.onConfigChanged(config.copyWith(wifiQuality: next)),
            ),
            SettingsChoiceItem<String>(
              icon: Icons.signal_cellular_alt,
              title: 'Mobile Data Audio Quality',
              description:
                  'Preferred quality on cellular networks to save bandwidth and buffer faster.',
              selected: config.mobileQuality,
              enabled: widget.enabled,
              showDivider: false,
              choices: const [
                AppChoice<String>(
                  'LOSSLESS',
                  Icons.music_note,
                  'FLAC Lossless',
                  subtitle: 'Uncompressed lossless over mobile data',
                ),
                AppChoice<String>(
                  'OPUS_320',
                  Icons.graphic_eq,
                  'Opus 320 kbps (Default)',
                  subtitle: 'High quality, smaller cellular footprint',
                ),
                AppChoice<String>(
                  'MP3_320',
                  Icons.audiotrack,
                  'MP3 320 kbps',
                  subtitle: 'Standard high-bitrate compressed audio',
                ),
                AppChoice<String>(
                  'OPUS_128',
                  Icons.data_saver_on_outlined,
                  'Opus 128 kbps',
                  subtitle: 'Maximum data savings & fastest buffering',
                ),
              ],
              onSelected: (next) =>
                  widget.onConfigChanged(config.copyWith(mobileQuality: next)),
            ),
          ],
        ),
        const SettingsSectionHeader(title: 'BYOK AI Curator'),
        SettingsGroup(
          connected: true,
          children: [
            SettingsChoiceItem<AiProviderType>(
              icon: Icons.cloud_outlined,
              title: 'AI Provider',
              description:
                  'Choose local Zero-Key Mode or bring your own free API key.',
              selected: provider,
              enabled: widget.enabled,
              showDivider: provider != AiProviderType.none || !context.isMornye,
              choices: [
                for (final item in AiProviderType.values)
                  AppChoice<AiProviderType>(
                    item,
                    _providerIcon(item),
                    aiProviderDisplayName(item),
                    subtitle: _providerSubtitle(item),
                  ),
              ],
              onSelected: _handleProviderSelected,
            ),
            if (provider == AiProviderType.none)
              _buildZeroKeyNote(context)
            else ...[
              if (presets.isNotEmpty)
                _buildPresetModelRow(context, provider, presets),
              if (provider == AiProviderType.openaiCompatible)
                _AdaptiveSettingsFieldRow(
                  fieldKey: const ValueKey('smart-shuffle-base-url-field'),
                  title: 'API Base URL',
                  formTitle: 'Base URL',
                  hintText: 'https://api.openai.com/v1',
                  controller: _baseUrlController,
                  enabled: widget.enabled,
                  keyboardType: TextInputType.url,
                  onChanged: (value) {
                    setState(() => _testResult = null);
                    widget.onConfigChanged(
                      config.copyWith(aiBaseUrl: value.trim()),
                    );
                  },
                ),
              if (showCustomModel)
                _AdaptiveSettingsFieldRow(
                  fieldKey: const ValueKey('smart-shuffle-custom-model-field'),
                  title: 'Custom Model ID',
                  formTitle: 'Model ID',
                  hintText: 'e.g. gpt-4o-mini or llama3.2',
                  controller: _customModelController,
                  enabled: widget.enabled,
                  onChanged: (value) {
                    setState(() => _testResult = null);
                    widget.onConfigChanged(
                      config.copyWith(aiModel: value.trim()),
                    );
                  },
                ),
              _buildApiKeyAndTestRow(context),
            ],
          ],
        ),
        const SettingsSectionHeader(title: 'Diagnostics'),
        SettingsGroup(
          connected: true,
          children: const [_DebugLogSection()],
        ),
      ],
    );
  }

  Widget _buildDiscoverySliderRow(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final level = widget.config.discoveryLevel.clamp(0.0, 1.0);
    final label = widget.config.discoveryLabel;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        tokens.rowPaddingH,
        tokens.gapSm,
        tokens.rowPaddingH,
        tokens.gapMd,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SliderValueHeader(
            title: 'Discovery & Dilution',
            value: '$label (${(level * 100).round()}%)',
          ),
          AppSlider(
            value: level,
            min: 0.0,
            max: 1.0,
            divisions: 4,
            onChanged: widget.enabled
                ? (next) => widget.onConfigChanged(
                    widget.config.copyWith(discoveryLevel: next),
                  )
                : null,
          ),
          Text(
            'Familiar <-> Balanced <-> Deep Explore. Anchors to the current track vibe while scaling fresh artist discovery.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVerificationPromptRow(
    BuildContext context,
    SmartShuffleConfig config,
    List<String> visibleBlocked,
  ) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final extId in visibleBlocked)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: [
                  AppIcon(
                    Icons.verified_user_outlined,
                    size: 20,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Verification needed: $extId',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          'Skipped until verified once, or permanently skip it.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: widget.enabled
                        ? () {
                            final next = <String>{
                              ...config.ignoredVerificationExtensions,
                              extId,
                            }.toList(growable: false);
                            widget.onConfigChanged(
                              config.copyWith(
                                ignoredVerificationExtensions: next,
                              ),
                            );
                          }
                        : null,
                    child: const Text('Skip'),
                  ),
                  const SizedBox(width: 4),
                  ExpressiveButton(
                    onPressed: widget.enabled
                        ? () async {
                            final ok = await openVerificationAndAwaitGrant(
                              extId,
                              browserMode: widget.verificationBrowserMode,
                            );
                            if (ok) {
                              MornyeTrackResolver.instance
                                  .clearVerificationCooldown(extId);
                              if (mounted) setState(() {});
                            }
                          }
                        : null,
                    child: const Text('Verify Once'),
                  ),
                ],
              ),
            ),
          if (config.ignoredVerificationExtensions.isNotEmpty)
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Permanently skipped: ${config.ignoredVerificationExtensions.join(', ')}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: widget.enabled
                      ? () {
                          for (final id
                              in config.ignoredVerificationExtensions) {
                            MornyeTrackResolver.instance
                                .clearVerificationCooldown(id);
                          }
                          widget.onConfigChanged(
                            config.copyWith(
                              ignoredVerificationExtensions: const <String>[],
                            ),
                          );
                        }
                      : null,
                  child: const Text('Re-enable'),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildCacheUsageRow(BuildContext context) {
    final onClear = widget.enabled && widget.onClearCache != null
        ? _clearCache
        : null;
    final stream = widget.cacheStatsStream;
    if (stream == null) {
      return _CacheUsageCard(
        stats: widget.cacheStats,
        fallbackMaxBytes: widget.config.maxCacheBytes,
        clearing: _clearingCache,
        statusMessage: _cacheStatusMessage,
        onClear: onClear,
      );
    }
    return StreamBuilder<TempCacheStats>(
      stream: stream,
      initialData: widget.cacheStats,
      builder: (context, snapshot) => _CacheUsageCard(
        stats: snapshot.data ?? widget.cacheStats,
        fallbackMaxBytes: widget.config.maxCacheBytes,
        clearing: _clearingCache,
        statusMessage: _cacheStatusMessage,
        onClear: onClear,
      ),
    );
  }

  Widget _buildCacheLimitSliderRow(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final displayMb = (_draftCacheMb ?? _configuredCacheMb().toDouble())
        .round()
        .clamp(_minCacheMb, _maxCacheMb);

    return SettingsSearchTarget(
      label: 'Cache size limit',
      child: Padding(
        padding: settingsRowPadding(
          context,
          EdgeInsets.symmetric(
            horizontal: tokens.rowPaddingH,
            vertical: tokens.rowPaddingV,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            SliderValueHeader(
              title: 'Cache size limit',
              value: '$displayMb MB',
              enabled: widget.enabled,
            ),
            AppSlider(
              key: const ValueKey('smart-shuffle-cache-limit-slider'),
              value: displayMb.toDouble(),
              min: _minCacheMb.toDouble(),
              max: _maxCacheMb.toDouble(),
              label: '$displayMb MB',
              semanticLabel: 'Rolling temp cache size limit',
              semanticFormatterCallback: (value) => '${value.round()} MB',
              onChanged: widget.enabled
                  ? (value) => setState(
                      () => _draftCacheMb = _snapCacheMb(value).toDouble(),
                    )
                  : null,
              onChangeEnd: widget.enabled
                  ? (value) {
                      final mb = _snapCacheMb(value);
                      setState(() => _draftCacheMb = null);
                      widget.onConfigChanged(
                        widget.config.copyWith(maxCacheBytes: mb * _bytesPerMb),
                      );
                    }
                  : null,
            ),
            DefaultTextStyle(
              style: theme.textTheme.bodySmall!.copyWith(
                color: widget.enabled
                    ? colors.onSurfaceVariant
                    : colors.outline,
              ),
              child: Row(
                children: [
                  const Expanded(child: Text('200 MB')),
                  SizedBox(width: tokens.gapMd),
                  const Expanded(
                    child: Text('2048 MB', textAlign: TextAlign.end),
                  ),
                ],
              ),
            ),
            SizedBox(height: tokens.gapSm),
            Text(
              'Default 600 MB. Least recently played temp tracks are evicted automatically once this cap is reached.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildZeroKeyNote(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Padding(
      padding: settingsRowPadding(
        context,
        EdgeInsets.symmetric(
          horizontal: tokens.rowPaddingH,
          vertical: tokens.rowPaddingV,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AppIcon.adaptive(
            Icons.info_outline,
            size: 18,
            color: colors.onSurfaceVariant,
          ),
          SizedBox(width: tokens.gapSm),
          Expanded(
            child: Text(
              'Zero-Key Mode runs locally using listening stats, skip feedback, and public Deezer/ListenBrainz metadata - no API key required.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPresetModelRow(
    BuildContext context,
    AiProviderType provider,
    List<String> presets,
  ) {
    final currentModel = widget.config.aiModel.trim();
    final selectedValue = _customModelSelected
        ? _customModelValue
        : presets.contains(currentModel)
        ? currentModel
        : presets.first;

    if (MornyeSettingsForm.of(context)) {
      final options = <String>[...presets, _customModelValue];
      return SettingsFormChoiceRow(
        title: 'Model',
        labels: <String>[...presets, 'Custom model...'],
        selectedIndex: options.indexOf(selectedValue),
        enabled: widget.enabled,
        onChanged: (index) => _handlePresetModelSelected(options[index]),
      );
    }

    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mornye = context.isMornye;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: EdgeInsets.symmetric(
            horizontal: tokens.rowPaddingH,
            vertical: tokens.rowPaddingVCompact,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Preset Model', style: theme.textTheme.bodyLarge),
              SizedBox(height: tokens.gapSm),
              InputDecorator(
                decoration: InputDecoration(
                  filled: true,
                  fillColor: mornye
                      ? MornyeTheme.controlFill(
                          context,
                          enabled: widget.enabled,
                        )
                      : colors.surfaceContainerHighest.withValues(alpha: 0.45),
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: tokens.gapMd,
                    vertical: tokens.gapXs,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(tokens.radiusControl),
                    borderSide: BorderSide.none,
                  ),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    key: ValueKey(
                      'smart-shuffle-model-dropdown-${provider.name}',
                    ),
                    value: selectedValue,
                    isExpanded: true,
                    borderRadius: BorderRadius.circular(tokens.radiusControl),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colors.onSurface,
                    ),
                    items: [
                      for (final preset in presets)
                        DropdownMenuItem<String>(
                          value: preset,
                          child: Text(preset, overflow: TextOverflow.ellipsis),
                        ),
                      const DropdownMenuItem<String>(
                        value: _customModelValue,
                        child: Text('Custom model...'),
                      ),
                    ],
                    onChanged: !widget.enabled
                        ? null
                        : (value) {
                            if (value != null) {
                              _handlePresetModelSelected(value);
                            }
                          },
                  ),
                ),
              ),
            ],
          ),
        ),
        _MornyeRowDivider(show: mornye && !settingsRowsConnected(context)),
      ],
    );
  }

  Widget _buildApiKeyAndTestRow(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mornye = context.isMornye;
    final form = MornyeSettingsForm.of(context);
    final isOpenAiCompatible =
        widget.config.aiProvider == AiProviderType.openaiCompatible;

    final suffixControls = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AppIconButton(
          tooltip: _obscureApiKey ? 'Show API key' : 'Hide API key',
          icon: AppIcon.adaptive(
            _obscureApiKey
                ? Icons.visibility_outlined
                : Icons.visibility_off_outlined,
            size: 18,
          ),
          onPressed: widget.enabled
              ? () => setState(() => _obscureApiKey = !_obscureApiKey)
              : null,
        ),
        AppIconButton(
          tooltip: 'Paste API key',
          icon: AppIcon.adaptive(
            mornye ? CupertinoIcons.doc_on_doc : Icons.content_paste,
            size: 18,
          ),
          onPressed: widget.enabled ? _pasteApiKey : null,
        ),
        if (_apiKeyController.text.isNotEmpty)
          AppIconButton(
            tooltip: 'Clear API key',
            icon: const AppIcon.adaptive(Icons.clear, size: 18),
            onPressed: widget.enabled
                ? () {
                    _apiKeyController.clear();
                    _updateApiKey('');
                  }
                : null,
          ),
      ],
    );

    final testButton = form
        ? SettingsFormPushButton(
            title: _testingKey ? 'Testing...' : 'Test Key',
            onPressed: _canTestConnection ? _runKeyTest : null,
          )
        : ExpressiveButton(
            tonal: true,
            onPressed: _canTestConnection ? _runKeyTest : null,
            icon: _testingKey
                ? const AppLoadingIndicator(size: 16, strokeWidth: 2)
                : const AppIcon.adaptive(Icons.verified_outlined, size: 18),
            child: Text(_testingKey ? 'Testing...' : 'Test Key'),
          );

    final result = _testResult;
    final statusColor = result != null && result.success
        ? (mornye
              ? CupertinoColors.systemGreen.resolveFrom(context)
              : colors.primary)
        : colors.error;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _AdaptiveSettingsFieldRow(
          fieldKey: const ValueKey('smart-shuffle-api-key-field'),
          title: 'API Key',
          formTitle: 'API Key',
          helperText: isOpenAiCompatible
              ? 'Stored in encrypted local storage. Optional for unauthenticated local endpoints.'
              : 'Stored locally in secure device storage. Never sent anywhere except the chosen provider.',
          hintText: isOpenAiCompatible
              ? 'API key (optional for local servers)'
              : 'Paste API key',
          controller: _apiKeyController,
          enabled: widget.enabled,
          obscureText: _obscureApiKey,
          suffix: suffixControls,
          showDivider: false,
          onChanged: _updateApiKey,
        ),
        Padding(
          padding: settingsRowPadding(
            context,
            EdgeInsets.fromLTRB(
              tokens.rowPaddingH,
              0,
              tokens.rowPaddingH,
              tokens.rowPaddingV,
            ),
          ),
          child: Wrap(
            spacing: tokens.gapMd,
            runSpacing: tokens.gapSm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              testButton,
              if (result != null)
                Semantics(
                  liveRegion: true,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AppIcon.adaptive(
                        result.success
                            ? Icons.check_circle_outline
                            : Icons.error_outline,
                        size: 18,
                        color: statusColor,
                      ),
                      SizedBox(width: tokens.gapXs + 2),
                      Flexible(
                        child: Text(
                          result.message,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: statusColor,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  IconData _providerIcon(AiProviderType provider) => switch (provider) {
    AiProviderType.none => Icons.memory_outlined,
    AiProviderType.gemini => Icons.auto_awesome_outlined,
    AiProviderType.groq => Icons.bolt,
    AiProviderType.openaiCompatible => Icons.dns_outlined,
  };

  String _providerSubtitle(AiProviderType provider) => switch (provider) {
    AiProviderType.none => '100% local taste scoring + public metadata',
    AiProviderType.gemini => 'Google AI Studio free-tier models',
    AiProviderType.groq => 'GroqCloud fast free-tier inference',
    AiProviderType.openaiCompatible => 'Custom base URL & model ID',
  };
}

class _AdaptiveSettingsFieldRow extends StatelessWidget {
  const _AdaptiveSettingsFieldRow({
    required this.fieldKey,
    required this.title,
    required this.formTitle,
    required this.hintText,
    required this.controller,
    required this.enabled,
    required this.onChanged,
    this.helperText,
    this.keyboardType,
    this.obscureText = false,
    this.suffix,
    this.showDivider = true,
  });

  final Key fieldKey;
  final String title;
  final String formTitle;
  final String? helperText;
  final String hintText;
  final TextEditingController controller;
  final bool enabled;
  final TextInputType? keyboardType;
  final bool obscureText;
  final Widget? suffix;
  final bool showDivider;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mornye = context.isMornye;

    if (MornyeSettingsForm.of(context)) {
      return SettingsFormTitledRow(
        title: formTitle,
        enabled: enabled,
        child: suffix != null
            ? TextField(
                key: fieldKey,
                controller: controller,
                enabled: enabled,
                obscureText: obscureText,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                keyboardType: keyboardType,
                decoration: InputDecoration(
                  isDense: true,
                  hintText: hintText,
                  suffixIcon: suffix,
                ),
                onChanged: onChanged,
              )
            : SettingsFormTextField(
                controller: controller,
                hintText: hintText,
                enabled: enabled,
                onSubmitted: onChanged,
              ),
      );
    }

    final Widget input = mornye
        ? CupertinoTextField(
            key: fieldKey,
            controller: controller,
            enabled: enabled,
            obscureText: obscureText,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            keyboardType: keyboardType,
            placeholder: hintText,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: MornyeTheme.controlFill(context, enabled: enabled),
              borderRadius: BorderRadius.circular(tokens.radiusControl),
            ),
            style: theme.textTheme.bodyLarge,
            suffix: suffix,
            onChanged: onChanged,
          )
        : obscureText
        ? TextField(
            key: fieldKey,
            controller: controller,
            enabled: enabled,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            keyboardType: keyboardType,
            decoration: InputDecoration(hintText: hintText, suffixIcon: suffix),
            onChanged: onChanged,
          )
        : AppTextField(
            key: fieldKey,
            controller: controller,
            hint: hintText,
            keyboardType: keyboardType,
            autocorrect: false,
            onChanged: onChanged,
          );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: EdgeInsets.symmetric(
            horizontal: tokens.rowPaddingH,
            vertical: tokens.rowPaddingVCompact,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: theme.textTheme.bodyLarge),
              if (helperText != null) ...[
                SizedBox(height: tokens.gapXs),
                Text(
                  helperText!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
              SizedBox(height: tokens.gapSm),
              input,
            ],
          ),
        ),
        _MornyeRowDivider(
          show: showDivider && mornye && !settingsRowsConnected(context),
        ),
      ],
    );
  }
}

class _CacheUsageCard extends StatelessWidget {
  const _CacheUsageCard({
    required this.stats,
    required this.fallbackMaxBytes,
    required this.clearing,
    required this.statusMessage,
    required this.onClear,
  });

  final TempCacheStats? stats;
  final int fallbackMaxBytes;
  final bool clearing;
  final String? statusMessage;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mornye = context.isMornye;
    final form = MornyeSettingsForm.of(context);

    final usedBytes = stats?.usedBytes ?? 0;
    final maxBytes = (stats != null && stats!.maxBytes > 0)
        ? stats!.maxBytes
        : fallbackMaxBytes;
    final usedMb = usedBytes / _bytesPerMb;
    final maxMb = (maxBytes / _bytesPerMb).round();
    final trackCount = stats?.cachedTrackCount ?? 0;
    final pinnedCount = stats?.pinnedTrackCount ?? 0;
    final ratio = maxBytes <= 0 ? 0.0 : (usedBytes / maxBytes).clamp(0.0, 1.0);
    final trackWord = trackCount == 1 ? 'track' : 'tracks';
    final summary =
        '${usedMb.toStringAsFixed(1)} MB / $maxMb MB - $trackCount cached $trackWord';

    final clearButton = form
        ? SettingsFormPushButton(
            title: clearing ? 'Clearing...' : 'Clear Temp Cache',
            onPressed: clearing ? null : onClear,
          )
        : ExpressiveButton(
            outlined: true,
            onPressed: clearing ? null : onClear,
            icon: clearing
                ? const AppLoadingIndicator(size: 16, strokeWidth: 2)
                : const AppIcon.adaptive(Icons.delete_outline, size: 18),
            child: Text(clearing ? 'Clearing...' : 'Clear Temp Cache'),
          );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: settingsRowPadding(
            context,
            EdgeInsets.symmetric(
              horizontal: tokens.rowPaddingH,
              vertical: tokens.rowPaddingV,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Rolling Cache Usage',
                      style: theme.textTheme.bodyLarge,
                    ),
                  ),
                  if (pinnedCount > 0)
                    Text(
                      '$pinnedCount pinned',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: colors.primary,
                      ),
                    ),
                ],
              ),
              SizedBox(height: tokens.gapXs),
              Text(
                summary,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
              SizedBox(height: tokens.gapSm),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: AppProgressIndicator.linear(
                  value: ratio,
                  minHeight: 8,
                  wavy: false,
                  trackColor: colors.surfaceContainerHighest,
                  color: ratio >= 0.9 ? colors.error : colors.primary,
                  semanticsLabel: 'Temp cache storage usage',
                  semanticsValue: summary,
                ),
              ),
              SizedBox(height: tokens.gapMd),
              Wrap(
                spacing: tokens.gapMd,
                runSpacing: tokens.gapSm,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  clearButton,
                  if (statusMessage != null)
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        statusMessage!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        _MornyeRowDivider(show: mornye && !settingsRowsConnected(context)),
      ],
    );
  }
}

class _DebugLogSection extends StatefulWidget {
  const _DebugLogSection();

  @override
  State<_DebugLogSection> createState() => _DebugLogSectionState();
}

class _DebugLogSectionState extends State<_DebugLogSection> {
  bool _expanded = false;
  bool _copied = false;

  Future<void> _copyLogs() async {
    final text = SmartShuffleDebugLog.instance.exportText();
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copied = true);
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return ValueListenableBuilder<List<String>>(
      valueListenable: SmartShuffleDebugLog.instance.entriesNotifier,
      builder: (context, entries, _) {
        return Padding(
          padding: EdgeInsets.symmetric(
            horizontal: tokens.rowPaddingH,
            vertical: tokens.gapSm,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(tokens.radiusControl),
                onTap: () => setState(() => _expanded = !_expanded),
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: tokens.gapXs),
                  child: Row(
                    children: [
                      AppIcon.adaptive(
                        Icons.terminal_outlined,
                        size: 20,
                        color: scheme.onSurfaceVariant,
                      ),
                      SizedBox(width: tokens.gapMd),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Activity & Debug Log',
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            Text(
                              entries.isEmpty
                                  ? 'No Smart Shuffle events yet'
                                  : '${entries.length} recent event(s)',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      AppIconButton(
                        tooltip: _copied ? 'Copied' : 'Copy debug log',
                        icon: AppIcon.adaptive(
                          _copied ? Icons.check : Icons.content_copy_outlined,
                          size: 18,
                          color: _copied
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                        onPressed: entries.isEmpty ? null : _copyLogs,
                      ),
                      AppIconButton(
                        tooltip: _expanded
                            ? 'Collapse debug log'
                            : 'Expand debug log',
                        icon: AppIcon.adaptive(
                          _expanded ? Icons.expand_less : Icons.expand_more,
                          size: 20,
                          color: scheme.onSurfaceVariant,
                        ),
                        onPressed: () =>
                            setState(() => _expanded = !_expanded),
                      ),
                    ],
                  ),
                ),
              ),
              if (_expanded) ...[
                SizedBox(height: tokens.gapXs),
                Container(
                  constraints: const BoxConstraints(maxHeight: 200),
                  padding: EdgeInsets.all(tokens.gapSm),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLowest,
                    borderRadius: BorderRadius.circular(tokens.radiusControl),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.6),
                    ),
                  ),
                  child: entries.isEmpty
                      ? Text(
                          'Play with Smart Shuffle or generate an AI playlist to see events.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        )
                      : SingleChildScrollView(
                          reverse: true,
                          child: SelectableText(
                            entries.join('\n'),
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                              height: 1.35,
                              color: scheme.onSurface,
                            ),
                          ),
                        ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _MornyeRowDivider extends StatelessWidget {
  const _MornyeRowDivider({required this.show});

  final bool show;

  @override
  Widget build(BuildContext context) {
    if (!show) return const SizedBox.shrink();
    final tokens = context.tokens;
    return Divider(
      height: 1,
      indent: tokens.rowPaddingH,
      endIndent: tokens.rowPaddingH,
      color: Theme.of(context).colorScheme.outlineVariant,
    );
  }
}

class _TagPreferenceRow extends StatelessWidget {
  const _TagPreferenceRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.hintText,
    required this.addTooltip,
    required this.items,
    required this.controller,
    required this.enabled,
    required this.onChanged,
    this.showDivider = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String hintText;
  final String addTooltip;
  final List<String> items;
  final TextEditingController controller;
  final bool enabled;
  final ValueChanged<List<String>> onChanged;
  final bool showDivider;

  void _commitValue() {
    final trimmed = controller.text.trim();
    if (trimmed.isEmpty) return;
    final lower = trimmed.toLowerCase();
    if (items.any((existing) => existing.toLowerCase() == lower)) {
      controller.clear();
      return;
    }
    onChanged(<String>[...items, trimmed]);
    controller.clear();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            tokens.rowPaddingH,
            tokens.gapSm,
            tokens.rowPaddingH,
            tokens.gapMd,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  AppIcon(
                    icon,
                    size: 20,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: theme.textTheme.bodyLarge),
                        Text(
                          subtitle,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: IgnorePointer(
                      ignoring: !enabled,
                      child: Opacity(
                        opacity: enabled ? 1.0 : 0.5,
                        child: AppTextField(
                          controller: controller,
                          hint: hintText,
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _commitValue(),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  AppIconButton(
                    tooltip: addTooltip,
                    onPressed: enabled ? _commitValue : null,
                    icon: const AppIcon(Icons.add, size: 20),
                  ),
                ],
              ),
              if (items.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final item in items)
                      InputChip(
                        label: Text(item),
                        onDeleted: enabled
                            ? () => onChanged(
                                items
                                    .where((existing) => existing != item)
                                    .toList(growable: false),
                              )
                            : null,
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        _MornyeRowDivider(show: showDivider),
      ],
    );
  }
}

/// Standalone Settings page hosting [SmartShuffleSettingsView].
class SmartShuffleSettingsPage extends StatelessWidget {
  const SmartShuffleSettingsPage({
    super.key,
    required this.config,
    required this.onConfigChanged,
    this.cacheStats,
    this.cacheStatsStream,
    this.onClearCache,
    this.onTestConnection,
    this.availableProviders = const <({String id, String name})>[],
    this.verificationBrowserMode = 'in_app_first',
  });

  final SmartShuffleConfig config;
  final ValueChanged<SmartShuffleConfig> onConfigChanged;
  final TempCacheStats? cacheStats;
  final Stream<TempCacheStats>? cacheStatsStream;
  final Future<void> Function()? onClearCache;
  final Future<SmartShuffleKeyTestResult> Function(SmartShuffleConfig config)?
  onTestConnection;
  final List<({String id, String name})> availableProviders;
  final String verificationBrowserMode;

  @override
  Widget build(BuildContext context) {
    return MornyeSettingsTheme(
      child: Scaffold(
        body: CustomScrollView(
          slivers: [
            const AppSliverHeader.page(title: 'Smart Shuffle'),
            SliverToBoxAdapter(
              child: SmartShuffleSettingsView(
                config: config,
                onConfigChanged: onConfigChanged,
                cacheStats: cacheStats,
                cacheStatsStream: cacheStatsStream,
                onClearCache: onClearCache,
                onTestConnection: onTestConnection,
                availableProviders: availableProviders,
                verificationBrowserMode: verificationBrowserMode,
              ),
            ),
            SliverToBoxAdapter(
              child: SizedBox(
                height: MediaQuery.paddingOf(context).bottom + 32,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
