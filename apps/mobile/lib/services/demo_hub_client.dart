import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../models/hub_models.dart';
import '../widgets/link_safety_sheet.dart';
import 'hub_api_client.dart';

/// Reserved hub identifier for the built-in interactive Demo Mode sandbox.
const String kDemoHubId = '__demo_hub__';

/// Reserved pseudo-URL for the built-in interactive Demo Mode sandbox.
const String kDemoHubUrl = 'demo://peers-bridge';

/// Non-secret placeholder token used exclusively inside the local Demo Mode.
const String kDemoHubToken = 'demo-mode-token';

/// Six public, portable default operating guidelines shipped with Demo Mode.
///
/// Distribution-safe by design: no hostnames, operator names, or private
/// workspace details. Real hubs serve the same shape from
/// `GET /hubbot/config` as additive `default_guidelines`.
const List<HubBotDefaultGuideline> kDemoHubBotDefaultGuidelines =
    <HubBotDefaultGuideline>[
      HubBotDefaultGuideline(
        id: 'confirm-irreversible',
        category: 'safety',
        title: '되돌릴 수 없는 실행은 먼저 확인',
        rule: '배포·결제·삭제처럼 되돌리기 어려운 작업은 실행 전에 사람의 '
            '확인을 받고, 확인된 범위 안에서만 진행합니다.',
        tags: <String>['safety', 'approval'],
      ),
      HubBotDefaultGuideline(
        id: 'evidence-before-claim',
        category: 'quality',
        title: '근거 없는 단정 금지',
        rule: '확인되지 않은 내용은 추측으로 단정하지 않고, 확인된 근거와 '
            '불확실한 부분을 나누어 안내합니다.',
        tags: <String>['quality', 'evidence'],
      ),
      HubBotDefaultGuideline(
        id: 'concise-korean',
        category: 'communication',
        title: '간결한 안내',
        rule: '한 문장에는 핵심 하나만 담고, 단계가 여러 개일 때만 목록으로 '
            '나누어 짧게 설명합니다.',
        tags: <String>['communication', 'clarity'],
      ),
      HubBotDefaultGuideline(
        id: 'least-privilege',
        category: 'security',
        title: '최소 권한 원칙',
        rule: '업무에 필요한 최소 범위의 권한만 요청하고, 비밀값·토큰은 '
            '화면이나 대화에 그대로 노출하지 않습니다.',
        tags: <String>['security', 'privacy'],
      ),
      HubBotDefaultGuideline(
        id: 'small-steps-verify',
        category: 'reliability',
        title: '작게 실행하고 바로 검증',
        rule: '한 번에 하나씩 작게 실행하고 결과를 확인한 뒤 다음 단계로 '
            '진행하며, 실패하면 원인을 먼저 확인합니다.',
        tags: <String>['reliability', 'verification'],
      ),
      HubBotDefaultGuideline(
        id: 'state-limits',
        category: 'trust',
        title: '모르면 솔직하게 알림',
        rule: '지원하지 않는 기능이나 사람의 확인이 필요한 부분은 가능한 대안과 '
            '함께 분명하게 알립니다.',
        tags: <String>['trust', 'transparency'],
      ),
    ];

/// Returns `true` when [profile] refers to the local Demo Mode hub.
bool isDemoHub(HubProfile? profile) =>
    profile != null && (profile.id == kDemoHubId || profile.url == kDemoHubUrl);

/// Builds a [HubProfile] for the interactive local Demo Mode sandbox.
HubProfile createDemoHubProfile({bool korean = true}) => HubProfile(
  id: kDemoHubId,
  name: korean ? '데모 허브 (체험 모드)' : 'Demo Hub (Sandbox)',
  url: kDemoHubUrl,
  token: kDemoHubToken,
  addedAt: '2026-01-01T00:00:00Z',
);

/// Convenience alias for [createDemoHubProfile].
HubProfile createDemoHubConfig({bool korean = true}) =>
    createDemoHubProfile(korean: korean);

const _demoMimeTypes = <String, String>{
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'svg': 'image/svg+xml',
  'pdf': 'application/pdf',
  'txt': 'text/plain',
  'md': 'text/markdown',
  'csv': 'text/csv',
  'html': 'text/html',
  'htm': 'text/html',
  'json': 'application/json',
  'zip': 'application/zip',
  'mp3': 'audio/mpeg',
  'wav': 'audio/wav',
  'm4a': 'audio/mp4',
  'mp4': 'video/mp4',
  'mov': 'video/quicktime',
  'webm': 'video/webm',
};

String _detectMimeType(String filename) {
  final dot = filename.lastIndexOf('.');
  if (dot < 0 || dot == filename.length - 1) {
    return 'application/octet-stream';
  }
  final ext = filename.substring(dot + 1).toLowerCase();
  return _demoMimeTypes[ext] ?? 'application/octet-stream';
}

/// Self-contained, in-memory [HubApiClient] powering Demo Mode with zero
/// network calls.
///
/// Pre-populates generic OSS peers (`me`, `scout`, `builder`, `reviewer`),
/// direct/group/all rooms, quick-reply choice buttons, a sample text
/// attachment card, and Task Board items across all four statuses
/// (`queued`, `in_progress`, `review`, `done`). All mutations emit live
/// [SseEvent] updates through [connectSse], and sending messages to online
/// demo bots schedules cancelable simulated replies.
class DemoHubApiClient extends HubApiClient {
  DemoHubApiClient({
    this.korean = true,
    this.replyDelay = const Duration(milliseconds: 350),
    super.httpClient,
  }) : super(baseUrl: 'http://localhost', token: kDemoHubToken) {
    _seedInitialData();
  }

  /// Controls whether seeded copy and simulated bot replies default to Korean.
  final bool korean;

  /// Delay before online demo bots respond to user messages.
  ///
  /// Keep configurable so unit and widget tests can use short delays and
  /// verify clean timer cancellation on [close].
  final Duration replyDelay;

  final StreamController<SseEvent> _streamController =
      StreamController<SseEvent>.broadcast();
  final Set<Timer> _pendingTimers = <Timer>{};

  final List<PeerInfo> _peers = <PeerInfo>[];
  final List<DeletedPeerInfo> _deletedPeers = <DeletedPeerInfo>[];
  final List<ChatRoomInfo> _rooms = <ChatRoomInfo>[];
  final List<ChatMessage> _messages = <ChatMessage>[];
  final List<TaskItem> _tasks = <TaskItem>[];
  final Set<String> _hiddenTaskRoomIds = <String>{};
  bool _autoHideCompletedTaskRooms = false;
  final List<HumanApproval> _approvals = <HumanApproval>[];
  final Map<String, MessageAttachment> _attachmentsById =
      <String, MessageAttachment>{};

  late VoiceSttConfig _voiceConfig;
  late TelephonyConfig _telephonyConfig;
  late HubBotInfo _hubBotInfo;
  late HubBotConfig _hubBotConfig;
  HubBotAuthFlow? _hubBotFlow;

  /// Demo decision-model telemetry, advanced by [testHubBotDecision] so the
  /// settings sheet's stats banner has something to show.
  HubBotDecisionStats _hubBotDecisionStats =
      const HubBotDecisionStats.empty();
  late HubBotBriefing _hubBotBriefing;
  final List<HubBotMemory> _hubBotMemories = <HubBotMemory>[];
  final List<HubBotMission> _hubBotMissions = <HubBotMission>[];
  final List<HubBotRoutine> _hubBotRoutines = <HubBotRoutine>[];
  final List<HubBotSkill> _hubBotSkills = <HubBotSkill>[];
  final List<HubBotEvolution> _hubBotEvolutions = <HubBotEvolution>[];
  HubBotDreamResult? _lastHubBotDream;
  int _nextEvolutionId = 1;
  int _nextMemoryId = 1;
  int _nextMissionId = 1;
  int _nextRoutineId = 1;
  int _nextRoutineRunId = 1;
  String? _telephonySecret;
  int _telephonySecretSeq = 0;
  int _telephonyTestSeq = 0;
  int _telephonyDeliveriesLastHour = 0;
  final bool _autoTaskEnabled = false;
  bool _closed = false;

  int _nextMessageId = 1;
  int _nextTaskId = 1;
  int _nextApprovalId = 1;
  int _nextRoomSeq = 1;
  int _nextPeerSeq = 1;
  int _nextAttachmentSeq = 1;

  bool get isClosed => _closed;

  @override
  String get baseUrl => kDemoHubUrl;

  @override
  Map<String, String> get imageHeaders => const {};

  @override
  String attachmentUrl(String attachmentId, {bool inline = true}) {
    final encoded = Uri.encodeComponent(attachmentId);
    return '$kDemoHubUrl/attachments/$encoded${inline ? '?inline=1' : ''}';
  }

  String _t(String ko, String en) => korean ? ko : en;

  String _isoOffset(Duration offset) =>
      DateTime.now().toUtc().add(offset).toIso8601String();

  String _nowIso() => DateTime.now().toUtc().toIso8601String();

