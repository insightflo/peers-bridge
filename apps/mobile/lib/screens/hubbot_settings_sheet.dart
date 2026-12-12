import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/app_sheet.dart';

/// Opens the built-in HubBot AI-brain settings as a modal bottom sheet.
Future<void> showHubBotSettingsSheet(
  BuildContext context,
  HubController controller,
) async {
  try {
    await controller.refreshHubBotConfig();
  } catch (_) {}
  if (!context.mounted) return;
  await showAppModalBottomSheet<void>(
    context: context,
    builder: (_) => HubBotSettingsSheet(controller: controller),
  );
}

/// Three-tab HubBot settings: 구독 인증 / API 키 / 운영 옵션.
///
/// Renders cleanly at `360x640` with `1.3x` text scaling and owns (and always
/// cancels) its auth polling [Timer] plus all text controllers in [dispose].
class HubBotSettingsSheet extends StatefulWidget {
  const HubBotSettingsSheet({super.key, required this.controller});

  final HubController controller;

  @override
  State<HubBotSettingsSheet> createState() => _HubBotSettingsSheetState();
}

/// Built-in subscription / gateway providers used when the hub advertises no
/// dynamic catalog (older hubs) and as a label fallback for server entries.
const _kFallbackAuthProviders = <({String id, String label})>[
  (id: 'chatgpt-sub', label: 'ChatGPT 구독'),
  (id: 'claude-sub', label: 'Claude 구독'),
  (id: 'gemini-sub', label: 'Gemini 구독'),
  (id: 'grok-sub', label: 'Grok 구독'),
  (id: 'ocx-proxy', label: 'OpenCodex (ocx) 로컬 게이트웨이'),
  (id: 'oauth-bearer', label: 'OAuth 토큰 직접 연결'),
];

/// Rich fallback API-key catalog mirroring the broker's `ocx`-inspired list.
/// Used only when the hub does not advertise its own `providers` array.
const _kFallbackApiProviders = <HubBotProviderSpec>[
  HubBotProviderSpec(
    id: 'openai',
    label: 'OpenAI',
    authType: 'api_key',
    baseUrl: 'https://api.openai.com/v1',
    defaultModel: 'gpt-5.2',
  ),
  HubBotProviderSpec(
    id: 'anthropic',
    label: 'Anthropic',
    authType: 'api_key',
    baseUrl: 'https://api.anthropic.com/v1',
    defaultModel: 'claude-sonnet-4.6',
  ),
  HubBotProviderSpec(
    id: 'gemini',
    label: 'Gemini',
    authType: 'api_key',
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    defaultModel: 'gemini-2.5-flash',
  ),
  HubBotProviderSpec(
    id: 'zai',
    label: 'Z.AI · GLM Coding Plan',
    authType: 'api_key',
    baseUrl: 'https://api.z.ai/api/coding/paas/v4',
    defaultModel: 'glm-5.3',
  ),
  HubBotProviderSpec(
    id: 'zhipu-bigmodel',
    label: 'Zhipu BigModel',
    authType: 'api_key',
    baseUrl: 'https://open.bigmodel.cn/api/paas/v4',
    defaultModel: 'glm-4.6',
  ),
  HubBotProviderSpec(
    id: 'xai',
    label: 'xAI Grok',
    authType: 'api_key',
    baseUrl: 'https://api.x.ai/v1',
    defaultModel: 'grok-4',
  ),
  HubBotProviderSpec(
    id: 'deepseek',
    label: 'DeepSeek',
    authType: 'api_key',
    baseUrl: 'https://api.deepseek.com/v1',
    defaultModel: 'deepseek-chat',
  ),
  HubBotProviderSpec(
    id: 'moonshot',
    label: 'Moonshot Kimi',
    authType: 'api_key',
    baseUrl: 'https://api.moonshot.cn/v1',
    defaultModel: 'kimi-k2-0905-preview',
  ),
  HubBotProviderSpec(
    id: 'kimi-coding',
    label: 'Kimi Coding Plan',
    authType: 'api_key',
    baseUrl: 'https://api.kimi.com/coding/v1',
    defaultModel: 'kimi-k2-turbo-preview',
  ),
  HubBotProviderSpec(
    id: 'qwen-cloud',
    label: 'Qwen Cloud',
    authType: 'api_key',
    baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
    defaultModel: 'qwen3-coder-plus',
  ),
  HubBotProviderSpec(
    id: 'minimax',
    label: 'MiniMax',
    authType: 'api_key',
    baseUrl: 'https://api.minimax.io/v1',
    defaultModel: 'MiniMax-M2',
  ),
  HubBotProviderSpec(
    id: 'groq',
    label: 'Groq',
    authType: 'api_key',
    baseUrl: 'https://api.groq.com/openai/v1',
    defaultModel: 'llama-3.3-70b-versatile',
  ),
  HubBotProviderSpec(
    id: 'cerebras',
    label: 'Cerebras',
    authType: 'api_key',
    baseUrl: 'https://api.cerebras.ai/v1',
    defaultModel: 'llama-3.3-70b',
  ),
  HubBotProviderSpec(
    id: 'openrouter',
    label: 'OpenRouter',
    authType: 'api_key',
    baseUrl: 'https://openrouter.ai/api/v1',
    defaultModel: 'openai/gpt-4.1-mini',
  ),
  HubBotProviderSpec(
    id: 'ollama',
    label: 'Ollama / Custom',
    authType: 'api_key',
    baseUrl: 'http://127.0.0.1:11434/v1',
    defaultModel: 'llama3.1',
    requiresBaseUrl: true,
  ),
  HubBotProviderSpec(
    id: 'anthropic-compat',
    label: 'Anthropic 호환 (Custom)',
    authType: 'api_key',
    baseUrl: 'https://api.anthropic.com/v1',
    defaultModel: 'claude-sonnet-4.6',
    requiresBaseUrl: true,
  ),
];

const _kOcxProxyDefaultBaseUrl = 'http://127.0.0.1:8080/v1';
const _kOcxProxyDefaultModel = 'glm-zcode/glm-5.3';

String _normalizeProviderId(String id) {
  final trimmed = id.trim();
  return trimmed == 'openai-compat' ? 'ollama' : trimmed;
}

HubBotProviderSpec? _fallbackApiProvider(String id) {
  for (final spec in _kFallbackApiProviders) {
    if (spec.id == id) return spec;
  }
  return null;
}

class _HubBotSettingsSheetState extends State<HubBotSettingsSheet> {
  static const _pollInterval = Duration(seconds: 2);

  String _tab = 'subscription';

  late final TextEditingController _baseUrlCtrl;
  late final TextEditingController _modelCtrl;
  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _oauthTokenCtrl;
  late final TextEditingController _oauthRefreshUrlCtrl;
  late final TextEditingController _gatewayTokenCtrl;
  late final TextEditingController _systemPromptCtrl;
  late final TextEditingController _codeCtrl;
  late final TextEditingController _stallThresholdCtrl;
  late final TextEditingController _decisionModelCtrl;
  late final TextEditingController _decisionBaseUrlCtrl;
  late final TextEditingController _decisionApiKeyCtrl;

  String _apiProvider = 'openai';
  bool _confirmBeforeAction = true;
  bool _autoWelcome = true;
  bool _proactiveWatchdog = true;

  /// 3-stage decision model mode: `off` | `shadow` | `on`.
  String _decisionMode = 'off';
  String _decisionProvider = 'none';
  double _decisionConfidenceThreshold = 0.70;
  List<HubBotDecisionProviderInfo> _decisionProviders =
      kFallbackHubBotDecisionProviders;
  HubBotDecisionStats _decisionStats = const HubBotDecisionStats.empty();
  HubBotLocalDecisionStatus _localStatus =
      const HubBotLocalDecisionStatus.unavailable();

  /// Provider id the current [_localStatus] probe belongs to (`local-ollaya` or
  /// `local-ollama`); guards against rendering a stale runtime card.
  String _localStatusProvider = 'local-ollama';

  /// Providers already probed in this sheet session; prevents a rebuild loop
  /// when an older hub answers `unavailable`.
  final Set<String> _localStatusTried = <String>{};

  bool _saving = false;
  bool _testing = false;
  bool _resetting = false;
  bool _startingAuth = false;
  bool _polling = false;
  bool _testingDecision = false;
  bool _loadingLocal = false;
  bool _installingLocal = false;
  String _installingModelId = '';

  /// Set when the user types into any text field so background config
  /// refreshes never overwrite their in-progress input.
  bool _userEditedFields = false;

  String? _feedback;
  bool _feedbackIsError = false;

  Timer? _pollTimer;
  HubBotAuthFlow? _flow;
  String _authProvider = 'chatgpt-sub';

  List<HubBotProviderSpec> _providers = const [];
  List<HubBotCliStatus> _cliStatus = const [];

  HubController get _controller => widget.controller;

  bool get _busy =>
      _saving || _testing || _resetting || _startingAuth || _polling;