  void _seedInitialData() {
    _voiceConfig = VoiceSttConfig(
      provider: 'none',
      ttsProvider: 'device',
      ttsEnabled: false,
      language: korean ? 'ko' : 'en',
      source: 'demo',
    );
    _telephonySecret = null;
    _telephonySecretSeq = 0;
    _telephonyTestSeq = 0;
    _telephonyDeliveriesLastHour = 0;
    _telephonyConfig = const TelephonyConfig.empty();

    _hubBotInfo = HubBotInfo(
      displayName: _t('허브봇', 'HubBot'),
      summary: _t(
        '내 봇·업무·설정을 안내하는 기본 내장 AI',
        'Built-in AI guide for bots, tasks & settings',
      ),
      mode: 'autonomous',
      provider: 'chatgpt-sub',
      authType: 'subscription',
      model: 'gpt-5.2',
      configured: true,
      activity: 'idle',
      avatarId: 'spark',
      proactiveWatchdog: true,
      stallThresholdMinutes: 15,
      needsYouCount: 1,
      activeMemoriesCount: 1,
      runningMissionsCount: 0,
      enabledSkills: const [
        'pstack',
        'neverstuck',
        'mistology',
        'dreaming',
        'rrsi',
      ],
      lastDreamAt: DateTime.now()
          .toUtc()
          .subtract(const Duration(hours: 6))
          .millisecondsSinceEpoch,
      pendingEvolutionsCount: 1,
      lastMessage: HubBotLastMessage(
        id: 0,
        fromId: 'hubbot',
        text: _t(
          '안녕하세요! 허브봇입니다. 무엇을 도와드릴까요?',
          'Hi, I am HubBot. How can I help?',
        ),
        createdAt: _nowIso(),
      ),
    );
    _hubBotConfig = HubBotConfig(
      configured: true,
      mode: 'autonomous',
      provider: 'chatgpt-sub',
      authType: 'subscription',
      model: 'gpt-5.2',
      confirmBeforeAction: true,
      autoWelcome: true,
      proactiveWatchdog: true,
      stallThresholdMinutes: 15,
      systemPrompt: _t(
        '간결하고 친절하게 한국어로 안내합니다.',
        'Be concise, friendly and helpful.',
      ),
      defaultGuidelines: kDemoHubBotDefaultGuidelines,
      defaultSystemPrompt: _t(
        '공용 기본 운영 지침을 항상 따르고, 확실하지 않은 내용은 확인된 근거와 함께 안내합니다.',
        'Always follow the shared default operating guidelines and ground uncertain claims in verified evidence.',
      ),
      providers: const [
        HubBotProviderSpec(
          id: 'chatgpt-sub',
          label: 'ChatGPT 구독',
          authType: 'subscription',
          defaultModel: 'gpt-5.2',
        ),
        HubBotProviderSpec(
          id: 'claude-sub',
          label: 'Claude 구독',
          authType: 'subscription',
          defaultModel: 'claude-sonnet-4.6',
        ),
        HubBotProviderSpec(
          id: 'gemini-sub',
          label: 'Gemini 구독',
          authType: 'subscription',
          defaultModel: 'gemini-2.5-pro',
        ),
        HubBotProviderSpec(
          id: 'grok-sub',
          label: 'Grok 구독',
          authType: 'subscription',
          defaultModel: 'grok-4',
        ),
        HubBotProviderSpec(
          id: 'ocx-proxy',
          label: 'OpenCodex (ocx) 로컬 게이트웨이',
          authType: 'subscription',
          baseUrl: 'http://127.0.0.1:8080/v1',
          defaultModel: 'glm-zcode/glm-5.3',
        ),
        HubBotProviderSpec(
          id: 'oauth-bearer',
          label: 'OAuth 토큰 직접 연결',
          authType: 'oauth',
        ),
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
          baseUrl: 'http://localhost:11434/v1',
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
      ],
      cliStatus: const [
        HubBotCliStatus(
          id: 'claude',
          label: 'Claude Code CLI',
          installed: true,
          authenticated: true,
          version: '2.1.0',
        ),
        HubBotCliStatus(
          id: 'codex',
          label: 'Codex CLI',
          installed: true,
          authenticated: false,
          version: '0.9.4',
        ),
        HubBotCliStatus(id: 'grok', label: 'Grok CLI'),
      ],
    );

    final now = _nowIso();

    _hubBotBriefing = HubBotBriefing(
      generatedAt: now,
      summary: _t(
        '결제 승인 1건이 대기 중이고, 모든 봇이 정상입니다.',
        '1 approval is waiting and every bot looks healthy.',
      ),
      needsYouCount: 1,
      pendingApprovals: [
        _t('결제 승인: 이번 달 호스팅 비용', 'Approval: this month hosting cost'),
      ],
      stallThresholdMinutes: 15,
    );
    _hubBotMemories.add(
      HubBotMemory(
        id: _nextMemoryId++,
        title: _t('승인 기준', 'Approval policy'),
        content: _t(
          '10만원 이상 결제는 반드시 사람이 승인한다.',
          'Any payment over 100k KRW needs human approval.',
        ),
        active: true,
        scope: 'shared',
        createdAt: now,
        updatedAt: now,
      ),
    );
    _hubBotSkills.addAll(const [
      HubBotSkill(
        id: 'pstack',
        name: 'pstack (품질·병렬 실행 규율)',
        category: 'execution',
        license: 'MIT',
        sourceUrl: 'https://github.com/cursor/plugins/tree/main/pstack',
        summary: '근본 원인 우선, 파급 범위 확인, 위임 작업의 명시적 검증 기준, 반복 교훈의 구조화.',
        enabled: true,
      ),
      HubBotSkill(
        id: 'neverstuck',
        name: 'NeverStuck (반복 막힘·루프 탈출)',
        category: 'reliability',
        license: 'MIT',
        sourceUrl: 'https://github.com/chldbwnstm/NeverStuck',
        summary: '2회 이상 실패/정체 시 원인 메커니즘 진단, 경쟁 가설, 반증 가능한 실험 1개 후 재시도.',
        enabled: true,
      ),
      HubBotSkill(
        id: 'mistology',
        name: 'MISTOLOGY (오답 온톨로지·검증 기억)',
        category: 'memory',
        license: 'Apache-2.0',
        sourceUrl: 'https://github.com/chldbwnstm/mistology',
        summary: '검증된 교훈만 저장(evidence+verified), supersede 버전관리, 1~2홉 태그 프리플라이트.',
        enabled: true,
      ),
      HubBotSkill(
        id: 'dreaming',
        name: 'Dreaming (유휴 기억 통합·패턴 정제)',
        category: 'memory',
        license: 'Clean-room (AGPL-3.0)',
        sourceUrl: 'https://github.com/insightflo/peers-bridge',
        summary: '유휴/요청 시 최근 메시지·업무·승인·기억을 스캔해 중복·모순·정체 패턴을 정리하고 감사 기록.',
        enabled: true,
      ),
      HubBotSkill(
        id: 'rrsi',
        name: 'RRSI (정규화 자기진화 하네스)',
        category: 'governance',
        license: 'Apache-2.0',
        sourceUrl: 'https://github.com/google-research/rrsi',
        summary: '하네스 자기개선 로그: 라운드당 제안 2개 상한, SHA-256 시도집합 중복 차단, 비평가 안전/누출 심사.',
        enabled: true,
      ),
    ]);
    _lastHubBotDream = HubBotDreamResult(
      runId: 1,
      dryRun: false,
      scannedMessages: 12,
      scannedTasks: 4,
      scannedApprovals: 1,
      scannedMemories: 1,
      duplicatesFound: 1,
      mergedCount: 1,
      contradictionsFound: 0,
      staleRules: 0,
      patternsExtracted: 2,
      summary: _t(
        '중복 기억 1건을 병합하고 반복 패턴 2개를 추출했습니다.',
        'Merged 1 duplicate memory and extracted 2 recurring patterns.',
      ),
      lastDreamAt: DateTime.now()
          .toUtc()
          .subtract(const Duration(hours: 6))
          .millisecondsSinceEpoch,
    );
    _hubBotEvolutions.add(
      HubBotEvolution(
        id: _nextEvolutionId++,
        component: 'memory',
        hypothesis: _t(
          '승인 기준을 "10만원 이상 결제"로 통일하면 규칙 중복이 줄어든다.',
          'Unifying the approval rule at "payments over 100k KRW" removes duplicates.',
        ),
        hypothesisHash: 'a1b2c3d4e5f60718',
        diffSummary: _t(
          '공유 규칙 2건을 1건으로 병합',
          'Merge 2 shared rules into 1',
        ),
        evidence: _t('최근 승인 3건이 모두 동일 기준', '3 recent approvals share one rule'),
        scoreBefore: 0.62,
        scoreAfter: 0.78,
        status: 'proposed',
        criticNote: _t('안전 심사 통과', 'Safety screen passed'),
        createdAt: now,
      ),
    );
    _hubBotMissions.add(
      HubBotMission(
        id: _nextMissionId++,
        goal: _t('이번 주 봇 알림 정리', 'Tidy up bot alerts this week'),
        status: 'planned',
        summary: _t(
          '쌓인 알림을 분류하고 오래된 알림을 정리합니다.',
          'Classify alerts and prune the stale ones.',
        ),
        steps: [
          HubBotMissionStep(
            index: 0,
            title: _t('알림 수집', 'Collect alerts'),
            status: 'done',
          ),
          HubBotMissionStep(
            index: 1,
            title: _t('중요도 분류', 'Classify by importance'),
            status: 'pending',
          ),
          HubBotMissionStep(
            index: 2,
            title: _t('정리 결과 보고', 'Report the cleanup'),
            status: 'pending',
          ),
        ],
        createdAt: now,
        updatedAt: now,
      ),
    );

    _peers.addAll([
      PeerInfo(
        id: 'me',
        alias: 'Operator',
        displayName: 'Operator',
        role: 'human',
        kind: 'peer',
        status: 'online',
        summary: _t('모바일 운영자', 'Mobile operator'),
        lastSeen: now,
      ),
      PeerInfo(
        id: 'scout',
        alias: 'Scout',
        displayName: 'Scout',
        role: 'claude',
        kind: 'mcp',
        status: 'online',
        activity: 'idle',
        summary: _t(
          '리서치·코드 분석 및 일정 요약 에이전트',
          'Research, code analysis & sprint summary agent',
        ),
        lastSeen: now,
        clientVersion: kAppVersion,
        clientAdapter: 'peers_client.py',
        voiceId: 'nova',
        voiceLabel: _t('노바 (선명한 여성)', 'Nova (Clear Female)'),
        voiceProvider: 'device',
        effectiveVoiceId: 'nova',
        effectiveVoiceLabel: _t('노바 (선명한 여성)', 'Nova (Clear Female)'),
        effectiveVoiceProvider: 'device',
      ),
      PeerInfo(
        id: 'builder',
        alias: 'Builder',
        displayName: 'Builder',
        role: 'codex',
        kind: 'mcp',
        status: 'online',
        activity: 'idle',
        summary: _t(
          '기능 구현·테스트 자동화 및 빌드 에이전트',
          'Feature implementation, test automation & build agent',
        ),
        lastSeen: now,
        clientVersion: kAppVersion,
        clientAdapter: 'peers_client.py',
        voiceId: 'echo',
        voiceLabel: _t('에코 (차분한 남성)', 'Echo (Calm Male)'),
        voiceProvider: 'device',
        effectiveVoiceId: 'echo',
        effectiveVoiceLabel: _t('에코 (차분한 남성)', 'Echo (Calm Male)'),
        effectiveVoiceProvider: 'device',
      ),
      PeerInfo(
        id: 'reviewer',
        alias: 'Reviewer',
        displayName: 'Reviewer',
        role: 'mcp',
        kind: 'service',
        status: 'offline',
        activity: 'idle',
        summary: _t(
          'PR 코드 리뷰·보안 점검 에이전트 (오프라인 대기)',
          'PR code review & security audit agent (offline standby)',
        ),
        lastSeen: _isoOffset(const Duration(minutes: -42)),
        clientVersion: kAppVersion,
        clientAdapter: 'peers_client.py',
        hasWakeHook: true,
      ),
    ]);

    _rooms.add(
      ChatRoomInfo(
        id: 'grp:launch',
        name: 'Launch Crew',
        members: const ['scout', 'builder', 'reviewer'],
        updatedAt: _isoOffset(const Duration(minutes: -4)),
        botRelay: true,
      ),
    );

    const sampleAttachment = MessageAttachment(
      id: 'demo_att_checklist',
      name: 'release-checklist.md',
      size: 1842,
      mime: 'text/markdown',
      sha256: 'demo-sha256-release-checklist',
    );
    _attachmentsById[sampleAttachment.id] = sampleAttachment;

    // 1) Offline reviewer message (older)
    _addSeedMessage(
      fromId: 'reviewer',
      toId: 'me',
      roomId: 'direct:reviewer',
      text: _t(
        '직전 릴리스 보안 점검과 정적 분석을 마쳤습니다. 현재는 오프라인 대기 중이며, 봇 탭에서 깨우거나 메시지를 남겨 두면 재연결 시 바로 처리합니다.',
        'Completed the previous release security check and static analysis. I am currently offline on standby — wake me from the Bots tab or leave a message for when I reconnect.',
      ),
      sentAt: _isoOffset(const Duration(minutes: -45)),
      delivered: true,
    );

    // 2) All-bots room broadcast
    _addSeedMessage(
      fromId: 'scout',
      toId: 'me',
      roomId: 'all',
      text: _t(
        '📣 데모 허브 준비 완료! 온라인 에이전트(Scout, Builder)가 대기 중입니다. 전체 대화방에서 `@Scout` 또는 `@Builder`로 지목하거나 모든 봇에게 한 번에 물어보세요.',
        '📣 Demo Hub is ready! Online agents (Scout, Builder) are standing by. Mention `@Scout` or `@Builder` here, or broadcast to all online bots at once.',
      ),
      sentAt: _isoOffset(const Duration(minutes: -20)),
      delivered: true,
    );

    // 3) 1:1 direct:builder with sample text attachment card
    _addSeedMessage(
      fromId: 'me',
      toId: 'builder',
      roomId: 'direct:builder',
      text: _t(
        '이번 오픈소스 릴리스 체크리스트와 테스트 결과 공유해 줄래?',
        'Can you share the open-source release checklist and test results?',
      ),
      sentAt: _isoOffset(const Duration(minutes: -14)),
      delivered: true,
    );
    _addSeedMessage(
      fromId: 'builder',
      toId: 'me',
      roomId: 'direct:builder',
      text: _t(
        '단위 테스트와 정적 분석 모두 통과했습니다. 아래 체크리스트 문서를 첨부해 두었어요.',
        'All unit tests and static analysis checks passed. I attached the release checklist below.',
      ),
      sentAt: _isoOffset(const Duration(minutes: -12)),
      delivered: true,
      attachments: const [sampleAttachment],
    );

    // 4) Group room grp:launch collaboration
    final launchAskTime = _isoOffset(const Duration(minutes: -8));
    final launchAskText = _t(
      '출시 전 최종 점검 현황 공유해 주세요!',
      'Please share the final pre-launch readiness update!',
    );
    _addSeedMessage(
      fromId: 'me',
      toId: 'scout',
      roomId: 'grp:launch',
      text: launchAskText,
      sentAt: launchAskTime,
      delivered: true,
    );
    _addSeedMessage(
      fromId: 'me',
      toId: 'builder',
      roomId: 'grp:launch',
      text: launchAskText,
      sentAt: launchAskTime,
      delivered: true,
    );
    final launchScoutMessage = _addSeedMessage(
      fromId: 'scout',
      toId: 'me',
      roomId: 'grp:launch',
      text: _t(
        '릴리스 노트 초안과 스토어 스크린샷 문구 정리를 완료했습니다. 업무 보드의 확인필요(Review) 카드에서 바로 검토하실 수 있어요.',
        'Drafted the release notes and store listing copy. You can review them right away on the Task Board under Review.',
      ),
      sentAt: _isoOffset(const Duration(minutes: -6)),
      delivered: true,
    );
    _addSeedMessage(
      fromId: 'builder',
      toId: 'me',
      roomId: 'grp:launch',
      text: _t(
        '빌드 파이프라인과 회귀 테스트가 모두 녹색(100% 통과)입니다. 추가 수정 사항이 있으면 바로 말씀해 주세요.',
        'The build pipeline and regression suite are all green (100% passing). Let me know if you need any last-minute tweaks.',
      ),
      sentAt: _isoOffset(const Duration(minutes: -4)),
      delivered: true,
    );

    final approvalId = _nextApprovalId++;
    final approvalCreatedAt = _isoOffset(const Duration(minutes: -3));
    final approvalRelay = _addSeedMessage(
      fromId: 'scout',
      toId: 'me',
      roomId: 'direct:scout',
      text: _t(
        '[승인요청 #$approvalId] 릴리스 태그 생성 승인\nLaunch Crew 협업 결과를 바탕으로 Scout가 v$kAppVersion 태그 생성을 요청했습니다.',
        '[Approval Request #$approvalId] Approve release tag creation\nScout requested creation of the v$kAppVersion tag from the Launch Crew collaboration.',
      ),
      sentAt: approvalCreatedAt,
      delivered: true,
    );
    _approvals.add(
      HumanApproval(
        id: approvalId,
        requesterId: 'scout',
        requesterAlias: 'Scout',
        targetHumanId: 'me',
        sourceRoomId: 'grp:launch',
        sourceRoomLabel: 'Launch Crew',
        sourceMessageId: launchScoutMessage.id,
        relayMessageId: approvalRelay.id,
        title: _t('릴리스 태그 생성 승인', 'Approve release tag creation'),
        summary: _t(
          'Scout가 정리한 릴리스 노트와 체크리스트를 바탕으로 v$kAppVersion 태그를 만들지 확인해 주세요.',
          'Confirm whether Scout may create the v$kAppVersion tag using the prepared release notes and checklist.',
        ),
        status: 'pending',
        createdAt: approvalCreatedAt,
      ),
    );

    // 5) 1:1 direct:scout welcome message with quick-reply choice buttons
    _addSeedMessage(
      fromId: 'scout',
      toId: 'me',
      roomId: 'direct:scout',
      text: _t(
        '안녕하세요! **peers-bridge 데모 허브**에 오신 것을 환영합니다. 👋\n'
            '서버 설정 없이 1:1 채팅, 그룹 협업방, 업무 보드, 파일 첨부, 빠른 선택지를 지금 바로 체험해 보세요.\n\n'
            '[선택지]\n'
            '- 프로젝트 상태 요약\n'
            '- 오늘 할 일 보기\n'
            '- 기능 안내',
        'Welcome to the **peers-bridge Demo Hub**! 👋\n'
            'Try 1:1 chats, group rooms, the task board, file attachments, and quick-reply choices right away — no server setup needed.\n\n'
            '[choices]\n'
            '- Project status summary\n'
            '- Show today\'s tasks\n'
            '- Feature guide',
      ),
      sentAt: _isoOffset(const Duration(minutes: -2)),
      delivered: false,
    );

    // Seed Task Board items across queued, in_progress, review, done
    _tasks.addAll([
      TaskItem(
        id: _nextTaskId++,
        title: _t('다국어 온보딩 카피 다듬기', 'Polish multilingual onboarding copy'),
        description: _t(
          '첫 실행 화면의 한국어/영어 안내 문구와 데모 진입 버튼을 점검합니다.',
          'Review Korean/English welcome strings and the one-tap demo entry copy.',
        ),
        status: 'queued',
        priority: 'low',
        assignees: const ['scout'],
        roomId: 'direct:scout',
        latestUpdate: _t('대기열에 등록됨', 'Added to backlog queue'),
        createdAt: _isoOffset(const Duration(hours: -3)),
        updatedAt: _isoOffset(const Duration(hours: -2)),
        updates: [
          TaskUpdateEntry(
            at: _isoOffset(const Duration(hours: -3)),
            by: 'Operator',
            kind: 'created',
            text: _t('업무 생성됨', 'Task created'),
          ),
        ],
      ),
      TaskItem(
        id: _nextTaskId++,
        title: _t('오프라인 봇 재연결 알림 테스트', 'Verify offline bot reconnect alerts'),
        description: _t(
          '오프라인 상태인 Reviewer 봇에게 보낸 메시지가 재연결 시 누락 없이 전달되는지 확인합니다.',
          'Confirm messages queued for an offline bot deliver cleanly upon reconnect.',
        ),
        status: 'in_progress',
        priority: 'high',
        assignees: const ['builder'],
        responded: const ['builder'],
        roomId: 'direct:builder',
        latestUpdate: _t(
          'Builder가 재전송 큐 시나리오 테스트 실행 중',
          'Builder is running delivery queue tests',
        ),
        createdAt: _isoOffset(const Duration(hours: -2)),
        updatedAt: _isoOffset(const Duration(minutes: -18)),
        updates: [
          TaskUpdateEntry(
            at: _isoOffset(const Duration(minutes: -18)),
            by: 'Builder',
            kind: 'progress',
            text: _t(
              '재전송 큐 시나리오 4/5 통과',
              'Delivery queue scenarios 4/5 passing',
            ),
          ),
        ],
      ),
      TaskItem(
        id: _nextTaskId++,
        title: _t(
          'v$kAppVersion 릴리스 노트 및 체크리스트 검토',
          'Review v$kAppVersion release notes & checklist',
        ),
        description: _t(
          'Launch Crew가 정리한 릴리스 노트와 스토어 심사 안내 문구를 최종 확인합니다.',
          'Final review of the release notes and store review guide drafted by Launch Crew.',
        ),
        status: 'review',
        priority: 'high',
        assignees: const ['scout', 'builder'],
        responded: const ['scout', 'builder'],
        roomId: 'grp:launch',
        latestUpdate: _t(
          'Scout가 초안 작성을 마쳐 확인을 기다리고 있습니다.',
          'Scout finished the draft and requested your review.',
        ),
        createdAt: _isoOffset(const Duration(hours: -4)),
        updatedAt: _isoOffset(const Duration(minutes: -6)),
        updates: [
          TaskUpdateEntry(
            at: _isoOffset(const Duration(minutes: -6)),
            by: 'Scout',
            kind: 'review',
            text: _t('초안 및 체크리스트 첨부 완료', 'Draft and checklist attached'),
          ),
        ],
      ),
      TaskItem(
        id: _nextTaskId++,
        title: _t(
          'CI 정적 분석 및 단위 테스트 통과',
          'Pass CI static analysis & unit tests',
        ),
        description: _t(
          '모바일 클라이언트 전체 분석기와 핵심 테스트 스위트 검증을 완료했습니다.',
          'Completed full analyzer and core unit test suite verification.',
        ),
        status: 'done',
        priority: 'normal',
        assignees: const ['builder', 'reviewer'],
        responded: const ['builder', 'reviewer'],
        roomId: 'grp:launch',
        latestUpdate: _t('모든 검사 항목 통과 완료', 'All checks passed'),
        createdAt: _isoOffset(const Duration(hours: -5)),
        updatedAt: _isoOffset(const Duration(minutes: -30)),
        updates: [
          TaskUpdateEntry(
            at: _isoOffset(const Duration(minutes: -30)),
            by: 'Reviewer',
            kind: 'done',
            text: _t('정적 분석·보안 체크 이상 없음', 'Analyzer and security checks clean'),
          ),
        ],
      ),
    ]);
  }

  ChatMessage _addSeedMessage({
    required String fromId,
    required String toId,
    required String roomId,
    required String text,
    required String sentAt,
    required bool delivered,
    List<MessageAttachment> attachments = const [],
  }) {
    final fromPeer = _peerById(fromId);
    final toPeer = _peerById(toId);
    final msg = ChatMessage(
      id: _nextMessageId++,
      fromId: fromId,
      toId: toId,
      fromAlias: fromPeer?.alias ?? fromId,
      fromDisplayName: fromPeer?.displayName ?? fromPeer?.alias ?? fromId,
      toAlias: toPeer?.alias ?? toId,
      text: text,
      sentAt: sentAt,
      delivered: delivered,
      deliveredAt: delivered ? sentAt : null,
      roomId: roomId,
      attachments: attachments,
    );
    _messages.add(msg);
    return msg;
  }

  PeerInfo? _peerById(String id) {
    for (final p in _peers) {
      if (p.id == id) return p;
    }
    return null;
  }

  ChatMessage? _messageById(int id) {
    for (final m in _messages) {
      if (m.id == id) return m;
    }
    return null;
  }

  Map<String, int> _computeTaskCounts() {
    final counts = <String, int>{
      'queued': 0,
      'in_progress': 0,
      'review': 0,
      'done': 0,
    };
    for (final t in _tasks) {
      counts[t.status] = (counts[t.status] ?? 0) + 1;
    }
    return counts;
  }

  void _recomputePeerUndeliveredCounts() {
    for (var i = 0; i < _peers.length; i++) {
      final peer = _peers[i];
      final count = _messages
          .where((m) => m.toId == peer.id && !m.delivered)
          .length;
      if (peer.undeliveredCount != count) {
        _peers[i] = _copyPeer(peer, undeliveredCount: count);
      }
    }
  }

  HubSnapshot _buildSnapshot() {
    _recomputePeerUndeliveredCounts();
    return HubSnapshot(
      peers: List<PeerInfo>.unmodifiable(_peers),
      recentMessages: List<ChatMessage>.unmodifiable(_messages),
      rooms: List<ChatRoomInfo>.unmodifiable(_rooms),
      tasks: List<TaskItem>.unmodifiable(_tasks),
      taskCounts: Map<String, int>.unmodifiable(_computeTaskCounts()),
      autoTaskEnabled: _autoTaskEnabled,
      approvals: List<HumanApproval>.unmodifiable(_approvals),
      pendingApprovalsCount: _approvals.where((a) => a.isPending).length,
      hubbot: _hubBotInfo,
    );
  }

  Map<String, dynamic> _peerToJson(PeerInfo p) => <String, dynamic>{
    'id': p.id,
    'alias': p.alias,
    'alias_custom': p.aliasCustom,
    'display_name': p.displayName,
    'agent_name': p.agentName,
    'host_alias': p.hostAlias,
    'role': p.role,
    'kind': p.kind,
    'status': p.status,
    'activity': p.activity,
    'activity_detail': p.activityDetail,
    'activity_updated_at': p.activityUpdatedAt,
    'summary': p.summary,
    'host_id': p.hostId,
    'agent_id': p.agentId,
    'muted': p.muted,
    'notify_muted': p.notifyMuted,
    'undelivered_count': p.undeliveredCount,
    'last_seen': p.lastSeen,
    'client_version': p.clientVersion,
    'client_adapter': p.clientAdapter,
    'update_available': p.updateAvailable,
    'update_mode': p.updateMode,
    'remote_update_status': p.remoteUpdateStatus,
    'remote_update_detail': p.remoteUpdateDetail,
    'voice_id': p.voiceId,
    'voice_label': p.voiceLabel,
    'voice_provider': p.voiceProvider,
    'effective_voice_id': p.effectiveVoiceId,
    'effective_voice_label': p.effectiveVoiceLabel,
    'effective_voice_provider': p.effectiveVoiceProvider,
    'avatar_character': p.avatarCharacter,
    'avatar_shape': p.avatarShape,
    'avatar_color': p.avatarColor,
  };

  Map<String, dynamic> _attachmentToJson(MessageAttachment a) =>
      <String, dynamic>{
        'id': a.id,
        'name': a.name,
        'size': a.size,
        'mime': a.mime,
        'sha256': a.sha256,
      };

  Map<String, dynamic> _messageToJson(ChatMessage m) => <String, dynamic>{
    'id': m.id,
    'from_id': m.fromId,
    'to_id': m.toId,
    'from_alias': m.fromAlias,
    'from_display_name': m.fromDisplayName,
    'to_alias': m.toAlias,
    'text': m.text,
    'sent_at': m.sentAt,
    'delivered': m.delivered,
    'delivered_at': m.deliveredAt,
    'room_id': m.roomId,
    'reply_to_id': m.replyToId,
    'reply_to_from_id': m.replyToFromId,
    'reply_to_alias': m.replyToAlias,
    'reply_to_text': m.replyToText,
    'attachments': m.attachments.map(_attachmentToJson).toList(),
  };