  @override
  void initState() {
    super.initState();
    _baseUrlCtrl = TextEditingController();
    _modelCtrl = TextEditingController();
    _apiKeyCtrl = TextEditingController();
    _oauthTokenCtrl = TextEditingController();
    _oauthRefreshUrlCtrl = TextEditingController();
    _gatewayTokenCtrl = TextEditingController();
    _systemPromptCtrl = TextEditingController();
    _codeCtrl = TextEditingController();
    _stallThresholdCtrl = TextEditingController();
    _decisionModelCtrl = TextEditingController();
    _decisionBaseUrlCtrl = TextEditingController();
    _decisionApiKeyCtrl = TextEditingController();
    _applyConfig(_controller.hubBotConfig);
    _flow = _controller.hubBotAuthFlow;
    unawaited(_refreshConfig());
    unawaited(_loadSkills());
    _scheduleLocalStatusLoad(_decisionProvider);
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _baseUrlCtrl.dispose();
    _modelCtrl.dispose();
    _apiKeyCtrl.dispose();
    _oauthTokenCtrl.dispose();
    _oauthRefreshUrlCtrl.dispose();
    _gatewayTokenCtrl.dispose();
    _systemPromptCtrl.dispose();
    _codeCtrl.dispose();
    _stallThresholdCtrl.dispose();
    _decisionModelCtrl.dispose();
    _decisionBaseUrlCtrl.dispose();
    _decisionApiKeyCtrl.dispose();
    super.dispose();
  }

  /// API-key providers for the current render pass.
  ///
  /// The server catalog wins whenever it advertises at least one API-key
  /// provider; otherwise the rich built-in fallback catalog is used so older
  /// hubs still expose the full OpenCodex-style provider list.
  List<HubBotProviderSpec> get _apiProviderOptions {
    final fromServer = <String, HubBotProviderSpec>{};
    for (final raw in _providers) {
      final id = _normalizeProviderId(raw.id);
      if (id.isEmpty || raw.authType != 'api_key') continue;
      final fallback = _fallbackApiProvider(id);
      // Keyed by id so legacy aliases that normalize to the same provider (for
      // example `openai-compat` + `ollama`) can never duplicate a menu value.
      fromServer[id] = HubBotProviderSpec(
        id: id,
        label: raw.label.trim().isNotEmpty
            ? raw.label.trim()
            : (fallback?.label ?? id),
        authType: 'api_key',
        baseUrl: raw.baseUrl.trim().isNotEmpty
            ? raw.baseUrl.trim()
            : (fallback?.baseUrl ?? ''),
        defaultModel: raw.defaultModel.trim().isNotEmpty
            ? raw.defaultModel.trim()
            : (fallback?.defaultModel ?? ''),
        requiresBaseUrl:
            raw.requiresBaseUrl || (fallback?.requiresBaseUrl ?? false),
      );
    }
    if (fromServer.isNotEmpty) {
      return List<HubBotProviderSpec>.unmodifiable(fromServer.values);
    }
    return _kFallbackApiProviders;
  }

  /// Subscription / OAuth / local-gateway providers for the current pass.
  List<({String id, String label})> get _authProviderOptions {
    final options = <String, String>{
      for (final provider in _kFallbackAuthProviders)
        provider.id: provider.label,
    };
    for (final raw in _providers) {
      final id = _normalizeProviderId(raw.id);
      if (id.isEmpty || raw.authType == 'api_key') continue;
      if (raw.authType.trim().isEmpty && _fallbackApiProvider(id) != null) {
        continue;
      }
      final label = raw.label.trim();
      options[id] = label.isNotEmpty ? label : (options[id] ?? id);
    }
    return [
      for (final entry in options.entries)
        (id: entry.key, label: entry.value),
    ];
  }

  HubBotProviderSpec _apiProviderSpec(String id) {
    for (final spec in _apiProviderOptions) {
      if (spec.id == id) return spec;
    }
    return _fallbackApiProvider(id) ?? HubBotProviderSpec(id: id);
  }

  /// Keeps [_apiProvider] inside the exactly-rendered dropdown items so
  /// [DropdownButtonFormField] never asserts on a missing value.
  String _safeApiProvider(List<HubBotProviderSpec> options) {
    if (options.isEmpty) return 'openai';
    if (options.any((spec) => spec.id == _apiProvider)) return _apiProvider;
    return options.first.id;
  }

  void _applyOcxProxyDefaults({bool force = false}) {
    if (force || _baseUrlCtrl.text.trim().isEmpty) {
      _baseUrlCtrl.text = _kOcxProxyDefaultBaseUrl;
    }
    if (force || _modelCtrl.text.trim().isEmpty) {
      _modelCtrl.text = _kOcxProxyDefaultModel;
    }
  }

  /// Decision-provider catalog for the current render pass (never empty).
  List<HubBotDecisionProviderInfo> get _decisionProviderOptions {
    final out = <String, HubBotDecisionProviderInfo>{};
    for (final spec in _decisionProviders) {
      final id = spec.id.trim();
      if (id.isEmpty || id == 'none') continue;
      out[id] = spec;
    }
    if (out.isEmpty) {
      for (final spec in kFallbackHubBotDecisionProviders) {
        out[spec.id] = spec;
      }
    }
    return List<HubBotDecisionProviderInfo>.unmodifiable(out.values);
  }

  /// Keeps the decision provider inside the exactly-rendered dropdown items so
  /// [DropdownButtonFormField] never asserts on a missing value.
  String _safeDecisionProvider(List<HubBotDecisionProviderInfo> options) {
    if (options.isEmpty) return 'jev-openrouter';
    if (options.any((spec) => spec.id == _decisionProvider)) {
      return _decisionProvider;
    }
    return options.first.id;
  }

  HubBotDecisionProviderInfo _decisionProviderSpec(String id) {
    for (final spec in _decisionProviderOptions) {
      if (spec.id == id) return spec;
    }
    return HubBotDecisionProviderInfo(id: id);
  }

  /// Provider id persisted on save: `none` while the mode is off, otherwise the
  /// currently rendered dropdown value.
  String _effectiveDecisionProvider() {
    if (_decisionMode == 'off') return _decisionProvider;
    return _safeDecisionProvider(_decisionProviderOptions);
  }

  void _onDecisionProviderChanged(String value) {
    if (!_decisionProviderOptions.any((spec) => spec.id == value)) return;
    final spec = _decisionProviderSpec(value);
    setState(() {
      _decisionProvider = value;
      _decisionModelCtrl.text = spec.defaultModel;
      _decisionBaseUrlCtrl.text = spec.defaultBaseUrl;
    });
    // Both local System-1 runtimes (`local-ollaya`, `local-ollama`) expose the
    // approval-gated install card, so refresh the probe for whichever was picked.
    if (_isLocalDecisionProvider(value)) {
      _scheduleLocalStatusLoad(value, force: true);
    }
  }

  /// `local-ollaya` and `local-ollama` are the approval-gated System-1 runtimes.
  bool _isLocalDecisionProvider(String id) =>
      id == 'local-ollaya' || id == 'local-ollama';

  String _resolveLocalProvider(String provider) {
    final explicit = provider.trim();
    if (explicit.isNotEmpty) return explicit;
    final selected = _decisionProvider.trim();
    return _isLocalDecisionProvider(selected) ? selected : 'local-ollama';
  }