  Map<String, dynamic> _taskToJson(TaskItem t) => <String, dynamic>{
    'id': t.id,
    'title': t.title,
    'description': t.description,
    'status': t.status,
    'priority': t.priority,
    'assignees': t.assignees,
    'responded': t.responded,
    'updates': t.updates
        .map(
          (u) => <String, dynamic>{
            'at': u.at,
            'by': u.by,
            'kind': u.kind,
            'text': u.text,
          },
        )
        .toList(),
    'room_id': t.roomId,
    'source_message_id': t.sourceMessageId,
    'latest_message_id': t.latestMessageId,
    'latest_update': t.latestUpdate,
    'created_at': t.createdAt,
    'updated_at': t.updatedAt,
  };

  Map<String, dynamic> _snapshotToJson() {
    final snap = _buildSnapshot();
    return <String, dynamic>{
      'peers': snap.peers.map(_peerToJson).toList(),
      'recent_messages': snap.recentMessages.map(_messageToJson).toList(),
      'rooms': snap.rooms.map((r) => r.toJson()).toList(),
      'tasks': snap.tasks.map(_taskToJson).toList(),
      'task_counts': snap.taskCounts,
      'auto_task_enabled': snap.autoTaskEnabled,
      'approvals': snap.approvals.map((a) => a.toJson()).toList(),
      'pending_approvals_count': snap.pendingApprovalsCount,
      if (snap.hubbot != null)
        'hubbot': <String, dynamic>{
          'id': snap.hubbot!.id,
          'name': snap.hubbot!.name,
          'display_name': snap.hubbot!.displayName,
          'kind': snap.hubbot!.kind,
          'is_builtin': snap.hubbot!.isBuiltin,
          'status': snap.hubbot!.status,
          'online': snap.hubbot!.online,
          'room_id': snap.hubbot!.roomId,
          'activity': snap.hubbot!.activity,
          'activity_detail': snap.hubbot!.activityDetail,
          'summary': snap.hubbot!.summary,
          'mode': snap.hubbot!.mode,
          'provider': snap.hubbot!.provider,
          'auth_type': snap.hubbot!.authType,
          'model': snap.hubbot!.model,
          'configured': snap.hubbot!.configured,
          'confirm_before_action': snap.hubbot!.confirmBeforeAction,
          'auto_welcome': snap.hubbot!.autoWelcome,
          'avatar_id': snap.hubbot!.avatarId,
          'avatar_color': snap.hubbot!.avatarColor,
          'proactive_watchdog': snap.hubbot!.proactiveWatchdog,
          'stall_threshold_minutes': snap.hubbot!.stallThresholdMinutes,
          'needs_you_count': snap.hubbot!.needsYouCount,
          'active_memories_count': snap.hubbot!.activeMemoriesCount,
          'running_missions_count': snap.hubbot!.runningMissionsCount,
          if (snap.hubbot!.lastMessage != null)
            'last_message': <String, dynamic>{
              'id': snap.hubbot!.lastMessage!.id,
              'from_id': snap.hubbot!.lastMessage!.fromId,
              'text': snap.hubbot!.lastMessage!.text,
              'created_at': snap.hubbot!.lastMessage!.createdAt,
            },
        },
    };
  }

  SseEvent _buildSnapshotEvent() =>
      SseEvent(event: 'snapshot', data: jsonEncode(_snapshotToJson()));

  SseEvent _buildMessageEvent(ChatMessage msg) =>
      SseEvent(event: 'message', data: jsonEncode(_messageToJson(msg)));

  void _emitEvent(SseEvent event) {
    if (_closed || _streamController.isClosed) return;
    _streamController.add(event);
  }

  void _emitSnapshot() => _emitEvent(_buildSnapshotEvent());

  PeerInfo _copyPeer(
    PeerInfo p, {
    String? alias,
    bool? aliasCustom,
    String? displayName,
    String? role,
    String? status,
    String? activity,
    String? activityDetail,
    String? activityUpdatedAt,
    String? summary,
    bool? muted,
    bool? notifyMuted,
    int? undeliveredCount,
    String? lastSeen,
    bool? updateAvailable,
    String? updateMode,
    String? remoteUpdateStatus,
    String? remoteUpdateDetail,
    bool updateVoice = false,
    String? voiceId,
    String? voiceLabel,
    String? voiceProvider,
    String? avatarCharacter,
    String? avatarShape,
    String? avatarColor,
  }) {
    final nextVoiceId = updateVoice ? _nonEmptyOrNull(voiceId) : p.voiceId;
    final nextVoiceLabel = updateVoice
        ? _nonEmptyOrNull(voiceLabel)
        : p.voiceLabel;
    final nextVoiceProvider = updateVoice
        ? _nonEmptyOrNull(voiceProvider)
        : p.voiceProvider;
    return PeerInfo(
      id: p.id,
      alias: alias ?? p.alias,
      aliasCustom: aliasCustom ?? p.aliasCustom,
      displayName: displayName ?? p.displayName,
      agentName: p.agentName,
      hostAlias: p.hostAlias,
      role: role ?? p.role,
      kind: p.kind,
      status: status ?? p.status,
      activity: activity ?? p.activity,
      activityDetail: activityDetail ?? p.activityDetail,
      activityUpdatedAt: activityUpdatedAt ?? p.activityUpdatedAt,
      summary: summary ?? p.summary,
      hostId: p.hostId,
      agentId: p.agentId,
      muted: muted ?? p.muted,
      notifyMuted: notifyMuted ?? p.notifyMuted,
      undeliveredCount: undeliveredCount ?? p.undeliveredCount,
      lastSeen: lastSeen ?? p.lastSeen,
      agentNames: p.agentNames,
      hostAgents: p.hostAgents,
      clientVersion: p.clientVersion,
      clientAdapter: p.clientAdapter,
      updateAvailable: updateAvailable ?? p.updateAvailable,
      updateMode: updateMode ?? p.updateMode,
      remoteUpdateStatus: remoteUpdateStatus ?? p.remoteUpdateStatus,
      remoteUpdateDetail: remoteUpdateDetail ?? p.remoteUpdateDetail,
      voiceId: nextVoiceId,
      voiceLabel: nextVoiceLabel,
      voiceProvider: nextVoiceProvider,
      effectiveVoiceId: nextVoiceId,
      effectiveVoiceLabel: nextVoiceLabel,
      effectiveVoiceProvider: nextVoiceProvider,
      avatarCharacter: avatarCharacter ?? p.avatarCharacter,
      avatarShape: avatarShape ?? p.avatarShape,
      avatarColor: avatarColor ?? p.avatarColor,
    );
  }

  TaskItem _copyTask(
    TaskItem t, {
    String? title,
    String? description,
    String? status,
    String? priority,
    List<String>? assignees,
    List<String>? responded,
    List<TaskUpdateEntry>? updates,
    String? roomId,
    int? sourceMessageId,
    int? latestMessageId,
    String? latestUpdate,
    String? updatedAt,
  }) => TaskItem(
    id: t.id,
    title: title ?? t.title,
    description: description ?? t.description,
    status: status ?? t.status,
    priority: priority ?? t.priority,
    assignees: assignees ?? t.assignees,
    responded: responded ?? t.responded,
    updates: updates ?? t.updates,
    roomId: roomId ?? t.roomId,
    sourceMessageId: sourceMessageId ?? t.sourceMessageId,
    latestMessageId: latestMessageId ?? t.latestMessageId,
    latestUpdate: latestUpdate ?? t.latestUpdate,
    createdAt: t.createdAt,
    updatedAt: updatedAt ?? t.updatedAt,
  );