  /// Defers a provider-scoped local status probe to the next frame so it can be
  /// requested straight from `build` without a `setState()`-during-build.
  void _scheduleLocalStatusLoad(String providerId, {bool force = false}) {
    if (!_isLocalDecisionProvider(providerId)) return;
    if (force) _localStatusTried.remove(providerId);
    if (_localStatusTried.contains(providerId)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_localStatusTried.contains(providerId)) return;
      unawaited(_loadLocalStatus(provider: providerId));
    });
  }

  /// Probes the local System-1 runtime; older hubs fail closed to `unavailable`.
  Future<void> _loadLocalStatus({String provider = ''}) async {
    final target = _resolveLocalProvider(provider);
    if (_loadingLocal) return;
    _localStatusTried.add(target);
    setState(() => _loadingLocal = true);
    try {
      final status = await _controller.fetchHubBotLocalDecisionStatus(
        provider: target,
      );
      if (!mounted) return;
      setState(() {
        _localStatus = status;
        _localStatusProvider = target;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _localStatus = HubBotLocalDecisionStatus.unavailable(provider: target);
        _localStatusProvider = target;
      });
    } finally {
      if (mounted) setState(() => _loadingLocal = false);
    }
  }

  Map<String, dynamic> _buildDecisionTestOverride() {
    final override = <String, dynamic>{
      'decision_provider': _effectiveDecisionProvider(),
      'decision_confidence_threshold': _decisionConfidenceThreshold,
    };
    final model = _decisionModelCtrl.text.trim();
    if (model.isNotEmpty) override['decision_model'] = model;
    final baseUrl = _decisionBaseUrlCtrl.text.trim();
    if (baseUrl.isNotEmpty) override['decision_base_url'] = baseUrl;
    final key = _decisionApiKeyCtrl.text.trim();
    if (key.isNotEmpty) override['decision_api_key'] = key;
    return override;
  }

  Future<void> _testDecision() async {
    final s = AppStrings.of(context, _controller);
    setState(() {
      _testingDecision = true;
      _feedback = null;
    });
    try {
      final result = await _controller.testHubBotDecision(
        override: _buildDecisionTestOverride(),
      );
      if (!mounted) return;
      final parts = <String>[
        if (result.provider.trim().isNotEmpty) result.provider.trim(),
        if (result.intent.trim().isNotEmpty) result.intent.trim(),
        if (result.verdict.trim().isNotEmpty) result.verdict.trim(),
        if (result.latencyMs > 0) '${result.latencyMs}ms',
      ];
      final detail = parts.isEmpty ? '' : ' · ${parts.join(' · ')}';
      _setFeedback(
        result.ok
            ? '${result.message.trim().isEmpty ? s.t('디시전 테스트 성공', 'Decision test passed') : result.message}$detail'
            : (result.message.trim().isEmpty
                  ? s.t('디시전 테스트에 실패했습니다.', 'Decision test failed.')
                  : result.message),
        isError: !result.ok,
      );
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _testingDecision = false);
    }
  }

  /// Mandatory explicit approval gate before any local System-1 model install.
  ///
  /// Applies to BOTH `local-ollaya` and `local-ollama`; cancelling sends zero
  /// install requests, confirming sends exactly one with `confirmed: true`.
  Future<void> _confirmInstallLocalModel(
    HubBotLocalDecisionModel model,
    String providerId,
  ) async {
    if (!mounted) return;
    final s = AppStrings.of(context, _controller);
    final runtimeName = providerId == 'local-ollaya' ? 'Ollaya' : 'Ollama';
    final size = model.sizeHint.trim().isEmpty
        ? s.t('약 1.4GB', 'about 1.4GB')
        : model.sizeHint.trim();
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('hubbot-decision-install-confirm-dialog'),
        title: Text(s.t('로컬 모델 설치', 'Install local model')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${model.displayLabel} (${model.id})',
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              s.t('다운로드 용량: $size', 'Download size: $size'),
              style: const TextStyle(fontSize: 12.5),
            ),
            const SizedBox(height: 8),
            Text(
              s.t(
                '허브 서버($runtimeName)에 이 모델을 내려받아 설치합니다. 계속할까요?',
                'This model will be downloaded and installed on the hub server ($runtimeName). Continue?',
              ),
              style: const TextStyle(fontSize: 12, height: 1.35),
            ),
          ],
        ),
        actions: [
          TextButton(
            key: const ValueKey('hubbot-decision-install-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.t('취소', 'Cancel')),
          ),
          FilledButton(
            key: const ValueKey('hubbot-decision-install-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.t('설치', 'Install')),
          ),
        ],
      ),
    );
    if (approved != true) return;
    await _installLocalModel(model, providerId);
  }

  Future<void> _installLocalModel(
    HubBotLocalDecisionModel model,
    String providerId,
  ) async {
    final s = AppStrings.of(context, _controller);
    setState(() {
      _installingLocal = true;
      _installingModelId = model.id;
    });
    try {
      final status = await _controller.installHubBotLocalDecisionModel(
        model.id,
        confirmed: true,
        provider: providerId,
      );
      if (!mounted) return;
      setState(() {
        _localStatus = status;
        _localStatusProvider = providerId;
        _localStatusTried.add(providerId);
      });
      final message = status.activeInstallMessage.trim();
      _setFeedback(
        message.isNotEmpty
            ? message
            : s.t('${model.id} 설치를 시작했습니다.', 'Started installing ${model.id}.'),
        isError:
            status.activeInstallStatus.trim().toLowerCase() == 'error',
      );
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _installingLocal = false;
          _installingModelId = '';
        });
      }
    }
  }

  void _applyConfig(HubBotConfig cfg) {
    _providers = cfg.providers;
    _cliStatus = cfg.cliStatus;
    _confirmBeforeAction = cfg.confirmBeforeAction;
    _autoWelcome = cfg.autoWelcome;
    _proactiveWatchdog = cfg.proactiveWatchdog;
    // Decision-model fields are always mirrored so telemetry and the mode
    // selector stay live even while the user is typing elsewhere.
    _decisionMode = cfg.decisionMode.trim().isEmpty ? 'off' : cfg.decisionMode;
    _decisionProvider = cfg.decisionProvider.trim().isEmpty
        ? 'none'
        : cfg.decisionProvider.trim();
    _decisionConfidenceThreshold = cfg.decisionConfidenceThreshold;
    _decisionProviders = cfg.decisionProviders.isEmpty
        ? kFallbackHubBotDecisionProviders
        : cfg.decisionProviders;
    _decisionStats = cfg.decisionStats;
    final providerId = _normalizeProviderId(cfg.provider);
    final apiOptions = _apiProviderOptions;
    _apiProvider = apiOptions.any((p) => p.id == providerId)
        ? providerId
        : (apiOptions.isEmpty ? 'openai' : apiOptions.first.id);
    final authOptions = _authProviderOptions;
    if (authOptions.any((p) => p.id == providerId)) {
      _authProvider = providerId;
    }
    if (_userEditedFields) return;
    _stallThresholdCtrl.text = '${cfg.stallThresholdMinutes}';
    _baseUrlCtrl.text = cfg.baseUrl;
    _modelCtrl.text = cfg.model;
    if (providerId == 'ocx-proxy') _applyOcxProxyDefaults();
    _systemPromptCtrl.text = cfg.systemPrompt;
    _apiKeyCtrl.clear();
    _oauthTokenCtrl.clear();
    _gatewayTokenCtrl.clear();
    _oauthRefreshUrlCtrl.text = cfg.oauthRefreshUrl;
    _decisionModelCtrl.text = cfg.decisionModel;
    _decisionBaseUrlCtrl.text = cfg.decisionBaseUrl;
    _decisionApiKeyCtrl.clear();
  }

  Future<void> _refreshConfig() async {
    try {
      await _controller.refreshHubBotConfig();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _applyConfig(_controller.hubBotConfig);
      _flow = _controller.hubBotAuthFlow ?? _flow;
    });
    _syncPolling();
  }

  /// Loads the optional built-in skill pack; older hubs return an empty list.
  Future<void> _loadSkills() async {
    try {
      await _controller.loadHubBotSkills();
    } catch (_) {}
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _toggleSkill(HubBotSkill skill, bool enabled) async {
    try {
      await _controller.toggleHubBotSkill(skill.id, enabled);
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
      return;
    }
    if (!mounted) return;
    setState(() {});
  }

  void _setFeedback(String message, {bool isError = false}) {
    if (!mounted) return;
    setState(() {
      _feedback = message;
      _feedbackIsError = isError;
    });
  }

  Future<void> _copy(String value, String label) async {
    final s = AppStrings.of(context, _controller);
    if (value.trim().isEmpty) return;
    await Clipboard.setData(ClipboardData(text: value.trim()));
    _setFeedback(s.t('$label을(를) 복사했습니다.', 'Copied $label.'));
  }

  Future<void> _openUrl(String url) async {
    final s = AppStrings.of(context, _controller);
    if (url.trim().isEmpty) return;
    final ok = await launchUrl(
      Uri.parse(url.trim()),
      mode: LaunchMode.externalApplication,
    );
    if (!ok) {
      _setFeedback(
        s.t('브라우저를 열 수 없습니다. 주소를 복사해 주세요.', 'Could not open browser. Copy the URL instead.'),
        isError: true,
      );
    }
  }

  void _syncPolling() {
    final flow = _flow;
    if (flow == null || !flow.isPending) {
      _pollTimer?.cancel();
      _pollTimer = null;
      return;
    }
    if (_pollTimer != null) return;
    _pollTimer = Timer.periodic(_pollInterval, (_) => _pollAuth());
  }

  Future<void> _startAuth(String provider) async {
    final s = AppStrings.of(context, _controller);
    setState(() {
      _startingAuth = true;
      _authProvider = provider;
      _feedback = null;
    });
    try {
      final flow = await _controller.startHubBotAuth(provider);
      if (!mounted) return;
      setState(() => _flow = flow);
      final label = _authProviderOptions
          .firstWhere(
            (p) => p.id == provider,
            orElse: () => (id: provider, label: provider),
          )
          .label;
      _setFeedback(s.t('$label 인증을 시작했습니다.', 'Started $label authorization.'));
      _syncPolling();
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _startingAuth = false);
    }
  }

  Future<void> _pollAuth() async {
    final flow = _flow;
    if (flow == null || flow.flowId.trim().isEmpty || _polling) return;
    _polling = true;
    try {
      final next = await _controller.fetchHubBotAuthStatus(
        flowId: flow.flowId,
      );
      if (!mounted) return;
      setState(() => _flow = next);
      if (next.authorized) {
        _pollTimer?.cancel();
        _pollTimer = null;
        setState(() {
          _userEditedFields = false;
          _applyConfig(_controller.hubBotConfig);
        });
        _setFeedback(
          AppStrings.of(context, _controller).t(
            '인증이 완료되었습니다. AI 자율 모드로 전환되었습니다.',
            'Authorization complete. Switched to autonomous AI mode.',
          ),
        );
      } else if (next.failed) {
        _pollTimer?.cancel();
        _pollTimer = null;
        _setFeedback(
          next.error.trim().isNotEmpty
              ? next.error
              : AppStrings.of(context, _controller).t(
                  '인증에 실패했습니다.',
                  'Authorization failed.',
                ),
          isError: true,
        );
      }
    } catch (_) {
      // Transient polling failures are expected (network hiccup, hub restart);
      // keep the flow alive and try again on the next tick.
    } finally {
      _polling = false;
    }
  }

  Future<void> _submitCode() async {
    final s = AppStrings.of(context, _controller);
    final flow = _flow;
    final code = _codeCtrl.text.trim();
    if (flow == null || flow.flowId.trim().isEmpty) return;
    if (code.isEmpty) {
      _setFeedback(s.t('인증 코드를 입력해 주세요.', 'Enter the authorization code.'));
      return;
    }
    setState(() => _polling = true);
    try {
      final next = await _controller.submitHubBotAuthCode(flow.flowId, code);
      if (!mounted) return;
      setState(() => _flow = next);
      if (next.authorized) {
        _pollTimer?.cancel();
        _pollTimer = null;
        setState(() {
          _userEditedFields = false;
          _applyConfig(_controller.hubBotConfig);
        });
        _setFeedback(s.t('인증 코드가 확인되었습니다.', 'Authorization code accepted.'));
      } else {
        _setFeedback(
          next.error.trim().isNotEmpty
              ? next.error
              : s.t('아직 인증이 완료되지 않았습니다.', 'Authorization is not complete yet.'),
          isError: !next.authorized,
        );
      }
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _polling = false);
    }
  }

  Future<void> _cancelAuth() async {
    final s = AppStrings.of(context, _controller);
    final flow = _flow;
    if (flow == null || flow.flowId.trim().isEmpty) return;
    try {
      final next = await _controller.cancelHubBotAuth(flow.flowId);
      if (!mounted) return;
      _pollTimer?.cancel();
      _pollTimer = null;
      setState(() => _flow = next);
      _setFeedback(s.t('인증을 취소했습니다.', 'Authorization cancelled.'));
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    }
  }

  Future<void> _signOut() async {
    final s = AppStrings.of(context, _controller);
    final provider = _flow?.provider.trim().isNotEmpty == true
        ? _flow!.provider.trim()
        : _authProvider;
    try {
      await _controller.signOutHubBotAuth(provider);
      if (!mounted) return;
      _pollTimer?.cancel();
      _pollTimer = null;
      setState(() {
        _flow = null;
        _userEditedFields = false;
        _applyConfig(_controller.hubBotConfig);
      });
      _setFeedback(s.t('로그아웃했습니다.', 'Signed out.'));
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    }
  }

  int _stallThresholdMinutes() {
    final parsed = int.tryParse(_stallThresholdCtrl.text.trim());
    if (parsed == null) return 15;
    return parsed.clamp(1, 1440);
  }

  /// Unsaved form values forwarded to `POST /hubbot/test`.
  ///
  /// The broker accepts `overrideConfig` (`provider`, `base_url`, `model`,
  /// `api_key`, `oauth_token`), so 연결 테스트 probes exactly what the user just
  /// typed instead of the persisted server config. Older hubs ignore the extra
  /// payload and fall back to their saved config; an empty map keeps the body a
  /// valid JSON object `{}` (never a bodyless POST).
  Map<String, dynamic> _buildTestOverride() {
    final baseUrl = _baseUrlCtrl.text.trim();
    final model = _modelCtrl.text.trim();
    if (_tab == 'api_key') {
      final override = <String, dynamic>{'provider': _apiProvider};
      if (baseUrl.isNotEmpty) override['base_url'] = baseUrl;
      if (model.isNotEmpty) override['model'] = model;
      final key = _apiKeyCtrl.text.trim();
      if (key.isNotEmpty) override['api_key'] = key;
      return override;
    }
    if (_tab == 'subscription' && _authProvider == 'oauth-bearer') {
      final override = <String, dynamic>{'provider': 'oauth-bearer'};
      if (baseUrl.isNotEmpty) override['base_url'] = baseUrl;
      if (model.isNotEmpty) override['model'] = model;
      final token = _oauthTokenCtrl.text.trim();
      if (token.isNotEmpty) override['oauth_token'] = token;
      return override;
    }
    if (_tab == 'subscription' && _authProvider == 'ocx-proxy') {
      final override = <String, dynamic>{'provider': 'ocx-proxy'};
      if (baseUrl.isNotEmpty) override['base_url'] = baseUrl;
      if (model.isNotEmpty) override['model'] = model;
      final token = _gatewayTokenCtrl.text.trim();
      if (token.isNotEmpty) override['oauth_token'] = token;
      return override;
    }
    return const <String, dynamic>{};
  }

  Future<void> _save() async {
    final s = AppStrings.of(context, _controller);
    setState(() {
      _saving = true;
      _feedback = null;
    });
    try {
      final body = <String, dynamic>{
        'confirm_before_action': _confirmBeforeAction,
        'auto_welcome': _autoWelcome,
        'proactive_watchdog': _proactiveWatchdog,
        'stall_threshold_minutes': _stallThresholdMinutes(),
        'system_prompt_extra': _systemPromptCtrl.text.trim(),
        // Optional 2-tier decision model (`off` | `shadow` | `on`). Older hubs
        // ignore the additive fields and simply keep decision_mode `off`.
        'decision_mode': _decisionMode,
        'decision_enabled': _decisionMode != 'off',
        'decision_provider': _effectiveDecisionProvider(),
        'decision_model': _decisionModelCtrl.text.trim(),
        'decision_base_url': _decisionBaseUrlCtrl.text.trim(),
        'decision_confidence_threshold': _decisionConfidenceThreshold,
      };
      final decisionKey = _decisionApiKeyCtrl.text.trim();
      if (decisionKey.isNotEmpty) body['decision_api_key'] = decisionKey;
      if (_tab == 'api_key') {
        body.addAll({
          'mode': 'autonomous',
          'provider': _apiProvider,
          'auth_type': 'api_key',
          'model': _modelCtrl.text.trim(),
          'base_url': _baseUrlCtrl.text.trim(),
        });
        final key = _apiKeyCtrl.text.trim();
        if (key.isNotEmpty) body['api_key'] = key;
      }
      if (_tab == 'subscription' && _authProvider == 'oauth-bearer') {
        body.addAll({
          'mode': 'autonomous',
          'provider': 'oauth-bearer',
          'auth_type': 'subscription',
          'model': _modelCtrl.text.trim(),
          'base_url': _baseUrlCtrl.text.trim(),
          'oauth_refresh_url': _oauthRefreshUrlCtrl.text.trim(),
        });
        final token = _oauthTokenCtrl.text.trim();
        if (token.isNotEmpty) body['oauth_token'] = token;
      }
      if (_tab == 'subscription' && _authProvider == 'ocx-proxy') {
        _applyOcxProxyDefaults();
        body.addAll({
          'mode': 'autonomous',
          'provider': 'ocx-proxy',
          'auth_type': 'subscription',
          'model': _modelCtrl.text.trim(),
          'base_url': _baseUrlCtrl.text.trim(),
        });
        final token = _gatewayTokenCtrl.text.trim();
        if (token.isNotEmpty) body['oauth_token'] = token;
      }
      final cfg = await _controller.saveHubBotConfig(body);
      if (!mounted) return;
      setState(() {
        _userEditedFields = false;
        _applyConfig(cfg);
      });
      _setFeedback(s.t('허브봇 설정을 저장했습니다.', 'HubBot settings saved.'));
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _test() async {
    final s = AppStrings.of(context, _controller);
    setState(() {
      _testing = true;
      _feedback = null;
    });
    try {
      final result = await _controller.testHubBotConnection(
        override: _buildTestOverride(),
      );
      if (!mounted) return;
      final latency = result.latencyMs > 0 ? ' (${result.latencyMs}ms)' : '';
      _setFeedback(
        result.ok
            ? '${result.message.trim().isEmpty ? s.t('연결 테스트 성공', 'Connection test passed') : result.message}$latency'
            : (result.message.trim().isEmpty
                  ? s.t('연결 테스트에 실패했습니다.', 'Connection test failed.')
                  : result.message),
        isError: !result.ok,
      );
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _reset() async {
    final s = AppStrings.of(context, _controller);
    setState(() {
      _resetting = true;
      _feedback = null;
    });
    try {
      final cfg = await _controller.resetHubBotConfig();
      if (!mounted) return;
      _pollTimer?.cancel();
      _pollTimer = null;
      setState(() {
        _flow = null;
        _userEditedFields = false;
        _applyConfig(cfg);
      });
      _setFeedback(
        s.t('기본 모드(무키)로 초기화했습니다.', 'Reset to built-in keyless mode.'),
      );
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _resetting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final s = AppStrings.of(context, _controller);
    final cs = Theme.of(context).colorScheme;

    return AppSheetSafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.92,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final isCompact = constraints.maxHeight < 360;
            final body = switch (_tab) {
              'api_key' => _buildApiKeyTab(s, cs, isDark),
              'options' => _buildOptionsTab(context, s, cs),
              _ => _buildSubscriptionTab(s, cs, isDark),
            };
            final footer = <Widget>[
              const Divider(height: 14),
              _buildFooterActions(s),
              if (_feedback != null && _feedback!.trim().isNotEmpty) ...[
                const SizedBox(height: 6),
                _buildFeedback(isDark),
              ],
            ];

            // Compact / landscape / split-screen: the whole sheet scrolls so
            // TextFields never collapse to 0px above the soft keyboard.
            if (isCompact) {
              return SingleChildScrollView(
                key: const ValueKey('hubbot-settings-scroll'),
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
                child: Column(
                  key: const ValueKey('hubbot-settings-sheet'),
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildHeader(s, cs),
                    const SizedBox(height: 6),
                    _buildTabs(s),
                    const SizedBox(height: 8),
                    body,
                    ...footer,
                  ],
                ),
              );
            }

            return Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
              child: Column(
                key: const ValueKey('hubbot-settings-sheet'),
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHeader(s, cs),
                  const SizedBox(height: 6),
                  _buildTabs(s),
                  const SizedBox(height: 8),
                  Flexible(
                    child: SingleChildScrollView(
                      key: const ValueKey('hubbot-settings-scroll'),
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: const EdgeInsets.only(bottom: 8),
                      child: body,
                    ),
                  ),
                  ...footer,
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildHeader(AppStrings s, ColorScheme cs) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.t('허브봇 AI 두뇌 설정', 'HubBot AI Brain Settings'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                _controller.hubBotConfig.isAutonomous
                    ? s.t('현재 연결됨 · 저장하면 즉시 반영됩니다', 'Connected · changes apply on save')
                    : s.t('기본 모드(무키)로 동작 중입니다', 'Running in built-in keyless mode'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurface.withValues(alpha: 0.66),
                ),
              ),
            ],
          ),
        ),
        IconButton(
          key: const ValueKey('hubbot-settings-close-btn'),
          tooltip: s.t('닫기', 'Close'),
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          onPressed: () => Navigator.of(context).maybePop(),
          icon: const Icon(Icons.close_rounded, size: 20),
        ),
      ],
    );
  }

  Widget _buildTabs(AppStrings s) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SegmentedButton<String>(
        showSelectedIcon: false,
        style: ButtonStyle(
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.padded,
          minimumSize: WidgetStateProperty.all(const Size(48, 48)),
        ),
        segments: [
          ButtonSegment<String>(
            value: 'subscription',
            label: Text(
              s.t('구독 인증', 'Subscription'),
              key: const ValueKey('hubbot-tab-subscription'),
            ),
          ),
          ButtonSegment<String>(
            value: 'api_key',
            label: Text(
              s.t('API 키', 'API Key'),
              key: const ValueKey('hubbot-tab-api-key'),
            ),
          ),
          ButtonSegment<String>(
            value: 'options',
            label: Text(
              s.t('운영 옵션', 'Options'),
              key: const ValueKey('hubbot-tab-options'),
            ),
          ),
        ],
        selected: {_tab},
        onSelectionChanged: (selection) =>
            setState(() => _tab = selection.first),
      ),
    );
  }

  Widget _buildFooterActions(AppStrings s) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        OutlinedButton.icon(
          key: const ValueKey('hubbot-test-btn'),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(48, 48),
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _busy ? null : _test,
          icon: const Icon(Icons.network_check_rounded, size: 17),
          label: Text(s.t('연결 테스트', 'Test')),
        ),
        OutlinedButton.icon(
          key: const ValueKey('hubbot-reset-btn'),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(48, 48),
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _busy ? null : _reset,
          icon: const Icon(Icons.restart_alt_rounded, size: 17),
          label: Text(s.t('초기화', 'Reset')),
        ),
        FilledButton.icon(
          key: const ValueKey('hubbot-save-btn'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _busy ? null : _save,
          icon: const Icon(Icons.save_outlined, size: 17),
          label: Text(s.t('저장', 'Save')),
        ),
      ],
    );
  }

  Widget _buildFeedback(bool isDark) {
    return Semantics(
      liveRegion: true,
      child: Text(
        _feedback!,
        key: const ValueKey('hubbot-feedback'),
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: _feedbackIsError
              ? (isDark ? AppColors.rose : AppColors.roseLightText)
              : (isDark
                    ? AppColors.primaryText
                    : AppColors.emeraldLightText),
        ),
      ),
    );
  }

  Widget _buildSubscriptionTab(
    AppStrings s,
    ColorScheme cs,
    bool isDark,
  ) {
    final flow = _flow;
    final accent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    return Column(
      key: const ValueKey('hubbot-pane-subscription'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          s.t(
            'ChatGPT·Claude·Gemini·Grok 구독을 그대로 연결하거나 OAuth 토큰, 로컬 OpenCodex 게이트웨이를 직접 연결할 수 있습니다.',
            'Reuse a ChatGPT, Claude, Gemini or Grok subscription, or connect an OAuth token or a local OpenCodex gateway.',
          ),
          style: TextStyle(
            fontSize: 12,
            height: 1.35,
            color: cs.onSurface.withValues(alpha: 0.72),
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final provider in _authProviderOptions)
              ChoiceChip(
                key: ValueKey('hubbot-auth-provider-${provider.id}'),
                visualDensity: VisualDensity.standard,
                materialTapTargetSize: MaterialTapTargetSize.padded,
                label: Text(provider.label),
                selected: _authProvider == provider.id,
                onSelected: _busy
                    ? null
                    : (_) {
                        // Direct OAuth-bearer tokens and the local OpenCodex
                        // gateway are configured inline instead of starting a
                        // device-code flow.
                        if (provider.id == 'oauth-bearer' ||
                            provider.id == 'ocx-proxy') {
                          setState(() {
                            final wasSelected = _authProvider == provider.id;
                            _authProvider = provider.id;
                            if (provider.id == 'ocx-proxy') {
                              _applyOcxProxyDefaults(force: !wasSelected);
                            }
                          });
                          return;
                        }
                        _startAuth(provider.id);
                      },
              ),
          ],
        ),
        if (_authProvider == 'ocx-proxy') ...[
          const SizedBox(height: 12),
          Container(
            key: const ValueKey('hubbot-ocx-proxy-form'),
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.onSurface.withValues(alpha: 0.04),
              // Concentric: outer = inner (AppRadius.md fields) + padding + border.
              borderRadius: BorderRadius.circular(
                AppRadius.concentric(AppRadius.md, padding: 12),
              ),
              border: Border.all(
                color: cs.onSurface.withValues(alpha: 0.12),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.t(
                    '로컬 OpenCodex 게이트웨이 주소와 모델을 지정합니다. 구독 인증은 게이트웨이가 대신 처리합니다.',
                    'Point HubBot at your local OpenCodex gateway; it handles subscription auth.',
                  ),
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.35,
                    color: cs.onSurface.withValues(alpha: 0.72),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('hubbot-ocx-proxy-base-url-field'),
                  controller: _baseUrlCtrl,
                  enabled: !_busy,
                  keyboardType: TextInputType.url,
                  scrollPadding: const EdgeInsets.only(bottom: 72),
                  onChanged: (_) => _userEditedFields = true,
                  decoration: InputDecoration(
                    labelText: s.t('게이트웨이 Base URL', 'Gateway base URL'),
                    hintText: _kOcxProxyDefaultBaseUrl,
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('hubbot-ocx-proxy-model-field'),
                  controller: _modelCtrl,
                  enabled: !_busy,
                  scrollPadding: const EdgeInsets.only(bottom: 72),
                  onChanged: (_) => _userEditedFields = true,
                  decoration: InputDecoration(
                    labelText: s.t('모델', 'Model'),
                    hintText: _kOcxProxyDefaultModel,
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('hubbot-ocx-proxy-token-field'),
                  controller: _gatewayTokenCtrl,
                  enabled: !_busy,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  scrollPadding: const EdgeInsets.only(bottom: 72),
                  onChanged: (_) => _userEditedFields = true,
                  decoration: InputDecoration(
                    labelText: s.t('Bearer 토큰 (선택)', 'Bearer token (optional)'),
                    hintText: 'ocx-...',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  s.t(
                    '토큰을 비워 저장하면 게이트웨이의 기존 인증을 그대로 사용합니다.',
                    'Leave the token empty to reuse the gateway\'s existing auth.',
                  ),
                  style: TextStyle(
                    fontSize: 11,
                    color: cs.onSurface.withValues(alpha: 0.62),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (_authProvider == 'oauth-bearer') ...[
          const SizedBox(height: 12),
          Container(
            key: const ValueKey('hubbot-oauth-bearer-form'),
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.onSurface.withValues(alpha: 0.04),
              // Concentric: outer = inner (AppRadius.md fields) + padding + border.
              borderRadius: BorderRadius.circular(
                AppRadius.concentric(AppRadius.md, padding: 12),
              ),
              border: Border.all(
                color: cs.onSurface.withValues(alpha: 0.12),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.t(
                    'OAuth 액세스 토큰과 갱신 주소를 직접 저장합니다.',
                    'Store an OAuth access token and refresh URL directly.',
                  ),
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.35,
                    color: cs.onSurface.withValues(alpha: 0.72),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('hubbot-oauth-token-field'),
                  controller: _oauthTokenCtrl,
                  enabled: !_busy,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  scrollPadding: const EdgeInsets.only(bottom: 72),
                  onChanged: (_) => _userEditedFields = true,
                  decoration: InputDecoration(
                    labelText: s.t('OAuth 액세스 토큰', 'OAuth access token'),
                    hintText: _controller.hubBotConfig.oauthTokenHint
                            .trim()
                            .isNotEmpty
                        ? s.t(
                            '저장됨: ${_controller.hubBotConfig.oauthTokenHint}',
                            'Saved: ${_controller.hubBotConfig.oauthTokenHint}',
                          )
                        : 'ya29...',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('hubbot-oauth-refresh-url-field'),
                  controller: _oauthRefreshUrlCtrl,
                  enabled: !_busy,
                  keyboardType: TextInputType.url,
                  scrollPadding: const EdgeInsets.only(bottom: 72),
                  onChanged: (_) => _userEditedFields = true,
                  decoration: InputDecoration(
                    labelText: s.t(
                      'OAuth 갱신 주소 (선택)',
                      'OAuth refresh URL (optional)',
                    ),
                    hintText: 'https://oauth2.googleapis.com/token',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('hubbot-oauth-base-url-field'),
                  controller: _baseUrlCtrl,
                  enabled: !_busy,
                  keyboardType: TextInputType.url,
                  scrollPadding: const EdgeInsets.only(bottom: 72),
                  onChanged: (_) => _userEditedFields = true,
                  decoration: InputDecoration(
                    labelText: s.t('Base URL (선택)', 'Base URL (optional)'),
                    hintText: 'https://api.openai.com/v1',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('hubbot-oauth-model-field'),
                  controller: _modelCtrl,
                  enabled: !_busy,
                  scrollPadding: const EdgeInsets.only(bottom: 72),
                  onChanged: (_) => _userEditedFields = true,
                  decoration: InputDecoration(
                    labelText: s.t('모델', 'Model'),
                    hintText: 'gpt-5.2',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  s.t(
                    '토큰을 비워 저장하면 기존 토큰을 유지합니다.',
                    'Leave the token empty to keep the existing token.',
                  ),
                  style: TextStyle(
                    fontSize: 11,
                    color: cs.onSurface.withValues(alpha: 0.62),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        _sectionTitle(s.t('감지된 CLI 상태', 'Detected CLI status'), cs),
        const SizedBox(height: 6),
        if (_cliStatus.isEmpty)
          Text(
            s.t('감지된 구독 CLI가 없습니다.', 'No subscription CLI detected.'),
            style: TextStyle(
              fontSize: 12,
              color: cs.onSurface.withValues(alpha: 0.66),
            ),
          )
        else
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final cli in _cliStatus)
                Container(
                  key: ValueKey('hubbot-cli-status-${cli.id}'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: cs.onSurface.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    border: Border.all(
                      color: cs.onSurface.withValues(alpha: 0.12),
                    ),
                  ),
                  child: Text(
                    '${cli.displayLabel} · ${cli.statusLabel}',
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
            ],
          ),
        if (flow != null) ...[
          const SizedBox(height: 12),
          Container(
            key: const ValueKey('hubbot-auth-flow-card'),
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: isDark ? 0.12 : 0.08),
              // Concentric: wraps AppRadius.md buttons/pills at 12dp inset.
              borderRadius: BorderRadius.circular(
                AppRadius.concentric(AppRadius.md, padding: 12),
              ),
              border: Border.all(color: accent.withValues(alpha: 0.34)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    _statusChip(
                      flow.authorized
                          ? s.t('인증 완료', 'Authorized')
                          : flow.failed
                          ? s.t('인증 실패', 'Failed')
                          : s.t('인증 대기', 'Waiting'),
                      flow.authorized
                          ? AppColors.emerald
                          : flow.failed
                          ? AppColors.rose
                          : AppColors.amber,
                    ),
                    if (flow.provider.trim().isNotEmpty)
                      _statusChip(flow.provider, AppColors.violet),
                  ],
                ),
                if (flow.verificationUrl.trim().isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    s.t('아래 주소를 브라우저에서 여세요', 'Open this URL in your browser'),
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 3),
                  SelectableText(
                    flow.verificationUrl,
                    key: const ValueKey('hubbot-auth-url'),
                    style: TextStyle(
                      fontSize: 12,
                      color: isDark
                          ? AppColors.primaryText
                          : AppColors.chatUnreadLight,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        key: const ValueKey('hubbot-open-auth-url-btn'),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(48, 48),
                          tapTargetSize: MaterialTapTargetSize.padded,
                        ),
                        onPressed: () => _openUrl(flow.verificationUrl),
                        icon: const Icon(Icons.open_in_new_rounded, size: 16),
                        label: Text(s.t('주소 열기', 'Open URL')),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('hubbot-copy-auth-url-btn'),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(48, 48),
                          tapTargetSize: MaterialTapTargetSize.padded,
                        ),
                        onPressed: () => _copy(
                          flow.verificationUrl,
                          s.t('인증 주소', 'authorization URL'),
                        ),
                        icon: const Icon(Icons.copy_rounded, size: 16),
                        label: Text(s.t('주소 복사', 'Copy URL')),
                      ),
                    ],
                  ),
                ],
                if (flow.userCode.trim().isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    s.t('일회용 코드', 'One-time code'),
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      Expanded(
                        child: SelectableText(
                          flow.userCode,
                          key: const ValueKey('hubbot-auth-user-code'),
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 1.4,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('hubbot-copy-user-code-btn'),
                        tooltip: s.t('코드 복사', 'Copy code'),
                        constraints: const BoxConstraints(
                          minWidth: 48,
                          minHeight: 48,
                        ),
                        onPressed: () => _copy(
                          flow.userCode,
                          s.t('일회용 코드', 'one-time code'),
                        ),
                        icon: const Icon(Icons.copy_rounded, size: 18),
                      ),
                    ],
                  ),
                ],
                if (flow.needsCodeInput && !flow.authorized) ...[
                  const SizedBox(height: 10),
                  TextField(
                    key: const ValueKey('hubbot-auth-code-field'),
                    controller: _codeCtrl,
                    enabled: !_busy,
                    textInputAction: TextInputAction.done,
                    scrollPadding: const EdgeInsets.only(bottom: 72),
                    onSubmitted: (_) => _submitCode(),
                    decoration: InputDecoration(
                      labelText: s.t('인증 코드 붙여넣기', 'Paste authorization code'),
                      hintText: s.t('브라우저에 표시된 코드', 'Code shown in browser'),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.icon(
                    key: const ValueKey('hubbot-submit-code-btn'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: _polling ? null : _submitCode,
                    icon: const Icon(Icons.check_rounded, size: 17),
                    label: Text(s.t('코드 확인', 'Submit code')),
                  ),
                ],
                if (flow.error.trim().isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    flow.error,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: isDark
                          ? AppColors.rose
                          : AppColors.roseLightText,
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton.icon(
                      key: const ValueKey('hubbot-cancel-auth-btn'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: _busy ? null : _cancelAuth,
                      icon: const Icon(Icons.close_rounded, size: 16),
                      label: Text(s.t('인증 취소', 'Cancel')),
                    ),
                    TextButton.icon(
                      key: const ValueKey('hubbot-signout-btn'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: _busy ? null : _signOut,
                      icon: const Icon(Icons.logout_rounded, size: 16),
                      label: Text(s.t('로그아웃', 'Sign out')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildApiKeyTab(AppStrings s, ColorScheme cs, bool isDark) {
    final providerSpecs = _apiProviderOptions;
    final selectedProvider = _safeApiProvider(providerSpecs);
    return Column(
      key: const ValueKey('hubbot-pane-api-key'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          s.t(
            'API 키 방식은 서버에 키를 저장하고 모델을 직접 호출합니다.',
            'API-key mode stores the key on the hub and calls the model directly.',
          ),
          style: TextStyle(
            fontSize: 12,
            height: 1.35,
            color: cs.onSurface.withValues(alpha: 0.72),
          ),
        ),
        const SizedBox(height: 10),
        DropdownButtonFormField<String>(
          key: const ValueKey('hubbot-api-provider-dropdown'),
          initialValue: selectedProvider,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: s.t('제공자', 'Provider'),
            isDense: true,
          ),
          items: [
            for (final spec in providerSpecs)
              DropdownMenuItem<String>(
                value: spec.id,
                child: Text(
                  spec.displayLabel,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: _busy
              ? null
              : (value) {
                  if (value == null) return;
                  // Ignore stale selections from a catalog that just changed.
                  if (!providerSpecs.any((spec) => spec.id == value)) return;
                  setState(() {
                    _apiProvider = value;
                    final spec = _apiProviderSpec(value);
                    _baseUrlCtrl.text = spec.baseUrl;
                    _modelCtrl.text = spec.defaultModel;
                  });
                },
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('hubbot-base-url-field'),
          controller: _baseUrlCtrl,
          enabled: !_busy,
          keyboardType: TextInputType.url,
          scrollPadding: const EdgeInsets.only(bottom: 72),
          onChanged: (_) => _userEditedFields = true,
          decoration: InputDecoration(
            labelText: s.t('Base URL (선택)', 'Base URL (optional)'),
            hintText: 'https://api.openai.com/v1',
            isDense: true,
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('hubbot-model-field'),
          controller: _modelCtrl,
          enabled: !_busy,
          scrollPadding: const EdgeInsets.only(bottom: 72),
          onChanged: (_) => _userEditedFields = true,
          decoration: InputDecoration(
            labelText: s.t('모델', 'Model'),
            hintText: 'gpt-5.2',
            isDense: true,
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('hubbot-api-key-field'),
          controller: _apiKeyCtrl,
          enabled: !_busy,
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          scrollPadding: const EdgeInsets.only(bottom: 72),
          onChanged: (_) => _userEditedFields = true,
          decoration: InputDecoration(
            labelText: s.t('API 키', 'API key'),
            hintText: _controller.hubBotConfig.apiKeyHint.trim().isNotEmpty
                ? s.t(
                    '저장됨: ${_controller.hubBotConfig.apiKeyHint}',
                    'Saved: ${_controller.hubBotConfig.apiKeyHint}',
                  )
                : s.t('sk-...', 'sk-...'),
            isDense: true,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          s.t(
            '키를 비워 저장하면 기존 키를 유지합니다.',
            'Leave the key empty to keep the existing key.',
          ),
          style: TextStyle(
            fontSize: 11,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
      ],
    );
  }

  Widget _buildOptionsTab(
    BuildContext context,
    AppStrings s,
    ColorScheme cs,
  ) {
    final skills = _controller.hubBotSkills;
    final defaultGuidelines = _controller.hubBotConfig.defaultGuidelines;
    return Column(
      key: const ValueKey('hubbot-pane-options'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (skills.isNotEmpty) ...[
          _sectionTitle(s.t('기본 탑재 스킬', 'Built-in skills'), cs),
          const SizedBox(height: 2),
          Text(
            s.t(
              '허브봇이 따르는 운영 규율을 켜고 끕니다.',
              'Toggle the operating disciplines HubBot follows.',
            ),
            style: TextStyle(
              fontSize: 11,
              color: cs.onSurface.withValues(alpha: 0.62),
            ),
          ),
          const SizedBox(height: 2),
          for (final skill in skills)
            SwitchListTile(
              key: ValueKey('hubbot-skill-${skill.id}-switch'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              visualDensity: VisualDensity.compact,
              title: Text(
                skill.label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 2),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (skill.license.trim().isNotEmpty)
                        _statusChip(
                          skill.license.trim(),
                          AppColors.violet,
                        ),
                      if (skill.category.trim().isNotEmpty)
                        _statusChip(
                          skill.category.trim(),
                          AppColors.emerald,
                        ),
                    ],
                  ),
                  if (skill.summary.trim().isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      skill.summary.trim(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11.5, height: 1.3),
                    ),
                  ],
                ],
              ),
              value: skill.enabled,
              onChanged: _busy
                  ? null
                  : (value) => _toggleSkill(skill, value),
            ),
          const Divider(height: 18),
        ],
        _buildDecisionCard(s, cs, context),
        const SizedBox(height: 12),
        SwitchListTile(
          key: const ValueKey('hubbot-confirm-before-action-switch'),
          contentPadding: EdgeInsets.zero,
          title: Text(
            s.t('실행 전 확인 받기', 'Confirm before actions'),
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            s.t(
              '봇·업무·설정을 바꾸기 전에 먼저 확인을 요청합니다.',
              'Ask for confirmation before changing bots, tasks or settings.',
            ),
            style: const TextStyle(fontSize: 11.5),
          ),
          value: _confirmBeforeAction,
          onChanged: _busy
              ? null
              : (value) => setState(() => _confirmBeforeAction = value),
        ),
        SwitchListTile(
          key: const ValueKey('hubbot-auto-welcome-switch'),
          contentPadding: EdgeInsets.zero,
          title: Text(
            s.t('첫 진입 자동 환영', 'Auto welcome on first open'),
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            s.t(
              '허브봇 방을 처음 열 때 선택지 안내를 자동으로 보여줍니다.',
              'Show onboarding choices automatically when the HubBot room opens.',
            ),
            style: const TextStyle(fontSize: 11.5),
          ),
          value: _autoWelcome,
          onChanged: _busy
              ? null
              : (value) => setState(() => _autoWelcome = value),
        ),
        const SizedBox(height: 8),
        SwitchListTile(
          key: const ValueKey('hubbot-proactive-watchdog-switch'),
          contentPadding: EdgeInsets.zero,
          title: Text(
            s.t('능동 멈춤·장애 감지', 'Proactive stall & failure watchdog'),
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            s.t(
              '작업이 멈추거나 봇이 저하되면 허브봇이 먼저 점검합니다.',
              'HubBot checks in when tasks stall or bots degrade.',
            ),
            style: const TextStyle(fontSize: 11.5),
          ),
          value: _proactiveWatchdog,
          onChanged: _busy
              ? null
              : (value) => setState(() => _proactiveWatchdog = value),
        ),
        TextField(
          key: const ValueKey('hubbot-stall-threshold-field'),
          controller: _stallThresholdCtrl,
          enabled: !_busy,
          keyboardType: TextInputType.number,
          scrollPadding: const EdgeInsets.only(bottom: 72),
          onChanged: (_) => _userEditedFields = true,
          decoration: InputDecoration(
            labelText: s.t('멈춤 감지 기준 (분)', 'Stall threshold (minutes)'),
            hintText: '15',
            helperText: s.t(
              '이 시간 동안 움직임이 없으면 멈춤으로 봅니다.',
              'Flag a task as stalled after this much inactivity.',
            ),
            isDense: true,
          ),
        ),
        const SizedBox(height: 8),
        if (defaultGuidelines.isNotEmpty) ...[
          _buildDefaultGuidelinesCard(defaultGuidelines, s, cs, context),
          const SizedBox(height: 10),
        ],
        TextField(
          key: const ValueKey('hubbot-system-prompt-field'),
          controller: _systemPromptCtrl,
          enabled: !_busy,
          minLines: 3,
          maxLines: 6,
          scrollPadding: const EdgeInsets.only(bottom: 72),
          onChanged: (_) => _userEditedFields = true,
          decoration: InputDecoration(
            labelText: s.t('사용자 지정 시스템 지시', 'Custom system instruction'),
            hintText: s.t(
              '허브봇이 항상 따를 말투·규칙을 적어 주세요.',
              'Describe tone and rules HubBot should always follow.',
            ),
            alignLabelWithHint: true,
            isDense: true,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          s.t(
            '저장 후 새 메시지부터 바로 적용됩니다.',
            'Applies to new messages right after saving.',
          ),
          style: TextStyle(
            fontSize: 11,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
      ],
    );
  }

  /// Compact "빠른 판단(디시전) 모델 (선택)" card inside the 운영 옵션 pane.
  ///
  /// Zero-chrome: the 3-stage mode selector always shows, the provider form only
  /// reveals when the mode is `shadow`/`on`, and observed telemetry appears only
  /// once the hub reports calls. Everything uses [Wrap]/`isExpanded` so the card
  /// never overflows at `360x640` with `1.3x` text scaling.
  Widget _buildDecisionCard(
    AppStrings s,
    ColorScheme cs,
    BuildContext context,
  ) {
    final options = _decisionProviderOptions;
    final providerId = _safeDecisionProvider(options);
    final spec = _decisionProviderSpec(providerId);
    final decisionKeyHint = _controller.hubBotConfig.decisionApiKeyHint.trim();
    final modeHint = switch (_decisionMode) {
      'shadow' => s.t(
        '관찰: 응답 변경 없이 속도·절감만 측정',
        'Shadow: measure latency and savings without changing replies',
      ),
      'on' => s.t(
        '적용: 빠른 분류로 즉시 응답·토큰 절약',
        'On: fast classification for instant replies and token savings',
      ),
      _ => s.t(
        '끄기: 허브봇은 지금처럼 기본 응답만 사용합니다.',
        'Off: HubBot keeps using the standard reply path only.',
      ),
    };
    return Container(
      key: const ValueKey('hubbot-decision-card'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        // Concentric: wraps AppRadius.md inputs/controls at a 12dp inset.
        borderRadius: BorderRadius.circular(
          AppRadius.concentric(AppRadius.md, padding: 12),
        ),
        border: Border.all(
          color: cs.onSurface.withValues(alpha: 0.10),
          width: 0.8,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            s.t(
              '빠른 판단(디시전) 모델 (선택)',
              'Fast decision model (optional)',
            ),
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              height: 1.25,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            modeHint,
            style: TextStyle(
              fontSize: 11,
              height: 1.35,
              color: cs.onSurface.withValues(alpha: 0.68),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            key: const ValueKey('hubbot-decision-mode-selector'),
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final mode in <({String id, String label})>[
                (id: 'off', label: s.t('끄기', 'Off')),
                (id: 'shadow', label: s.t('관찰', 'Shadow')),
                (id: 'on', label: s.t('적용', 'On')),
              ])
                ChoiceChip(
                  key: ValueKey('hubbot-decision-mode-${mode.id}'),
                  label: Text(mode.label),
                  selected: _decisionMode == mode.id,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                  onSelected: _busy
                      ? null
                      : (_) => setState(() => _decisionMode = mode.id),
                ),
            ],
          ),
          if (!_decisionStats.isEmpty) ...[
            const SizedBox(height: 8),
            _buildDecisionStatsBanner(s, cs),
          ],
          if (_decisionMode != 'off') ...[
            const SizedBox(height: 10),
            DropdownButtonFormField<String>(
              key: const ValueKey('hubbot-decision-provider-dropdown'),
              initialValue: providerId,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: s.t('빠른 판단 모델', 'Decision model provider'),
                isDense: true,
              ),
              items: [
                for (final option in options)
                  DropdownMenuItem<String>(
                    value: option.id,
                    child: Text(
                      option.displayLabel,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (value) {
                      if (value == null) return;
                      _onDecisionProviderChanged(value);
                    },
            ),
            const SizedBox(height: 4),
            Text(
              spec.capabilityNote,
              key: const ValueKey('hubbot-decision-provider-note'),
              style: TextStyle(
                fontSize: 11,
                color: cs.onSurface.withValues(alpha: 0.62),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('hubbot-decision-model-field'),
              controller: _decisionModelCtrl,
              enabled: !_busy,
              scrollPadding: const EdgeInsets.only(bottom: 72),
              onChanged: (_) => _userEditedFields = true,
              decoration: InputDecoration(
                labelText: s.t('모델', 'Model'),
                hintText: spec.defaultModel.trim().isEmpty
                    ? 'typesafe/jev-1.14'
                    : spec.defaultModel,
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('hubbot-decision-base-url-field'),
              controller: _decisionBaseUrlCtrl,
              enabled: !_busy,
              keyboardType: TextInputType.url,
              scrollPadding: const EdgeInsets.only(bottom: 72),
              onChanged: (_) => _userEditedFields = true,
              decoration: InputDecoration(
                labelText: s.t('Base URL (선택)', 'Base URL (optional)'),
                hintText: spec.defaultBaseUrl.trim().isEmpty
                    ? 'https://api.openai.com/v1'
                    : spec.defaultBaseUrl,
                isDense: true,
              ),
            ),
            if (spec.requiresApiKey) ...[
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('hubbot-decision-api-key-field'),
                controller: _decisionApiKeyCtrl,
                enabled: !_busy,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                scrollPadding: const EdgeInsets.only(bottom: 72),
                onChanged: (_) => _userEditedFields = true,
                decoration: InputDecoration(
                  labelText: s.t('디시전 API 키', 'Decision API key'),
                  hintText: decisionKeyHint.isNotEmpty
                      ? s.t(
                          '저장됨: $decisionKeyHint',
                          'Saved: $decisionKeyHint',
                        )
                      : s.t('비우면 기존 키 유지', 'Leave empty to keep the key'),
                  isDense: true,
                ),
              ),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton.icon(
                  key: const ValueKey('hubbot-decision-test-btn'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  onPressed: _busy || _testingDecision ? null : _testDecision,
                  icon: const Icon(Icons.bolt_rounded, size: 17),
                  label: Text(s.t('디시전 테스트', 'Test decision')),
                ),
              ],
            ),
            if (_isLocalDecisionProvider(providerId)) ...[
              const SizedBox(height: 10),
              _buildLocalDecisionCard(s, cs, providerId),
            ],
          ],
        ],
      ),
    );
  }

  /// Compact observed-stats banner (`decision_stats`).
  Widget _buildDecisionStatsBanner(AppStrings s, ColorScheme cs) {
    final stats = _decisionStats;
    return Container(
      key: const ValueKey('hubbot-decision-stats-banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: cs.onSurface.withValues(alpha: 0.10)),
      ),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          _statusChip(
            s.t('호출 ${stats.totalCalls}', 'Calls ${stats.totalCalls}'),
            AppColors.violet,
          ),
          _statusChip(
            s.t(
              '즉시 응답 ${stats.fastPathHits}',
              'Fast-path ${stats.fastPathHits}',
            ),
            AppColors.emerald,
          ),
          if (stats.avgLatencyMs > 0)
            _statusChip(
              s.t(
                '평균 ${stats.avgLatencyMs}ms',
                'Avg ${stats.avgLatencyMs}ms',
              ),
              AppColors.teal,
            ),
          if (stats.estimatedTokensSaved > 0)
            _statusChip(
              s.t(
                '절감 토큰 ~${stats.estimatedTokensSaved}',
                '~${stats.estimatedTokensSaved} tokens saved',
              ),
              AppColors.amber,
            ),
        ],
      ),
    );
  }

  /// Local System-1 model card (`local-ollaya` / `local-ollama`) with the
  /// mandatory approval-gated install flow.
  Widget _buildLocalDecisionCard(
    AppStrings s,
    ColorScheme cs,
    String providerId,
  ) {
    _scheduleLocalStatusLoad(providerId);
    final runtimeName = providerId == 'local-ollaya' ? 'Ollaya' : 'Ollama';
    final status = _localStatus;
    // A probe result only applies to the provider it was requested for.
    final matches = status.available && _localStatusProvider == providerId;
    final models = matches
        ? status.models
        : fallbackHubBotLocalDecisionModels(providerId);
    final installed = matches ? status.installedModels : const <String>[];
    final statusLabel = !matches
        ? (_loadingLocal
              ? s.t('$runtimeName 확인 중…', 'Checking $runtimeName…')
              : s.t('$runtimeName 확인 필요', '$runtimeName not checked'))
        : status.runtimeRunning
        ? s.t('$runtimeName 실행 중', '$runtimeName running')
        : status.runtimeInstalled
        ? s.t(
            '$runtimeName 설치됨 · 실행 안 됨',
            '$runtimeName installed · not running',
          )
        : s.t('$runtimeName 미설치 · 확인 필요', '$runtimeName not detected');
    return Container(
      key: const ValueKey('hubbot-decision-local-card'),
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: 0.03),
        // Concentric: outer = inner (AppRadius.md install action) + padding + border.
        borderRadius: BorderRadius.circular(
          AppRadius.concentric(AppRadius.md, padding: 10),
        ),
        border: Border.all(color: cs.onSurface.withValues(alpha: 0.10)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            s.t('로컬 $runtimeName 모델', 'Local $runtimeName models'),
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              height: 1.25,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            statusLabel,
            key: const ValueKey('hubbot-decision-local-status'),
            style: TextStyle(
              fontSize: 11,
              height: 1.3,
              color: cs.onSurface.withValues(alpha: 0.64),
            ),
          ),
          if (_loadingLocal) ...[
            const SizedBox(height: 6),
            const LinearProgressIndicator(minHeight: 2),
          ],
          const SizedBox(height: 4),
          for (final model in models)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          model.displayLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          model.sizeHint.trim().isEmpty
                              ? model.id
                              : '${model.id} · ${model.sizeHint}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            height: 1.3,
                            color: cs.onSurface.withValues(alpha: 0.6),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (model.installed || installed.contains(model.id))
                    _statusChip(s.t('설치됨', 'Installed'), AppColors.emerald)
                  else
                    TextButton(
                      key: ValueKey('hubbot-decision-install-${model.id}'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: _busy || _installingLocal
                          ? null
                          : () => _confirmInstallLocalModel(model, providerId),
                      child: _installingLocal && _installingModelId == model.id
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(s.t('설치', 'Install')),
                    ),
                ],
              ),
            ),
          if (status.activeInstallMessage.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              status.activeInstallMessage.trim(),
              key: const ValueKey('hubbot-decision-local-install-message'),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                height: 1.3,
                color: cs.onSurface.withValues(alpha: 0.64),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Compact, collapsible card listing the hub's public default guidelines.
  ///
  /// Shown only when `GET /hubbot/config` advertises `default_guidelines` so
  /// older hubs keep the options tab unchanged.
  Widget _buildDefaultGuidelinesCard(
    List<HubBotDefaultGuideline> guidelines,
    AppStrings s,
    ColorScheme cs,
    BuildContext context,
  ) {
    return Container(
      key: const ValueKey('hubbot-default-guidelines-card'),
      width: double.infinity,
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(
          color: cs.onSurface.withValues(alpha: 0.10),
          width: 0.8,
        ),
      ),
      child: Theme(
        data: Theme.of(context).copyWith(
          dividerColor: Colors.transparent,
        ),
        child: ExpansionTile(
          key: const ValueKey('hubbot-default-guidelines-tile'),
          tilePadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
          childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          visualDensity: VisualDensity.compact,
          shape: const Border(),
          collapsedShape: const Border(),
          title: Text(
            s.t(
              '기본 탑재 운영 지침 (공용 · ${guidelines.length}개)',
              'Built-in guidelines (shared · ${guidelines.length})',
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              height: 1.25,
            ),
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              s.t(
                '허브가 기본으로 따르는 공용 규칙입니다.',
                'Shared rules the hub follows by default.',
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                height: 1.3,
                color: cs.onSurface.withValues(alpha: 0.62),
              ),
            ),
          ),
          children: [
            for (final guideline in guidelines)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      guideline.label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                      ),
                    ),
                    if (guideline.rule.trim().isNotEmpty &&
                        guideline.rule.trim() != guideline.label) ...[
                      const SizedBox(height: 2),
                      Text(
                        guideline.rule.trim(),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          height: 1.35,
                          color: cs.onSurface.withValues(alpha: 0.72),
                        ),
                      ),
                    ],
                    if (guideline.category.trim().isNotEmpty ||
                        guideline.tags.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          if (guideline.category.trim().isNotEmpty)
                            _statusChip(
                              guideline.category.trim(),
                              AppColors.emerald,
                            ),
                          for (final tag in guideline.tags.take(3))
                            _statusChip(tag, AppColors.violet),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(String text, ColorScheme cs) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.1,
        color: cs.onSurface.withValues(alpha: 0.78),
      ),
    );
  }

  Widget _statusChip(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: color.withValues(alpha: 0.36)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}