  String? _nonEmptyOrNull(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Health check summary matching the `/health` contract without network I/O.
  Future<Map<String, dynamic>> checkHealth() async => <String, dynamic>{
    'ok': true,
    'status': 'ok',
    'version': kAppVersion,
    'peers': _peers.length,
    'demo': true,
  };

  @override
  Future<ConnectionTestResult> testConnection() async => ConnectionTestResult(
    ok: true,
    message: _t(
      '데모 허브 연결 준비 완료 (피어 ${_peers.length}개)',
      'Demo Hub ready (${_peers.length} peers)',
    ),
    peerCount: _peers.length,
  );

  @override
  Future<HubSnapshot> fetchSnapshot() async => _buildSnapshot();

  @override
  Future<List<HumanApproval>> fetchApprovals({String status = 'all'}) async {
    final normalized = status.trim().toLowerCase();
    if (normalized.isEmpty || normalized == 'all') {
      return List<HumanApproval>.unmodifiable(_approvals);
    }
    return List<HumanApproval>.unmodifiable(
      _approvals.where((a) {
        final current = a.status.trim().toLowerCase();
        if (normalized == 'pending') return a.isPending;
        return current == normalized;
      }),
    );
  }

  @override
  Future<HumanApproval> decideApproval(
    int approvalId, {
    required String decision,
    String? note,
    String? decidedBy,
  }) async {
    final idx = _approvals.indexWhere((a) => a.id == approvalId);
    if (idx < 0) {
      throw HubApiException('approval_not_found', statusCode: 404);
    }
    final current = _approvals[idx];
    if (!current.isPending) {
      throw HubApiException('approval_already_decided', statusCode: 409);
    }
    final normalized = decision.trim().toLowerCase();
    final nextStatus = switch (normalized) {
      'approve' || 'approved' => 'approved',
      'reject' || 'rejected' => 'rejected',
      'revise' || 'revised' || 'revision_requested' => 'revised',
      _ => '',
    };
    if (nextStatus.isEmpty) {
      throw HubApiException('invalid_decision', statusCode: 400);
    }
    final trimmedNote = note?.trim() ?? '';
    if (nextStatus == 'revised' && trimmedNote.isEmpty) {
      throw HubApiException('revision_note_required', statusCode: 400);
    }
    final updated = current.copyWith(
      status: nextStatus,
      decisionNote: trimmedNote.isNotEmpty ? trimmedNote : null,
      decidedBy: decidedBy?.trim().isNotEmpty == true
          ? decidedBy!.trim()
          : 'me',
      decidedAt: _nowIso(),
    );
    _approvals[idx] = updated;
    _emitSnapshot();
    return updated;
  }

  @override
  Future<LinkSafetyResult> checkLinkSafety(String url, {String? label}) async {
    final local = assessLinkSafetyLocally(url, linkLabel: label);
    return LinkSafetyResult(
      url: local.url,
      finalUrl: local.finalUrl,
      host: local.host,
      finalHost: local.finalHost,
      scheme: local.scheme,
      risk: local.risk,
      reasons: local.reasons,
      redirectCount: local.redirectCount,
      httpStatus: local.httpStatus,
      contentType: local.contentType,
      probeStatus: 'demo_local',
    );
  }

  @override
  Future<VersionInfo> fetchVersionInfo({
    String appVersion = kAppVersion,
    bool refresh = false,
  }) async => VersionInfo(
    serverVersion: kAppVersion,
    appVersion: appVersion,
    repo: 'insightflo/peers-bridge',
    checkedAt: _nowIso(),
    serverUpdateAvailable: false,
    appUpdateAvailable: false,
    versionMismatch: false,
    updateAvailable: false,
    deployMode: 'demo',
    selfUpdateEnabled: false,
  );

  /// Demo mode never queries GitHub Releases over the network.
  Future<VersionInfo?> fetchLatestRelease() async => null;

  @override
  Future<ServerUpdateResult> triggerServerUpdate() async => ServerUpdateResult(
    ok: false,
    status: 'demo',
    error: 'demo_mode',
    message: _t(
      '데모 모드에서는 서버 자가 업데이트를 실행할 수 없습니다.',
      'Server self-update is not available in Demo Mode.',
    ),
  );

  @override
  Future<PeerUpdateResult> triggerPeerUpdate(String peerId) async {
    final idx = _peers.indexWhere((p) => p.id == peerId);
    if (idx < 0) {
      return PeerUpdateResult(
        ok: false,
        status: 'failed',
        detail: _t('피어를 찾을 수 없습니다.', 'Peer not found.'),
        targetId: peerId,
      );
    }
    final peer = _peers[idx];
    final mode = peer.updateMode;
    final isBotChat = mode == 'bot_chat';
    final detail = isBotChat
        ? _t(
            '봇에게 업데이트 요청을 보냈습니다. 데모에서는 바로 최신 상태로 표시됩니다.',
            'Update request sent to the bot. Demo Mode marks it up to date immediately.',
          )
        : _t(
            '자동 업데이트가 완료되었습니다. 데모에서는 바로 최신 상태로 표시됩니다.',
            'Automatic update completed. Demo Mode marks it up to date immediately.',
          );
    const status = 'updated';
    _peers[idx] = _copyPeer(
      peer,
      updateAvailable: false,
      updateMode: mode,
      remoteUpdateStatus: status,
      remoteUpdateDetail: detail,
    );
    _emitSnapshot();
    return PeerUpdateResult(
      ok: true,
      mode: mode,
      status: status,
      detail: detail,
      targetId: peerId,
      roomId: isBotChat ? 'direct:$peerId' : null,
    );
  }

  String _effectiveRoomId(ChatMessage m) {
    final rid = m.roomId?.trim() ?? '';
    if (rid.isNotEmpty) return rid;
    if (m.fromId == 'me' || m.fromId == 'dashboard') {
      return 'direct:${m.toId}';
    }
    if (m.toId == 'me' || m.toId == 'dashboard') {
      return 'direct:${m.fromId}';
    }
    final pair = [m.fromId, m.toId]..sort();
    return 'peer:${pair[0]}:${pair[1]}';
  }

  @override
  Future<MessagePage> fetchRoomMessages(
    String roomId, {
    int limit = 50,
    int? beforeId,
  }) async {
    final normalized = roomId.trim();
    var filtered = _messages.where((m) {
      if (normalized == 'history') return true;
      return _effectiveRoomId(m) == normalized;
    }).toList()..sort((a, b) => a.id.compareTo(b.id));

    if (beforeId != null) {
      filtered = filtered.where((m) => m.id < beforeId).toList();
    }

    final safeLimit = limit <= 0 ? 50 : limit;
    final hasMore = filtered.length > safeLimit;
    final page = hasMore
        ? filtered.sublist(filtered.length - safeLimit)
        : filtered;
    final nextBeforeId = hasMore && page.isNotEmpty ? page.first.id : null;

    return MessagePage(
      messages: List<ChatMessage>.unmodifiable(page),
      hasMore: hasMore,
      nextBeforeId: nextBeforeId,
    );
  }

  @override
  Future<MessageAttachment> uploadAttachment({
    required List<int> bytes,
    required String filename,
    String? fromId,
  }) async {
    final cleanName = filename.trim().isEmpty
        ? 'attachment.bin'
        : filename.trim();
    final id = 'demo_att_${_nextAttachmentSeq++}';
    final attachment = MessageAttachment(
      id: id,
      name: cleanName,
      size: bytes.length,
      mime: _detectMimeType(cleanName),
      sha256: 'demo-sha256-$id',
    );
    _attachmentsById[id] = attachment;
    return attachment;
  }

  @override
  Future<void> sendMessage({
    String? fromId,
    String? toId,
    List<String>? toIds,
    required String text,
    String? roomId,
    int? replyToId,
    bool createTask = false,
    List<String>? attachments,
  }) async {
    final senderId = (fromId != null && fromId.trim().isNotEmpty)
        ? fromId.trim()
        : 'me';
    final sender = _peerById(senderId);

    final targets = <String>[];
    if (toIds != null && toIds.isNotEmpty) {
      for (final id in toIds) {
        final trimmed = id.trim();
        if (trimmed.isNotEmpty && !targets.contains(trimmed)) {
          targets.add(trimmed);
        }
      }
    } else if (toId != null && toId.trim().isNotEmpty) {
      targets.add(toId.trim());
    } else if (roomId != null && roomId.startsWith('direct:')) {
      targets.add(roomId.substring(7));
    } else if (roomId == 'all') {
      targets.addAll(
        _peers.where((p) => !p.isHuman && p.isOnline).map((p) => p.id),
      );
    } else if (roomId != null) {
      for (final room in _rooms) {
        if (room.id == roomId) {
          targets.addAll(room.members);
          break;
        }
      }
    }

    if (targets.isEmpty) {
      targets.add('scout');
    }

    final resolvedRoomId = (roomId != null && roomId.trim().isNotEmpty)
        ? roomId.trim()
        : (targets.length == 1 ? 'direct:${targets.first}' : 'all');

    final resolvedAttachments = <MessageAttachment>[];
    if (attachments != null) {
      for (final attId in attachments) {
        final existing = _attachmentsById[attId];
        if (existing != null) {
          resolvedAttachments.add(existing);
        } else if (attId.trim().isNotEmpty) {
          resolvedAttachments.add(
            MessageAttachment(
              id: attId.trim(),
              name: attId.trim(),
              size: 0,
              mime: 'application/octet-stream',
            ),
          );
        }
      }
    }

    final replyTarget = replyToId != null ? _messageById(replyToId) : null;
    final sentAt = _nowIso();
    var hadOfflineTarget = false;
    var hubBotTarget = false;
    final onlineBotTargets = <PeerInfo>[];

    for (final targetId in targets) {
      final isHubBot = targetId == 'hubbot';
      if (isHubBot) hubBotTarget = true;
      final targetPeer = _peerById(targetId);
      final isOnline = targetPeer?.isOnline ?? (isHubBot && _hubBotInfo.online);
      if (!isOnline) {
        hadOfflineTarget = true;
      } else if (targetPeer != null &&
          !targetPeer.isHuman &&
          !targetPeer.muted) {
        onlineBotTargets.add(targetPeer);
      }

      final msg = ChatMessage(
        id: _nextMessageId++,
        fromId: senderId,
        toId: targetId,
        fromAlias: sender?.alias ?? senderId,
        fromDisplayName: sender?.displayName ?? sender?.alias ?? senderId,
        toAlias: targetPeer?.alias ?? (isHubBot ? _hubBotInfo.label : targetId),
        text: text,
        sentAt: sentAt,
        delivered: isOnline,
        deliveredAt: isOnline ? sentAt : null,
        roomId: resolvedRoomId,
        replyToId: replyToId,
        replyToFromId: replyTarget?.fromId,
        replyToAlias: replyTarget?.senderLabel,
        replyToText: replyTarget?.text,
        attachments: List<MessageAttachment>.unmodifiable(resolvedAttachments),
      );
      _messages.add(msg);
      _emitEvent(_buildMessageEvent(msg));
    }

    if (createTask) {
      final summaryTitle = text.trim().isEmpty
          ? _t('첨부파일 확인 요청', 'Attachment review request')
          : (text.trim().length > 48
                ? '${text.trim().substring(0, 48)}…'
                : text.trim());
      final createdAt = _nowIso();
      _tasks.insert(
        0,
        TaskItem(
          id: _nextTaskId++,
          title: summaryTitle,
          description: text.trim(),
          status: onlineBotTargets.isNotEmpty ? 'in_progress' : 'queued',
          priority: 'normal',
          assignees: List<String>.unmodifiable(targets),
          roomId: resolvedRoomId,
          latestUpdate: _t('채팅에서 업무로 등록됨', 'Created from chat message'),
          createdAt: createdAt,
          updatedAt: createdAt,
          updates: [
            TaskUpdateEntry(
              at: createdAt,
              by: sender?.label ?? senderId,
              kind: 'created',
              text: _t('채팅 메시지로 업무 등록', 'Created task from chat'),
            ),
          ],
        ),
      );
      _emitSnapshot();
    } else if (hadOfflineTarget) {
      _emitSnapshot();
    }

    // Schedule simulated replies from online demo bots when the human operator
    // sends a message.
    if (senderId == 'me' || senderId == 'dashboard') {
      if (hubBotTarget && _hubBotInfo.online) {
        _scheduleHubBotReply(
          roomId: resolvedRoomId.isNotEmpty ? resolvedRoomId : 'direct:hubbot',
          userText: text,
          delay: replyDelay == Duration.zero
              ? Duration.zero
              : replyDelay,
        );
      }
      for (var i = 0; i < onlineBotTargets.length; i++) {
        final bot = onlineBotTargets[i];
        final stagger = replyDelay == Duration.zero
            ? Duration.zero
            : replyDelay + Duration(milliseconds: i * 180);
        _scheduleBotReply(
          bot: bot,
          roomId: resolvedRoomId,
          userText: text,
          attachmentCount: resolvedAttachments.length,
          delay: stagger,
        );
      }
    }
  }

  void _scheduleHubBotReply({
    required String roomId,
    required String userText,
    required Duration delay,
  }) {
    if (_closed) return;
    late final Timer timer;
    timer = Timer(delay, () {
      _pendingTimers.remove(timer);
      if (_closed) return;
      final sentAt = _nowIso();
      final reply = ChatMessage(
        id: _nextMessageId++,
        fromId: 'hubbot',
        toId: 'me',
        fromAlias: 'hubbot',
        fromDisplayName: _hubBotInfo.label,
        toAlias: _peerById('me')?.alias ?? 'Operator',
        text: _composeHubBotReply(userText),
        sentAt: sentAt,
        delivered: true,
        deliveredAt: sentAt,
        roomId: roomId,
      );
      _messages.add(reply);
      _hubBotInfo = HubBotInfo(
        id: _hubBotInfo.id,
        name: _hubBotInfo.name,
        displayName: _hubBotInfo.displayName,
        kind: _hubBotInfo.kind,
        isBuiltin: _hubBotInfo.isBuiltin,
        status: _hubBotInfo.status,
        online: _hubBotInfo.online,
        roomId: _hubBotInfo.roomId,
        activity: 'idle',
        activityDetail: '',
        summary: _hubBotInfo.summary,
        mode: _hubBotInfo.mode,
        provider: _hubBotInfo.provider,
        authType: _hubBotInfo.authType,
        model: _hubBotInfo.model,
        configured: _hubBotInfo.configured,
        confirmBeforeAction: _hubBotInfo.confirmBeforeAction,
        autoWelcome: _hubBotInfo.autoWelcome,
        avatarId: _hubBotInfo.avatarId,
        avatarColor: _hubBotInfo.avatarColor,
        pendingAction: _hubBotInfo.pendingAction,
        lastMessage: HubBotLastMessage(
          id: reply.id,
          fromId: 'hubbot',
          text: reply.text,
          createdAt: sentAt,
        ),
        enabledSkills: _hubBotInfo.enabledSkills,
        lastDreamAt: _hubBotInfo.lastDreamAt,
        pendingEvolutionsCount: _hubBotInfo.pendingEvolutionsCount,
      );
      _emitEvent(_buildMessageEvent(reply));
      _emitSnapshot();
    });
    _pendingTimers.add(timer);
  }

  String _composeHubBotReply(String userText) {
    final trimmed = userText.trim();
    final lower = trimmed.toLowerCase();
    if (trimmed.contains('설정') || lower.contains('setup') ||
        lower.contains('config')) {
      return _t(
        '⚙️ **허브봇 AI 두뇌 설정**\n'
            '• 구독 인증: ChatGPT / Claude / Grok 구독 토큰 연결\n'
            '• API 키: OpenAI · Anthropic · Gemini · OpenRouter · Ollama\n'
            '• 운영 옵션: 실행 전 확인, 첫 진입 자동 환영\n'
            '채팅 상단의 ⚙️ 아이콘을 눌러 바로 설정할 수 있어요.\n\n'
            '[선택지]\n'
            '- 구독 인증 안내\n'
            '- API 키 설정 안내',
        '⚙️ **HubBot AI Brain Settings**\n'
            '• Subscription auth: ChatGPT / Claude / Grok\n'
            '• API keys: OpenAI · Anthropic · Gemini · OpenRouter · Ollama\n'
            '• Options: confirm before actions, auto welcome\n'
            'Tap the ⚙️ icon in the chat header to configure.\n\n'
            '[choices]\n'
            '- Subscription auth guide\n'
            '- API key setup guide',
      );
    }
    if (trimmed.contains('구독') || lower.contains('subscription')) {
      return _t(
        '🔐 구독 인증은 ChatGPT·Claude·Grok 구독을 그대로 연결합니다. '
            '설정 > 구독 인증에서 시작하고, 표시되는 주소와 코드를 브라우저에 입력해 주세요.\n\n'
            '[선택지]\n- API 키 설정 안내\n- 운영 옵션 안내',
        '🔐 Subscription auth reuses your ChatGPT/Claude/Grok plan. '
            'Open Settings > Subscription, then enter the shown URL and code in your browser.\n\n'
            '[choices]\n- API key setup guide\n- Operating options guide',
      );
    }
    if (trimmed.contains('API') || trimmed.contains('api')) {
      return _t(
        '🔑 API 키 방식은 OpenAI·Anthropic·Gemini·OpenRouter·Ollama를 지원합니다. '
            '설정 > API 키에서 Base URL과 모델을 확인하고 키를 저장해 주세요.\n\n'
            '[선택지]\n- 연결 테스트\n- 운영 옵션 안내',
        '🔑 API-key mode supports OpenAI, Anthropic, Gemini, OpenRouter and Ollama. '
            'In Settings > API Key, confirm the base URL/model and save your key.\n\n'
            '[choices]\n- Connection test\n- Operating options guide',
      );
    }
    return _t(
      '안녕하세요! 허브봇입니다. 봇 연결, 업무 보드, 메시지, AI 두뇌 설정을 도와드릴게요.\n\n'
          '[선택지]\n- 봇 연결 안내\n- 프로젝트 상태 요약\n- 허브봇 설정',
      'Hi, I am HubBot. I can help with bots, the task board, messages, and AI brain settings.\n\n'
          '[choices]\n- Connect a bot\n- Project status summary\n- HubBot settings',
    );
  }

  @override
  Future<HubBotConfig> fetchHubBotConfig() async => _hubBotConfig;

  @override
  Future<HubBotConfig> saveHubBotConfig(Map<String, dynamic> body) async {
    final mode =
        (body['mode'] ?? _hubBotConfig.mode).toString().trim().isEmpty
        ? _hubBotConfig.mode
        : body['mode'].toString();
    final provider = (body['provider'] ?? _hubBotConfig.provider).toString();
    final configured =
        provider.trim().isNotEmpty || body['configured'] == true;
    _hubBotConfig = HubBotConfig(
      configured: configured,
      mode: mode,
      provider: provider,
      authType: (body['auth_type'] ?? _hubBotConfig.authType).toString(),
      model: (body['model'] ?? _hubBotConfig.model).toString(),
      baseUrl: (body['base_url'] ?? _hubBotConfig.baseUrl).toString(),
      apiKeySet: body['api_key']?.toString().trim().isNotEmpty == true ||
          _hubBotConfig.apiKeySet,
      apiKeyHint: _apiKeyHintFor(body['api_key']),
      confirmBeforeAction: body['confirm_before_action'] == null
          ? _hubBotConfig.confirmBeforeAction
          : body['confirm_before_action'] == true,
      autoWelcome: body['auto_welcome'] == null
          ? _hubBotConfig.autoWelcome
          : body['auto_welcome'] == true,
      proactiveWatchdog: body['proactive_watchdog'] == null
          ? _hubBotConfig.proactiveWatchdog
          : body['proactive_watchdog'] == true,
      stallThresholdMinutes:
          (body['stall_threshold_minutes'] as num?)?.toInt() ??
          _hubBotConfig.stallThresholdMinutes,
      systemPrompt:
          (body['system_prompt'] ?? _hubBotConfig.systemPrompt).toString(),
      defaultGuidelines: _hubBotConfig.defaultGuidelines,
      defaultSystemPrompt: _hubBotConfig.defaultSystemPrompt,
      providers: _hubBotConfig.providers,
      cliStatus: _hubBotConfig.cliStatus,
      authFlow: _hubBotFlow,
      decisionMode: _decisionModeFromBody(body),
      decisionEnabled: _decisionModeFromBody(body) != 'off',
      decisionProvider:
          (body['decision_provider'] ?? _hubBotConfig.decisionProvider)
              .toString()
              .trim(),
      decisionModel: (body['decision_model'] ?? _hubBotConfig.decisionModel)
          .toString()
          .trim(),
      decisionBaseUrl:
          (body['decision_base_url'] ?? _hubBotConfig.decisionBaseUrl)
              .toString()
              .trim(),
      hasDecisionApiKey:
          body['decision_api_key']?.toString().trim().isNotEmpty == true ||
              _hubBotConfig.hasDecisionApiKey,
      decisionApiKeyHint: _decisionApiKeyHintFor(body['decision_api_key']),
      decisionConfidenceThreshold:
          (body['decision_confidence_threshold'] as num?)?.toDouble() ??
              _hubBotConfig.decisionConfidenceThreshold,
      decisionProviders: _hubBotConfig.decisionProviders,
      decisionStats: _hubBotDecisionStats,
      updatedAt: _nowIso(),
    );
    _hubBotInfo = HubBotInfo(
      id: _hubBotInfo.id,
      name: _hubBotInfo.name,
      displayName: _hubBotInfo.displayName,
      kind: _hubBotInfo.kind,
      isBuiltin: _hubBotInfo.isBuiltin,
      status: _hubBotInfo.status,
      online: _hubBotInfo.online,
      roomId: _hubBotInfo.roomId,
      activity: _hubBotInfo.activity,
      activityDetail: _hubBotInfo.activityDetail,
      summary: _hubBotInfo.summary,
      mode: _hubBotConfig.mode,
      provider: _hubBotConfig.provider,
      authType: _hubBotConfig.authType,
      model: _hubBotConfig.model,
      configured: _hubBotConfig.configured,
      confirmBeforeAction: _hubBotConfig.confirmBeforeAction,
      autoWelcome: _hubBotConfig.autoWelcome,
      avatarId: _hubBotInfo.avatarId,
      avatarColor: _hubBotInfo.avatarColor,
      pendingAction: _hubBotInfo.pendingAction,
      lastMessage: _hubBotInfo.lastMessage,
      proactiveWatchdog: _hubBotConfig.proactiveWatchdog,
      stallThresholdMinutes: _hubBotConfig.stallThresholdMinutes,
      needsYouCount: _hubBotInfo.needsYouCount,
      activeMemoriesCount: _hubBotMemories.length,
      runningMissionsCount: _hubBotMissions.where((m) => m.isRunning).length,
      enabledSkills: _hubBotInfo.enabledSkills,
      lastDreamAt: _hubBotInfo.lastDreamAt,
      pendingEvolutionsCount: _hubBotEvolutions
          .where((e) => e.isProposed)
          .length,
    );
    _emitSnapshot();
    return _hubBotConfig;
  }

  String _apiKeyHintFor(dynamic rawKey) {
    final key = rawKey?.toString().trim() ?? '';
    if (key.isEmpty) return _hubBotConfig.apiKeyHint;
    final tail = key.length <= 4 ? key : key.substring(key.length - 4);
    return '••••$tail';
  }

  String _decisionApiKeyHintFor(dynamic rawKey) {
    final key = rawKey?.toString().trim() ?? '';
    if (key.isEmpty) return _hubBotConfig.decisionApiKeyHint;
    final tail = key.length <= 4 ? key : key.substring(key.length - 4);
    return '••••$tail';
  }

  /// Resolves the 3-stage decision mode from a `PUT /hubbot/config` body,
  /// honouring the legacy `decision_enabled` boolean alias.
  String _decisionModeFromBody(Map<String, dynamic> body) {
    final raw = body['decision_mode']?.toString().trim().toLowerCase();
    if (raw == 'off' || raw == 'shadow' || raw == 'on') return raw!;
    final enabled = body['decision_enabled'];
    if (enabled is bool) return enabled ? 'on' : 'off';
    return _hubBotConfig.decisionMode;
  }

  @override
  Future<HubBotConfig> resetHubBotConfig() async {
    _hubBotConfig = HubBotConfig(
      mode: 'builtin_stage1',
      providers: _hubBotConfig.providers,
      cliStatus: _hubBotConfig.cliStatus,
      decisionProviders: _hubBotConfig.decisionProviders,
    );
    _hubBotDecisionStats = const HubBotDecisionStats.empty();
    _hubBotInfo = HubBotInfo(
      displayName: _hubBotInfo.label,
      summary: _hubBotInfo.summary,
      mode: 'builtin_stage1',
      avatarId: _hubBotInfo.avatarId,
      lastMessage: _hubBotInfo.lastMessage,
      needsYouCount: _hubBotInfo.needsYouCount,
      activeMemoriesCount: _hubBotMemories.length,
      runningMissionsCount: _hubBotMissions.where((m) => m.isRunning).length,
    );
    _hubBotFlow = null;
    _emitSnapshot();
    return _hubBotConfig;
  }

  @override
  Future<HubBotTestResult> testHubBotConnection({
    Map<String, dynamic>? override,
  }) async => HubBotTestResult(
    ok: _hubBotConfig.configured || _hubBotInfo.configured,
    message: _hubBotConfig.configured
        ? _t('연결 테스트 성공', 'Connection test passed')
        : _t('기본 모드에서는 연결 테스트가 필요 없습니다.', 'Built-in mode needs no connection test.'),
    provider: _hubBotConfig.provider,
    model: _hubBotConfig.model,
    latencyMs: 42,
  );

  @override
  Future<HubBotDecisionTestResult> testHubBotDecision({
    Map<String, dynamic>? override,
  }) async {
    final provider =
        (override?['decision_provider'] ?? _hubBotConfig.decisionProvider)
            .toString()
            .trim();
    final spec = _hubBotConfig.decisionProviders.firstWhere(
      (p) => p.id == provider,
      orElse: () => const HubBotDecisionProviderInfo(id: 'none'),
    );
    final rawModel = override?['decision_model'] ??
        (spec.defaultModel.isNotEmpty
            ? spec.defaultModel
            : _hubBotConfig.decisionModel);
    final model = rawModel.toString().trim();
    const latencyMs = 38;
    _hubBotDecisionStats = HubBotDecisionStats(
      totalCalls: _hubBotDecisionStats.totalCalls + 1,
      fastPathHits: _hubBotDecisionStats.fastPathHits + 1,
      compressedLlmHits: _hubBotDecisionStats.compressedLlmHits,
      shadowCalls: _hubBotDecisionStats.shadowCalls +
          (_hubBotConfig.decisionMode == 'shadow' ? 1 : 0),
      localSkips: _hubBotDecisionStats.localSkips,
      abstains: _hubBotDecisionStats.abstains,
      fallbacks: _hubBotDecisionStats.fallbacks,
      avgLatencyMs: latencyMs,
      estimatedTokensSaved: _hubBotDecisionStats.estimatedTokensSaved + 940,
    );
    _hubBotConfig = _hubBotConfig.copyWithDecision(
      decisionStats: _hubBotDecisionStats,
      updatedAt: _nowIso(),
    );
    _emitSnapshot();
    return HubBotDecisionTestResult(
      ok: true,
      provider: provider.isEmpty ? 'none' : provider,
      model: model,
      intent: 'find_status',
      localProb: 0.92,
      confidence: 0.88,
      verdict: 'fast_path',
      latencyMs: latencyMs,
      message: _t('디시전 테스트 성공', 'Decision test passed'),
    );
  }

  @override
  Future<HubBotLocalDecisionStatus> fetchHubBotLocalDecisionStatus({
    String provider = 'local-ollama',
  }) async {
    final target = provider.trim().isEmpty
        ? 'local-ollama'
        : provider.trim();
    final models = fallbackHubBotLocalDecisionModels(target);
    return HubBotLocalDecisionStatus(
      available: true,
      provider: target,
      runtimeInstalled: true,
      runtimeRunning: true,
      installedModels: <String>[models.first.id],
      recommendedModels: models,
    );
  }

  @override
  Future<HubBotLocalDecisionStatus> installHubBotLocalDecisionModel(
    String model, {
    required bool confirmed,
    String provider = 'local-ollama',
  }) async {
    final target = provider.trim().isEmpty
        ? 'local-ollama'
        : provider.trim();
    final clean = model.trim();
    final allowlist = fallbackHubBotLocalDecisionModels(target);
    final allowed = allowlist.any((m) => m.id == clean);
    final installed = <String>[allowlist.first.id];
    if (!confirmed || !allowed) {
      return HubBotLocalDecisionStatus(
        available: true,
        provider: target,
        runtimeInstalled: true,
        runtimeRunning: true,
        installedModels: installed,
        recommendedModels: allowlist,
        activeInstallStatus: confirmed ? 'error' : 'cancelled',
        activeInstallModel: clean,
        activeInstallMessage: confirmed
            ? _t('지원하지 않는 로컬 모델입니다.', 'Unsupported local model.')
            : _t('사용자 승인이 필요합니다.', 'User approval is required.'),
      );
    }
    return HubBotLocalDecisionStatus(
      available: true,
      provider: target,
      runtimeInstalled: true,
      runtimeRunning: true,
      installedModels: <String>[...installed, clean],
      recommendedModels: [
        for (final m in allowlist)
          HubBotLocalDecisionModel(
            id: m.id,
            label: m.label,
            sizeHint: m.sizeHint,
            installed: true,
          ),
      ],
      activeInstallStatus: 'succeeded',
      activeInstallModel: clean,
      activeInstallMessage: _t('설치를 완료했습니다.', 'Install finished.'),
    );
  }

  @override
  Future<HubBotAuthFlow> startHubBotAuth(String provider) async {
    final pasteCode = provider == 'claude-sub';
    _hubBotFlow = HubBotAuthFlow(
      flowId: 'demo-flow-${provider.trim()}',
      provider: provider.trim(),
      status: pasteCode ? 'awaiting_code' : 'pending',
      method: pasteCode ? 'paste_code' : 'device_code',
      verificationUrl: pasteCode
          ? 'https://claude.ai/login'
          : 'https://chatgpt.com/auth/device',
      userCode: pasteCode ? '' : 'HUB-4242',
      expiresAt: _isoOffset(const Duration(minutes: 10)),
    );
    return _hubBotFlow!;
  }

  @override
  Future<HubBotAuthFlow> fetchHubBotAuthStatus({String? flowId}) async {
    final flow = _hubBotFlow ??
        HubBotAuthFlow(
          flowId: flowId ?? '',
          provider: 'chatgpt-sub',
          status: 'pending',
          method: 'device_code',
        );
    return flow;
  }

  @override
  Future<HubBotAuthFlow> submitHubBotAuthCode(
    String flowId,
    String code,
  ) async {
    final ok = code.trim().isNotEmpty;
    _hubBotFlow = HubBotAuthFlow(
      flowId: flowId,
      provider: _hubBotFlow?.provider ?? 'claude-sub',
      status: ok ? 'authorized' : 'error',
      method: 'paste_code',
      error: ok ? '' : '코드를 입력해 주세요.',
    );
    return _hubBotFlow!;
  }

  @override
  Future<HubBotAuthFlow> cancelHubBotAuth(String flowId) async {
    _hubBotFlow = HubBotAuthFlow(
      flowId: flowId,
      provider: _hubBotFlow?.provider ?? '',
      status: 'cancelled',
    );
    return _hubBotFlow!;
  }

  @override
  Future<HubBotAuthFlow> signOutHubBotAuth(String provider) async {
    _hubBotFlow = null;
    return HubBotAuthFlow(provider: provider, status: 'signed_out');
  }

  @override
  Future<Map<String, dynamic>> triggerHubBotWelcome() async {
    final already = _messages.any((m) => m.roomId == 'direct:hubbot');
    if (already) return {'ok': true, 'seeded': false};
    final sentAt = _nowIso();
    final msg = ChatMessage(
      id: _nextMessageId++,
      fromId: 'hubbot',
      toId: 'me',
      fromAlias: 'hubbot',
      fromDisplayName: _hubBotInfo.label,
      toAlias: _peerById('me')?.alias ?? 'Operator',
      text: _composeHubBotReply(''),
      sentAt: sentAt,
      delivered: true,
      deliveredAt: sentAt,
      roomId: 'direct:hubbot',
    );
    _messages.add(msg);
    _emitEvent(_buildMessageEvent(msg));
    return {'ok': true, 'seeded': true, 'id': msg.id};
  }

  /// Demo-only hook: toggles HubBot's live working state so widgets/tests can
  /// exercise presence surfaces without a real backend.
  void demoSetHubBotWorking({bool working = true, String? detail}) {
    final detailText = (detail ?? '').trim();
    _hubBotInfo = HubBotInfo(
      id: _hubBotInfo.id,
      name: _hubBotInfo.name,
      displayName: _hubBotInfo.displayName,
      kind: _hubBotInfo.kind,
      isBuiltin: _hubBotInfo.isBuiltin,
      status: _hubBotInfo.status,
      online: _hubBotInfo.online,
      roomId: _hubBotInfo.roomId,
      activity: working ? 'working' : 'idle',
      activityDetail: working
          ? (detailText.isNotEmpty
                ? detailText
                : _t('입력 중…', 'Typing…'))
          : '',
      activityUpdatedAt: working
          ? DateTime.now().millisecondsSinceEpoch
          : null,
      summary: _hubBotInfo.summary,
      mode: _hubBotInfo.mode,
      provider: _hubBotInfo.provider,
      authType: _hubBotInfo.authType,
      model: _hubBotInfo.model,
      configured: _hubBotInfo.configured,
      confirmBeforeAction: _hubBotInfo.confirmBeforeAction,
      autoWelcome: _hubBotInfo.autoWelcome,
      avatarId: _hubBotInfo.avatarId,
      avatarColor: _hubBotInfo.avatarColor,
      pendingAction: _hubBotInfo.pendingAction,
      lastMessage: _hubBotInfo.lastMessage,
      proactiveWatchdog: _hubBotInfo.proactiveWatchdog,
      stallThresholdMinutes: _hubBotInfo.stallThresholdMinutes,
      needsYouCount: _hubBotInfo.needsYouCount,
      activeMemoriesCount: _hubBotInfo.activeMemoriesCount,
      runningMissionsCount: _hubBotInfo.runningMissionsCount,
      enabledSkills: _hubBotInfo.enabledSkills,
      lastDreamAt: _hubBotInfo.lastDreamAt,
      pendingEvolutionsCount: _hubBotInfo.pendingEvolutionsCount,
    );
    _emitSnapshot();
  }

  @override
  Future<HubBotBriefing> fetchHubBotBriefing() async => _hubBotBriefing;

  @override
  Future<HubBotBriefing> triggerHubBotWatchdogScan({
    bool postToChat = true,
    bool force = true,
  }) async {
    _hubBotBriefing = HubBotBriefing(
      generatedAt: _nowIso(),
      summary: _t(
        '점검 완료: 대기 중인 승인 1건, 멈춘 작업 없음.',
        'Scan complete: 1 pending approval, no stalled tasks.',
      ),
      needsYouCount: 1,
      pendingApprovals: _hubBotBriefing.pendingApprovals,
      proactiveWatchdog: _hubBotConfig.proactiveWatchdog,
      stallThresholdMinutes: _hubBotConfig.stallThresholdMinutes,
      postedToChat: postToChat,
    );
    _hubBotInfo = _hubBotInfoWith(
      needsYouCount: _hubBotBriefing.needsYouCount,
    );
    _emitSnapshot();
    return _hubBotBriefing;
  }

  @override
  Future<List<HubBotMemory>> fetchHubBotMemories() async =>
      List<HubBotMemory>.unmodifiable(_hubBotMemories);

  @override
  Future<HubBotMemory> createHubBotMemory({
    required String title,
    required String content,
    String scope = '',
  }) async {
    final now = _nowIso();
    final memory = HubBotMemory(
      id: _nextMemoryId++,
      title: title.trim(),
      content: content.trim(),
      active: true,
      scope: scope.trim().isEmpty ? 'shared' : scope.trim(),
      createdAt: now,
      updatedAt: now,
    );
    _hubBotMemories.add(memory);
    _hubBotInfo = _hubBotInfoWith(activeMemoriesCount: _hubBotMemories.length);
    _emitSnapshot();
    return memory;
  }

  @override
  Future<HubBotMemory> updateHubBotMemory(
    int id, {
    String? title,
    String? content,
    bool? active,
    String? scope,
  }) async {
    final index = _hubBotMemories.indexWhere((m) => m.id == id);
    if (index < 0) {
      throw HubApiException(_t('규칙을 찾을 수 없습니다.', 'Rule not found.'));
    }
    final updated = HubBotMemory(
      id: id,
      title: title ?? _hubBotMemories[index].title,
      content: content ?? _hubBotMemories[index].content,
      active: active ?? _hubBotMemories[index].active,
      scope: scope ?? _hubBotMemories[index].scope,
      createdAt: _hubBotMemories[index].createdAt,
      updatedAt: _nowIso(),
    );
    _hubBotMemories[index] = updated;
    _emitSnapshot();
    return updated;
  }

  @override
  Future<void> deleteHubBotMemory(int id) async {
    _hubBotMemories.removeWhere((m) => m.id == id);
    _hubBotInfo = _hubBotInfoWith(activeMemoriesCount: _hubBotMemories.length);
    _emitSnapshot();
  }

  @override
  Future<HubBotSeedGuidelinesResult?> seedHubBotDefaultGuidelines() async {
    final existingIds = <String>{
      for (final memory in _hubBotMemories) memory.title.trim().toLowerCase(),
    };
    final now = _nowIso();
    final created = <HubBotMemory>[];
    var skipped = 0;
    for (final guideline in kDemoHubBotDefaultGuidelines) {
      final key = guideline.title.trim().toLowerCase();
      if (existingIds.contains(key)) {
        skipped++;
        continue;
      }
      final memory = HubBotMemory(
        id: _nextMemoryId++,
        title: guideline.title.trim(),
        content: guideline.rule.trim(),
        active: true,
        scope: 'shared',
        createdAt: now,
        updatedAt: now,
      );
      _hubBotMemories.add(memory);
      existingIds.add(key);
      created.add(memory);
    }
    if (created.isNotEmpty) {
      _hubBotInfo = _hubBotInfoWith(
        activeMemoriesCount: _hubBotMemories.length,
      );
      _emitSnapshot();
    }
    return HubBotSeedGuidelinesResult(
      createdCount: created.length,
      skipped: skipped,
      memories: List<HubBotMemory>.unmodifiable(_hubBotMemories),
    );
  }

  @override
  Future<List<HubBotMission>> fetchHubBotMissions() async =>
      List<HubBotMission>.unmodifiable(_hubBotMissions);

  @override
  Future<HubBotMission> createHubBotMission(String goal) async {
    final now = _nowIso();
    final mission = HubBotMission(
      id: _nextMissionId++,
      goal: goal.trim(),
      status: 'planned',
      summary: _t(
        '허브봇이 단계별 계획을 세웠습니다.',
        'HubBot drafted a step-by-step plan.',
      ),
      steps: [
        HubBotMissionStep(
          index: 0,
          title: _t('현재 상태 확인', 'Check current state'),
        ),
        HubBotMissionStep(
          index: 1,
          title: _t('작업 실행', 'Run the work'),
        ),
        HubBotMissionStep(
          index: 2,
          title: _t('결과 보고', 'Report the result'),
        ),
      ],
      createdAt: now,
      updatedAt: now,
    );
    _hubBotMissions.insert(0, mission);
    _emitSnapshot();
    return mission;
  }

  @override
  Future<HubBotMission> launchHubBotMission(int id) async {
    return _setMissionStatus(id, 'running');
  }

  @override
  Future<HubBotMission> cancelHubBotMission(int id) async {
    return _setMissionStatus(id, 'cancelled');
  }

  // ---- HubBot routines (in-memory preview parity with the broker store) ----

  @override
  Future<List<HubBotRoutine>> fetchHubBotRoutines() async =>
      List<HubBotRoutine>.unmodifiable(_hubBotRoutines);

  @override
  Future<HubBotRoutine> createHubBotRoutine(
    Map<String, dynamic> payload,
  ) async {
    final spec = HubBotRoutine.fromJson(payload);
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    final routine = HubBotRoutine(
      id: _nextRoutineId++,
      title: spec.title.trim().isEmpty
          ? _t('새 루틴', 'New routine')
          : spec.title.trim(),
      prompt: spec.prompt,
      scheduleKind: spec.scheduleKind,
      intervalMinutes: spec.intervalMinutes,
      timeOfDay: spec.timeOfDay,
      daysOfWeek: spec.daysOfWeek,
      timezone: spec.timezone,
      notifyPolicy: spec.notifyPolicy,
      allowBotOutreach: spec.allowBotOutreach,
      quietHoursStart: spec.quietHoursStart,
      quietHoursEnd: spec.quietHoursEnd,
      enabled: true,
      nextRunAt: _demoNextRunAt(spec, now),
      lastRunAt: 0,
      lastStatus: 'idle',
      lastSummary: '',
      runCount: 0,
      consecutiveFailures: 0,
      createdAt: now,
      updatedAt: now,
    );
    _hubBotRoutines.insert(0, routine);
    _emitSnapshot();
    return routine;
  }

  @override
  Future<HubBotRoutine> updateHubBotRoutine(
    int id,
    Map<String, dynamic> patch,
  ) async {
    final index = _hubBotRoutines.indexWhere((r) => r.id == id);
    if (index < 0) {
      throw HubApiException(_t('루틴을 찾을 수 없습니다.', 'Routine not found.'));
    }
    final current = _hubBotRoutines[index];
    final spec = HubBotRoutine.fromJson(patch);
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    final enabled = patch.containsKey('enabled') ? spec.enabled : current.enabled;
    final scheduleChanged =
        patch.containsKey('schedule_kind') ||
        patch.containsKey('interval_minutes') ||
        patch.containsKey('time_of_day') ||
        patch.containsKey('days_of_week');
    final updated = current.copyWith(
      title: patch.containsKey('title') ? spec.title : null,
      prompt: patch.containsKey('prompt') ? spec.prompt : null,
      scheduleKind: patch.containsKey('schedule_kind')
          ? spec.scheduleKind
          : null,
      intervalMinutes: patch.containsKey('interval_minutes')
          ? spec.intervalMinutes
          : null,
      timeOfDay: patch.containsKey('time_of_day') ? spec.timeOfDay : null,
      daysOfWeek: patch.containsKey('days_of_week') ? spec.daysOfWeek : null,
      timezone: patch.containsKey('timezone') ? spec.timezone : null,
      notifyPolicy: patch.containsKey('notify_policy')
          ? spec.notifyPolicy
          : null,
      allowBotOutreach: patch.containsKey('allow_bot_outreach')
          ? spec.allowBotOutreach
          : null,
      enabled: enabled,
      updatedAt: now,
    );
    final rescheduled = enabled
        ? (scheduleChanged || (patch.containsKey('enabled') && enabled))
              ? updated.copyWith(nextRunAt: _demoNextRunAt(updated, now))
              : updated
        : updated.copyWith(nextRunAt: 0);
    _hubBotRoutines[index] = rescheduled;
    _emitSnapshot();
    return rescheduled;
  }

  @override
  Future<void> deleteHubBotRoutine(int id) async {
    final before = _hubBotRoutines.length;
    _hubBotRoutines.removeWhere((r) => r.id == id);
    if (_hubBotRoutines.length == before) {
      throw HubApiException(_t('루틴을 찾을 수 없습니다.', 'Routine not found.'));
    }
    _emitSnapshot();
  }

  @override
  Future<HubBotRoutine> runHubBotRoutineNow(int id) async {
    final index = _hubBotRoutines.indexWhere((r) => r.id == id);
    if (index < 0) {
      throw HubApiException(_t('루틴을 찾을 수 없습니다.', 'Routine not found.'));
    }
    final current = _hubBotRoutines[index];
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    final summary = _t(
      '봇 3대 온라인 · 대기 중인 승인 없음.',
      '3 bots online · no pending approvals.',
    );
    final run = HubBotRoutineRun(
      id: _nextRoutineRunId++,
      routineId: current.id,
      trigger: 'manual',
      status: 'ok',
      notified: true,
      actions: const <String>['get_fleet_status', 'list_pending_approvals'],
      summary: summary,
      startedAt: now,
      finishedAt: now + 800,
    );
    final updated = current.copyWith(
      lastRunAt: now,
      lastStatus: 'ok',
      lastSummary: summary,
      runCount: current.runCount + 1,
      consecutiveFailures: 0,
      nextRunAt: current.enabled ? _demoNextRunAt(current, now) : 0,
      updatedAt: now,
      recentRuns: List<HubBotRoutineRun>.unmodifiable([
        run,
        ...current.recentRuns,
      ].take(20).toList()),
    );
    _hubBotRoutines[index] = updated;
    _emitSnapshot();
    return updated;
  }

  /// Next-run estimate for the demo preview (real math lives in the broker).
  int _demoNextRunAt(HubBotRoutine routine, int nowMs) {
    if (!routine.enabled) return 0;
    final minutes = routine.intervalMinutes <= 0
        ? 120
        : routine.intervalMinutes;
    final delta = switch (routine.normalizedScheduleKind) {
      'daily' => const Duration(days: 1),
      'weekly' => const Duration(days: 7),
      _ => Duration(minutes: minutes),
    };
    return nowMs + delta.inMilliseconds;
  }

  Set<String> _completedTaskRoomIds() => <String>{
    for (final task in _tasks)
      if (task.status.toLowerCase() == 'done' ||
          task.status.toLowerCase() == 'completed')
        'task:${task.id}',
  };

  HiddenTaskRoomPrefs _hiddenTaskPrefs() => HiddenTaskRoomPrefs(
    hiddenRoomIds: Set<String>.unmodifiable(_hiddenTaskRoomIds),
    autoHideCompleted: _autoHideCompletedTaskRooms,
  );

  @override
  Future<HiddenTaskRoomPrefs?> fetchHiddenTaskRooms() async =>
      _hiddenTaskPrefs();

  @override
  Future<HiddenTaskRoomPrefs?> saveHiddenTaskRooms({
    Set<String>? hiddenRoomIds,
    bool? autoHideCompleted,
  }) async {
    if (hiddenRoomIds != null) {
      _hiddenTaskRoomIds
        ..clear()
        ..addAll(
          hiddenRoomIds.map((id) => id.trim()).where((id) => id.isNotEmpty),
        );
    }
    if (autoHideCompleted != null) {
      _autoHideCompletedTaskRooms = autoHideCompleted;
    }
    return _hiddenTaskPrefs();
  }

  @override
  Future<HiddenTaskRoomPrefs?> hideAllCompletedTaskRooms() async {
    _hiddenTaskRoomIds.addAll(_completedTaskRoomIds());
    return _hiddenTaskPrefs();
  }

  @override
  Future<List<HubBotSkill>> fetchHubBotSkills() async =>
      List<HubBotSkill>.unmodifiable(_hubBotSkills);

  @override
  Future<List<HubBotSkill>> updateHubBotSkills(
    List<String> enabledSkills,
  ) async {
    final enabled = enabledSkills
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet();
    for (var i = 0; i < _hubBotSkills.length; i++) {
      _hubBotSkills[i] = _hubBotSkills[i].copyWith(
        enabled: enabled.contains(_hubBotSkills[i].id),
      );
    }
    _hubBotInfo = _hubBotInfoWith(enabledSkills: _enabledSkillIds());
    _emitSnapshot();
    return List<HubBotSkill>.unmodifiable(_hubBotSkills);
  }

  List<String> _enabledSkillIds() => [
    for (final skill in _hubBotSkills)
      if (skill.enabled) skill.id,
  ];

  @override
  Future<HubBotDreamResult?> runHubBotDream({bool dryRun = false}) async {
    final activeMemories = _hubBotMemories.where((m) => m.active).length;
    final duplicateTitles = <String>{};
    var duplicates = 0;
    for (final memory in _hubBotMemories) {
      if (!duplicateTitles.add(memory.label)) duplicates++;
    }
    final merged = dryRun ? 0 : duplicates;
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    final result = HubBotDreamResult(
      runId: (_lastHubBotDream?.runId ?? 0) + 1,
      dryRun: dryRun,
      scannedMessages: _messages.length,
      scannedTasks: _tasks.length,
      scannedApprovals: _approvals.length,
      scannedMemories: activeMemories,
      duplicatesFound: duplicates,
      mergedCount: merged,
      contradictionsFound: 0,
      staleRules: 0,
      patternsExtracted: dryRun ? 0 : 1,
      summary: dryRun
          ? _t(
              '미리보기입니다. 실제로 병합하지 않고 중복·모순만 확인했습니다.',
              'Preview only: duplicates and contradictions were checked without merging.',
            )
          : _t(
              '기억 통합 완료: 중복 $merged건 병합, 반복 패턴 1개 추출.',
              'Consolidation done: merged $merged duplicates, extracted 1 pattern.',
            ),
      lastDreamAt: dryRun ? _lastHubBotDream?.lastDreamAt : now,
    );
    _lastHubBotDream = result;
    if (!dryRun) {
      _hubBotInfo = _hubBotInfoWith(lastDreamAt: now);
      _emitSnapshot();
    }
    return result;
  }

  @override
  Future<List<HubBotEvolution>> fetchHubBotEvolutions({int limit = 30}) async {
    final items = _hubBotEvolutions.take(limit).toList();
    return List<HubBotEvolution>.unmodifiable(items);
  }

  @override
  Future<HubBotEvolution?> decideHubBotEvolution(
    int id,
    String decision, {
    String? note,
  }) async {
    final index = _hubBotEvolutions.indexWhere((e) => e.id == id);
    if (index < 0) {
      throw HubApiException(_t('제안을 찾을 수 없습니다.', 'Proposal not found.'));
    }
    final normalized = decision.trim().toLowerCase();
    final status = switch (normalized) {
      'accept' => 'accepted',
      'reject' => 'rejected',
      'prune' => 'pruned',
      _ => normalized,
    };
    final current = _hubBotEvolutions[index];
    final updated = HubBotEvolution(
      id: current.id,
      component: current.component,
      hypothesis: current.hypothesis,
      hypothesisHash: current.hypothesisHash,
      diffSummary: current.diffSummary,
      evidence: current.evidence,
      scoreBefore: current.scoreBefore,
      scoreAfter: current.scoreAfter,
      status: status,
      criticNote: (note != null && note.trim().isNotEmpty)
          ? note.trim()
          : current.criticNote,
      targetMemoryId: current.targetMemoryId,
      createdAt: current.createdAt,
      decidedAt: _nowIso(),
    );
    _hubBotEvolutions[index] = updated;
    _hubBotInfo = _hubBotInfoWith(
      pendingEvolutionsCount: _hubBotEvolutions
          .where((e) => e.isProposed)
          .length,
    );
    _emitSnapshot();
    return updated;
  }

  HubBotMission _setMissionStatus(int id, String status) {
    final index = _hubBotMissions.indexWhere((m) => m.id == id);
    if (index < 0) {
      throw HubApiException(_t('미션을 찾을 수 없습니다.', 'Mission not found.'));
    }
    final current = _hubBotMissions[index];
    _hubBotMissions[index] = HubBotMission(
      id: current.id,
      goal: current.goal,
      status: status,
      summary: current.summary,
      steps: status == 'running'
          ? [
              for (final step in current.steps)
                step.isDone
                    ? step
                    : HubBotMissionStep(
                        index: step.index,
                        title: step.title,
                        status: step.isActive ? 'running' : 'pending',
                        detail: step.detail,
                      ),
            ]
          : current.steps,
      createdAt: current.createdAt,
      updatedAt: _nowIso(),
    );
    _hubBotInfo = _hubBotInfoWith(
      runningMissionsCount: _hubBotMissions.where((m) => m.isRunning).length,
    );
    _emitSnapshot();
    return _hubBotMissions[index];
  }

  HubBotInfo _hubBotInfoWith({
    int? needsYouCount,
    int? activeMemoriesCount,
    int? runningMissionsCount,
    List<String>? enabledSkills,
    int? lastDreamAt,
    int? pendingEvolutionsCount,
  }) {
    return HubBotInfo(
      id: _hubBotInfo.id,
      name: _hubBotInfo.name,
      displayName: _hubBotInfo.displayName,
      kind: _hubBotInfo.kind,
      isBuiltin: _hubBotInfo.isBuiltin,
      status: _hubBotInfo.status,
      online: _hubBotInfo.online,
      roomId: _hubBotInfo.roomId,
      activity: _hubBotInfo.activity,
      activityDetail: _hubBotInfo.activityDetail,
      summary: _hubBotInfo.summary,
      mode: _hubBotInfo.mode,
      provider: _hubBotInfo.provider,
      authType: _hubBotInfo.authType,
      model: _hubBotInfo.model,
      configured: _hubBotInfo.configured,
      confirmBeforeAction: _hubBotInfo.confirmBeforeAction,
      autoWelcome: _hubBotInfo.autoWelcome,
      avatarId: _hubBotInfo.avatarId,
      avatarColor: _hubBotInfo.avatarColor,
      pendingAction: _hubBotInfo.pendingAction,
      lastMessage: _hubBotInfo.lastMessage,
      proactiveWatchdog: _hubBotConfig.proactiveWatchdog,
      stallThresholdMinutes: _hubBotConfig.stallThresholdMinutes,
      needsYouCount: needsYouCount ?? _hubBotInfo.needsYouCount,
      activeMemoriesCount:
          activeMemoriesCount ?? _hubBotInfo.activeMemoriesCount,
      runningMissionsCount:
          runningMissionsCount ?? _hubBotInfo.runningMissionsCount,
      enabledSkills: enabledSkills ?? _hubBotInfo.enabledSkills,
      lastDreamAt: lastDreamAt ?? _hubBotInfo.lastDreamAt,
      pendingEvolutionsCount:
          pendingEvolutionsCount ?? _hubBotInfo.pendingEvolutionsCount,
    );
  }

  void _scheduleBotReply({
    required PeerInfo bot,
    required String roomId,
    required String userText,
    required int attachmentCount,
    required Duration delay,
  }) {
    if (_closed) return;
    late final Timer timer;
    timer = Timer(delay, () {
      _pendingTimers.remove(timer);
      if (_closed) return;
      final latestBot = _peerById(bot.id);
      if (latestBot == null || !latestBot.isOnline || latestBot.muted) return;

      final replyText = _composeBotReply(
        bot: latestBot,
        roomId: roomId,
        userText: userText,
        attachmentCount: attachmentCount,
      );
      final sentAt = _nowIso();
      final reply = ChatMessage(
        id: _nextMessageId++,
        fromId: latestBot.id,
        toId: 'me',
        fromAlias: latestBot.alias ?? latestBot.id,
        fromDisplayName: latestBot.displayName ?? latestBot.label,
        toAlias: _peerById('me')?.alias ?? 'Operator',
        text: replyText,
        sentAt: sentAt,
        delivered: false,
        roomId: roomId,
      );
      _messages.add(reply);
      _emitEvent(_buildMessageEvent(reply));
    });
    _pendingTimers.add(timer);
  }

  String _composeBotReply({
    required PeerInfo bot,
    required String roomId,
    required String userText,
    required int attachmentCount,
  }) {
    final trimmed = userText.trim();
    final lower = trimmed.toLowerCase();
    final counts = _computeTaskCounts();
    final onlineCount = _peers.where((p) => !p.isHuman && p.isOnline).length;
    final totalBots = _peers.where((p) => !p.isHuman).length;

    // Handle quick-reply choices and common summary queries cleanly.
    if (trimmed.contains('프로젝트 상태 요약') ||
        lower.contains('project status summary')) {
      return _t(
        '📊 **데모 프로젝트 현황 요약**\n'
            '• 온라인 에이전트: $onlineCount / $totalBots대 (Scout, Builder 활성)\n'
            '• 업무 보드: 대기 ${counts['queued']} · 진행중 ${counts['in_progress']} · 확인필요 ${counts['review']} · 완료 ${counts['done']}\n'
            '• 다음 권장 작업: 업무 보드의 **확인필요(Review)** 카드를 검토해 보세요.\n\n'
            '[선택지]\n'
            '- 오늘 할 일 보기\n'
            '- 기능 안내',
        '📊 **Demo Project Status Summary**\n'
            '• Online agents: $onlineCount / $totalBots active\n'
            '• Task Board: ${counts['queued']} queued · ${counts['in_progress']} in progress · ${counts['review']} review · ${counts['done']} done\n'
            '• Next step: check the **Review** item on the Task Board.\n\n'
            '[choices]\n'
            '- Show today\'s tasks\n'
            '- Feature guide',
      );
    }

    if (trimmed.contains('오늘 할 일 보기') ||
        lower.contains("today's tasks") ||
        lower.contains('today tasks')) {
      final activeTasks = _tasks.where((t) => t.status != 'done').take(4);
      final buffer = StringBuffer(
        _t('📋 **진행·대기 중인 업무 목록**\n', '📋 **Active & Queued Tasks**\n'),
      );
      if (activeTasks.isEmpty) {
        buffer.writeln(
          _t('• 모든 업무가 완료되었습니다! 🎉', '• All tasks are complete! 🎉'),
        );
      } else {
        for (final t in activeTasks) {
          buffer.writeln('• [#${t.id}] ${t.title} (${t.status})');
        }
      }
      buffer.write(
        _t(
          '\n[선택지]\n- 프로젝트 상태 요약\n- 기능 안내',
          '\n[choices]\n- Project status summary\n- Feature guide',
        ),
      );
      return buffer.toString();
    }

    if (trimmed.contains('기능 안내') || lower.contains('feature guide')) {
      return _t(
        '✨ **peers-bridge 핵심 기능 안내**\n'
            '1. **채팅 탭**: 1:1 봇 대화, 그룹방(Launch Crew), 전체 대화방(@멘션 지원)\n'
            '2. **업무 보드**: 대기 → 진행중 → 확인필요 → 완료 상태 전환 및 추가 지시\n'
            '3. **봇 탭**: 온라인/오프라인 상태 확인, 오프라인 봇 깨우기(Wake), 새 봇 등록\n'
            '4. **첨부파일 & 선택지**: 파일 첨부 전송 및 버튼형 빠른 응답 지원\n\n'
            '[선택지]\n'
            '- 프로젝트 상태 요약\n'
            '- 오늘 할 일 보기',
        '✨ **peers-bridge Feature Guide**\n'
            '1. **Chats tab**: 1:1 bot chats, Group rooms (Launch Crew), and All Bots broadcast\n'
            '2. **Task Board**: Track tasks across Queued → In Progress → Review → Done\n'
            '3. **Bots tab**: Inspect online/offline agents, wake offline bots, or register new ones\n'
            '4. **Attachments & Quick Replies**: Share files and tap structured choice chips\n\n'
            '[choices]\n'
            '- Project status summary\n'
            '- Show today\'s tasks',
      );
    }

    if (attachmentCount > 0 && trimmed.isEmpty) {
      return _t(
        '첨부파일 $attachmentCount건을 잘 받았습니다. 데모 모드에서 파일 메타데이터를 확인했어요!',
        'Received $attachmentCount attachment(s) and verified metadata in Demo Mode!',
      );
    }

    if (bot.id == 'builder') {
      final snippet = trimmed.length > 60
          ? '${trimmed.substring(0, 60)}…'
          : trimmed;
      if (roomId == 'grp:launch') {
        return _t(
          'Builder 확인했습니다! "$snippet" 기준으로 빌드와 테스트 항목을 바로 점검해 둘게요.',
          'Builder here — noted "$snippet". I will verify the build and test checks right away.',
        );
      }
      return _t(
        '요청하신 "$snippet" 내용을 반영할 준비가 되었습니다. 테스트 통과 여부까지 묶어서 보고드릴게요.',
        'Ready to implement "$snippet". I will bundle test verification with the update.',
      );
    }

    if (bot.id == 'scout') {
      final snippet = trimmed.length > 60
          ? '${trimmed.substring(0, 60)}…'
          : trimmed;
      if (roomId == 'grp:launch') {
        return _t(
          'Scout 정리 완료: "$snippet" 건을 Launch Crew 체크리스트에 반영했습니다.',
          'Scout update: logged "$snippet" on the Launch Crew checklist.',
        );
      }
      return _t(
        '"$snippet" 요청을 확인했어요! 관련 현황을 정리해 두었으며, 필요하면 업무 보드에도 바로 등록할 수 있습니다.',
        'Got "$snippet"! I summarized the context and can also log it as a task on the Board whenever you like.',
      );
    }

    final snippet = trimmed.length > 60
        ? '${trimmed.substring(0, 60)}…'
        : trimmed;
    return _t(
      '${bot.label} 응답: "$snippet" 메시지를 정상적으로 수신했습니다.',
      '${bot.label} reply: received "$snippet" loud and clear.',
    );
  }

  @override
  Future<void> markMessagesRead(List<int> ids) async {
    final targetIds = ids.where((id) => id > 0).toSet();
    if (targetIds.isEmpty) return;
    var changed = false;
    final now = _nowIso();
    for (var i = 0; i < _messages.length; i++) {
      final m = _messages[i];
      if (targetIds.contains(m.id) && !m.delivered) {
        _messages[i] = ChatMessage(
          id: m.id,
          fromId: m.fromId,
          toId: m.toId,
          fromAlias: m.fromAlias,
          fromDisplayName: m.fromDisplayName,
          toAlias: m.toAlias,
          text: m.text,
          sentAt: m.sentAt,
          delivered: true,
          deliveredAt: m.deliveredAt ?? now,
          roomId: m.roomId,
          replyToId: m.replyToId,
          replyToFromId: m.replyToFromId,
          replyToAlias: m.replyToAlias,
          replyToText: m.replyToText,
          attachments: m.attachments,
        );
        changed = true;
      }
    }
    if (changed) {
      _emitSnapshot();
    }
  }

  String _maskTelephonySecret(String secret) {
    if (secret.length <= 4) return '••••';
    return '••••••••${secret.substring(secret.length - 4)}';
  }

  String _generateTelephonySecret() {
    _telephonySecretSeq += 1;
    _telephonySecret = 'demo-010-connect-key-$_telephonySecretSeq';
    return _telephonySecret!;
  }

  TelephonyConfig _buildTelephonyConfig({
    bool? enabled,
    String? defaultPeerId,
    int? maxPerHour,
    List<String>? allowedNumbers,
  }) {
    final cur = _telephonyConfig;
    final secret = _telephonySecret;
    return TelephonyConfig(
      enabled: enabled ?? cur.enabled,
      configured: secret != null,
      hasSecret: secret != null,
      secretMasked: secret == null ? '' : _maskTelephonySecret(secret),
      secretSource: secret == null ? '' : 'demo',
      webhookUrl: 'https://demo.peers-bridge.local/api/webhooks/telephony',
      mcpUrl: 'https://demo.peers-bridge.local/mcp',
      defaultPeerId: defaultPeerId ?? cur.defaultPeerId,
      maxPerHour: maxPerHour ?? cur.maxPerHour,
      allowedNumbers: allowedNumbers ?? cur.allowedNumbers,
      mcpAllowedHostsConfigured: true,
      deliveriesLastHour: _telephonyDeliveriesLastHour,
      updatedAt: _nowIso(),
    );
  }

  @override
  Future<TelephonyConfig> fetchTelephonyConfig() async =>
      _buildTelephonyConfig();

  @override
  Future<TelephonyConfig> saveTelephonyConfig({
    bool? enabled,
    String? defaultPeerId,
    int? maxPerHour,
    List<String>? allowedNumbers,
    bool rotateSecret = false,
  }) async {
    final nextEnabled = enabled ?? _telephonyConfig.enabled;
    var generatedSecret = false;
    if (rotateSecret || (nextEnabled && _telephonySecret == null)) {
      _generateTelephonySecret();
      generatedSecret = true;
    }
    final normalizedLimit = maxPerHour == null
        ? _telephonyConfig.maxPerHour
        : maxPerHour < 1
        ? 1
        : (maxPerHour > 1000 ? 1000 : maxPerHour);
    final normalizedAllowed = allowedNumbers == null
        ? _telephonyConfig.allowedNumbers
        : allowedNumbers
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toList(growable: false);
    _telephonyConfig = _buildTelephonyConfig(
      enabled: nextEnabled,
      defaultPeerId: defaultPeerId?.trim() ?? _telephonyConfig.defaultPeerId,
      maxPerHour: normalizedLimit,
      allowedNumbers: normalizedAllowed,
    );
    final saved = _telephonyConfig;
    return generatedSecret
        ? saved.copyWith(revealedSecret: _telephonySecret)
        : saved;
  }

  @override
  Future<TelephonyConfig> clearTelephonyConfig() async {
    _telephonySecret = null;
    _telephonyDeliveriesLastHour = 0;
    _telephonyConfig = TelephonyConfig.empty();
    return _buildTelephonyConfig();
  }

  @override
  Future<String> revealTelephonySecret() async {
    final secret = _telephonySecret;
    if (secret == null || secret.isEmpty) {
      throw HubApiException(
        'telephony secret is not configured',
        statusCode: 404,
      );
    }
    return secret;
  }

  @override
  Future<Map<String, dynamic>> sendTelephonyTestAlert() async {
    if (!_telephonyConfig.enabled || _telephonySecret == null) {
      throw HubApiException('telephony bridge is disabled', statusCode: 409);
    }
    _telephonyTestSeq += 1;
    _telephonyDeliveriesLastHour += 1;
    _telephonyConfig = _buildTelephonyConfig();
    final targetId = _telephonyConfig.defaultPeerId.trim().isNotEmpty
        ? _telephonyConfig.defaultPeerId.trim()
        : 'all';
    final targetLabel = targetId == 'all'
        ? _t('전체 시스템', 'System All')
        : (_peerById(targetId)?.label ?? targetId);
    return <String, dynamic>{
      'ok': true,
      'dry_run': false,
      'message_id': 9000 + _telephonyTestSeq,
      'room_id': targetId == 'all' ? 'all' : 'direct:$targetId',
      'target_id': targetId,
      'summary': _t(
        '010 통화·문자 테스트 요약이 $targetLabel에게 전달되었습니다.',
        'The 010 call/SMS test summary was delivered to $targetLabel.',
      ),
    };
  }

  @override
  Future<VoiceSttConfig> fetchVoiceConfig() async => _voiceConfig;

  @override
  Future<VoiceSttConfig> saveVoiceConfig({
    String provider = '',
    String directApiKey = '',
    String directModel = '',
    String ttsProvider = '',
    String ttsApiKey = '',
    String ttsModel = '',
    String ttsVoice = '',
    String url = '',
    String apiKey = '',
    String apiSecret = '',
    String model = 'deepgram/nova-3',
    String language = 'ko',
  }) async {
    _voiceConfig = VoiceSttConfig(
      provider: provider.trim().isNotEmpty
          ? provider.trim()
          : _voiceConfig.provider,
      directSttEnabled: false,
      directProvider: _voiceConfig.directProvider,
      directModel: directModel.trim().isNotEmpty
          ? directModel.trim()
          : _voiceConfig.directModel,
      ttsProvider: ttsProvider.trim().isNotEmpty
          ? ttsProvider.trim()
          : _voiceConfig.ttsProvider,
      ttsEnabled: false,
      ttsModel: ttsModel.trim().isNotEmpty
          ? ttsModel.trim()
          : _voiceConfig.ttsModel,
      ttsVoice: ttsVoice.trim().isNotEmpty
          ? ttsVoice.trim()
          : _voiceConfig.ttsVoice,
      livekitEnabled: false,
      workerOnline: false,
      model: model.trim().isNotEmpty ? model.trim() : _voiceConfig.model,
      language: language.trim().isNotEmpty
          ? language.trim()
          : _voiceConfig.language,
      source: 'demo',
    );
    return _voiceConfig;
  }

  @override
  Future<VoiceSttConfig> clearVoiceConfig() async {
    _voiceConfig = VoiceSttConfig(
      provider: 'none',
      ttsProvider: 'device',
      ttsEnabled: false,
      language: korean ? 'ko' : 'en',
      source: 'demo',
    );
    return _voiceConfig;
  }

  @override
  Future<VoiceTestResult> testVoiceConfig({
    String provider = '',
    String directApiKey = '',
    String directModel = '',
    String url = '',
    String apiKey = '',
    String apiSecret = '',
    String model = '',
    String language = '',
  }) async => VoiceTestResult(
    ok: true,
    serverAuthOk: true,
    workerOnline: false,
    provider: provider.trim().isNotEmpty ? provider.trim() : 'device',
    latencyMs: 12,
    model: model.trim().isNotEmpty ? model.trim() : _voiceConfig.model,
    detail: _t(
      '데모 모드에서는 기기 내장 음성 인식을 사용합니다.',
      'Demo Mode uses built-in on-device speech recognition.',
    ),
  );

  @override
  Future<VoiceTestResult> testTtsConfig({
    String ttsProvider = '',
    String ttsApiKey = '',
    String ttsModel = '',
    String ttsVoice = '',
    String sttProvider = '',
    String directApiKey = '',
  }) async => VoiceTestResult(
    ok: true,
    serverAuthOk: true,
    provider: ttsProvider.trim().isNotEmpty ? ttsProvider.trim() : 'device',
    latencyMs: 10,
    detail: _t(
      '데모 모드에서는 기기 내장 TTS를 사용합니다.',
      'Demo Mode uses built-in on-device TTS.',
    ),
  );

  @override
  Future<Uint8List> synthesizeSpeechBytes(
    String text, {
    String language = 'ko-KR',
    String? peerId,
    String? voice,
  }) async => Uint8List(0);

  @override
  Future<VoiceCatalog> fetchVoiceCatalog() async => const VoiceCatalog(
    provider: 'device',
    ttsEnabled: false,
    presets: [
      VoiceOption(
        id: 'nova',
        name: 'Nova',
        labelKo: '노바 (선명한 여성)',
        labelEn: 'Nova (Clear Female)',
        category: 'preset',
        gender: 'female',
      ),
      VoiceOption(
        id: 'echo',
        name: 'Echo',
        labelKo: '에코 (차분한 남성)',
        labelEn: 'Echo (Calm Male)',
        category: 'preset',
        gender: 'male',
      ),
      VoiceOption(
        id: 'alloy',
        name: 'Alloy',
        labelKo: '알로이 (균형 잡힌 톤)',
        labelEn: 'Alloy (Balanced)',
        category: 'preset',
        gender: 'neutral',
      ),
      VoiceOption(
        id: 'shimmer',
        name: 'Shimmer',
        labelKo: '쉬머 (따뜻한 여성)',
        labelEn: 'Shimmer (Warm Female)',
        category: 'preset',
        gender: 'female',
      ),
    ],
  );

  /// Alias for [fetchVoiceCatalog].
  Future<VoiceCatalog> fetchVoiceVoices() => fetchVoiceCatalog();

  @override
  Future<VoiceCallToken> requestVoiceCallToken(
    String peerId, {
    String? roomId,
    String? language,
  }) async {
    final normalizedPeerId = peerId.trim();
    if (normalizedPeerId == 'hubbot') {
      // The built-in HubBot only accepts AI-mode voice calls.
      if (!_hubBotInfo.isAutonomous) {
        throw HubApiException(
          _t(
            '허브봇 음성 통화는 AI 자율 모드에서만 사용할 수 있습니다.',
            'HubBot voice calls are available in AI autonomous mode only.',
          ),
          statusCode: 409,
        );
      }
      return VoiceCallToken(
        mode: 'turn',
        livekitEnabled: false,
        workerOnline: false,
        ttsEnabled: false,
        peerId: 'hubbot',
        peerLabel: _hubBotInfo.label,
        humanId: 'me',
        chatRoomId: 'direct:hubbot',
        voiceId: '',
        voiceLabel: '',
        voiceProvider: 'device',
        language: (language != null && language.trim().isNotEmpty)
            ? language.trim()
            : (korean ? 'ko' : 'en'),
      );
    }
    final peer = _peerById(peerId);
    return VoiceCallToken(
      mode: 'turn',
      livekitEnabled: false,
      workerOnline: false,
      ttsEnabled: false,
      peerId: peerId,
      peerLabel: peer?.label ?? peerId,
      humanId: 'me',
      chatRoomId: (roomId != null && roomId.trim().isNotEmpty)
          ? roomId.trim()
          : 'direct:$peerId',      voiceId: peer?.effectiveVoiceId ?? '',
      voiceLabel: peer?.effectiveVoiceLabel ?? '',
      voiceProvider: 'device',
      language: (language != null && language.trim().isNotEmpty)
          ? language.trim()
          : (korean ? 'ko' : 'en'),
    );
  }

  @override
  Future<String> transcribeAudioBytes(
    Uint8List bytes, {
    String mimeType = 'audio/mp4',
    String language = 'ko',
  }) async => '';

  @override
  Future<LiveKitVoiceToken> fetchLiveKitVoiceToken({
    String language = 'ko',
    String? roomId,
  }) async {
    throw HubApiException(
      _t(
        '데모 모드에서는 클라우드 LiveKit 음성 서버가 비활성화되어 있습니다.',
        'Cloud LiveKit voice streaming is disabled in Demo Mode.',
      ),
      statusCode: 400,
    );
  }

  @override
  Future<ChatRoomInfo> createRoom({
    required String name,
    required List<String> members,
    bool botRelay = false,
  }) async {
    final cleanMembers = members
        .map((m) => m.trim())
        .where((m) => m.isNotEmpty)
        .toSet()
        .toList();
    final room = ChatRoomInfo(
      id: 'grp:demo_${_nextRoomSeq++}',
      name: name.trim(),
      members: List<String>.unmodifiable(cleanMembers),
      updatedAt: _nowIso(),
      botRelay: botRelay,
    );
    _rooms.add(room);
    _emitSnapshot();
    return room;
  }

  @override
  Future<ChatRoomInfo> updateRoom({
    required String roomId,
    String? name,
    List<String>? members,
    bool? botRelay,
  }) async {
    final idx = _rooms.indexWhere((r) => r.id == roomId);
    if (idx < 0) {
      throw HubApiException('Room not found: $roomId', statusCode: 404);
    }
    final current = _rooms[idx];
    final updated = current.copyWith(
      name: name != null ? name.trim() : current.name,
      members: members != null
          ? List<String>.unmodifiable(
              members.map((m) => m.trim()).where((m) => m.isNotEmpty).toSet(),
            )
          : current.members,
      botRelay: botRelay ?? current.botRelay,
      updatedAt: _nowIso(),
    );
    _rooms[idx] = updated;
    _emitSnapshot();
    return updated;
  }

  @override
  Future<void> deleteRoom(String roomId) async {
    _rooms.removeWhere((r) => r.id == roomId);
    _messages.removeWhere((m) => _effectiveRoomId(m) == roomId);
    _emitSnapshot();
  }

  @override
  Future<TaskItem> createTask({
    required String title,
    String description = '',
    String status = 'queued',
    String priority = 'normal',
    List<String> assignees = const [],
    bool dispatch = false,
    String? fromId,
    String? roomId,
    int? sourceMessageId,
  }) async {
    final now = _nowIso();
    final author = _peerById(fromId ?? 'me')?.label ?? 'Operator';
    final cleanAssignees = assignees
        .map((a) => a.trim())
        .where((a) => a.isNotEmpty)
        .toSet()
        .toList();
    final trimmedRoomId = roomId?.trim();
    final task = TaskItem(
      id: _nextTaskId++,
      title: title.trim(),
      description: description.trim(),
      status: status.trim().isEmpty ? 'queued' : status.trim(),
      priority: priority.trim().isEmpty ? 'normal' : priority.trim(),
      assignees: List<String>.unmodifiable(cleanAssignees),
      roomId: (trimmedRoomId != null && trimmedRoomId.isNotEmpty)
          ? trimmedRoomId
          : (cleanAssignees.length == 1
                ? 'direct:${cleanAssignees.first}'
                : 'grp:launch'),
      sourceMessageId: sourceMessageId,
      latestMessageId: sourceMessageId,
      latestUpdate: dispatch && cleanAssignees.isNotEmpty
          ? _t('담당 봇에게 지시 전송됨', 'Dispatched to assigned bots')
          : _t('새 업무 등록됨', 'Task created'),
      createdAt: now,
      updatedAt: now,
      updates: [
        TaskUpdateEntry(
          at: now,
          by: author,
          kind: dispatch ? 'dispatched' : 'created',
          text: dispatch && cleanAssignees.isNotEmpty
              ? _t('담당 봇에게 지시 전송됨', 'Dispatched to assigned bots')
              : _t('업무 생성됨', 'Task created'),
        ),
      ],
    );
    _tasks.insert(0, task);
    _emitSnapshot();
    return task;
  }

  @override
  Future<TaskItem> updateTask(
    int taskId, {
    String? status,
    String? title,
    String? description,
    String? priority,
    List<String>? assignees,
    String? latestUpdate,
  }) async {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) {
      throw HubApiException('Task not found: $taskId', statusCode: 404);
    }
    final current = _tasks[idx];
    final now = _nowIso();
    final nextStatus = status?.trim().isNotEmpty == true
        ? status!.trim()
        : current.status;
    final List<String>? nextAssignees = assignees != null
        ? List<String>.unmodifiable(
            assignees
                .map((a) => a.trim())
                .where((a) => a.isNotEmpty)
                .toSet()
                .toList(),
          )
        : null;
    final nextUpdates = List<TaskUpdateEntry>.from(current.updates);
    String nextLatest = current.latestUpdate;
    if (latestUpdate != null && latestUpdate.trim().isNotEmpty) {
      nextLatest = latestUpdate.trim();
      nextUpdates.add(
        TaskUpdateEntry(
          at: now,
          by: 'Operator',
          kind: 'note',
          text: nextLatest,
        ),
      );
    } else if (nextStatus != current.status) {
      nextLatest = _t('상태 변경: $nextStatus', 'Status changed to $nextStatus');
      nextUpdates.add(
        TaskUpdateEntry(
          at: now,
          by: 'Operator',
          kind: 'status',
          text: nextLatest,
        ),
      );
    }
    final updated = _copyTask(
      current,
      title: title != null ? title.trim() : current.title,
      description: description != null
          ? description.trim()
          : current.description,
      status: nextStatus,
      priority: priority != null ? priority.trim() : current.priority,
      assignees: nextAssignees ?? current.assignees,
      latestUpdate: nextLatest,
      updates: List<TaskUpdateEntry>.unmodifiable(nextUpdates),
      updatedAt: now,
    );
    _tasks[idx] = updated;
    _emitSnapshot();
    return updated;
  }

  @override
  Future<void> followupTask(
    int taskId, {
    required String text,
    String? fromId,
  }) async {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) {
      throw HubApiException('Task not found: $taskId', statusCode: 404);
    }
    final current = _tasks[idx];
    final activeAssignees = current.assignees.where((id) {
      final p = _peerById(id);
      return p == null || !p.muted;
    }).toList();
    if (activeAssignees.isEmpty) {
      throw HubApiException(
        'No active assignees available for follow-up',
        statusCode: 400,
      );
    }
    final now = _nowIso();
    final author = _peerById(fromId ?? 'me')?.label ?? 'Operator';
    final cleanText = text.trim();
    final nextUpdates = <TaskUpdateEntry>[
      ...current.updates,
      TaskUpdateEntry(at: now, by: author, kind: 'followup', text: cleanText),
    ];
    _tasks[idx] = _copyTask(
      current,
      latestUpdate: cleanText,
      updates: List<TaskUpdateEntry>.unmodifiable(nextUpdates),
      updatedAt: now,
    );
    _emitSnapshot();
  }

  @override
  Future<void> deleteTask(int taskId) async {
    _tasks.removeWhere((t) => t.id == taskId);
    _emitSnapshot();
  }

  @override
  Future<ChatRoomInfo?> ensureTaskTopicRoom(int taskId) async {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return null;
    final task = _tasks[idx];
    final topicRoomId = 'task:$taskId';
    final existingIdx = _rooms.indexWhere((r) => r.id == topicRoomId);
    final members = task.assignees.isNotEmpty
        ? List<String>.unmodifiable(task.assignees)
        : List<String>.unmodifiable(
            _peers.where((p) => !p.isHuman && p.isOnline).map((p) => p.id),
          );
    final roomName = task.title.trim().isNotEmpty
        ? task.title.trim()
        : _t('업무 #$taskId', 'Task #$taskId');
    final now = _nowIso();
    final ChatRoomInfo room;
    if (existingIdx >= 0) {
      final cur = _rooms[existingIdx];
      room = cur.copyWith(
        name: cur.name.trim().isNotEmpty ? cur.name : roomName,
        members: cur.members.isNotEmpty ? cur.members : members,
        updatedAt: now,
      );
      _rooms[existingIdx] = room;
    } else {
      room = ChatRoomInfo(
        id: topicRoomId,
        name: roomName,
        members: members,
        updatedAt: now,
        botRelay: members.length > 1,
      );
      _rooms.add(room);
    }
    if (task.roomId != topicRoomId) {
      _tasks[idx] = _copyTask(task, roomId: topicRoomId, updatedAt: now);
    }
    _emitSnapshot();
    return room;
  }

  @override
  Future<TaskSplitResult> splitRoomToTask({
    required String sourceRoomId,
    String? title,
    List<String>? assignees,
    String priority = 'normal',
    String contextMode = 'recent',
    int recentCount = 10,
    int? anchorMessageId,
    List<int>? messageIds,
    bool notifyBots = true,
    bool postSourceNotice = true,
    String? fromId,
  }) async {
    final cleanSource = sourceRoomId.trim();
    if (cleanSource.isEmpty || cleanSource == 'history') {
      throw HubApiException(
        'Cannot split empty or history room',
        statusCode: 400,
      );
    }

    final resolvedAssignees = <String>[];
    if (assignees != null) {
      for (final raw in assignees) {
        final id = raw.trim();
        if (id.isEmpty || id == 'me' || id == 'human' || id == 'dashboard') {
          continue;
        }
        final peer = _peerById(id);
        if (peer != null && peer.isHuman) continue;
        if (!resolvedAssignees.contains(id)) resolvedAssignees.add(id);
      }
    }
    if (resolvedAssignees.isEmpty) {
      if (cleanSource.startsWith('direct:')) {
        final pid = cleanSource.substring(7).trim();
        final peer = _peerById(pid);
        if (pid.isNotEmpty && (peer == null || !peer.isHuman)) {
          resolvedAssignees.add(pid);
        }
      } else if (cleanSource.startsWith('grp:') ||
          cleanSource.startsWith('task:')) {
        for (final room in _rooms) {
          if (room.id == cleanSource) {
            for (final m in room.members) {
              final id = m.trim();
              final peer = _peerById(id);
              if (id.isNotEmpty &&
                  id != 'me' &&
                  id != 'human' &&
                  id != 'dashboard' &&
                  (peer == null || !peer.isHuman) &&
                  !resolvedAssignees.contains(id)) {
                resolvedAssignees.add(id);
              }
            }
            break;
          }
        }
      } else if (cleanSource.startsWith('peer:')) {
        final rest = cleanSource.substring(5);
        final sep = rest.indexOf(':');
        if (sep > 0 && sep < rest.length - 1) {
          for (final id in [
            rest.substring(0, sep).trim(),
            rest.substring(sep + 1).trim(),
          ]) {
            if (id.isNotEmpty && !resolvedAssignees.contains(id)) {
              resolvedAssignees.add(id);
            }
          }
        }
      } else if (cleanSource == 'all') {
        for (final p in _peers) {
          if (!p.isHuman && p.isOnline && !resolvedAssignees.contains(p.id)) {
            resolvedAssignees.add(p.id);
          }
        }
      }
    }
    if (resolvedAssignees.isEmpty) {
      throw HubApiException(
        'Assign at least one bot before splitting to a topic room',
        statusCode: 400,
      );
    }

    final roomMessages =
        _messages
            .where(
              (m) =>
                  _effectiveRoomId(m) == cleanSource &&
                  m.text.trim().isNotEmpty,
            )
            .toList()
          ..sort((a, b) => a.id.compareTo(b.id));

    final mode = contextMode.trim().isEmpty ? 'recent' : contextMode.trim();
    List<ChatMessage> contextMessages;
    switch (mode) {
      case 'none':
        contextMessages = const [];
      case 'from_message':
        if (anchorMessageId == null || anchorMessageId <= 0) {
          throw HubApiException(
            'anchor_message_id is required for from_message mode',
            statusCode: 400,
          );
        }
        final anchorIdx = roomMessages.indexWhere(
          (m) => m.id == anchorMessageId,
        );
        if (anchorIdx < 0) {
          throw HubApiException(
            'Anchor message not found in source room',
            statusCode: 404,
          );
        }
        contextMessages = roomMessages.sublist(anchorIdx).take(30).toList();
      case 'selected':
        final wanted = (messageIds ?? const <int>[])
            .where((id) => id > 0)
            .toSet();
        contextMessages = roomMessages
            .where((m) => wanted.contains(m.id))
            .take(30)
            .toList();
        if (contextMessages.isEmpty) {
          throw HubApiException(
            'No selected messages found in source room',
            statusCode: 400,
          );
        }
      case 'recent':
        final clamped = recentCount.clamp(0, 30);
        if (clamped == 0) {
          contextMessages = const [];
        } else if (roomMessages.length <= clamped) {
          contextMessages = roomMessages;
        } else {
          contextMessages = roomMessages.sublist(
            roomMessages.length - clamped,
          );
        }
      default:
        throw HubApiException('Invalid context_mode: $mode', statusCode: 400);
    }

    String deriveTitle() {
      final explicit = title?.trim() ?? '';
      if (explicit.isNotEmpty) {
        return explicit.length <= 80
            ? explicit
            : explicit.substring(0, 80).trimRight();
      }
      if (contextMessages.isNotEmpty) {
        for (final line in contextMessages.first.text.split(RegExp(r'\r?\n'))) {
          final cleaned = line.trim();
          if (cleaned.isNotEmpty) {
            return cleaned.length <= 80
                ? cleaned
                : cleaned.substring(0, 80).trimRight();
          }
        }
      }
      return _t('주제 분리 업무', 'Split Topic Task');
    }

    final resolvedTitle = deriveTitle();
    final now = _nowIso();
    final senderId = (fromId != null && fromId.trim().isNotEmpty)
        ? fromId.trim()
        : 'me';
    final senderPeer = _peerById(senderId);
    final authorLabel = senderPeer?.label ?? 'Operator';

    final contextLines = <String>[];
    for (final cm in contextMessages) {
      final senderLabel = _peerById(cm.fromId)?.label ?? cm.senderLabel;
      final singleLine = cm.text.trim().replaceAll(RegExp(r'\s+'), ' ');
      final clipped = singleLine.length <= 240
          ? singleLine
          : '${singleLine.substring(0, 240)}…';
      contextLines.add('$senderLabel: $clipped');
    }

    final rawDesc = contextLines.join('\n');
    final description = rawDesc.length <= 2000
        ? rawDesc
        : rawDesc.substring(0, 2000);

    final taskId = _nextTaskId++;
    final topicRoomId = 'task:$taskId';
    final cleanPriority =
        (priority == 'low' || priority == 'high' || priority == 'normal')
        ? priority
        : 'normal';

    final briefingBuf = StringBuffer()
      ..writeln('[대화에서 분리된 업무 #$taskId] $resolvedTitle')
      ..write(
        contextLines.isEmpty
            ? '원본 방: $cleanSource · 맥락 없음'
            : '원본 방: $cleanSource · 맥락 ${contextLines.length}건',
      );
    if (contextLines.isNotEmpty) {
      briefingBuf
        ..writeln()
        ..write(contextLines.join('\n'));
    }
    var briefingText = briefingBuf.toString();
    if (briefingText.length > 4000) {
      briefingText = briefingText.substring(0, 4000);
    }

    final dispatched = <int>[];
    int? briefingMessageId;
    final activeAssignees = resolvedAssignees.where((id) {
      final p = _peerById(id);
      return p == null || !p.muted;
    }).toList();

    if (notifyBots && activeAssignees.isNotEmpty) {
      for (final targetId in activeAssignees) {
        final targetPeer = _peerById(targetId);
        final msg = ChatMessage(
          id: _nextMessageId++,
          fromId: senderId,
          toId: targetId,
          fromAlias: senderPeer?.alias ?? authorLabel,
          fromDisplayName: senderPeer?.displayName ?? authorLabel,
          toAlias: targetPeer?.alias ?? targetId,
          text: briefingText,
          sentAt: now,
          delivered: targetPeer?.isOnline ?? true,
          deliveredAt: (targetPeer?.isOnline ?? true) ? now : null,
          roomId: topicRoomId,
        );
        _messages.add(msg);
        dispatched.add(msg.id);
        briefingMessageId ??= msg.id;
        _emitEvent(_buildMessageEvent(msg));
      }
    } else {
      final targetId = resolvedAssignees.first;
      final targetPeer = _peerById(targetId);
      final msg = ChatMessage(
        id: _nextMessageId++,
        fromId: senderId,
        toId: targetId,
        fromAlias: senderPeer?.alias ?? authorLabel,
        fromDisplayName: senderPeer?.displayName ?? authorLabel,
        toAlias: targetPeer?.alias ?? targetId,
        text: briefingText,
        sentAt: now,
        delivered: true,
        deliveredAt: now,
        repliedAt: now,
        unansweredClearedAt: now,
        roomId: topicRoomId,
      );
      _messages.add(msg);
      briefingMessageId = msg.id;
      _emitEvent(_buildMessageEvent(msg));
    }

    int? sourceNoticeId;
    if (postSourceNotice) {
      final noticeToId = cleanSource.startsWith('direct:')
          ? cleanSource.substring(7).trim()
          : resolvedAssignees.first;
      final noticeTarget = _peerById(noticeToId);
      final noticeText =
          '📌 업무 #$taskId "$resolvedTitle" 전용 주제방(task:$taskId)으로 대화를 분리했습니다.';
      final noticeMsg = ChatMessage(
        id: _nextMessageId++,
        fromId: senderId,
        toId: noticeToId,
        fromAlias: senderPeer?.alias ?? authorLabel,
        fromDisplayName: senderPeer?.displayName ?? authorLabel,
        toAlias: noticeTarget?.alias ?? noticeToId,
        text: noticeText,
        sentAt: now,
        delivered: true,
        deliveredAt: now,
        repliedAt: now,
        unansweredClearedAt: now,
        roomId: cleanSource,
      );
      _messages.add(noticeMsg);
      sourceNoticeId = noticeMsg.id;
      _emitEvent(_buildMessageEvent(noticeMsg));
    }

    final task = TaskItem(
      id: taskId,
      title: resolvedTitle,
      description: description,
      status: 'in_progress',
      priority: cleanPriority,
      assignees: List<String>.unmodifiable(resolvedAssignees),
      roomId: topicRoomId,
      sourceMessageId:
          anchorMessageId ??
          (contextMessages.isNotEmpty ? contextMessages.first.id : null),
      latestMessageId: briefingMessageId,
      latestUpdate: _t('대화에서 전용 주제방으로 분리됨', 'Split from chat into topic room'),
      createdAt: now,
      updatedAt: now,
      updates: [
        TaskUpdateEntry(
          at: now,
          by: authorLabel,
          kind: 'created',
          text: _t('대화에서 전용 주제방으로 분리됨', 'Split from chat into topic room'),
        ),
      ],
    );
    _tasks.insert(0, task);

    final room = ChatRoomInfo(
      id: topicRoomId,
      name: '📋 #$taskId $resolvedTitle',
      members: List<String>.unmodifiable(resolvedAssignees),
      updatedAt: now,
      botRelay: resolvedAssignees.length > 1,
    );
    _rooms.removeWhere((r) => r.id == topicRoomId);
    _rooms.add(room);

    _emitSnapshot();

    return TaskSplitResult(
      task: task,
      room: room,
      sourceRoomId: cleanSource,
      contextCount: contextMessages.length,
      dispatched: List<int>.unmodifiable(dispatched),
      briefingMessageId: briefingMessageId,
      sourceNoticeId: sourceNoticeId,
    );
  }

  @override
  Future<PeerInfo> createPeer({
    required String alias,
    String role = 'mcp',
    String kind = 'service',
    String summary = '',
    Map<String, dynamic>? serviceConfig,
    String? hostId,
    String? agentId,
  }) async {
    final cleanAlias = alias.trim().isEmpty
        ? 'Bot $_nextPeerSeq'
        : alias.trim();
    final slug = cleanAlias
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    final id = slug.isNotEmpty && _peerById(slug) == null
        ? slug
        : 'demo_bot_${_nextPeerSeq++}';
    final cleanHostId = (hostId ?? '').trim();
    final cleanAgentId = (agentId ?? '').trim();
    final peer = PeerInfo(
      id: id,
      alias: cleanAlias,
      displayName: cleanAlias,
      role: role.trim().isEmpty ? 'mcp' : role.trim(),
      kind: kind.trim().isEmpty ? 'service' : kind.trim(),
      status: 'online',
      activity: 'idle',
      summary: summary.trim(),
      lastSeen: _nowIso(),
      clientVersion: kAppVersion,
      clientAdapter: 'peers_client.py',
      hostId: cleanHostId.isNotEmpty ? cleanHostId : null,
      agentId: cleanAgentId.isNotEmpty ? cleanAgentId : null,
    );
    _peers.add(peer);
    _emitSnapshot();
    return peer;
  }

  /// Convenience alias for [createPeer].
  Future<PeerInfo> registerPeer({
    required String alias,
    String role = 'mcp',
    String kind = 'service',
    String summary = '',
    Map<String, dynamic>? serviceConfig,
    String? hostId,
    String? agentId,
  }) => createPeer(
    alias: alias,
    role: role,
    kind: kind,
    summary: summary,
    serviceConfig: serviceConfig,
    hostId: hostId,
    agentId: agentId,
  );

  @override
  Future<void> setPeerMuted(String peerId, bool muted) async {
    final idx = _peers.indexWhere((p) => p.id == peerId);
    if (idx < 0) return;
    _peers[idx] = _copyPeer(_peers[idx], muted: muted);
    _emitSnapshot();
  }

  @override
  Future<PeerInfo?> setPeerNotifyMuted(String peerId, bool notifyMuted) async {
    final idx = _peers.indexWhere((p) => p.id == peerId);
    if (idx < 0) return null;
    final updated = _copyPeer(_peers[idx], notifyMuted: notifyMuted);
    _peers[idx] = updated;
    _emitSnapshot();
    return updated;
  }

  @override
  Future<bool> cancelPendingMessage(int messageId) async {
    final beforeLen = _messages.length;
    _messages.removeWhere((m) => m.id == messageId);
    if (_messages.length != beforeLen) {
      _emitSnapshot();
    }
    return true;
  }

  @override
  Future<bool> interruptPeer(String peerId, {String? roomId}) async {
    final idx = _peers.indexWhere((p) => p.id == peerId);
    if (idx >= 0) {
      final p = _peers[idx];
      if (p.isWorking || p.isWaiting) {
        _peers[idx] = _copyPeer(
          p,
          activity: 'idle',
          activityDetail: '',
          activityUpdatedAt: _nowIso(),
        );
        _emitSnapshot();
      }
    }
    return true;
  }

  @override
  Future<Map<String, dynamic>> wakePeer(String peerId) async {
    final idx = _peers.indexWhere((p) => p.id == peerId);
    if (idx < 0) {
      throw HubApiException('Peer not found: $peerId', statusCode: 404);
    }
    final now = _nowIso();
    final target = _peers[idx];
    final wasOffline = !target.isOnline;
    _peers[idx] = _copyPeer(target, status: 'online', lastSeen: now);

    // Deliver any queued messages addressed to the newly awakened peer.
    for (var i = 0; i < _messages.length; i++) {
      final m = _messages[i];
      if (m.toId == peerId && !m.delivered) {
        _messages[i] = ChatMessage(
          id: m.id,
          fromId: m.fromId,
          toId: m.toId,
          fromAlias: m.fromAlias,
          fromDisplayName: m.fromDisplayName,
          toAlias: m.toAlias,
          text: m.text,
          sentAt: m.sentAt,
          delivered: true,
          deliveredAt: now,
          roomId: m.roomId,
          replyToId: m.replyToId,
          replyToFromId: m.replyToFromId,
          replyToAlias: m.replyToAlias,
          replyToText: m.replyToText,
          attachments: m.attachments,
        );
      }
    }

    _emitSnapshot();
    return <String, dynamic>{
      'ok': true,
      'peer_id': peerId,
      'detail': wasOffline
          ? _t(
              '${target.label} 봇이 온라인 상태로 전환되었습니다.',
              '${target.label} is now online.',
            )
          : _t(
              '${target.label} 봇에게 깨우기 신호를 보냈습니다.',
              'Wake signal sent to ${target.label}.',
            ),
    };
  }

  @override
  Future<PeerInfo> updatePeer(
    String peerId, {
    String? alias,
    String? summary,
    String? role,
    String? voiceId,
    String? voiceLabel,
    String? voiceProvider,
    bool updateVoice = false,
  }) async {
    final idx = _peers.indexWhere((p) => p.id == peerId);
    if (idx < 0) {
      throw HubApiException('Peer not found: $peerId', statusCode: 404);
    }
    final current = _peers[idx];
    final cleanAlias = alias?.trim();
    final shouldApplyVoice =
        updateVoice ||
        voiceId != null ||
        voiceLabel != null ||
        voiceProvider != null;
    final updated = _copyPeer(
      current,
      alias: (cleanAlias != null && cleanAlias.isNotEmpty)
          ? cleanAlias
          : current.alias,
      aliasCustom: (cleanAlias != null && cleanAlias.isNotEmpty)
          ? true
          : current.aliasCustom,
      displayName: (cleanAlias != null && cleanAlias.isNotEmpty)
          ? cleanAlias
          : current.displayName,
      summary: summary != null ? summary.trim() : current.summary,
      role: (role != null && role.trim().isNotEmpty)
          ? role.trim()
          : current.role,
      updateVoice: shouldApplyVoice,
      voiceId: updateVoice ? voiceId : (voiceId ?? current.voiceId),
      voiceLabel: updateVoice ? voiceLabel : (voiceLabel ?? current.voiceLabel),
      voiceProvider: updateVoice
          ? voiceProvider
          : (voiceProvider ?? current.voiceProvider),
    );
    _peers[idx] = updated;
    _emitSnapshot();
    return updated;
  }

  @override
  Future<Map<String, dynamic>> updatePeerAvatar(
    String peerId, {
    required String character,
    required String shape,
    required String color,
  }) async {
    final idx = _peers.indexWhere((p) => p.id == peerId);
    if (idx < 0) {
      throw HubApiException('Peer not found: $peerId', statusCode: 404);
    }
    final cleanChar = character.trim().toLowerCase();
    final cleanShape = shape.trim().toLowerCase();
    final cleanColor = color.trim().toLowerCase();
    _peers[idx] = _copyPeer(
      _peers[idx],
      avatarCharacter: cleanChar,
      avatarShape: cleanShape,
      avatarColor: cleanColor,
    );
    _emitSnapshot();
    return <String, dynamic>{
      'ok': true,
      'id': peerId,
      'avatar_character': cleanChar,
      'avatar_shape': cleanShape,
      'avatar_color': cleanColor,
    };
  }

  @override
  Future<void> deletePeer(String peerId, {bool force = true}) async {
    final idx = _peers.indexWhere((p) => p.id == peerId);
    if (idx < 0) return;
    final removed = _peers.removeAt(idx);
    _deletedPeers.removeWhere((d) => d.id == peerId);
    _deletedPeers.insert(
      0,
      DeletedPeerInfo(
        id: removed.id,
        alias: removed.alias ?? removed.label,
        role: removed.role,
        kind: removed.kind,
        deletedAt: _nowIso(),
      ),
    );
    for (var i = 0; i < _rooms.length; i++) {
      final room = _rooms[i];
      if (room.members.contains(peerId)) {
        _rooms[i] = room.copyWith(
          members: room.members.where((m) => m != peerId).toList(),
        );
      }
    }
    _emitSnapshot();
  }

  @override
  Future<List<DeletedPeerInfo>> fetchDeletedPeers() async =>
      List<DeletedPeerInfo>.unmodifiable(_deletedPeers);

  @override
  Future<void> restoreDeletedPeer(String peerId) async {
    final idx = _deletedPeers.indexWhere((d) => d.id == peerId);
    if (idx < 0) return;
    final deleted = _deletedPeers.removeAt(idx);
    if (_peerById(peerId) == null) {
      _peers.add(
        PeerInfo(
          id: deleted.id,
          alias: deleted.alias ?? deleted.id,
          displayName: deleted.alias ?? deleted.id,
          role: deleted.role ?? 'mcp',
          kind: deleted.kind ?? 'service',
          status: 'online',
          lastSeen: _nowIso(),
          clientVersion: kAppVersion,
          clientAdapter: 'peers_client.py',
        ),
      );
    }
    _emitSnapshot();
  }

  @override
  Future<Map<String, dynamic>> updateHostCliBots(
    String hostId,
    List<Map<String, dynamic>> bots,
  ) async {
    final idx = _peers.indexWhere((p) => p.id == hostId);
    final parsedBots = bots
        .map((b) => HostManagedCliBot.fromJson(Map<String, dynamic>.from(b)))
        .where((b) => b.cli.isNotEmpty || b.alias.isNotEmpty)
        .toList(growable: false);
    if (idx >= 0) {
      final host = _peers[idx];
      final caps = host.hostCapabilities ?? const HostCapabilities();
      final updatedManaged = parsedBots
          .map(
            (b) => b.copyWith(
              status: b.enabled ? 'running' : 'stopped',
            ),
          )
          .toList(growable: false);
      _peers[idx] = host.copyWith(
        desiredCliBots: List<HostManagedCliBot>.unmodifiable(parsedBots),
        hostCapabilities: HostCapabilities(
          installedClis: caps.installedClis,
          managedBots: List<HostManagedCliBot>.unmodifiable(updatedManaged),
        ),
      );
      _emitSnapshot();
    }
    return <String, dynamic>{
      'ok': true,
      'host_id': hostId,
      'desired_cli_bots': bots,
    };
  }

  /// Emits an initial `snapshot` event followed by all live `message` and
  /// `snapshot` events until [close] is called.
  @override
  Stream<SseEvent> connectSse({
    Duration idleTimeout = const Duration(seconds: 45),
  }) {
    return Stream<SseEvent>.multi((controller) {
      if (_closed) {
        controller.close();
        return;
      }
      controller.add(_buildSnapshotEvent());
      final sub = _streamController.stream.listen(
        controller.add,
        onError: controller.addError,
        onDone: controller.close,
      );
      controller.onCancel = () => sub.cancel();
    });
  }

  /// Convenience alias for [connectSse].
  Stream<SseEvent> connectStream() => connectSse();

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    for (final timer in _pendingTimers) {
      timer.cancel();
    }
    _pendingTimers.clear();
    if (!_streamController.isClosed) {
      _streamController.close();
    }
    super.close();
  }
}
