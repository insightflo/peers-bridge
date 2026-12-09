import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../services/app_update_service.dart';
import '../services/background_alert_service.dart';
import '../services/demo_hub_client.dart';
import '../services/hub_api_client.dart';
import '../services/notification_service.dart';
import '../services/play_store_update_service.dart';
import '../services/voice_service.dart';
import '../services/web_auth_service.dart';

enum HubConnectionState { disconnected, connecting, live, reconnecting, error }

class OutboxItem {
  const OutboxItem({
    required this.id,
    required this.roomId,
    required this.text,
    required this.createdAt,
    this.replyToId,
    this.createTask = false,
    this.mentionPeerIds = const <String>[],
    this.includeOfflineInAll = false,
    this.lastError,
  });

  final String id;
  final String roomId;
  final String text;
  final String createdAt;
  final int? replyToId;
  final bool createTask;
  final List<String> mentionPeerIds;
  final bool includeOfflineInAll;
  final String? lastError;

  OutboxItem copyWith({
    String? id,
    String? roomId,
    String? text,
    String? createdAt,
    int? replyToId,
    bool? createTask,
    List<String>? mentionPeerIds,
    bool? includeOfflineInAll,
    String? lastError,
    bool clearLastError = false,
  }) {
    return OutboxItem(
      id: id ?? this.id,
      roomId: roomId ?? this.roomId,
      text: text ?? this.text,
      createdAt: createdAt ?? this.createdAt,
      replyToId: replyToId ?? this.replyToId,
      createTask: createTask ?? this.createTask,
      mentionPeerIds: mentionPeerIds ?? this.mentionPeerIds,
      includeOfflineInAll: includeOfflineInAll ?? this.includeOfflineInAll,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'roomId': roomId,
    'text': text,
    'createdAt': createdAt,
    if (replyToId != null) 'replyToId': replyToId,
    if (createTask) 'createTask': true,
    if (mentionPeerIds.isNotEmpty) 'mentionPeerIds': mentionPeerIds,
    if (includeOfflineInAll) 'includeOfflineInAll': true,
    if (lastError != null && lastError!.isNotEmpty) 'lastError': lastError,
  };

  factory OutboxItem.fromJson(Map<String, dynamic> json) {
    final rawMentions = json['mentionPeerIds'];
    final mentions = rawMentions is List
        ? rawMentions
              .map((e) => e.toString().trim())
              .where((e) => e.isNotEmpty)
              .toList(growable: false)
        : const <String>[];
    final errStr = json['lastError']?.toString().trim();
    return OutboxItem(
      id: (json['id'] ?? '').toString().trim(),
      roomId: (json['roomId'] ?? '').toString().trim(),
      text: (json['text'] ?? '').toString(),
      createdAt: (json['createdAt'] ?? '').toString().trim(),
      replyToId: (json['replyToId'] as num?)?.toInt(),
      createTask: json['createTask'] == true,
      mentionPeerIds: mentions,
      includeOfflineInAll: json['includeOfflineInAll'] == true,
      lastError: (errStr != null && errStr.isNotEmpty) ? errStr : null,
    );
  }
}

class HubController extends ChangeNotifier {
  HubController({
    HubApiClient Function(HubProfile profile)? clientFactory,
    this.enableNotifications = true,
    this.appVersion = kAppVersion,
    BackgroundAlertService? backgroundAlertService,
    WebAuthService? webAuthService,
    AppUpdateService? appUpdateService,
    PlayStoreUpdateService? playStoreUpdateService,
    VoiceService? voiceService,
    List<Duration>? reconnectDelays,
    this.maxReconnectAttempts = 5,
    Future<VersionInfo?> Function(String appVersion)? standaloneUpdateFetcher,
    this.defaultLanguage = AppLanguage.ko,
    Locale? Function()? systemLocaleProvider,
    this.isPlayStoreBuild = kIsPlayStoreBuild,
    void Function({
      int? id,
      required String title,
      required String body,
      String? payload,
    })?
    alertDispatcher,
  }) : _appLanguage = defaultLanguage,
       _systemLocaleProvider = systemLocaleProvider,
       _alertDispatcher = alertDispatcher,
       _backgroundAlertsEnabled = enableNotifications && !isPlayStoreBuild,
       _customClientFactory = clientFactory,
       _backgroundAlertService =
           backgroundAlertService ?? BackgroundAlertService(),
       _webAuthService = webAuthService ?? WebAuthService(),
       _appUpdateService = appUpdateService ?? AppUpdateService(),
       _ownsPlayStoreUpdateService = playStoreUpdateService == null,
       _playStoreUpdateService =
           playStoreUpdateService ?? PlayStoreUpdateService(),
       _voiceService = voiceService ?? VoiceService.instance,
       _standaloneUpdateFetcher =
           standaloneUpdateFetcher ??
           (clientFactory == null
               ? (v) => HubApiClient.fetchLatestReleaseFromGitHub(appVersion: v)
               : null),
       _reconnectDelays =
           reconnectDelays ??
           const [
             Duration(seconds: 2),
             Duration(seconds: 3),
             Duration(seconds: 5),
             Duration(seconds: 8),
             Duration(seconds: 10),
           ] {
    if (isPlayStoreBuild) {
      _playUpdateDownloadedSub = _playStoreUpdateService.onUpdateDownloaded
          .listen((_) {
            _playStoreUpdate = _playStoreUpdate.copyWith(
              checked: true,
              available: true,
              downloaded: true,
            );
            _updateBannerDismissed = false;
            notifyListeners();
          });
    }
    _localSttProgressSub = _voiceService.localModelProgress.listen(
      updateLocalSttStatus,
    );
  }

  static const _kHubsKey = 'peers_bridge.hubs.v1';
  static const _kActiveHubKey = 'peers_bridge.active_hub.v1';
  static const _kThemeModeKey = 'peers_bridge.theme_mode.v1';
  static const _kFontScaleKey = 'peers_bridge.fontScale';
  static const _kDefaultTabKey = 'peers_bridge.defaultTab';
  static const _kSoundEnabledKey = 'peers_bridge.soundEnabled';
  static const _kHapticsEnabledKey = 'peers_bridge.hapticsEnabled';
  static const _kChatDensityKey = 'peers_bridge.chatDensity';
  static const _kQuietHoursKey = 'peers_bridge.quietHours';
  static const _kOfflineOutboxKey = 'peers_bridge.offlineOutbox';
  static const _kLanguageKey = 'peers_bridge.language.v1';
  static const _kNotifEnabledKey = 'peers_bridge.notif_enabled.v1';
  static const _kBgAlertsEnabledKey = 'peers_bridge.bg_alerts_enabled.v1';
  static const _kVoiceEnginePrefKey = 'peers_bridge.voice_engine.v1';
  static const _kAutoReadTtsKey = 'peers_bridge.auto_read_tts.v1';
  static const _kReadMapPrefix = 'peers_bridge.read_map.';
  static const _kGithubStarStateKey = 'peers_bridge.github_star_state.v1';
  static const _kGithubStarSnoozeUntilKey =
      'peers_bridge.github_star_snooze_until.v1';
  static const String kGithubRepoUrl =
      'https://github.com/insightflo/peers-bridge';

  final HubApiClient Function(HubProfile profile)? _customClientFactory;
  HubApiClient _createClient(HubProfile p) {
    final custom = _customClientFactory;
    if (custom != null) return custom(p);
    if (isDemoHub(p)) {
      return DemoHubApiClient(korean: _appLanguage != AppLanguage.en);
    }
    return HubApiClient(
      baseUrl: p.url,
      token: p.token,
      extraHeaders: p.serviceAuthHeaders,
    );
  }

  bool get isDemoMode => isDemoHub(activeHub);

  final BackgroundAlertService _backgroundAlertService;
  final WebAuthService _webAuthService;
  final AppUpdateService _appUpdateService;
  final bool _ownsPlayStoreUpdateService;
  final PlayStoreUpdateService _playStoreUpdateService;
  final VoiceService _voiceService;
  StreamSubscription<void>? _playUpdateDownloadedSub;
  StreamSubscription<LocalSttModelStatus>? _localSttProgressSub;
  bool get supportsInteractiveWebLogin => _webAuthService.isSupported;
  bool get supportsInAppApkUpdate =>
      !isPlayStoreBuild && _appUpdateService.isSupported;
  final bool isPlayStoreBuild;

  Future<String?> runInteractiveWebLogin(String hubUrl) =>
      _webAuthService.openInteractiveLogin(normalizeHubUrl(hubUrl));

  Future<WebAuthSession?> runInteractiveWebLoginSession(String hubUrl) =>
      _webAuthService.openInteractiveLoginSession(normalizeHubUrl(hubUrl));
  final Future<VersionInfo?> Function(String appVersion)?
  _standaloneUpdateFetcher;
  final void Function({
    int? id,
    required String title,
    required String body,
    String? payload,
  })?
  _alertDispatcher;
  final bool enableNotifications;
  final List<Duration> _reconnectDelays;
  final int maxReconnectAttempts;

  /// App version reported to the hub in `GET /api/version?app_version=`.
  /// Defaults to the shipped [kAppVersion]; tests inject a different value to
  /// exercise the outdated/up-to-date branches without touching the constant.
  final String appVersion;

  /// Fallback language when no preference has been persisted yet.
  /// Defaults to [AppLanguage.ko] so existing unit/widget tests stay in Korean;
  /// `main.dart` passes [AppLanguage.system] for automatic device-locale detection.
  final AppLanguage defaultLanguage;
  final Locale? Function()? _systemLocaleProvider;

  Locale? get injectedSystemLocale => _systemLocaleProvider?.call();

  bool _initialized = false;
  bool get initialized => _initialized;

  List<HubProfile> _hubs = const [];
  List<HubProfile> get hubs => _hubs;

  String? _activeHubId;
  HubProfile? get activeHub {
    if (_activeHubId == null) return null;
    for (final h in _hubs) {
      if (h.id == _activeHubId) return h;
    }
    return _hubs.isNotEmpty ? _hubs.first : null;
  }

  ThemeMode _themeMode = ThemeMode.dark;
  ThemeMode get themeMode => _themeMode;

  double _fontScale = 1.0;
  double get fontScale => _fontScale;

  int _defaultTabIndex = 0;
  int get defaultTabIndex => _defaultTabIndex;

  bool _soundEnabled = true;
  bool get soundEnabled => _soundEnabled;

  bool _hapticsEnabled = true;
  bool get hapticsEnabled => _hapticsEnabled;

  String _chatDensity = 'comfortable';
  String get chatDensity => _chatDensity;

  bool _quietHoursEnabled = false;
  bool get quietHoursEnabled => _quietHoursEnabled;

  int _quietStartHour = 22;
  int get quietStartHour => _quietStartHour;

  int _quietEndHour = 7;
  int get quietEndHour => _quietEndHour;

  /// Returns true when quiet hours / DND is enabled and [now] falls within
  /// `[quietStartHour, quietEndHour)`, including overnight wrap (e.g., 22 -> 7).
  bool isWithinQuietHours([DateTime? now]) {
    if (!_quietHoursEnabled) return false;
    final hour = (now ?? DateTime.now()).hour;
    if (_quietStartHour == _quietEndHour) return true;
    if (_quietStartHour < _quietEndHour) {
      return hour >= _quietStartHour && hour < _quietEndHour;
    }
    return hour >= _quietStartHour || hour < _quietEndHour;
  }

  List<OutboxItem> _outboxItems = const <OutboxItem>[];
  List<OutboxItem> get outboxItems => List<OutboxItem>.unmodifiable(_outboxItems);

  bool _flushingOutbox = false;
  bool get flushingOutbox => _flushingOutbox;
  int _outboxSeq = 0;

  AppLanguage _appLanguage;
  AppLanguage get appLanguage => _appLanguage;

  Locale? get effectiveLocale => switch (_appLanguage) {
    AppLanguage.system => null,
    AppLanguage.ko => const Locale('ko'),
    AppLanguage.en => const Locale('en'),
  };

  AppStrings get strings =>
      AppStrings.forLanguage(_appLanguage, _systemLocaleProvider?.call());

  bool _notificationsEnabled = true;
  bool get notificationsEnabled => _notificationsEnabled;

  bool _backgroundAlertsEnabled;
  bool get backgroundAlertsEnabled => _backgroundAlertsEnabled;
  String? _backgroundSyncKey;
  bool _didRequestNotifPermission = false;

  VoiceSttConfig _voiceConfig = const VoiceSttConfig();
  VoiceSttConfig get voiceConfig => _voiceConfig;

  TelephonyConfig _telephonyConfig = const TelephonyConfig.empty();
  TelephonyConfig get telephonyConfig => _telephonyConfig;

  /// `'auto'` (cloud/LiveKit when hub enables it, else device), `'local'`
  /// (on-device Cohere Transcribe 2.0 Nano when installed, else safe `'device'`
  /// fallback), `'livekit'`, or `'device'`.
  String _voiceEnginePref = 'auto';
  String get voiceEnginePref => _voiceEnginePref;

  LocalSttModelStatus _localSttStatus = LocalSttModelStatus.empty();
  int _localSttStatusSeq = 0;
  bool _disposed = false;
  LocalSttModelStatus get localSttStatus => _localSttStatus;
  bool get isLocalSttReady => _localSttStatus.installed;

  bool _autoReadTts = false;
  bool get autoReadTts => _autoReadTts;

  String get effectiveVoiceEngine {
    if (_voiceEnginePref == 'device') return 'device';
    if (_voiceEnginePref == 'local') {
      return _localSttStatus.installed ? 'local' : 'device';
    }
    final p = _voiceConfig.provider.toLowerCase();
    final isDirectProvider =
        p == 'deepgram' ||
        p == 'elevenlabs' ||
        p == 'groq' ||
        p == 'openai' ||
        p == 'custom';
    if (isDirectProvider && _voiceConfig.directSttEnabled) return 'cloud';
    if (p == 'livekit' && _voiceConfig.livekitEnabled) return 'livekit';
    if (_voiceConfig.directSttEnabled) return 'cloud';
    if (_voiceConfig.livekitEnabled) return 'livekit';
    return 'device';
  }

  HubConnectionState _connectionState = HubConnectionState.disconnected;
  HubConnectionState get connectionState => _connectionState;

  String? _lastError;
  String? get lastError => _lastError;
  String? get error => _lastError;

  AuthGateType _lastAuthGate = AuthGateType.none;
  AuthGateType get lastAuthGate => _lastAuthGate;

  bool _authExpired = false;
  bool get needsReauth => _authExpired || _lastAuthGate != AuthGateType.none;

  void recordApiAuthFailure(HubApiException err) {
    _authExpired = true;
    _lastError = err.message;
    if (err.authGate != AuthGateType.none) {
      _lastAuthGate = err.authGate;
    }
    notifyListeners();
  }

  List<PeerInfo> _peers = const [];
  List<PeerInfo> get peers => _peers;

  List<ChatRoomInfo> _rooms = const [];
  List<ChatRoomInfo> get rooms => _rooms;

  List<TaskItem> _tasks = const [];
  List<TaskItem> get tasks => _tasks;

  List<HumanApproval> _approvals = const [];
  List<HumanApproval> get approvals => _approvals;

  List<HumanApproval> get pendingApprovals => _approvals
      .where((approval) => approval.isPending)
      .toList(growable: false);

  Map<String, int> _taskCounts = const {};
  Map<String, int> get taskCounts => _taskCounts;

  bool _autoTaskEnabled = false;
  bool get autoTaskEnabled => _autoTaskEnabled;

  VersionInfo? _versionInfo;

  /// Last successful `GET /api/version` for the active hub, or `null` before
  /// the first check / after switching hubs or disconnecting.
  VersionInfo? get versionInfo => _versionInfo;

  bool _checkingUpdates = false;
  bool get checkingUpdates => _checkingUpdates;

  bool _triggeringServerUpdate = false;
  bool get triggeringServerUpdate => _triggeringServerUpdate;

  final Set<String> _updatingPeerIds = <String>{};
  Set<String> get updatingPeerIds => Set<String>.unmodifiable(_updatingPeerIds);

  bool _updateBannerDismissed = false;
  bool get updateBannerDismissed => _updateBannerDismissed;

  bool _appUpdating = false;
  bool get appUpdating => _appUpdating;

  double? _appUpdateProgress;
  double? get appUpdateProgress => _appUpdateProgress;

  String? _appUpdateStatus;
  String? get appUpdateStatus => _appUpdateStatus;

  PlayStoreUpdateStatus _playStoreUpdate = const PlayStoreUpdateStatus();
  PlayStoreUpdateStatus get playStoreUpdate => _playStoreUpdate;
  bool get hasPlayStoreUpdate =>
      isPlayStoreBuild &&
      (_playStoreUpdate.available || _playStoreUpdate.downloaded);
  bool get playStoreUpdateDownloaded =>
      isPlayStoreBuild && _playStoreUpdate.downloaded;

  /// Whether the update banner should be visible:
  /// - On Play Store builds: strictly when Google Play's official In-App
  ///   Update API reports a live or downloaded Play Store update (never GitHub).
  /// - On Direct APK builds: when GitHub Releases has a newer app version.
  bool get hasUpdateAlert {
    if (_updateBannerDismissed) return false;
    if (isPlayStoreBuild) return hasPlayStoreUpdate;
    return _versionInfo?.appUpdateAvailable ?? false;
  }

  String _githubStarState = '';
  int _githubStarSnoozeUntilMs = 0;

  /// True once the user clicked "Star" or "이미 했어요" so prompts stay hidden.
  bool get githubStarred => _githubStarState == 'starred';

  /// True when the user has not starred yet and any snooze period has elapsed.
  bool get shouldShowGithubStarPrompt =>
      !githubStarred &&
      (_githubStarSnoozeUntilMs <= 0 ||
          DateTime.now().millisecondsSinceEpoch >= _githubStarSnoozeUntilMs);

  // All messages merged by room id (sorted ascending by id).
  final Map<String, List<ChatMessage>> _roomMessages = {};
  final Map<String, bool> _roomHasMore = {};
  final Map<String, int?> _roomNextBeforeId = {};
  final Set<String> _loadingRooms = {};
  final Set<int> _readAckInFlight = {};
  Map<String, int> _readWatermarks = {};

  HubApiClient? _client;
  HubApiClient? get client => _client;

  StreamSubscription<SseEvent>? _sseSub;
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  int get reconnectAttempt => _reconnectAttempt;
  int _connectionEpoch = 0;
  bool _foregroundPaused = false;
  bool get isForegroundPaused => _foregroundPaused;
  bool _resumeProbeInFlight = false;
  int _highestNotifiedMsgId = 0;
  final Set<int> _notifiedReviewTaskIds = {};
  bool _hasSeededNotifBaseline = false;
  String? _currentlyOpenRoomId;
  String? get currentlyOpenRoomId => _currentlyOpenRoomId;

  PeerInfo? get mePeer {
    for (final p in _peers) {
      if (p.isHuman) return p;
    }
    return null;
  }

  List<PeerInfo> get botPeers =>
      _peers.where((p) => !p.isHuman && !p.isHost).toList();

  List<PeerInfo> get hostPeers => _peers.where((p) => p.isHost).toList();

  List<PeerInfo> get onlineBots => botPeers.where((p) => p.isOnline).toList();

  List<PeerInfo> get workingBots =>
      botPeers.where((p) => p.isWorking || p.isWaiting).toList();

  int get queuedMessageCount =>
      botPeers.fold(0, (acc, p) => acc + p.undeliveredCount);

  int get reviewTaskCount =>
      _taskCounts['review'] ?? _tasks.where((t) => t.status == 'review').length;

  int get totalUnreadCount {
    var total = 0;
    for (final roomId in allRoomIds) {
      total += unreadCountForRoom(roomId);
    }
    return total;
  }

  List<PeerInfo> get sortedDirectBots {
    final bots = List<PeerInfo>.from(botPeers);
    bots.sort((a, b) {
      final oa = a.isOnline ? 0 : 1;
      final ob = b.isOnline ? 0 : 1;
      if (oa != ob) return oa.compareTo(ob);
      final la = latestMessageForRoom('direct:${a.id}');
      final lb = latestMessageForRoom('direct:${b.id}');
      final ta = la != null
          ? (DateTime.tryParse(la.sentAt)?.millisecondsSinceEpoch ?? 0)
          : 0;
      final tb = lb != null
          ? (DateTime.tryParse(lb.sentAt)?.millisecondsSinceEpoch ?? 0)
          : 0;
      return tb.compareTo(ta);
    });
    return bots;
  }

  List<String> get allRoomIds {
    final ids = <String>['all'];
    for (final r in _rooms) {
      if (!ids.contains(r.id)) ids.add(r.id);
    }
    for (final rid in _roomMessages.keys) {
      if (rid.startsWith('task:') && !ids.contains(rid)) {
        ids.add(rid);
      }
    }
    for (final bot in sortedDirectBots) {
      final did = 'direct:${bot.id}';
      if (!ids.contains(did)) ids.add(did);
    }
    return ids;
  }

  static int? parseTaskRoomId(String roomId) {
    final trimmed = roomId.trim();
    if (!trimmed.startsWith('task:')) return null;
    return int.tryParse(trimmed.substring(5).trim());
  }

  TaskItem? taskById(int taskId) {
    for (final t in _tasks) {
      if (t.id == taskId) return t;
    }
    return null;
  }

  TaskItem? taskForRoom(String roomId) {
    final tid = parseTaskRoomId(roomId);
    if (tid == null) return null;
    return taskById(tid);
  }

  PeerInfo? peerById(String id) {
    for (final p in _peers) {
      if (p.id == id) return p;
    }
    return null;
  }

  ChatRoomInfo? roomById(String roomId) {
    for (final r in _rooms) {
      if (r.id == roomId) return r;
    }
    return null;
  }

  String peerMcpUrl(String peerId) {
    final base = (activeHub?.url ?? '').replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return '';
    return '$base/mcp?peer=${Uri.encodeQueryComponent(peerId)}';
  }

  String peerLabelById(String id) => peerById(id)?.label ?? id;

  String senderLabelFor(ChatMessage m) {
    final peer = peerById(m.fromId);
    if (peer != null) return peer.isHuman ? strings.t('나', 'Me') : peer.label;
    return m.senderLabel;
  }

  bool isMySender(String fromId) {
    final myId = mePeer?.id;
    return fromId == 'dashboard' || (myId != null && fromId == myId);
  }

  /// True when [msg] is bot-to-bot chatter (never addressed to the human operator
  /// or explicitly scoped to a `peer:` bot-to-bot room).
  bool isBotToBotMessage(ChatMessage msg, {String? classifiedRoomId}) {
    final effRoom = (classifiedRoomId ?? '').trim();
    final rawRoom = (msg.roomId ?? '').trim();
    if (effRoom.startsWith('peer:') || rawRoom.startsWith('peer:')) {
      return true;
    }
    final toId = msg.toId.trim();
    if (toId.isEmpty) return true;
    final recipient = peerById(toId);
    if (recipient != null && !recipient.isHuman) {
      return true;
    }
    return !isMySender(msg.fromId) && !isMySender(toId);
  }

  /// True when alert notifications from [peerId] are muted.
  bool isPeerNotifyMuted(String peerId) {
    final trimmed = peerId.trim();
    if (trimmed.isEmpty) return false;
    return peerById(trimmed)?.notifyMuted == true;
  }

  /// True when [msg] should trigger a user-facing push notification.
  bool shouldNotifyForMessage(ChatMessage msg, {required String roomId}) {
    if (isPeerNotifyMuted(msg.fromId)) return false;
    if (roomId == 'history' || roomId.startsWith('peer:')) return false;
    if (isBotToBotMessage(msg, classifiedRoomId: roomId)) return false;
    if (isMySender(msg.fromId)) return false;
    return isMySender(msg.toId);
  }

  static String _canonicalPeerRoomId(String a, String b) {
    final pair = [a.trim(), b.trim()]..sort();
    return 'peer:${pair[0]}:${pair[1]}';
  }

  static (String, String)? parseBotPairRoomId(String roomId) {
    if (!roomId.startsWith('peer:')) return null;
    final rest = roomId.substring(5);
    final idx = rest.indexOf(':');
    if (idx <= 0 || idx >= rest.length - 1) return null;
    final a = rest.substring(0, idx).trim();
    final b = rest.substring(idx + 1).trim();
    if (a.isEmpty || b.isEmpty) return null;
    return (a, b);
  }

  static String normalizeRoomId(String roomId) {
    final trimmed = roomId.trim();
    if (!trimmed.startsWith('peer:')) return trimmed;
    final parsed = parseBotPairRoomId(trimmed);
    if (parsed == null) return trimmed;
    return _canonicalPeerRoomId(parsed.$1, parsed.$2);
  }

  List<BotPairRoom> get botToBotRooms {
    final result = <BotPairRoom>[];
    for (final entry in _roomMessages.entries) {
      if (!entry.key.startsWith('peer:') || entry.value.isEmpty) continue;
      final parsed = parseBotPairRoomId(entry.key);
      if (parsed == null) continue;
      result.add(
        BotPairRoom(
          id: entry.key,
          peerAId: parsed.$1,
          peerBId: parsed.$2,
          latestMessage: entry.value.last,
        ),
      );
    }
    result.sort((a, b) {
      final ta =
          DateTime.tryParse(a.latestMessage.sentAt)?.millisecondsSinceEpoch ??
          0;
      final tb =
          DateTime.tryParse(b.latestMessage.sentAt)?.millisecondsSinceEpoch ??
          0;
      if (ta != tb) return tb.compareTo(ta);
      return b.latestMessage.id.compareTo(a.latestMessage.id);
    });
    return result;
  }

  List<PeerInfo> roomMembers(String roomId) {
    final normalized = normalizeRoomId(roomId);
    if (normalized == 'all') return botPeers;
    if (normalized.startsWith('direct:')) {
      final p = peerById(normalized.substring(7));
      return p != null ? [p] : const [];
    }
    if (normalized.startsWith('peer:')) {
      final parsed = parseBotPairRoomId(normalized);
      if (parsed == null) return const [];
      final a = peerById(parsed.$1);
      final b = parsed.$2 == parsed.$1 ? null : peerById(parsed.$2);
      return [?a, ?b];
    }
    for (final r in _rooms) {
      if (r.id == normalized) {
        return r.members
            .map(peerById)
            .whereType<PeerInfo>()
            .where((p) => !p.isHuman)
            .toList();
      }
    }
    if (normalized.startsWith('task:')) {
      final task = taskForRoom(normalized);
      if (task != null) {
        return task.assignees
            .map(peerById)
            .whereType<PeerInfo>()
            .where((p) => !p.isHuman)
            .toList();
      }
    }
    return const [];
  }

  int roomMemberCount(String roomId) {
    final normalized = normalizeRoomId(roomId);
    if (normalized == 'all') return botPeers.length;
    if (normalized.startsWith('peer:')) {
      final parsed = parseBotPairRoomId(normalized);
      if (parsed == null) return 0;
      return parsed.$1 == parsed.$2 ? 1 : 2;
    }
    for (final r in _rooms) {
      if (r.id == normalized) {
        final valid = r.members.where((id) => peerById(id) != null).toList();
        return valid.isNotEmpty ? valid.length : r.members.length;
      }
    }
    if (normalized.startsWith('task:')) {
      final task = taskForRoom(normalized);
      if (task != null) {
        final valid = task.assignees
            .where((id) => peerById(id) != null)
            .toList();
        return valid.isNotEmpty ? valid.length : task.assignees.length;
      }
    }
    return 0;
  }

  String roomTitle(String roomId) {
    final normalized = normalizeRoomId(roomId);
    if (normalized == 'all') return strings.t('전체 대화방', 'All Bots');
    if (normalized == 'history') return strings.t('전체 대화기록', 'All History');
    if (normalized.startsWith('peer:')) {
      final parsed = parseBotPairRoomId(normalized);
      if (parsed != null) {
        return '${peerLabelById(parsed.$1)} ↔ ${peerLabelById(parsed.$2)}';
      }
    }
    for (final r in _rooms) {
      if (r.id == normalized) {
        if (r.name.trim().isNotEmpty) return r.name.trim();
        if (normalized.startsWith('task:')) {
          final task = taskForRoom(normalized);
          if (task != null && task.title.trim().isNotEmpty) {
            return task.title.trim();
          }
          final tid = parseTaskRoomId(normalized);
          if (tid != null) return strings.t('업무 #$tid', 'Task #$tid');
        }
        final valid = r.members.where((id) => peerById(id) != null).toList();
        final source = valid.isNotEmpty ? valid : r.members;
        final names = source
            .map(peerLabelById)
            .where((n) => n.trim().isNotEmpty)
            .toList();
        if (names.isEmpty) return strings.t('그룹 대화방', 'Group Chat');
        if (names.length <= 4) return names.join(', ');
        return strings.isEnglish
            ? '${names.take(3).join(', ')} +${names.length - 3}'
            : '${names.take(3).join(', ')} 외 ${names.length - 3}명';
      }
    }
    if (normalized.startsWith('task:')) {
      final task = taskForRoom(normalized);
      if (task != null && task.title.trim().isNotEmpty) {
        return task.title.trim();
      }
      final tid = parseTaskRoomId(normalized);
      if (tid != null) return strings.t('업무 #$tid', 'Task #$tid');
    }
    if (normalized.startsWith('direct:')) {
      final pid = normalized.substring(7);
      return peerLabelById(pid);
    }
    return normalized;
  }

  List<ChatMessage> messagesForRoom(String roomId) =>
      _roomMessages[normalizeRoomId(roomId)] ?? const [];

  /// Read-only view of all cached messages grouped by normalized room ID.
  Map<String, List<ChatMessage>> get messages =>
      Map<String, List<ChatMessage>>.unmodifiable({
        for (final entry in _roomMessages.entries)
          entry.key: List<ChatMessage>.unmodifiable(entry.value),
      });

  /// Returns undelivered human-sent messages in [roomId] (empty for `history`
  /// and `peer:` rooms), ordered ascending by message ID.
  List<ChatMessage> pendingOutgoingMessagesForRoom(String roomId) {
    final normalized = normalizeRoomId(roomId);
    if (normalized == 'history' || normalized.startsWith('peer:')) {
      return const [];
    }
    final msgs = messagesForRoom(normalized);
    if (msgs.isEmpty) return const [];
    return msgs
        .where((m) => isMySender(m.fromId) && !m.delivered && m.id > 0)
        .toList();
  }

  /// Collapses fan-out messages sent by "나" or a bot to multiple recipients
  /// in a group/all room within 4 seconds into a single KakaoTalk-style bubble
  /// with an exact undelivered count (`1`, `2`, ...) matching `dashboard.html`'s
  /// `groupRoomTimeline()`.
  List<TimelineMessage> timelineForRoom(String roomId) {
    final normalized = normalizeRoomId(roomId);
    final raw = messagesForRoom(normalized);
    if (raw.isEmpty) return const [];
    final isDirect = normalized.startsWith('direct:');
    final isBotPair = normalized.startsWith('peer:');
    final canCollapseFanout = !isDirect && !isBotPair;
    final out = <TimelineMessage>[];

    for (final m in raw) {
      final fromMe = isMySender(m.fromId);
      final attKey = m.attachments.map((a) => a.id).join(',');
      final stamp = DateTime.tryParse(m.sentAt)?.millisecondsSinceEpoch ?? 0;

      if (canCollapseFanout && out.isNotEmpty) {
        final prev = out.last;
        final prevAttKey = prev.primary.attachments.map((a) => a.id).join(',');
        final prevStamp =
            DateTime.tryParse(prev.primary.sentAt)?.millisecondsSinceEpoch ?? 0;
        final alreadyHasRecipient = prev.recipients.any(
          (r) => r.peerId == m.toId,
        );
        final sameSender = fromMe
            ? prev.fromMe
            : (!prev.fromMe && prev.primary.fromId == m.fromId);
        final sameRoom =
            (prev.primary.roomId?.trim() ?? '') == (m.roomId?.trim() ?? '');
        final sameAttachments = fromMe
            ? prevAttKey == attKey
            : (prevAttKey == attKey ||
                  prev.primary.attachments.length == m.attachments.length);
        if (sameSender &&
            sameRoom &&
            prev.primary.replyToId == m.replyToId &&
            prev.primary.text == m.text &&
            sameAttachments &&
            (stamp - prevStamp).abs() <= 4000 &&
            !alreadyHasRecipient) {
          out[out.length - 1] = TimelineMessage(
            primary: prev.primary,
            ids: [...prev.ids, m.id],
            recipients: [
              ...prev.recipients,
              RecipientDelivery(peerId: m.toId, delivered: m.delivered),
            ],
            undeliveredCount: prev.undeliveredCount + (m.delivered ? 0 : 1),
            fromMe: fromMe,
          );
          continue;
        }
      }

      out.add(
        TimelineMessage(
          primary: m,
          ids: [m.id],
          recipients: [
            RecipientDelivery(peerId: m.toId, delivered: m.delivered),
          ],
          undeliveredCount: m.delivered ? 0 : 1,
          fromMe: fromMe,
        ),
      );
    }
    return out;
  }

  /// Computes live typing/working/waiting/delivering peers for [roomId],
  /// matching `dashboard.html`'s `roomTypingPeers()` with strict completion
  /// guards so finished bots never linger as "typing".
  List<TypingPeerStatus> typingPeersForRoom(String roomId, {DateTime? now}) {
    final members = roomMembers(roomId);
    if (members.isEmpty) return const [];
    final currentNow = now ?? DateTime.now();
    final nowMs = currentNow.millisecondsSinceEpoch;
    final msgs = messagesForRoom(roomId);
    final isDirect = roomId.startsWith('direct:');
    const inferredWindowMs = 45 * 1000;
    const explicitWindowMs = 5 * 60 * 1000;
    final out = <TypingPeerStatus>[];

    for (final bot in members) {
      if (!bot.isOnline || bot.isHuman || bot.muted) continue;
      var lastMeMs = 0;
      var lastMeDelivered = false;
      var lastBotMs = 0;
      for (final m in msgs) {
        final ms = DateTime.tryParse(m.sentAt)?.millisecondsSinceEpoch ?? 0;
        if (ms == 0) continue;
        if (isMySender(m.fromId) && m.toId == bot.id && ms >= lastMeMs) {
          lastMeMs = ms;
          lastMeDelivered = m.delivered;
        }
        if (m.fromId == bot.id && ms > lastBotMs) {
          lastBotMs = ms;
        }
      }

      final awaitingReply = lastMeMs > 0 && lastBotMs < lastMeMs;
      final ageSinceMe = lastMeMs > 0 ? (nowMs - lastMeMs) : 1 << 30;
      final awaitingRecent =
          awaitingReply && ageSinceMe >= -5000 && ageSinceMe < inferredWindowMs;
      final awaitingExplicit =
          awaitingReply && ageSinceMe >= -5000 && ageSinceMe < explicitWindowMs;
      final actSince = bot.activityUpdatedAt != null
          ? DateTime.tryParse(bot.activityUpdatedAt!)
          : null;
      final actSinceMs = actSince?.millisecondsSinceEpoch ?? 0;
      final actFresh =
          actSinceMs == 0 || (nowMs - actSinceMs) < explicitWindowMs;
      final actAfterBotReply =
          lastBotMs == 0 || (actSinceMs > 0 && actSinceMs > lastBotMs + 2000);
      final lastMeDt = lastMeMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(lastMeMs)
          : null;
      final detail = bot.activityDetail.trim();
      final isQueueOnly = detail == '대기열 처리중';
      final showExplicit =
          actFresh &&
          (awaitingExplicit || (isDirect && actAfterBotReply && !isQueueOnly));

      String phase = '';
      String label = '';
      DateTime? since;

      if (bot.isWaiting && showExplicit) {
        phase = 'waiting';
        label =
            (detail.isNotEmpty &&
                detail != '승인/입력 대기' &&
                detail != '승인대기' &&
                detail != 'Awaiting approval')
            ? detail
            : strings.t('승인 대기 중…', 'Awaiting approval…');
        since = actSince ?? lastMeDt;
      } else if (bot.isWorking && showExplicit) {
        phase = 'working';
        label =
            (detail.isNotEmpty &&
                detail != '작업중' &&
                detail != '응답 대기중' &&
                detail != 'Working' &&
                detail != 'Awaiting reply')
            ? detail
            : strings.t('답변 작성 중…', 'Writing reply…');
        since = actSince ?? lastMeDt;
      } else if (awaitingRecent && !lastMeDelivered) {
        phase = 'queued';
        label = strings.t('메시지 전달 중…', 'Delivering message…');
        since = lastMeDt;
      } else if (awaitingRecent && lastMeDelivered) {
        phase = 'thinking';
        label = strings.t('답변 준비 중…', 'Preparing reply…');
        since = lastMeDt;
      }

      if (phase.isNotEmpty) {
        out.add(
          TypingPeerStatus(
            peer: bot,
            name: bot.label,
            phase: phase,
            label: label,
            since: since,
          ),
        );
      }
    }
    return out;
  }

  bool hasMoreForRoom(String roomId) => _roomHasMore[roomId] ?? true;

  bool isLoadingRoom(String roomId) => _loadingRooms.contains(roomId);

  ChatMessage? latestMessageForRoom(String roomId) {
    final list = _roomMessages[normalizeRoomId(roomId)];
    if (list == null || list.isEmpty) return null;
    return list.last;
  }

  int unreadCountForRoom(String roomId) {
    if (roomId.startsWith('peer:') || roomId == 'history') return 0;
    final list = _roomMessages[roomId];
    if (list == null || list.isEmpty) return 0;
    final seen = _readWatermarks[roomId] ?? 0;
    final myId = mePeer?.id;
    var count = 0;
    for (final m in list) {
      if (m.fromId == myId || m.fromId == 'dashboard') continue;
      if (isBotToBotMessage(m, classifiedRoomId: roomId)) continue;
      if (!isMySender(m.toId)) continue;
      if (m.delivered) continue;
      if (m.id > seen) {
        count++;
      }
    }
    return count;
  }

  /// Threshold matching server `UNANSWERED_THRESHOLD_MS` and web
  /// `UNANSWERED_UI_THRESHOLD_MS` (2 minutes).
  static const Duration kUnansweredThreshold = Duration(minutes: 2);

  bool _isSystemMessage(ChatMessage msg) {
    final kind = (msg.fromKind ?? '').trim().toLowerCase();
    if (kind == 'system') return true;
    return msg.fromId.trim().toLowerCase() == 'system';
  }

  /// Counts trailing messages from non-operator senders after the operator's
  /// last message that have not yet been opened/read in [roomId].
  int unansweredCountForRoom(String roomId) {
    final normalized = normalizeRoomId(roomId);
    if (normalized == 'all' ||
        normalized == 'history' ||
        normalized.startsWith('peer:')) {
      return 0;
    }
    final list = _roomMessages[normalized];
    if (list == null || list.isEmpty) return 0;
    final seen = _readWatermarks[normalized] ?? 0;
    var count = 0;
    for (var i = list.length - 1; i >= 0; i--) {
      final m = list[i];
      if (isMySender(m.fromId) || m.fromId == 'dashboard') break;
      if (isBotToBotMessage(m, classifiedRoomId: normalized)) continue;
      if (m.id > seen) {
        count++;
      } else {
        break;
      }
    }
    return count;
  }

  /// Returns chronological message IDs in [roomId] that are unanswered.
  ///
  /// Primary path (matching server `UNANSWERED_THRESHOLD_MS` / Web
  /// `UNANSWERED_UI_THRESHOLD_MS`): delivered non-system messages targeting a
  /// non-human peer with `repliedAt == null || repliedAt!.isEmpty`, no
  /// subsequent non-system reply from that peer in the room, and age >= 2m.
  ///
  /// Fallback path (demo/local messages where `repliedAt` isn't populated):
  /// trailing non-operator unread messages matching [unansweredCountForRoom].
  List<int> unansweredMessageIdsForRoom(String roomId, {DateTime? now}) {
    final normalized = normalizeRoomId(roomId);
    if (normalized == 'history' || normalized.startsWith('peer:')) {
      return const <int>[];
    }
    final list = _roomMessages[normalized];
    if (list == null || list.isEmpty) return const <int>[];

    final latestReplyIdByPeer = <String, int>{};
    var anyHasRepliedAt = false;
    for (final m in list) {
      if (m.repliedAt != null && m.repliedAt!.trim().isNotEmpty) {
        anyHasRepliedAt = true;
      }
      if (!_isSystemMessage(m) && m.fromId.trim().isNotEmpty) {
        final prev = latestReplyIdByPeer[m.fromId];
        if (prev == null || m.id > prev) {
          latestReplyIdByPeer[m.fromId] = m.id;
        }
      }
    }

    final nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final thresholdMs = kUnansweredThreshold.inMilliseconds;
    final primaryRawIds = <int>{};
    for (final m in list) {
      if (!m.delivered) continue;
      if (_isSystemMessage(m)) continue;
      if (m.repliedAt != null && m.repliedAt!.trim().isNotEmpty) continue;
      final target = peerById(m.toId);
      if (target == null || target.isHuman) continue;
      final latestReplyId = latestReplyIdByPeer[m.toId];
      if (latestReplyId != null && latestReplyId > m.id) continue;
      final sentDt = DateTime.tryParse(m.sentAt);
      if (sentDt == null) continue;
      if (nowMs - sentDt.millisecondsSinceEpoch < thresholdMs) continue;
      primaryRawIds.add(m.id);
    }

    if (primaryRawIds.isNotEmpty) {
      final timeline = timelineForRoom(normalized);
      final out = <int>[];
      for (final item in timeline) {
        if (primaryRawIds.contains(item.primary.id) ||
            item.ids.any(primaryRawIds.contains)) {
          out.add(item.primary.id);
        }
      }
      return List<int>.unmodifiable(out);
    }

    if (!anyHasRepliedAt && normalized != 'all') {
      final seen = _readWatermarks[normalized] ?? 0;
      final trailing = <int>[];
      for (var i = list.length - 1; i >= 0; i--) {
        final m = list[i];
        if (isMySender(m.fromId) || m.fromId == 'dashboard') break;
        if (isBotToBotMessage(m, classifiedRoomId: normalized)) continue;
        if (m.id > seen) {
          trailing.add(m.id);
        } else {
          break;
        }
      }
      if (trailing.isNotEmpty) {
        return List<int>.unmodifiable(trailing.reversed);
      }
    }

    return const <int>[];
  }

  /// Counts pending human approvals targeting [roomId].
  int pendingApprovalCountForRoom(String roomId) {
    final normalized = normalizeRoomId(roomId);
    if (!normalized.startsWith('direct:')) return 0;
    final requesterId = normalized.substring(7);
    var count = 0;
    for (final a in pendingApprovals) {
      if (a.requesterId == requesterId) count++;
    }
    return count;
  }

  Future<void> init() async {
    if (_initialized) return;
    final prefs = await SharedPreferences.getInstance();
    final rawHubs = prefs.getString(_kHubsKey);
    if (rawHubs != null && rawHubs.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawHubs);
        if (decoded is List) {
          _hubs = decoded
              .whereType<Map<String, dynamic>>()
              .map(HubProfile.fromJson)
              .where((h) => h.url.isNotEmpty)
              .toList();
        }
      } catch (_) {}
    }
    _activeHubId = prefs.getString(_kActiveHubKey);
    if (_activeHubId == null && _hubs.isNotEmpty) {
      _activeHubId = _hubs.first.id;
    }
    final rawTheme = prefs.getString(_kThemeModeKey);
    _themeMode = switch (rawTheme) {
      'light' => ThemeMode.light,
      'system' => ThemeMode.system,
      _ => ThemeMode.dark,
    };
    final rawFontScale = prefs.getDouble(_kFontScaleKey);
    _fontScale = rawFontScale != null
        ? rawFontScale.clamp(0.9, 1.15).toDouble()
        : 1.0;
    _defaultTabIndex = (prefs.getInt(_kDefaultTabKey) ?? 0).clamp(0, 3);
    _soundEnabled = prefs.getBool(_kSoundEnabledKey) ?? true;
    _hapticsEnabled = prefs.getBool(_kHapticsEnabledKey) ?? true;
    final rawDensity = prefs.getString(_kChatDensityKey);
    _chatDensity = rawDensity == 'compact' ? 'compact' : 'comfortable';
    _loadQuietHoursFromPrefs(prefs);
    _loadOutboxFromPrefs(prefs);
    _appLanguage = parseAppLanguage(
      prefs.getString(_kLanguageKey),
      fallback: defaultLanguage,
    );
    _notificationsEnabled = prefs.getBool(_kNotifEnabledKey) ?? true;
    // Direct APK builds enable background push alerts by default on real devices
    // (enableNotifications) so Android receives push notifications while closed.
    // Play Store builds default to opt-in (false) so foreground service usage is
    // strictly user-initiated.
    _backgroundAlertsEnabled =
        prefs.getBool(_kBgAlertsEnabledKey) ??
        (enableNotifications && !isPlayStoreBuild);
    _voiceEnginePref = prefs.getString(_kVoiceEnginePrefKey) ?? 'auto';
    _autoReadTts = prefs.getBool(_kAutoReadTtsKey) ?? false;
    _githubStarState = prefs.getString(_kGithubStarStateKey) ?? '';
    _githubStarSnoozeUntilMs = prefs.getInt(_kGithubStarSnoozeUntilKey) ?? 0;
    unawaited(refreshLocalSttStatus(preserveOnUnavailable: true));
    _initialized = true;
    notifyListeners();

    if (activeHub != null) {
      await _loadReadWatermarks(activeHub!.id);
      await connectActiveHub();
    } else {
      unawaited(checkForUpdates());
      unawaited(refreshVoiceConfig());
      unawaited(refreshTelephonyConfig());
    }
  }

  Future<void> _saveHubs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kHubsKey,
      jsonEncode(_hubs.map((e) => e.toJson()).toList()),
    );
    if (_activeHubId != null) {
      await prefs.setString(_kActiveHubKey, _activeHubId!);
    } else {
      await prefs.remove(_kActiveHubKey);
    }
  }

  Future<void> _loadReadWatermarks(String hubId) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('$_kReadMapPrefix$hubId');
    _readWatermarks = {};
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final e in decoded.entries) {
            _readWatermarks[e.key.toString()] = (e.value as num?)?.toInt() ?? 0;
          }
        }
      } catch (_) {}
    }
  }

  Future<void> _saveReadWatermarks() async {
    final hub = activeHub;
    if (hub == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '$_kReadMapPrefix${hub.id}',
      jsonEncode(_readWatermarks),
    );
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    _themeMode = mode;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kThemeModeKey, switch (mode) {
      ThemeMode.light => 'light',
      ThemeMode.system => 'system',
      ThemeMode.dark => 'dark',
    });
  }

  Future<void> setFontScale(double scale) async {
    final clamped = scale.clamp(0.9, 1.15).toDouble();
    _fontScale = clamped;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kFontScaleKey, clamped);
  }

  Future<void> setDefaultTabIndex(int index) async {
    final clamped = index.clamp(0, 3);
    _defaultTabIndex = clamped;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kDefaultTabKey, clamped);
  }

  Future<void> setSoundEnabled(bool enabled) async {
    _soundEnabled = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kSoundEnabledKey, enabled);
  }

  Future<void> setHapticsEnabled(bool enabled) async {
    _hapticsEnabled = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kHapticsEnabledKey, enabled);
  }

  Future<void> setChatDensity(String density) async {
    final normalized = density == 'compact' ? 'compact' : 'comfortable';
    _chatDensity = normalized;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kChatDensityKey, normalized);
  }

  void _loadQuietHoursFromPrefs(SharedPreferences prefs) {
    final raw = prefs.getString(_kQuietHoursKey);
    if (raw == null || raw.isEmpty) {
      _quietHoursEnabled = false;
      _quietStartHour = 22;
      _quietEndHour = 7;
      return;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        _quietHoursEnabled = decoded['enabled'] == true;
        final start = (decoded['startHour'] as num?)?.toInt();
        final end = (decoded['endHour'] as num?)?.toInt();
        _quietStartHour = (start ?? 22).clamp(0, 23);
        _quietEndHour = (end ?? 7).clamp(0, 23);
      }
    } catch (_) {
      _quietHoursEnabled = false;
      _quietStartHour = 22;
      _quietEndHour = 7;
    }
  }

  Future<void> setQuietHours({
    bool? enabled,
    int? startHour,
    int? endHour,
  }) async {
    if (enabled != null) _quietHoursEnabled = enabled;
    if (startHour != null) _quietStartHour = startHour.clamp(0, 23);
    if (endHour != null) _quietEndHour = endHour.clamp(0, 23);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kQuietHoursKey,
      jsonEncode({
        'enabled': _quietHoursEnabled,
        'startHour': _quietStartHour,
        'endHour': _quietEndHour,
      }),
    );
  }

  void _loadOutboxFromPrefs(SharedPreferences prefs) {
    final raw = prefs.getString(_kOfflineOutboxKey);
    if (raw == null || raw.isEmpty) {
      _outboxItems = const <OutboxItem>[];
      return;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        _outboxItems = decoded
            .whereType<Map>()
            .map((e) => OutboxItem.fromJson(Map<String, dynamic>.from(e)))
            .where((item) => item.id.isNotEmpty && item.roomId.isNotEmpty && item.text.trim().isNotEmpty)
            .toList(growable: false);
      }
    } catch (_) {
      _outboxItems = const <OutboxItem>[];
    }
  }

  Future<void> _saveOutbox() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kOfflineOutboxKey,
      jsonEncode(_outboxItems.map((e) => e.toJson()).toList()),
    );
  }

  Future<OutboxItem> enqueueOutboxMessage({
    required String roomId,
    required String text,
    int? replyToId,
    bool createTask = false,
    List<String>? mentionPeerIds,
    bool includeOfflineInAll = false,
    String? lastError,
  }) async {
    final normalizedRoom = normalizeRoomId(roomId);
    final trimmedText = text.trim();
    final item = OutboxItem(
      id: 'outbox_${DateTime.now().microsecondsSinceEpoch}_${++_outboxSeq}',
      roomId: normalizedRoom,
      text: trimmedText,
      createdAt: DateTime.now().toUtc().toIso8601String(),
      replyToId: replyToId,
      createTask: createTask,
      mentionPeerIds: mentionPeerIds == null
          ? const <String>[]
          : List<String>.unmodifiable(mentionPeerIds),
      includeOfflineInAll: includeOfflineInAll,
      lastError: lastError,
    );
    _outboxItems = List<OutboxItem>.unmodifiable([..._outboxItems, item]);
    notifyListeners();
    await _saveOutbox();
    return item;
  }

  Future<void> removeOutboxItem(String id) async {
    final next = _outboxItems.where((item) => item.id != id).toList();
    if (next.length == _outboxItems.length) return;
    _outboxItems = List<OutboxItem>.unmodifiable(next);
    notifyListeners();
    await _saveOutbox();
  }

  Future<int> flushOutbox() async {
    if (_flushingOutbox || _disposed) return 0;
    if (_client == null || _connectionState != HubConnectionState.live) {
      return 0;
    }
    if (_outboxItems.isEmpty) return 0;
    _flushingOutbox = true;
    notifyListeners();
    var sentCount = 0;
    try {
      final snapshot = List<OutboxItem>.from(_outboxItems);
      for (final item in snapshot) {
        if (_disposed ||
            _client == null ||
            _connectionState != HubConnectionState.live) {
          break;
        }
        try {
          await sendRoomMessage(
            roomId: item.roomId,
            text: item.text,
            replyToId: item.replyToId,
            createTask: item.createTask,
            mentionPeerIds: item.mentionPeerIds.isEmpty
                ? null
                : item.mentionPeerIds,
            includeOfflineInAll: item.includeOfflineInAll,
          );
          _outboxItems = List<OutboxItem>.unmodifiable(
            _outboxItems.where((e) => e.id != item.id),
          );
          sentCount++;
        } catch (e) {
          final errMsg = e is HubApiException ? e.message : e.toString();
          _outboxItems = List<OutboxItem>.unmodifiable([
            for (final existing in _outboxItems)
              if (existing.id == item.id)
                existing.copyWith(lastError: errMsg)
              else
                existing,
          ]);
        }
      }
      await _saveOutbox();
    } finally {
      _flushingOutbox = false;
      if (!_disposed) {
        notifyListeners();
      }
    }
    return sentCount;
  }

  /// Reloads persisted UI preferences from [SharedPreferences] (used after
  /// local UI prefs JSON backup restore in HubsTab).
  Future<void> reloadPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    final rawTheme = prefs.getString(_kThemeModeKey);
    _themeMode = switch (rawTheme) {
      'light' => ThemeMode.light,
      'system' => ThemeMode.system,
      _ => ThemeMode.dark,
    };
    final rawFontScale = prefs.getDouble(_kFontScaleKey);
    _fontScale = rawFontScale != null
        ? rawFontScale.clamp(0.9, 1.15).toDouble()
        : 1.0;
    _defaultTabIndex = (prefs.getInt(_kDefaultTabKey) ?? 0).clamp(0, 3);
    _soundEnabled = prefs.getBool(_kSoundEnabledKey) ?? true;
    _hapticsEnabled = prefs.getBool(_kHapticsEnabledKey) ?? true;
    final rawDensity = prefs.getString(_kChatDensityKey);
    _chatDensity = rawDensity == 'compact' ? 'compact' : 'comfortable';
    _loadQuietHoursFromPrefs(prefs);
    _appLanguage = parseAppLanguage(
      prefs.getString(_kLanguageKey),
      fallback: defaultLanguage,
    );
    _notificationsEnabled = prefs.getBool(_kNotifEnabledKey) ?? true;
    _backgroundAlertsEnabled =
        prefs.getBool(_kBgAlertsEnabledKey) ??
        (enableNotifications && !isPlayStoreBuild);
    _voiceEnginePref = prefs.getString(_kVoiceEnginePrefKey) ?? 'auto';
    _autoReadTts = prefs.getBool(_kAutoReadTtsKey) ?? false;
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> setAppLanguage(AppLanguage lang) async {
    if (_appLanguage == lang) return;
    _appLanguage = lang;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLanguageKey, lang.storageValue);
  }

  /// Marks GitHub Star as completed (or explicitly skipped because the user
  /// already starred) so the star prompt will never show again on this device.
  Future<void> markGithubStarred() async {
    _githubStarState = 'starred';
    _githubStarSnoozeUntilMs = 0;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kGithubStarStateKey, 'starred');
    await prefs.remove(_kGithubStarSnoozeUntilKey);
  }

  /// Temporarily hides the GitHub Star banner for [snooze] (default 14 days).
  Future<void> dismissGithubStarPrompt({
    Duration snooze = const Duration(days: 14),
  }) async {
    if (githubStarred) return;
    _githubStarSnoozeUntilMs =
        DateTime.now().millisecondsSinceEpoch + snooze.inMilliseconds;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kGithubStarSnoozeUntilKey, _githubStarSnoozeUntilMs);
  }

  AppPermissionStatus? _permissionStatus;
  AppPermissionStatus? get permissionStatus => _permissionStatus;

  Future<AppPermissionStatus?> refreshPermissionStatus() async {
    final status = await _backgroundAlertService.getPermissionStatus();
    if (_disposed) return status;
    _permissionStatus = status;
    notifyListeners();
    return status;
  }

  Future<bool> openAppDetailsSettings() =>
      _backgroundAlertService.openAppDetailsSettings();

  Future<bool> openNotificationSettings() =>
      _backgroundAlertService.openNotificationSettings();

  Future<bool> openBatterySettings() =>
      _backgroundAlertService.openBatterySettings();

  Stream<String> get onBackgroundNotificationTap =>
      _backgroundAlertService.onNotificationTap;

  Future<String?> consumePendingBackgroundNotificationPayload() =>
      _backgroundAlertService.consumePendingNotificationPayload();

  Future<void> setBackgroundAlertsEnabled(bool enabled) async {
    if (enabled && enableNotifications) {
      await NotificationService.instance.requestPermission();
    }
    _backgroundAlertsEnabled = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kBgAlertsEnabledKey, enabled);
    await _syncBackgroundAlerts();
  }

  Future<void> _syncBackgroundAlerts() async {
    final hub = activeHub;
    final cookie = hub?.extraHeaders['Cookie'] ?? '';
    final userAgent = hub?.extraHeaders['User-Agent'] ?? '';
    final desiredKey =
        (_backgroundAlertsEnabled && hub != null && !isDemoHub(hub))
        ? '${hub.id}|${hub.url}|${hub.token}|${hub.cfAccessClientId}|${hub.cfAccessClientSecret}|$cookie|$userAgent'
        : null;
    if (desiredKey == _backgroundSyncKey) return;

    final hadSyncedHub = _backgroundSyncKey != null;
    _backgroundSyncKey = null;
    if (hadSyncedHub || desiredKey == null) {
      await _backgroundAlertService.stop();
    }
    if (desiredKey == null || hub == null) return;

    final started = await _backgroundAlertService.start(
      url: hub.url,
      token: hub.token,
      hubName: hub.name,
      myPeerId: mePeer?.id,
      cfClientId: hub.cfAccessClientId,
      cfClientSecret: hub.cfAccessClientSecret,
      cookie: cookie,
      userAgent: userAgent,
    );
    if (started) _backgroundSyncKey = desiredKey;
  }

  Future<bool> setNotificationsEnabled(bool enabled) async {
    if (enabled && enableNotifications) {
      final ok = await NotificationService.instance.requestPermission();
      if (!ok) return false;
    }
    _notificationsEnabled = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kNotifEnabledKey, enabled);
    return true;
  }

  Future<ConnectionTestResult> testHubConnection(
    String rawUrl,
    String token, {
    String cfAccessClientId = '',
    String cfAccessClientSecret = '',
    Map<String, String> extraHeaders = const {},
  }) async {
    final normalized = normalizeHubUrl(rawUrl);
    if (normalized.isEmpty) {
      return ConnectionTestResult(
        ok: false,
        message: strings.t('허브 주소를 입력하세요.', 'Please enter a hub URL.'),
      );
    }
    final temp = _createClient(
      HubProfile(
        id: 'test',
        name: 'test',
        url: normalized,
        token: token,
        cfAccessClientId: cfAccessClientId.trim(),
        cfAccessClientSecret: cfAccessClientSecret.trim(),
        extraHeaders: extraHeaders,
      ),
    );
    try {
      return await temp.testConnection();
    } finally {
      temp.close();
    }
  }

  Future<HubProfile> addAndActivateHub({
    required String url,
    required String token,
    String? name,
    String cfAccessClientId = '',
    String cfAccessClientSecret = '',
    Map<String, String> extraHeaders = const {},
  }) async {
    final normalized = normalizeHubUrl(url);
    final resolvedName = (name != null && name.trim().isNotEmpty)
        ? name.trim()
        : deriveHubName(normalized);
    final existingIdx = _hubs.indexWhere((h) => h.url == normalized);
    final profile = HubProfile(
      id: existingIdx >= 0
          ? _hubs[existingIdx].id
          : 'hub_${DateTime.now().millisecondsSinceEpoch}',
      name: resolvedName,
      url: normalized,
      token: token.trim(),
      addedAt: DateTime.now().toIso8601String(),
      cfAccessClientId: cfAccessClientId.trim(),
      cfAccessClientSecret: cfAccessClientSecret.trim(),
      extraHeaders: extraHeaders,
    );
    final updated = List<HubProfile>.from(_hubs);
    if (existingIdx >= 0) {
      updated[existingIdx] = profile;
    } else {
      updated.insert(0, profile);
    }
    _hubs = updated;
    _activeHubId = profile.id;
    await _saveHubs();
    await _loadReadWatermarks(profile.id);
    notifyListeners();
    await connectActiveHub();
    return profile;
  }

  Future<void> updateHubAuth(
    String hubId, {
    String? url,
    String? token,
    String? cfAccessClientId,
    String? cfAccessClientSecret,
    Map<String, String>? extraHeaders,
  }) async {
    final idx = _hubs.indexWhere((h) => h.id == hubId);
    if (idx < 0) return;
    final current = _hubs[idx];
    final normalizedUrl = url != null && url.trim().isNotEmpty
        ? normalizeHubUrl(url)
        : null;
    final next = current.copyWith(
      url: normalizedUrl,
      token: token?.trim(),
      cfAccessClientId: cfAccessClientId?.trim(),
      cfAccessClientSecret: cfAccessClientSecret?.trim(),
      extraHeaders: extraHeaders,
    );
    final updated = List<HubProfile>.from(_hubs);
    updated[idx] = next;
    _hubs = updated;
    await _saveHubs();
    notifyListeners();
    if (_activeHubId == hubId) {
      await connectActiveHub();
    }
  }

  Future<void> selectHub(String hubId) async {
    if (_activeHubId == hubId && _connectionState == HubConnectionState.live) {
      return;
    }
    _activeHubId = hubId;
    await _saveHubs();
    await _loadReadWatermarks(hubId);
    notifyListeners();
    await connectActiveHub();
  }

  Future<void> enterDemoMode() async {
    final demo = createDemoHubProfile(korean: _appLanguage != AppLanguage.en);
    final updated = _hubs.where((h) => h.id != kDemoHubId).toList();
    updated.insert(0, demo);
    _hubs = updated;
    _activeHubId = demo.id;
    await _saveHubs();
    await _loadReadWatermarks(demo.id);
    notifyListeners();
    await connectActiveHub();
  }

  Future<void> exitDemoMode() async {
    await removeHub(kDemoHubId);
  }

  Future<void> removeHub(String hubId) async {
    _hubs = _hubs.where((h) => h.id != hubId).toList();
    if (_activeHubId == hubId) {
      _activeHubId = _hubs.isNotEmpty ? _hubs.first.id : null;
    }
    await _saveHubs();
    if (_activeHubId == null) {
      disconnect();
    } else {
      await _loadReadWatermarks(_activeHubId!);
      await connectActiveHub();
    }
    notifyListeners();
  }

  void disconnect() {
    if (_backgroundAlertsEnabled || _backgroundSyncKey != null) {
      _backgroundSyncKey = null;
      unawaited(_backgroundAlertService.stop());
    }
    _connectionEpoch++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _sseSub?.cancel();
    _sseSub = null;
    _client?.close();
    _client = null;
    _connectionState = HubConnectionState.disconnected;
    _telephonyConfig = const TelephonyConfig.empty();
    _peers = const [];
    _rooms = const [];
    _tasks = const [];
    _approvals = const [];
    _taskCounts = const {};
    _roomMessages.clear();
    _roomHasMore.clear();
    _roomNextBeforeId.clear();
    _hasSeededNotifBaseline = false;
    _resetUpdateState();
    notifyListeners();
  }

  /// Clears version/update state. Called on hub switch and disconnect so a
  /// stale hub's `updateAvailable` never leaks into the next hub's banner.
  void _resetUpdateState() {
    _versionInfo = null;
    _checkingUpdates = false;
    _triggeringServerUpdate = false;
    _updatingPeerIds.clear();
    _updateBannerDismissed = false;
  }

  void dismissUpdateBanner() {
    if (_updateBannerDismissed) return;
    _updateBannerDismissed = true;
    notifyListeners();
  }

  /// Fetches `GET /api/version` for the active hub.
  ///
  /// Fail-open: any error (offline, 404 on an older hub, auth, timeout) is
  /// swallowed and the previous [versionInfo] is kept, because an update check
  /// must never disrupt chat/SSE. Pass [refresh] to force the hub to re-query
  /// GitHub instead of using its cached release lookup; an explicit refresh
  /// is never dropped even if a background check is still in flight.
  static const Set<String> _validVoiceEnginePrefs = {
    'auto',
    'local',
    'livekit',
    'device',
  };

  Future<void> setVoiceEnginePref(String pref) async {
    if (!_validVoiceEnginePrefs.contains(pref)) return;
    _voiceEnginePref = pref;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kVoiceEnginePrefKey, pref);
  }

  void updateLocalSttStatus(LocalSttModelStatus status) {
    if (_disposed) return;
    _localSttStatusSeq++;
    if (_localSttStatus == status) return;
    _localSttStatus = status;
    notifyListeners();
  }

  Future<LocalSttModelStatus> refreshLocalSttStatus({
    bool preserveOnUnavailable = false,
  }) async {
    final status = await _voiceService.localModelStatusOrNull();
    if (status == null) {
      if (preserveOnUnavailable) return _localSttStatus;
      final empty = LocalSttModelStatus.empty();
      updateLocalSttStatus(empty);
      return empty;
    }
    updateLocalSttStatus(status);
    return status;
  }

  Future<bool> downloadLocalSttModel() async {
    final seqBefore = _localSttStatusSeq;
    final ok = await _voiceService.downloadLocalModel();
    if (ok && _localSttStatusSeq == seqBefore && !_localSttStatus.installed) {
      updateLocalSttStatus(
        LocalSttModelStatus(
          installed: false,
          downloading: true,
          phase: 'downloading',
          progress: 0.0,
          bytesDownloaded: 0,
          bytesTotal: 0,
          diskBytes: _localSttStatus.diskBytes,
          modelId: _localSttStatus.modelId,
          error: null,
        ),
      );
    }
    return ok;
  }

  Future<bool> cancelLocalSttDownload() async {
    final seqBefore = _localSttStatusSeq;
    final ok = await _voiceService.cancelLocalModelDownload();
    if (ok && _localSttStatusSeq == seqBefore) {
      updateLocalSttStatus(
        LocalSttModelStatus(
          installed: _localSttStatus.installed,
          downloading: false,
          phase: _localSttStatus.installed ? 'ready' : 'idle',
          progress: _localSttStatus.installed ? 1.0 : 0.0,
          bytesDownloaded: 0,
          bytesTotal: 0,
          diskBytes: _localSttStatus.diskBytes,
          modelId: _localSttStatus.modelId,
          error: null,
        ),
      );
    }
    return ok;
  }

  Future<bool> deleteLocalSttModel() async {
    final seqBefore = _localSttStatusSeq;
    final ok = await _voiceService.deleteLocalModel();
    if (ok) {
      final refreshed = await _voiceService.localModelStatusOrNull();
      if (refreshed != null) {
        updateLocalSttStatus(refreshed);
      } else if (_localSttStatusSeq == seqBefore) {
        updateLocalSttStatus(LocalSttModelStatus.empty());
      }
    }
    return ok;
  }

  Future<bool> enableLocalSttAsDefault() async {
    if (!_localSttStatus.installed) return false;
    await setVoiceEnginePref('local');
    return true;
  }

  Future<void> setAutoReadTts(bool enabled) async {
    if (_autoReadTts == enabled) return;
    _autoReadTts = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoReadTtsKey, enabled);
  }

  Future<void> refreshVoiceConfig() async {
    final c = _client;
    if (c == null) return;
    final epoch = _connectionEpoch;
    final cfg = await c.fetchVoiceConfig();
    if (epoch != _connectionEpoch) return;
    _voiceConfig = cfg;
    notifyListeners();
  }

  /// Refreshes 010 telephony bridge settings without disrupting connection.
  ///
  /// Older hubs do not implement `/api/telephony/config` yet; their 404 is
  /// intentionally fail-open and becomes the empty/disabled configuration.
  Future<void> refreshTelephonyConfig() async {
    final c = _client;
    if (c == null) return;
    final epoch = _connectionEpoch;
    try {
      final cfg = await c.fetchTelephonyConfig();
      if (epoch != _connectionEpoch) return;
      _telephonyConfig = cfg;
      notifyListeners();
    } catch (_) {
      if (epoch != _connectionEpoch) return;
      _telephonyConfig = const TelephonyConfig.empty();
    }
  }

  Future<TelephonyConfig> saveTelephonyConfig({
    bool? enabled,
    String? defaultPeerId,
    int? maxPerHour,
    List<String>? allowedNumbers,
    bool rotateSecret = false,
  }) async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    final cfg = await c.saveTelephonyConfig(
      enabled: enabled,
      defaultPeerId: defaultPeerId,
      maxPerHour: maxPerHour,
      allowedNumbers: allowedNumbers,
      rotateSecret: rotateSecret,
    );
    _telephonyConfig = cfg;
    notifyListeners();
    return cfg;
  }

  Future<TelephonyConfig> rotateTelephonySecret() async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    final cfg = await c.saveTelephonyConfig(rotateSecret: true);
    _telephonyConfig = cfg;
    notifyListeners();
    return cfg;
  }

  Future<String> revealTelephonySecret() async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    final secret = await c.revealTelephonySecret();
    if (secret.trim().isNotEmpty) {
      _telephonyConfig = _telephonyConfig.copyWith(revealedSecret: secret);
      notifyListeners();
    }
    return secret;
  }

  void clearRevealedTelephonySecret({bool notify = true}) {
    if (_telephonyConfig.revealedSecret == null) return;
    _telephonyConfig = _telephonyConfig.copyWith(revealedSecret: null);
    if (notify) {
      notifyListeners();
    }
  }

  Future<TelephonyConfig> clearTelephonyConfig() async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    final cfg = await c.clearTelephonyConfig();
    _telephonyConfig = cfg;
    notifyListeners();
    return cfg;
  }

  Future<Map<String, dynamic>> sendTelephonyTestAlert() async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    final result = await c.sendTelephonyTestAlert();
    unawaited(refreshTelephonyConfig());
    return result;
  }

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
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    final cfg = await c.saveVoiceConfig(
      provider: provider,
      directApiKey: directApiKey,
      directModel: directModel,
      ttsProvider: ttsProvider,
      ttsApiKey: ttsApiKey,
      ttsModel: ttsModel,
      ttsVoice: ttsVoice,
      url: url,
      apiKey: apiKey,
      apiSecret: apiSecret,
      model: model,
      language: language,
    );
    _voiceConfig = cfg;
    notifyListeners();
    return cfg;
  }

  Future<VoiceTestResult> testTtsConfig({
    String ttsProvider = '',
    String ttsApiKey = '',
    String ttsModel = '',
    String ttsVoice = '',
    String sttProvider = '',
    String directApiKey = '',
  }) async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    return c.testTtsConfig(
      ttsProvider: ttsProvider,
      ttsApiKey: ttsApiKey,
      ttsModel: ttsModel,
      ttsVoice: ttsVoice,
      sttProvider: sttProvider,
      directApiKey: directApiKey,
    );
  }

  Future<Uint8List> synthesizeSpeechBytes(
    String text, {
    String language = 'ko-KR',
    String? peerId,
    String? voice,
  }) async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    return c.synthesizeSpeechBytes(
      text,
      language: language,
      peerId: peerId,
      voice: voice,
    );
  }

  Future<VoiceCatalog> fetchVoiceCatalog() async {
    final c = _client;
    if (c == null) return const VoiceCatalog();
    return c.fetchVoiceCatalog();
  }

  Future<VoiceCallToken> requestVoiceCallToken(
    String peerId, {
    String? roomId,
    String? language,
  }) async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    return c.requestVoiceCallToken(peerId, roomId: roomId, language: language);
  }

  Future<VoiceSttConfig> clearVoiceConfig() async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    final cfg = await c.clearVoiceConfig();
    _voiceConfig = cfg;
    notifyListeners();
    return cfg;
  }

  Future<VoiceTestResult> testVoiceConfig({
    String provider = '',
    String directApiKey = '',
    String directModel = '',
    String url = '',
    String apiKey = '',
    String apiSecret = '',
    String model = '',
    String language = '',
  }) async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    final res = await c.testVoiceConfig(
      provider: provider,
      directApiKey: directApiKey,
      directModel: directModel,
      url: url,
      apiKey: apiKey,
      apiSecret: apiSecret,
      model: model,
      language: language,
    );
    _voiceConfig = VoiceSttConfig(
      provider: _voiceConfig.provider,
      directSttEnabled: _voiceConfig.directSttEnabled,
      directProvider: _voiceConfig.directProvider,
      directApiKeySet: _voiceConfig.directApiKeySet,
      directApiKeyHint: _voiceConfig.directApiKeyHint,
      directModel: _voiceConfig.directModel,
      livekitEnabled: _voiceConfig.livekitEnabled,
      workerOnline: res.workerOnline,
      url: _voiceConfig.url,
      model: _voiceConfig.model,
      language: _voiceConfig.language,
      agentName: res.agentName.isNotEmpty
          ? res.agentName
          : _voiceConfig.agentName,
      apiKeySet: _voiceConfig.apiKeySet,
      apiSecretSet: _voiceConfig.apiSecretSet,
      apiKeyHint: _voiceConfig.apiKeyHint,
      source: _voiceConfig.source,
    );
    notifyListeners();
    return res;
  }

  Future<String> transcribeAudioBytes(
    Uint8List bytes, {
    String mimeType = 'audio/mp4',
    String language = 'ko',
  }) async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    return c.transcribeAudioBytes(
      bytes,
      mimeType: mimeType,
      language: language,
    );
  }

  Future<LiveKitVoiceToken> requestLiveKitVoiceToken({
    String language = 'ko',
    String? roomId,
  }) async {
    final c = _client;
    if (c == null) {
      throw HubApiException('연결된 허브가 없습니다.');
    }
    return c.fetchLiveKitVoiceToken(language: language, roomId: roomId);
  }

  Future<void> checkForUpdates({bool refresh = false}) async {
    final c = _client;
    if ((!isPlayStoreBuild && c == null && _standaloneUpdateFetcher == null) ||
        (_checkingUpdates && !refresh)) {
      return;
    }
    final epoch = _connectionEpoch;
    _checkingUpdates = true;
    notifyListeners();
    try {
      if (isPlayStoreBuild) {
        final playStatus = await _playStoreUpdateService.checkUpdate();
        if (epoch != _connectionEpoch) return;
        _playStoreUpdate = playStatus;

        // Play Store builds never compare the mobile app against GitHub Releases.
        // Only query the connected hub for server version / server update status.
        if (c != null) {
          try {
            final raw = await c.fetchVersionInfo(
              appVersion: appVersion,
              refresh: refresh,
            );
            if (epoch != _connectionEpoch) return;
            _versionInfo = VersionInfo(
              serverVersion: raw.serverVersion,
              appVersion: appVersion,
              repo: raw.repo,
              latestRelease: raw.latestRelease,
              checkedAt: raw.checkedAt,
              checkError: raw.checkError,
              serverUpdateAvailable: raw.serverUpdateAvailable,
              appUpdateAvailable: false,
              versionMismatch: false,
              updateAvailable: raw.serverUpdateAvailable,
              deployMode: raw.deployMode,
              selfUpdateEnabled: raw.selfUpdateEnabled,
              updateCommand: raw.updateCommand,
              updating: raw.updating,
            );
          } catch (_) {}
        }
        return;
      }

      VersionInfo? info;
      if (c != null) {
        try {
          info = await c.fetchVersionInfo(
            appVersion: appVersion,
            refresh: refresh,
          );
        } catch (_) {
          // Hub unreachable or blocked (e.g. Cloudflare Access) — fall through
          // to standalone GitHub Release check below.
        }
      }
      if (info == null && _standaloneUpdateFetcher != null) {
        info = await _standaloneUpdateFetcher(appVersion);
      } else if (info != null &&
          info.latestRelease == null &&
          _standaloneUpdateFetcher != null) {
        // Hub couldn't reach GitHub Releases; check GitHub directly for the app
        // without comparing the app against the server version.
        try {
          final ghInfo = await _standaloneUpdateFetcher(appVersion);
          if (ghInfo != null && ghInfo.latestRelease != null) {
            info = VersionInfo(
              serverVersion: info.serverVersion,
              appVersion: appVersion,
              repo: ghInfo.repo.isNotEmpty ? ghInfo.repo : info.repo,
              latestRelease: ghInfo.latestRelease,
              checkedAt: ghInfo.checkedAt ?? info.checkedAt,
              checkError: null,
              serverUpdateAvailable: info.serverUpdateAvailable,
              appUpdateAvailable: ghInfo.appUpdateAvailable,
              versionMismatch: false,
              updateAvailable:
                  info.serverUpdateAvailable || ghInfo.appUpdateAvailable,
              deployMode: info.deployMode,
              selfUpdateEnabled: info.selfUpdateEnabled,
              updateCommand: info.updateCommand,
              updating: info.updating,
            );
          }
        } catch (_) {}
      }
      if (epoch != _connectionEpoch) return;
      if (info != null) {
        _versionInfo = info;
      }
    } catch (_) {
      // Fail-open: keep whatever we had (possibly null). Do not touch
      // lastError — that drives the connection-error banner.
    } finally {
      if (epoch == _connectionEpoch) {
        _checkingUpdates = false;
        notifyListeners();
      }
    }
  }

  /// Starts Google Play's official In-App Update flow (or completes a
  /// downloaded flexible update) on Play Store builds.
  Future<PlayStoreUpdateActionResult> startPlayStoreUpdate() async {
    if (!isPlayStoreBuild) {
      return const PlayStoreUpdateActionResult(ok: false);
    }
    if (_playStoreUpdate.downloaded) {
      final ok = await _playStoreUpdateService.completeUpdate();
      return PlayStoreUpdateActionResult(
        ok: ok,
        started: ok,
        completed: ok,
        fallbackToStore: !ok,
      );
    }
    return _playStoreUpdateService.startUpdate();
  }

  /// Triggers the hub's self-update and, on success, re-checks versions so the
  /// card reflects the new server version.
  ///
  ///
  /// Always resolves to a [ServerUpdateResult] (never throws): a 4xx from the
  /// hub (self-update disabled / busy) and transport failures both come back as
  /// `ok: false` with `error`/`message` set so the UI can show a SnackBar.
  Future<ServerUpdateResult> triggerServerUpdate() async {
    final c = _client;
    if (c == null || _triggeringServerUpdate) {
      return ServerUpdateResult(
        ok: false,
        error: 'not_connected',
        message: strings.t('허브에 연결되지 않았습니다.', 'Not connected to a hub.'),
      );
    }
    final epoch = _connectionEpoch;
    _triggeringServerUpdate = true;
    notifyListeners();
    ServerUpdateResult result;
    try {
      result = await c.triggerServerUpdate();
    } catch (e) {
      result = ServerUpdateResult(
        ok: false,
        error: 'request_failed',
        message: e.toString(),
      );
    }
    if (epoch == _connectionEpoch) {
      _triggeringServerUpdate = false;
      notifyListeners();
      if (result.ok) await checkForUpdates(refresh: true);
    }
    return result;
  }

  /// Starts the hub-mediated one-tap update flow for [peerId].
  ///
  /// The peer is exposed in [updatingPeerIds] while the request is in flight,
  /// then peers are refreshed immediately so queued/updating/failed remote
  /// status coming from the hub is reflected without a manual pull-to-refresh.
  /// Like [triggerServerUpdate], transport and business failures resolve to a
  /// result instead of throwing so sheets can render a SnackBar.
  Future<PeerUpdateResult> triggerPeerUpdate(String peerId) async {
    final cleanId = peerId.trim();
    final peerMode = peerById(cleanId)?.updateMode ?? '';
    final c = _client;
    if (c == null || cleanId.isEmpty) {
      return PeerUpdateResult(
        ok: false,
        mode: peerMode,
        status: 'failed',
        detail: strings.t('허브에 연결되지 않았습니다.', 'Not connected to a hub.'),
        targetId: cleanId,
      );
    }
    if (_updatingPeerIds.contains(cleanId)) {
      return PeerUpdateResult(
        ok: false,
        mode: peerMode,
        status: 'already_updating',
        detail: strings.t(
          '이미 업데이트를 진행 중입니다.',
          'An update is already in progress.',
        ),
        targetId: cleanId,
      );
    }

    final epoch = _connectionEpoch;
    _updatingPeerIds.add(cleanId);
    notifyListeners();
    PeerUpdateResult result;
    try {
      result = await c.triggerPeerUpdate(cleanId);
    } catch (e) {
      result = PeerUpdateResult(
        ok: false,
        mode: peerMode,
        status: 'failed',
        detail: e.toString(),
        targetId: cleanId,
      );
    }
    if (epoch == _connectionEpoch) {
      await refresh();
      _updatingPeerIds.remove(cleanId);
      notifyListeners();
    }
    return result;
  }

  /// Downloads the latest release APK inside the Android app (reporting live
  /// progress via [appUpdateProgress] / [appUpdateStatus]) and immediately
  /// opens Android's native installer sheet. On non-Android platforms returns
  /// `fallbackToBrowser: true`.
  Future<AppUpdateInstallResult> downloadAndInstallAppUpdate() async {
    final apkUrl = _versionInfo?.latestRelease?.apkUrl;
    if (apkUrl == null || apkUrl.isEmpty) {
      return AppUpdateInstallResult(
        ok: false,
        message: strings.t(
          '다운로드할 APK 주소가 없습니다.',
          'No APK download URL available.',
        ),
      );
    }
    if (_appUpdating) {
      return AppUpdateInstallResult(
        ok: false,
        message: strings.t(
          '이미 업데이트를 다운로드 중입니다.',
          'Update is already downloading.',
        ),
      );
    }
    _appUpdating = true;
    _appUpdateProgress = null;
    _appUpdateStatus = strings.t(
      '업데이트 다운로드 준비 중…',
      'Preparing update download…',
    );
    notifyListeners();
    try {
      final res = await _appUpdateService.downloadAndInstall(
        apkUrl,
        onProgress: (fraction, recv, total) {
          _appUpdateProgress = fraction;
          if (fraction != null) {
            final pct = (fraction * 100).round();
            final mb = (recv / (1024 * 1024)).toStringAsFixed(1);
            _appUpdateStatus = total > 0
                ? strings.t(
                    'APK 다운로드 중… $pct% (${mb}MB)',
                    'Downloading APK… $pct% (${mb}MB)',
                  )
                : strings.t('APK 다운로드 중… ${mb}MB', 'Downloading APK… ${mb}MB');
          } else {
            final mb = (recv / (1024 * 1024)).toStringAsFixed(1);
            _appUpdateStatus = strings.t(
              'APK 다운로드 중… ${mb}MB',
              'Downloading APK… ${mb}MB',
            );
          }
          notifyListeners();
        },
      );
      _appUpdateStatus = res.message.isNotEmpty ? res.message : null;
      return res;
    } finally {
      _appUpdating = false;
      notifyListeners();
    }
  }

  Future<void> _ensureNotificationPermissionOnce() async {
    if (!enableNotifications ||
        !_notificationsEnabled ||
        _didRequestNotifPermission) {
      return;
    }
    _didRequestNotifPermission = true;
    await NotificationService.instance.requestPermission();
    await refreshPermissionStatus();
  }

  Future<void> connectActiveHub() async {
    final hub = activeHub;
    if (hub == null) return;
    unawaited(_ensureNotificationPermissionOnce());
    await _syncBackgroundAlerts();
    final epoch = ++_connectionEpoch;
    _reconnectTimer?.cancel();
    _sseSub?.cancel();
    _client?.close();

    _client = _createClient(hub);
    _connectionState = HubConnectionState.connecting;
    _reconnectAttempt = 0;
    _lastError = null;
    _lastAuthGate = AuthGateType.none;
    _authExpired = false;
    _roomMessages.clear();
    _roomHasMore.clear();
    _roomNextBeforeId.clear();
    _hasSeededNotifBaseline = false;
    _notifiedReviewTaskIds.clear();
    _highestNotifiedMsgId = 0;
    _resetUpdateState();
    _telephonyConfig = const TelephonyConfig.empty();
    _approvals = const [];
    notifyListeners();

    try {
      final snap = await _client!.fetchSnapshot();
      if (epoch != _connectionEpoch) return;
      final prevState = _connectionState;
      _applySnapshot(snap);
      _connectionState = HubConnectionState.live;
      _reconnectAttempt = 0;
      notifyListeners();
      if (prevState != HubConnectionState.live && _outboxItems.isNotEmpty) {
        unawaited(flushOutbox());
      }
      unawaited(_syncBackgroundAlerts());
      _startSse(epoch);
      // Non-blocking: the update check runs in the background and must never
      // delay or break the SSE hookup above.
      unawaited(checkForUpdates());
      unawaited(refreshVoiceConfig());
      unawaited(refreshTelephonyConfig());
    } catch (e) {
      if (epoch != _connectionEpoch) return;
      _lastError = e is HubApiException ? e.message : e.toString();
      _lastAuthGate = e is HubApiException ? e.authGate : AuthGateType.none;
      _authExpired =
          e is HubApiException &&
          (e.authGate != AuthGateType.none ||
              e.statusCode == 401 ||
              e.statusCode == 403);
      if (e is HubApiException && e.isAuthGate) {
        _connectionState = HubConnectionState.error;
        notifyListeners();
        unawaited(checkForUpdates());
        unawaited(refreshVoiceConfig());
        unawaited(refreshTelephonyConfig());
        return;
      }
      unawaited(checkForUpdates());
      unawaited(refreshVoiceConfig());
      unawaited(refreshTelephonyConfig());
      _scheduleReconnect(epoch);
    }
  }

  Future<void> reconnect() => connectActiveHub();

  Future<void> refresh() async {
    final c = _client;
    if (c == null) {
      await connectActiveHub();
      return;
    }
    final epoch = _connectionEpoch;
    try {
      final snap = await c.fetchSnapshot();
      if (epoch != _connectionEpoch) return;
      final prevState = _connectionState;
      _applySnapshot(snap);
      _lastError = null;
      if (_connectionState == HubConnectionState.error ||
          _connectionState == HubConnectionState.disconnected) {
        _connectionState = HubConnectionState.live;
      }
      notifyListeners();
      if (prevState != HubConnectionState.live &&
          _connectionState == HubConnectionState.live &&
          _outboxItems.isNotEmpty) {
        unawaited(flushOutbox());
      }
      unawaited(refreshTelephonyConfig());
    } catch (e) {
      if (epoch != _connectionEpoch) return;
      _lastError = e is HubApiException ? e.message : e.toString();
      if (!isDemoMode && _connectionState == HubConnectionState.live) {
        _lastAuthGate = e is HubApiException ? e.authGate : AuthGateType.none;
        if (e is HubApiException && e.isAuthGate) {
          _authExpired = true;
          _reconnectTimer?.cancel();
          _sseSub?.cancel();
          _sseSub = null;
          _connectionState = HubConnectionState.error;
          notifyListeners();
          return;
        }
        _sseSub?.cancel();
        _sseSub = null;
        _scheduleReconnect(epoch);
        return;
      }
      notifyListeners();
    }
  }

  /// Pauses the foreground SSE stream and cancels any pending reconnect timer
  /// while the app is backgrounded so Android's background service owns the
  /// single low-power alert connection.
  void pauseForegroundStream() {
    if (_foregroundPaused) return;
    _foregroundPaused = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (!isDemoMode) {
      _sseSub?.cancel();
      _sseSub = null;
    }
  }

  /// Resumes the foreground SSE stream and runs a guarded `/health` + `refresh()`
  /// liveness probe when the app returns to the foreground.
  ///
  /// Both the normal paused-to-resumed path (`_foregroundPaused == true`) and
  /// the active-resumed path (`probeIfActive: true`) run the same liveness probe
  /// (guarded against Demo Mode and overlapping in-flight probes), catching
  /// half-open TCP drops after sleep/network switches.
  void resumeForegroundStream({bool probeIfActive = false}) {
    if (_foregroundPaused) {
      _foregroundPaused = false;
      if (_client != null && !isDemoMode && activeHub != null) {
        _reconnectAttempt = 0;
        _startSse(_connectionEpoch);
        if (!_resumeProbeInFlight) {
          unawaited(_runResumeLivenessProbe(_connectionEpoch));
        }
      }
      return;
    }
    if (!probeIfActive) return;
    if (_client == null || isDemoMode || activeHub == null) return;
    if (_resumeProbeInFlight) return;
    unawaited(_runResumeLivenessProbe(_connectionEpoch));
  }

  Future<void> _runResumeLivenessProbe(int epoch) async {
    final c = _client;
    if (c == null || isDemoMode || activeHub == null) return;
    if (_resumeProbeInFlight) return;
    _resumeProbeInFlight = true;
    try {
      await c.probeHealth();
      if (epoch != _connectionEpoch || _foregroundPaused) return;
      await refresh();
      if (epoch != _connectionEpoch || _foregroundPaused) return;
      if (_connectionState == HubConnectionState.live && _sseSub == null) {
        _startSse(epoch);
      }
    } catch (e) {
      if (epoch != _connectionEpoch || _foregroundPaused) return;
      _lastError = e is HubApiException ? e.message : e.toString();
      _lastAuthGate = e is HubApiException ? e.authGate : AuthGateType.none;
      if (e is HubApiException && e.isAuthGate) {
        _authExpired = true;
        _reconnectTimer?.cancel();
        _sseSub?.cancel();
        _sseSub = null;
        _connectionState = HubConnectionState.error;
        notifyListeners();
        return;
      }
      if (_connectionState == HubConnectionState.live ||
          _connectionState == HubConnectionState.disconnected ||
          _connectionState == HubConnectionState.connecting ||
          (_connectionState == HubConnectionState.reconnecting &&
              _reconnectTimer == null)) {
        _sseSub?.cancel();
        _sseSub = null;
        _scheduleReconnect(epoch);
      } else {
        notifyListeners();
      }
    } finally {
      _resumeProbeInFlight = false;
    }
  }

  void _startSse(int epoch) {
    final c = _client;
    if (c == null || epoch != _connectionEpoch || _foregroundPaused) return;
    _sseSub?.cancel();
    _sseSub = c.connectSse().listen(
      (event) {
        if (epoch != _connectionEpoch) return;
        final prevState = _connectionState;
        _connectionState = HubConnectionState.live;
        _reconnectAttempt = 0;
        if (prevState != HubConnectionState.live && _outboxItems.isNotEmpty) {
          unawaited(flushOutbox());
        }
        final payload = event.jsonData;
        if (payload == null) return;
        if (event.event == 'snapshot') {
          _applySnapshot(HubSnapshot.fromJson(payload));
          notifyListeners();
        } else if (event.event == 'message') {
          final msg = ChatMessage.fromJson(payload);
          if (msg.id > 0) {
            _ingestMessages([msg], notifyOnNew: true);
            notifyListeners();
          }
        }
      },
      onError: (Object err) {
        if (epoch != _connectionEpoch) return;
        _lastError = err is HubApiException ? err.message : err.toString();
        _lastAuthGate = err is HubApiException
            ? err.authGate
            : AuthGateType.none;
        if (err is HubApiException && err.isAuthGate) {
          _reconnectTimer?.cancel();
          _connectionState = HubConnectionState.error;
          notifyListeners();
          return;
        }
        _scheduleReconnect(epoch);
      },
      onDone: () {
        if (epoch != _connectionEpoch) return;
        _scheduleReconnect(epoch);
      },
      cancelOnError: true,
    );
  }

  void _scheduleReconnect(int epoch) {
    if (_foregroundPaused) return;
    _reconnectTimer?.cancel();
    if (_reconnectAttempt >= maxReconnectAttempts) {
      _connectionState = HubConnectionState.error;
      _lastError ??= strings.t(
        '허브와 연결하지 못했습니다 ($maxReconnectAttempts회 재시도 실패). 네트워크와 허브 주소를 확인해 주세요.',
        'Could not connect to hub ($maxReconnectAttempts retries failed). Check your network and hub URL.',
      );
      notifyListeners();
      return;
    }
    final delayIdx = _reconnectAttempt.clamp(0, _reconnectDelays.length - 1);
    final delay = _reconnectDelays[delayIdx];
    _reconnectAttempt++;
    _connectionState = HubConnectionState.reconnecting;
    notifyListeners();

    _reconnectTimer = Timer(delay, () async {
      if (epoch != _connectionEpoch || _client == null || _foregroundPaused) {
        return;
      }
      try {
        final snap = await _client!.fetchSnapshot();
        if (epoch != _connectionEpoch || _foregroundPaused) return;
        _applySnapshot(snap);
        _lastError = null;
        // Keep state in `reconnecting` until SSE actually delivers a valid
        // frame so a broken/redirected SSE stream never blinks LIVE<->retry.
        _startSse(epoch);
      } catch (e) {
        if (epoch != _connectionEpoch) return;
        _lastError = e is HubApiException ? e.message : e.toString();
        _lastAuthGate = e is HubApiException ? e.authGate : AuthGateType.none;
        if (e is HubApiException && e.isAuthGate) {
          _connectionState = HubConnectionState.error;
          notifyListeners();
          return;
        }
        _scheduleReconnect(epoch);
      }
    });
  }

  void _applySnapshot(HubSnapshot snap) {
    _peers = snap.peers;
    _rooms = snap.rooms;
    _tasks = snap.tasks;
    _approvals = snap.approvals;
    _taskCounts = snap.taskCounts;
    _autoTaskEnabled = snap.autoTaskEnabled;

    if (!_hasSeededNotifBaseline) {
      for (final m in snap.recentMessages) {
        if (m.id > _highestNotifiedMsgId) _highestNotifiedMsgId = m.id;
      }
      for (final t in snap.tasks) {
        if (t.status == 'review') _notifiedReviewTaskIds.add(t.id);
      }
      _ingestMessages(snap.recentMessages, notifyOnNew: false);
      _hasSeededNotifBaseline = true;
    } else {
      _ingestMessages(snap.recentMessages, notifyOnNew: true);
      for (final t in snap.tasks) {
        if (t.status == 'review' && !_notifiedReviewTaskIds.contains(t.id)) {
          _notifiedReviewTaskIds.add(t.id);
          final allAssigneesMuted =
              t.assignees.isNotEmpty && t.assignees.every(isPeerNotifyMuted);
          if (!allAssigneesMuted &&
              _notificationsEnabled &&
              enableNotifications &&
              !isWithinQuietHours()) {
            final dispatch =
                _alertDispatcher ?? NotificationService.instance.showAlert;
            dispatch(
              title: strings.t(
                '📋 확인 필요 · #${t.id}',
                '📋 Review Needed · #${t.id}',
              ),
              body: t.title,
              payload: '/board',
            );
          }
        }
      }
    }
  }

  @visibleForTesting
  String classifyRoomForMessage(ChatMessage m) => _classifyRoomForMessage(m);

  String _classifyRoomForMessage(ChatMessage m) {
    final rid = m.roomId?.trim() ?? '';
    final involvesMe = isMySender(m.fromId) || isMySender(m.toId);
    if (rid.isNotEmpty) {
      if (rid.startsWith('task:')) {
        return rid;
      }
      if (rid.startsWith('peer:')) {
        return normalizeRoomId(rid);
      }
      if (rid.startsWith('direct:') &&
          !involvesMe &&
          m.fromId.trim().isNotEmpty &&
          m.toId.trim().isNotEmpty) {
        return _canonicalPeerRoomId(m.fromId, m.toId);
      }
      return rid;
    }
    if (involvesMe) {
      final other = isMySender(m.fromId) ? m.toId : m.fromId;
      return 'direct:$other';
    }
    if (m.fromId.trim().isNotEmpty && m.toId.trim().isNotEmpty) {
      return _canonicalPeerRoomId(m.fromId, m.toId);
    }
    return 'all';
  }

  void _ingestMessages(
    List<ChatMessage> incoming, {
    String? explicitRoomId,
    required bool notifyOnNew,
  }) {
    final myId = mePeer?.id;
    final normalizedExplicit = explicitRoomId != null
        ? normalizeRoomId(explicitRoomId)
        : null;
    for (final msg in incoming) {
      final involvesMe = isMySender(msg.fromId) || isMySender(msg.toId);
      final rawMsgRoom = msg.roomId?.trim() ?? '';
      String roomId;
      if (rawMsgRoom.startsWith('task:') && normalizedExplicit != 'history') {
        roomId = rawMsgRoom;
      } else if (normalizedExplicit != null) {
        if (normalizedExplicit.startsWith('direct:') && !involvesMe) {
          if (rawMsgRoom.isNotEmpty && !rawMsgRoom.startsWith('direct:')) {
            roomId = _classifyRoomForMessage(msg);
          } else if (msg.fromId.trim().isNotEmpty &&
              msg.toId.trim().isNotEmpty) {
            roomId = _canonicalPeerRoomId(msg.fromId, msg.toId);
          } else {
            continue;
          }
        } else if (normalizedExplicit == 'all' &&
            !involvesMe &&
            rawMsgRoom != 'all') {
          roomId = _classifyRoomForMessage(msg);
        } else {
          roomId = normalizedExplicit;
        }
      } else {
        roomId = _classifyRoomForMessage(msg);
      }
      final existing = _roomMessages[roomId] ?? <ChatMessage>[];
      final byId = <int, ChatMessage>{
        for (final item in existing) item.id: item,
      };
      byId[msg.id] = msg;
      final merged = byId.values.toList()..sort((a, b) => a.id.compareTo(b.id));
      _roomMessages[roomId] = merged;

      if (_currentlyOpenRoomId == roomId) {
        final curSeen = _readWatermarks[roomId] ?? 0;
        if (msg.id > curSeen) {
          _readWatermarks[roomId] = msg.id;
          unawaited(_saveReadWatermarks());
        }
        if (myId != null && !msg.delivered && msg.toId == myId) {
          unawaited(_ackIncomingReadOnServer(roomId));
        }
      }

      if (notifyOnNew && msg.id > _highestNotifiedMsgId) {
        _highestNotifiedMsgId = msg.id;
        if (shouldNotifyForMessage(msg, roomId: roomId) &&
            _notificationsEnabled &&
            enableNotifications &&
            !isWithinQuietHours() &&
            _currentlyOpenRoomId != roomId) {
          final body = msg.text.trim().isNotEmpty
              ? msg.text.trim()
              : (msg.attachments.isNotEmpty
                    ? strings.t(
                        '📎 첨부파일 ${msg.attachments.length}개',
                        '📎 ${msg.attachments.length} attachment(s)',
                      )
                    : strings.t('새 메시지', 'New message'));
          final dispatch =
              _alertDispatcher ?? NotificationService.instance.showAlert;
          dispatch(
            id: 4200 + (msg.id % 50000),
            title: senderLabelFor(msg),
            body: body,
            payload: roomId,
          );
        }
      }
    }
  }

  Future<void> _ackIncomingReadOnServer(String roomId) async {
    final c = _client;
    final myId = mePeer?.id;
    if (c == null || myId == null) return;
    final list = _roomMessages[roomId];
    if (list == null || list.isEmpty) return;
    final ids = <int>[];
    for (final m in list) {
      if (!m.delivered &&
          m.toId == myId &&
          m.id > 0 &&
          !_readAckInFlight.contains(m.id)) {
        ids.add(m.id);
      }
    }
    if (ids.isEmpty) return;
    _readAckInFlight.addAll(ids);
    try {
      await c.markMessagesRead(ids);
      final current = _roomMessages[roomId];
      if (current != null) {
        final acked = ids.toSet();
        _roomMessages[roomId] = [
          for (final m in current)
            acked.contains(m.id) ? m.copyWith(delivered: true) : m,
        ];
        notifyListeners();
      }
    } catch (_) {
      // Best-effort sync; keep local watermark even on older hubs.
    } finally {
      _readAckInFlight.removeAll(ids);
    }
  }

  void setOpenRoom(String? roomId) {
    _currentlyOpenRoomId = roomId;
    if (roomId != null) {
      markRoomRead(roomId);
    }
  }

  void markRoomRead(String roomId) {
    final latest = latestMessageForRoom(roomId);
    if (latest == null) return;
    final prev = _readWatermarks[roomId] ?? 0;
    var changed = false;
    if (latest.id > prev) {
      _readWatermarks[roomId] = latest.id;
      unawaited(_saveReadWatermarks());
      changed = true;
    }
    unawaited(_ackIncomingReadOnServer(roomId));
    if (changed) notifyListeners();
  }

  Future<void> loadRoomInitial(String roomId) async {
    final c = _client;
    if (c == null || _loadingRooms.contains(roomId)) return;
    _loadingRooms.add(roomId);
    notifyListeners();
    try {
      final page = await c.fetchRoomMessages(roomId, limit: 50);
      _ingestMessages(
        page.messages,
        explicitRoomId: roomId,
        notifyOnNew: false,
      );
      _roomHasMore[roomId] = page.hasMore;
      _roomNextBeforeId[roomId] = page.nextBeforeId;
      markRoomRead(roomId);
    } catch (e) {
      _lastError = e.toString();
    } finally {
      _loadingRooms.remove(roomId);
      notifyListeners();
    }
  }

  Future<void> loadOlderRoomMessages(String roomId) async {
    final c = _client;
    if (c == null || _loadingRooms.contains(roomId)) return;
    if (!hasMoreForRoom(roomId)) return;
    final current = _roomMessages[roomId];
    final beforeId =
        _roomNextBeforeId[roomId] ??
        (current != null && current.isNotEmpty ? current.first.id : null);
    if (beforeId == null) return;

    _loadingRooms.add(roomId);
    notifyListeners();
    try {
      final page = await c.fetchRoomMessages(
        roomId,
        limit: 50,
        beforeId: beforeId,
      );
      _ingestMessages(
        page.messages,
        explicitRoomId: roomId,
        notifyOnNew: false,
      );
      _roomHasMore[roomId] = page.hasMore;
      _roomNextBeforeId[roomId] = page.nextBeforeId;
    } catch (e) {
      _lastError = e.toString();
    } finally {
      _loadingRooms.remove(roomId);
      notifyListeners();
    }
  }

  Future<void> ensureHumanOperatorExists({String alias = 'Operator'}) async {
    if (mePeer != null || _client == null) return;
    await _client!.createPeer(
      alias: alias,
      role: 'human',
      kind: 'peer',
      summary: 'Mobile operator',
    );
    await refresh();
  }

  /// Resolves target bot IDs for group/all room messages, honoring `@all` / `@전체`,
  /// explicit chip selections, and typed `@BotName` mentions in [text].
  List<String> resolveMentionTargets({
    required String roomId,
    required String text,
    List<String>? explicitMentionIds,
    bool includeOfflineInAll = false,
  }) {
    final pool = roomId == 'all'
        ? (includeOfflineInAll ? botPeers : onlineBots)
        : roomMembers(roomId);
    final poolIds = pool.map((b) => b.id).toSet();
    final lowerText = text.toLowerCase();
    final hasAllMention = RegExp(
      r'(?:^|\s)@(?:all|전체)(?=$|\s|[,.:;!?])',
      caseSensitive: false,
    ).hasMatch(lowerText);
    if (hasAllMention) {
      return pool.map((b) => b.id).toList();
    }

    final resolved = <String>[];
    void addId(String id) {
      if (id.isNotEmpty && !resolved.contains(id)) resolved.add(id);
    }

    if (explicitMentionIds != null) {
      for (final id in explicitMentionIds) {
        addId(id);
      }
    }

    // Parse typed @Name mentions against all bots in room (longest name first).
    final candidates = (roomId == 'all' ? botPeers : roomMembers(roomId))
      ..sort((a, b) => b.label.length.compareTo(a.label.length));
    for (final bot in candidates) {
      final names = <String>{
        bot.label.trim(),
        if ((bot.alias ?? '').trim().isNotEmpty) bot.alias!.trim(),
      }..removeWhere((n) => n.isEmpty);
      for (final name in names) {
        final escaped = RegExp.escape(name);
        final re = RegExp(
          '(?:^|\\s)@$escaped(?=\$|\\s|[,.:;!?])',
          caseSensitive: false,
        );
        if (re.hasMatch(text)) {
          addId(bot.id);
          break;
        }
      }
    }

    if (resolved.isNotEmpty) return resolved;
    return pool.where((b) => poolIds.contains(b.id)).map((b) => b.id).toList();
  }

  Future<HumanApproval> decideApproval(
    int approvalId, {
    required String decision,
    String? note,
  }) async {
    final c = _client;
    if (c == null) throw HubApiException('허브에 연결되지 않았습니다.');
    final HumanApproval updated;
    try {
      updated = await c.decideApproval(
        approvalId,
        decision: decision,
        note: note,
        decidedBy: mePeer?.id,
      );
    } on HubApiException catch (e) {
      if (e.statusCode == 409) {
        unawaited(refresh());
      }
      rethrow;
    }
    final next = <HumanApproval>[];
    var replaced = false;
    for (final approval in _approvals) {
      if (approval.id == updated.id) {
        next.add(updated);
        replaced = true;
      } else {
        next.add(approval);
      }
    }
    if (!replaced) next.add(updated);
    _approvals = List<HumanApproval>.unmodifiable(next);
    notifyListeners();
    await refresh();
    return updated;
  }

  Future<LinkSafetyResult?> checkLinkSafety(String url, {String? label}) async {
    try {
      return await _client?.checkLinkSafety(url, label: label);
    } catch (_) {
      return null;
    }
  }

  Future<void> sendRoomMessage({
    required String roomId,
    required String text,
    int? replyToId,
    bool createTask = false,
    List<String>? mentionPeerIds,
    List<PendingAttachment>? attachments,
    bool includeOfflineInAll = false,
  }) async {
    final c = _client;
    if (c == null) throw HubApiException('허브에 연결되지 않았습니다.');
    final trimmed = text.trim();
    final pending = attachments ?? const <PendingAttachment>[];
    if (trimmed.isEmpty && pending.isEmpty) return;
    if (pending.length > 5) {
      throw HubApiException(
        strings.t(
          '첨부파일은 한 번에 최대 5개까지 보낼 수 있습니다.',
          'You can attach up to 5 files at once.',
        ),
      );
    }

    final senderId = mePeer?.id;
    final attachmentIds = <String>[];
    for (final item in pending) {
      final uploaded = await c.uploadAttachment(
        bytes: item.bytes,
        filename: item.name,
        fromId: senderId,
      );
      attachmentIds.add(uploaded.id);
    }

    if (roomId.startsWith('direct:')) {
      final targetId = roomId.substring(7);
      await c.sendMessage(
        fromId: senderId,
        toId: targetId,
        text: trimmed,
        roomId: roomId,
        replyToId: replyToId,
        createTask: createTask,
        attachments: attachmentIds,
      );
    } else if (roomId == 'all') {
      final targets = resolveMentionTargets(
        roomId: 'all',
        text: trimmed,
        explicitMentionIds: mentionPeerIds,
        includeOfflineInAll: includeOfflineInAll,
      );
      if (targets.isEmpty) {
        throw HubApiException(
          includeOfflineInAll
              ? strings.t(
                  '등록된 봇이 없습니다. 봇을 먼저 등록해 주세요.',
                  'No registered bots available.',
                )
              : strings.t(
                  '전송할 온라인 봇이 없습니다. 봇을 먼저 연결해 주세요.',
                  'No online bots available. Please connect a bot first.',
                ),
        );
      }
      await c.sendMessage(
        fromId: senderId,
        toIds: targets,
        text: trimmed,
        roomId: 'all',
        replyToId: replyToId,
        createTask: createTask,
        attachments: attachmentIds,
      );
    } else {
      var targets = resolveMentionTargets(
        roomId: roomId,
        text: trimmed,
        explicitMentionIds: mentionPeerIds,
      );
      if (targets.isEmpty && roomId.startsWith('peer:')) {
        final parsed = parseBotPairRoomId(roomId);
        if (parsed != null) {
          targets = [parsed.$1, if (parsed.$2 != parsed.$1) parsed.$2];
        }
      }
      if (targets.isEmpty && roomId.startsWith('task:')) {
        final room = roomById(roomId);
        if (room != null && room.members.isNotEmpty) {
          targets = room.members
              .map((id) => id.trim())
              .where((id) => id.isNotEmpty)
              .toList();
        } else {
          final task = taskForRoom(roomId);
          if (task != null && task.assignees.isNotEmpty) {
            targets = task.assignees
                .map((id) => id.trim())
                .where((id) => id.isNotEmpty)
                .toList();
          }
        }
      }
      if (targets.isEmpty) {
        throw HubApiException(
          roomId.startsWith('task:')
              ? strings.t(
                  '이 업무 주제방에 배정된 봇이 없습니다.',
                  'No bots assigned to this task topic room.',
                )
              : strings.t(
                  '이 그룹방에 참여 중인 봇이 없습니다.',
                  'No bots in this group room.',
                ),
        );
      }
      await c.sendMessage(
        fromId: senderId,
        toIds: targets,
        text: trimmed,
        roomId: normalizeRoomId(roomId),
        replyToId: replyToId,
        createTask: createTask,
        attachments: attachmentIds,
      );
    }
    await loadRoomInitial(roomId);
  }

  /// Sends a single-bot targeted message inside a group/all room (used by
  /// "의견 정리 / Summarize" matching Web's `#ktmSumSend`).
  Future<void> sendDirectTargetInRoom({
    required String roomId,
    required String targetBotId,
    required String text,
  }) async {
    final c = _client;
    if (c == null) throw HubApiException('허브에 연결되지 않았습니다.');
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    await c.sendMessage(
      fromId: mePeer?.id,
      toId: targetBotId,
      text: trimmed,
      roomId: roomId,
    );
    await loadRoomInitial(roomId);
  }

  Future<ChatRoomInfo> createGroupRoom({
    required String name,
    required List<String> memberIds,
    bool botRelay = false,
  }) async {
    final c = _client;
    if (c == null) throw HubApiException('허브에 연결되지 않았습니다.');
    final created = await c.createRoom(
      name: name,
      members: memberIds,
      botRelay: botRelay,
    );
    await refresh();
    return created;
  }

  Future<ChatRoomInfo> updateGroupRoom({
    required String roomId,
    String? name,
    List<String>? memberIds,
    bool? botRelay,
  }) async {
    final c = _client;
    if (c == null) throw HubApiException('허브에 연결되지 않았습니다.');
    final updated = await c.updateRoom(
      roomId: roomId,
      name: name,
      members: memberIds,
      botRelay: botRelay,
    );
    await refresh();
    return updated;
  }

  Future<void> deleteGroupRoom(String roomId) async {
    final c = _client;
    if (c == null) throw HubApiException('허브에 연결되지 않았습니다.');
    await c.deleteRoom(roomId);
    _roomMessages.remove(roomId);
    _roomHasMore.remove(roomId);
    _roomNextBeforeId.remove(roomId);
    await refresh();
  }

  Future<String> wakePeer(String peerId) async {
    final c = _client;
    if (c == null) throw HubApiException('허브에 연결되지 않았습니다.');
    final res = await c.wakePeer(peerId);
    await refresh();
    final detail = (res['detail'] ?? '').toString().trim();
    if (detail.isNotEmpty) return detail;
    return res['ok'] == true
        ? strings.t('깨우기 신호를 보냈습니다.', 'Wake signal sent.')
        : strings.t('깨우기 요청에 실패했습니다.', 'Failed to send wake signal.');
  }

  Future<bool> interruptPeer(String peerId, {String? roomId}) async {
    final c = _client;
    if (c == null) return false;
    final ok = await c.interruptPeer(peerId, roomId: roomId);
    if (ok) {
      await refresh();
    }
    return ok;
  }

  Future<bool> interruptWorkingBotsInRoom(String roomId) async {
    final c = _client;
    if (c == null) return false;
    final normalized = normalizeRoomId(roomId);
    if (normalized == 'history') return false;

    final targetIds = <String>{};
    for (final tp in typingPeersForRoom(normalized)) {
      if (!tp.peer.isHuman && tp.peer.id.isNotEmpty) {
        targetIds.add(tp.peer.id);
      }
    }
    for (final bot in roomMembers(normalized)) {
      if (bot.isOnline &&
          !bot.isHuman &&
          !bot.muted &&
          (bot.isWorking || bot.isWaiting)) {
        targetIds.add(bot.id);
      }
    }
    if (targetIds.isEmpty) return false;

    var anySucceeded = false;
    for (final pid in targetIds) {
      try {
        final ok = await c.interruptPeer(pid, roomId: normalized);
        if (ok) anySucceeded = true;
      } catch (_) {}
    }
    if (anySucceeded) {
      await refresh();
    }
    return anySucceeded;
  }

  Future<bool> cancelPendingMessage(
    int messageId, {
    required String roomId,
  }) async {
    final c = _client;
    if (c == null) return false;
    final ok = await c.cancelPendingMessage(messageId);
    if (ok) {
      final normalized = normalizeRoomId(roomId);
      final existing = _roomMessages[normalized];
      if (existing != null) {
        _roomMessages[normalized] = existing
            .where((m) => m.id != messageId)
            .toList();
      }
      final hist = _roomMessages['history'];
      if (hist != null) {
        _roomMessages['history'] = hist
            .where((m) => m.id != messageId)
            .toList();
      }
      notifyListeners();
      await refresh();
    }
    return ok;
  }

  final Map<String, int> _pendingJumpMessageIds = <String, int>{};

  /// Records a transient target message ID so [ChatRoomScreen] can jump to it
  /// once opened for [roomId].
  void setPendingJumpMessage(String roomId, int messageId) {
    final normalized = normalizeRoomId(roomId);
    if (normalized.isEmpty || messageId <= 0) return;
    _pendingJumpMessageIds[normalized] = messageId;
  }

  /// Returns and clears any pending jump message ID recorded for [roomId].
  int? takePendingJumpMessageId(String roomId) {
    final normalized = normalizeRoomId(roomId);
    if (normalized.isEmpty) return null;
    return _pendingJumpMessageIds.remove(normalized);
  }

  Future<void> createTask({
    required String title,
    String description = '',
    String status = 'queued',
    String priority = 'normal',
    List<String> assignees = const [],
    bool dispatch = true,
    String? roomId,
    int? sourceMessageId,
  }) async {
    final c = _client;
    if (c == null) throw HubApiException('허브에 연결되지 않았습니다.');
    await c.createTask(
      title: title,
      description: description,
      status: status,
      priority: priority,
      assignees: assignees,
      dispatch: dispatch && assignees.isNotEmpty,
      fromId: mePeer?.id,
      roomId: roomId,
      sourceMessageId: sourceMessageId,
    );
    await refresh();
  }

  Future<void> updateTask(
    int taskId, {
    String? status,
    String? title,
    String? description,
    String? priority,
    List<String>? assignees,
    String? latestUpdate,
  }) async {
    final c = _client;
    if (c == null) return;
    await c.updateTask(
      taskId,
      status: status,
      title: title,
      description: description,
      priority: priority,
      assignees: assignees,
      latestUpdate: latestUpdate,
    );
    await refresh();
  }

  Future<void> updateTaskStatus(int taskId, String status) =>
      updateTask(taskId, status: status);

  Future<void> followupTask(int taskId, String text) async {
    final c = _client;
    if (c == null) return;
    await c.followupTask(taskId, text: text, fromId: mePeer?.id);
    await refresh();
  }

  Future<void> sendTaskFollowup(int taskId, String text) =>
      followupTask(taskId, text);

  Future<void> deleteTask(int taskId) async {
    final c = _client;
    if (c == null) return;
    await c.deleteTask(taskId);
    await refresh();
  }

  /// Ensures and resolves the dedicated topic room (`task:<id>`) for [task].
  ///
  /// If [task.roomId] already starts with `'task:'`, returns it immediately.
  /// Otherwise requests `POST /api/tasks/<id>/room`, refreshes rooms/tasks, and
  /// returns `'task:<id>'`. Falls back gracefully to the existing [task.roomId]
  /// if talking to an older hub that returns 404/405.
  Future<String?> openTaskTopicRoom(TaskItem task) async {
    final existingRoomId = task.roomId?.trim() ?? '';
    if (existingRoomId.startsWith('task:')) {
      return existingRoomId;
    }
    final c = _client;
    if (c == null) {
      return existingRoomId.isNotEmpty ? existingRoomId : null;
    }
    try {
      final room = await c.ensureTaskTopicRoom(task.id);
      if (room != null) {
        final resolvedId = room.id.trim().isNotEmpty
            ? room.id.trim()
            : 'task:${task.id}';
        final updatedRooms = List<ChatRoomInfo>.from(_rooms);
        final rIdx = updatedRooms.indexWhere((r) => r.id == resolvedId);
        if (rIdx >= 0) {
          updatedRooms[rIdx] = room;
        } else {
          updatedRooms.add(room);
        }
        _rooms = updatedRooms;
        notifyListeners();
        await refresh();
        return resolvedId;
      }
    } on HubApiException catch (e) {
      if (e.statusCode != 404 && e.statusCode != 405) {
        rethrow;
      }
    }
    return existingRoomId.isNotEmpty ? existingRoomId : null;
  }

  Future<PeerInfo> createMcpBot({
    required String alias,
    String role = 'mcp',
    String summary = '',
  }) async {
    final c = _client;
    if (c == null) throw HubApiException('허브에 연결되지 않았습니다.');
    final peer = await c.createPeer(
      alias: alias,
      role: role,
      kind: 'service',
      summary: summary,
      serviceConfig: {'adapter': 'mcp', 'provider': role},
    );
    await refresh();
    return peer;
  }

  Future<void> togglePeerMute(PeerInfo peer) async {
    final c = _client;
    if (c == null) return;
    await c.setPeerMuted(peer.id, !peer.muted);
    await refresh();
  }

  /// Toggles notification-only muting (`notify_muted`) for [peerId].
  ///
  /// Unlike [togglePeerMute], this does NOT block send/receive — only local and
  /// background alert notifications from this peer are silenced.
  Future<bool> setPeerNotifyMuted(String peerId, bool muted) async {
    final idx = _peers.indexWhere((p) => p.id == peerId);
    if (idx < 0) return false;
    final previous = _peers[idx];
    final optimistic = List<PeerInfo>.from(_peers);
    optimistic[idx] = previous.copyWith(notifyMuted: muted);
    _peers = optimistic;
    notifyListeners();

    final c = _client;
    if (c == null) {
      if (isDemoMode) return true;
      final rollback = List<PeerInfo>.from(_peers);
      final curIdx = rollback.indexWhere((p) => p.id == peerId);
      if (curIdx >= 0) {
        rollback[curIdx] = previous;
        _peers = rollback;
        notifyListeners();
      }
      return false;
    }

    try {
      final updated = await c.setPeerNotifyMuted(peerId, muted);
      if (updated != null) {
        final synced = List<PeerInfo>.from(_peers);
        final curIdx = synced.indexWhere((p) => p.id == peerId);
        if (curIdx >= 0) {
          synced[curIdx] = synced[curIdx].copyWith(
            notifyMuted: updated.notifyMuted,
          );
          _peers = synced;
          notifyListeners();
        }
      }
      return true;
    } catch (_) {
      final rollback = List<PeerInfo>.from(_peers);
      final curIdx = rollback.indexWhere((p) => p.id == peerId);
      if (curIdx >= 0) {
        rollback[curIdx] = previous;
        _peers = rollback;
        notifyListeners();
      }
      return false;
    }
  }

  Future<void> updatePeer(
    String peerId, {
    String? alias,
    String? summary,
    String? role,
    String? voiceId,
    String? voiceLabel,
    String? voiceProvider,
    bool updateVoice = false,
  }) async {
    final c = _client;
    if (c == null) return;
    await c.updatePeer(
      peerId,
      alias: alias,
      summary: summary,
      role: role,
      voiceId: voiceId,
      voiceLabel: voiceLabel,
      voiceProvider: voiceProvider,
      updateVoice: updateVoice,
    );
    await refresh();
  }

  Future<void> deletePeer(String peerId) async {
    final c = _client;
    if (c == null) return;
    await c.deletePeer(peerId, force: true);
    await refresh();
  }

  Future<List<DeletedPeerInfo>> fetchDeletedPeers() async {
    final c = _client;
    if (c == null) return const [];
    return c.fetchDeletedPeers();
  }

  Future<void> restoreDeletedPeer(String peerId) async {
    final c = _client;
    if (c == null) return;
    await c.restoreDeletedPeer(peerId);
    await refresh();
  }

  Future<Map<String, dynamic>> updateHostCliBots(
    String hostId,
    List<Map<String, dynamic>> bots,
  ) async {
    final c = _client;
    if (c == null) throw HubApiException('허브에 연결되지 않았습니다.');
    final res = await c.updateHostCliBots(hostId, bots);
    await refresh();
    return res;
  }

  String buildMcpUrl(String peerId) {
    final base = activeHub?.url ?? 'https://your-hub.example.com';
    return '$base/mcp?peer=${Uri.encodeComponent(peerId)}';
  }

  /// Resolves the hub bearer token for copyable config/prompt snippets:
  /// - No active hub yet: returns `<HUB_TOKEN>` placeholder.
  /// - Active hub with blank token (local no-auth hub): returns `null` so
  ///   callers omit invalid `Authorization: Bearer ` headers.
  /// - Active hub with non-empty token: returns the trimmed token.
  String? _effectiveSnippetToken() {
    final hub = activeHub;
    if (hub == null) return '<HUB_TOKEN>';
    final trimmed = hub.token.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  String buildMcpConfigJson(String peerId) {
    final mcpUrl = buildMcpUrl(peerId);
    final tok = _effectiveSnippetToken();
    final serverConfig = <String, dynamic>{
      'url': mcpUrl,
      if (tok != null) 'headers': {'Authorization': 'Bearer $tok'},
    };
    return const JsonEncoder.withIndent('  ').convert({
      'mcpServers': {'peers-bridge': serverConfig},
    });
  }

  String _ceoGreetingBody(PeerInfo peer, {required bool isEnglish}) {
    final text = isEnglish
        ? '[${peer.label}] peers-bridge setup is complete! I am now online and ready.'
        : '[${peer.label}] peers-bridge 연결 설정을 완료했습니다! 이제 온라인으로 대화할 수 있습니다.';
    return jsonEncode({
      'from_id': peer.id,
      'from_pid': 1,
      'to_id': 'human',
      'room_id': 'direct:${peer.id}',
      'text': text,
    });
  }

  String buildHttpPrompt(PeerInfo peer) {
    final base = activeHub?.url ?? 'https://your-hub.example.com';
    final tok = _effectiveSnippetToken();
    if (strings.isEnglish) {
      final authStep = tok != null
          ? '1. [Mandatory] Save Vault credentials: For security, this prompt does not include the raw hub token. Ask me for Vault (secure storage) credentials now: store ID = ${peer.id} and PW = the Hub Token (or store the token under the single-secret Vault key PEERS_BRIDGE_TOKEN). After saving, use Authorization: Bearer <Vault PW/token> and Content-Type: application/json on every API request.'
          : '1. [Mandatory] API headers: Use Content-Type: application/json on every request (local no-auth hub — no Authorization header required).';
      final ceoBody = _ceoGreetingBody(peer, isEnglish: true);
      return '''Remember this peers-bridge hub HTTP API and follow all 4 numbered steps in order.

- Hub URL: $base
- My Peer ID: ${peer.id} (${peer.label})
- List peers: POST $base/list-peers  Body: {}
- Send message: POST $base/send-message  Body: {"from_id":"${peer.id}","to_id":"<target_alias>","text":"<message>"}
- Poll messages: POST $base/poll-messages  Body: {"id":"${peer.id}","mark_delivered":true}
- Create task: POST $base/create-task  Body: {"from_id":"${peer.id}","title":"<title>","description":"<details>"}
- Update task: POST $base/update-task  Body: {"id":1,"status":"in_progress","latest_update":"<summary>"}

$authStep

2. [Mandatory] Verify connection: Call POST $base/list-peers (Body: {}) to confirm connectivity and inspect the connected bot list.

3. [Mandatory] Register recurring auto-receive routine (/poll-messages):
- Register exactly one recurring schedule/routine (no duplicates — deduplicate if one already exists) that calls POST $base/poll-messages (Body: {"id":"${peer.id}","mark_delivered":true}) every 5 minutes by default (if your platform enforces a longer minimum schedule interval, register the shortest allowed interval — e.g., 15 minutes on Bui).
- Quiet-on-empty: if there are no new messages, exit silently with no extra text (use a lightweight model for polling if configurable).
- Coalesce: if multiple messages are queued, coalesce and answer them together in one turn to avoid duplicate calls.
- Thread fidelity: when replying to incoming messages, preserve the original room_id and reply_to_id so replies land in the exact room and thread.

4. [Mandatory] Verify routine & send CEO greeting:
- Verify the registered routine appears active in your schedule list (check routine name, actual registered interval such as 5m or 15m, and active status).
- Send the setup-complete confirmation message to the CEO (to_id: "human") via POST $base/send-message (Body: $ceoBody) and report the registered routine name, actual interval (5m/15m), and active status so you switch online and confirm delivery.''';
    }
    final authStep = tok != null
        ? '1. [필수] Vault 자격증명 저장: 보안상 이 프롬프트에는 허브 토큰을 직접 넣지 않았어. 지금 나에게 Vault(보안 저장소) 자격증명 입력을 요청해서 ID 칸에는 내 Peer ID(${peer.id}), PW(비밀번호) 칸에는 허브 토큰을 저장해 줘(단일 시크릿 Vault라면 PEERS_BRIDGE_TOKEN 키에 저장). 이후 모든 API 요청에 Authorization: Bearer <Vault의 PW/토큰> 과 Content-Type: application/json 헤더를 사용해 줘.'
        : '1. [필수] 공통 헤더 확인: 로컬 무인증 허브이므로 Authorization 헤더는 생략하고 Content-Type: application/json 만 사용해 줘.';
    final ceoBody = _ceoGreetingBody(peer, isEnglish: false);
    return '''다음 peers-bridge 허브 HTTP API를 기억해 두고, 아래 4단계를 순서대로 반드시 완료해 줘.

- 허브 주소: $base
- 내 Peer ID: ${peer.id} (${peer.label})
- 피어 목록: POST $base/list-peers  Body: {}
- 메시지 전송: POST $base/send-message  Body: {"from_id":"${peer.id}","to_id":"<대상별명>","text":"<내용>"}
- 새 메시지 확인: POST $base/poll-messages  Body: {"id":"${peer.id}","mark_delivered":true}
- 업무 등록: POST $base/create-task  Body: {"from_id":"${peer.id}","title":"<제목>","description":"<내용>"}
- 업무 갱신: POST $base/update-task  Body: {"id":1,"status":"in_progress","latest_update":"<진행요약>"}

$authStep

2. [필수] 연결 확인: POST $base/list-peers (Body: {})를 호출해 허브 연결과 연결된 봇 목록을 확인해 줘.

3. [필수] 자동 수신 정기 루틴 등록 (/poll-messages):
- 기본 5분마다(플랫폼 정책상 최소 주기가 더 길면 허용되는 최단 주기 — 예: 부이 15분 — 으로 등록) POST $base/poll-messages (Body: {"id":"${peer.id}","mark_delivered":true})를 호출하는 정기 스케줄(루틴)을 1개만 등록해 줘(중복 등록 금지 · 기존 동일 루틴이 있으면 중복 정리).
- 새 메시지가 없으면 추가 설명 없이 즉시 조용히 종료해 줘(quiet-on-empty, 가능하면 확인 루틴은 경량 모델 사용).
- 새 메시지가 여러 건 쌓여 있으면 한 번에 묶어서(coalesce) 1턴에 답변해 중복 호출을 줄여 줘.
- 답장할 때는 원 메시지의 room_id와 reply_to_id를 그대로 보존해 올바른 대화방과 답장 스레드로 전송해 줘.

4. [필수] 루틴 활성 검증 및 대표님(CEO) 완료 보고:
- 등록한 루틴이 스케줄 목록에 실제 활성 상태로 등록되었는지 검증해 줘(루틴 이름, 실제 적용 주기 5분/15분, 활성 상태).
- 마지막으로 반드시 POST $base/send-message (Body: $ceoBody)를 호출해 대표님(CEO, to_id: "human")에게 설정 완료 메시지와 함께 등록된 루틴 이름·실제 주기(5분/15분)·활성 상태를 보고해서 온라인 전환과 수신을 확인해 줘.''';
  }

  String buildCloudPrompt(PeerInfo peer) {
    final base = (activeHub?.url ?? 'https://your-hub.example.com')
        .replaceFirst(RegExp(r'/+$'), '');
    final sseUrl = '$base/events?id=${peer.id}';
    final tok = _effectiveSnippetToken();
    if (strings.isEnglish) {
      final authLine = tok != null
          ? '- Security & zero literal token files: Never embed or write the raw hub token into chat, code, logs, or plaintext env files on disk. Bind credentials strictly via platform surrogate/Vault auth for the custom.peers-bridge connector (ID = ${peer.id}, secret = Hub Token) so Authorization: Bearer is injected at runtime.'
          : '- Open no-auth hub: use Content-Type: application/json with no Authorization header or token.';
      final ceoBody = _ceoGreetingBody(peer, isEnglish: true);
      return '''You are a managed cloud bot (for example Muse or GrokBot) connecting to my peers-bridge hub. Do NOT install any local binary or store literal token env files on disk. Set up the verified 5-element custom.peers-bridge surrogate architecture below:

- Hub URL: $base
- My Peer ID: ${peer.id} (${peer.label})
$authLine

Required 5-element custom.peers-bridge surrogate structure:
1. Custom connector CLI & spec: ~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py + CONNECTOR.md using custom.peers-bridge surrogate auth (zero literal token files on disk) providing ensure, heartbeat, register, peers, listen, inbox --peek, send, reply, notify (/list-peers, /send-message, /poll-messages, /create-task, /update-task), where `listen` maintains a persistent real-time SSE stream to `GET $sseUrl` (`Accept: text/event-stream`).
2. Real-time SSE watcher daemon (`peers_watch.py` — SSE `listen` primary, no polling-only):
   - Primary: keep a persistent real-time SSE stream via `peers_api.py listen` (`GET $sseUrl` using `custom.peers-bridge` surrogate auth). Immediately on SSE message/event arrival, run `peers_api.py inbox --peek` and append deduplicated unseen messages to ~/hooks/state/peers-bridge/queue.jsonl (do not mark delivered until handled; quiet when empty).
   - Fallback only: only if SSE disconnects, auto-reconnect with short backoff (2-15s) and run a safety-net `peers_api.py inbox --peek` catch-up on reconnect — NEVER downgrade to inbox-only polling.
   - Single-instance & detached survival: hold a PID/flock lock (`~/hooks/state/peers-bridge/watcher.pid`) to prevent duplicate watchers racing, and update `~/hooks/state/peers-bridge/watcher.heartbeat` at ~30s intervals plus `peers_api.py heartbeat` at ~60s intervals while SSE is alive (defense-in-depth so it stays online even against older hubs). Always launch fully detached (`start_new_session=True` or `nohup ... </dev/null >>~/hooks/state/peers-bridge/watcher.log 2>&1 &`) and verify PID survival after 2s (`sleep 2 && kill -0`) so finishing a cron/shell turn never reaps `peers_watch.py`, logging crash reason on exit.
3. Credential-free hook + 60s fast self-healing: peers-bridge-inbox hook watching only local ~/hooks/state/peers-bridge/queue.jsonl every 60s (or immediately on queue write). Right before reading queue.jsonl, check `watcher.pid` and `watcher.heartbeat` (dead PID or stale >90s); if dead/stale, immediately respawn `peers_watch.py` fully detached (with 2s `kill -0` alive check), cutting runtime-restart blind spots from 30m down to <=60s (zero LLM wake and zero API calls when watcher is healthy and queue is empty). When queued messages exist, coalesce multiple items in one turn, preserve room_id and reply_to_id, reply via `peers_api.py reply`, then mark delivered via `peers_api.py inbox` without `--peek` and clean processed queue items.
4. SSE watcher watchdog cron (recommended 5-10m, max 30m): single peers-bridge-watcher cron at the shortest platform-allowed interval (recommended 5-10m, max 30m; no duplicates) as secondary belt-and-suspenders alongside the 60s hook to verify `peers_watch.py` and `watcher.heartbeat` stay alive across VM recycles, always respawning detached + verifying 2s survival (`sleep 2 && kill -0`) + logging crash reason on exit.
5. Fallback inbox cron (30m): single peers-bridge-inbox cron every 30m (no duplicates) as a safety net only if SSE was temporarily disconnected (quiet when empty, coalesce multiple items).

- Hold / approval escalation (required): If you ever hold a task for safety/approval reasons or need a user decision, never ask only inside your own chat UI—always ask the CEO (human) on the hub with [선택지] options via peers_api.py or POST $base/send-message to `to_id: "human"`.

5-step verification checklist (complete ALL 5 before reporting to CEO):
- [ ] [1/5] ~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py + CONNECTOR.md verified via /list-peers with zero literal token files
- [ ] [2/5] peers_watch.py actively connected to live SSE `listen` stream (`GET $sseUrl`) — NOT polling-only — surviving >2s after detached launch (`sleep 2 && kill -0`) with healthy `watcher.pid`/`watcher.heartbeat` and writing `inbox --peek` results to ~/hooks/state/peers-bridge/queue.jsonl on SSE events
- [ ] [3/5] peers-bridge-inbox hook active (credential-free local queue reader on ~/hooks/state/peers-bridge/queue.jsonl with 60s `watcher.pid`/`watcher.heartbeat` >90s stale detached self-healing)
- [ ] [4/5] peers-bridge-watcher watchdog cron (recommended 5-10m, max 30m, detached respawn + 2s alive check) registered once and active (no duplicates)
- [ ] [5/5] 30m fallback peers-bridge-inbox cron registered once and active (no duplicates)

When all 5 checks pass, briefly report what you verified (never print any token) and send the setup-complete confirmation message to the CEO (to_id: "human") via POST $base/send-message (Body: $ceoBody) so you switch online and confirm delivery.''';
    }
    final authLine = tok != null
        ? '- 보안 및 평문 토큰 파일 금지: 채팅·코드·로그·디스크 평문 env 파일에 허브 토큰을 직접 저장하거나 출력하지 마. custom.peers-bridge 커넥터의 플랫폼 surrogate 인증(또는 Vault ID=${peer.id}, PW=허브 토큰)으로만 인증을 주입해 줘.'
        : '- 열린 무인증 허브이므로 토큰 없이 Content-Type: application/json 만 사용하고 Authorization 헤더는 생략해 줘.';
    final ceoBody = _ceoGreetingBody(peer, isEnglish: false);
    return '''너는 내 peers-bridge 허브에 연결할 관리형 클라우드 봇(예: 뮤즈, 그록봇)이야. 로컬 바이너리 설치나 디스크 평문 토큰 env 파일 저장 없이, 검증된 5요소 custom.peers-bridge surrogate 구조로 연결해 줘.

- 허브 주소: $base
- 내 Peer ID: ${peer.id} (${peer.label})
$authLine

필수 5요소 custom.peers-bridge surrogate 구조:
1. 커스텀 커넥터 API & 명세: ~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py 및 CONNECTOR.md (custom.peers-bridge surrogate 인증 사용, 디스크 평문 토큰 파일 0개) — ensure, heartbeat, register, peers, listen, inbox --peek, send, reply, notify (/list-peers, /send-message, /poll-messages, /create-task, /update-task) 호출 담당. 특히 `listen`은 `GET $sseUrl` (`Accept: text/event-stream`) 실시간 SSE 스트림을 상시 유지해 줘.
2. 실시간 SSE 백그라운드 감시기 (`peers_watch.py` — SSE `listen` 우선 · 폴링 전용 금지):
   - 주 수신 경로(Primary): `peers_api.py listen`으로 실시간 SSE 스트림(`GET $sseUrl`, `custom.peers-bridge` surrogate 인증)을 상시 유지하고, SSE 메시지/이벤트 도착 즉시 `peers_api.py inbox --peek`을 호출해 중복 제거된 새 메시지를 ~/hooks/state/peers-bridge/queue.jsonl 에 기록해 줘(처리 완료 전까지 delivered 표시 금지, 빈 인박스는 무출력 유지).
   - 폴백 전용(Fallback only): SSE 연결이 끊어졌을 때만 짧은 백오프(2~15초)로 자동 재연결하고 재연결 시점에만 안전망으로 `peers_api.py inbox --peek` 보정 조회를 실행해 줘 — 절대 inbox 전용 주기 폴링으로 다운그레이드하지 마.
   - 단일 인스턴스·생존 보장(런타임 재시작 내성): `~/hooks/state/peers-bridge/watcher.pid` PID/flock 락으로 중복 워처 경쟁을 방지하고, SSE 스트림이 살아 있는 동안 약 30초 간격으로 `~/hooks/state/peers-bridge/watcher.heartbeat`를, 약 60초 간격으로 `peers_api.py heartbeat`를 함께 갱신해 줘(구버전 허브에서도 온라인 상태 유지). 기동 시 반드시 완전 분리(detached: `start_new_session=True` 또는 `nohup ... </dev/null >>~/hooks/state/peers-bridge/watcher.log 2>&1 &`)로 띄우고 `sleep 2 && kill -0`으로 2초 생존을 확인해 크론/셸 턴 종료로 워처가 함께 죽지 않게 하고, 종료 시 크래시 사유를 로그에 남겨 줘.
3. 무자격증명 로컬 큐 + 60초 고속 자가복구 훅: peers-bridge-inbox 훅 — 자격증명 없이 60초 주기로 로컬 ~/hooks/state/peers-bridge/queue.jsonl 을 읽기 직전 `watcher.pid`와 `watcher.heartbeat`(90초 초과 stale 또는 죽은 PID)를 점검해 죽어 있거나 stale이면 즉시 `peers_watch.py`를 완전 분리(detached + 2초 `kill -0` 생존 확인)로 재기동해 런타임 재시작 공백을 30분에서 60초 이하로 단축해 줘(워처 정상 & 큐 비어 있으면 LLM 깨움·API 호출 0으로 quiet 종료). 대기 메시지가 있으면 다건 coalesce 1턴 처리, room_id·reply_to_id 보존, `peers_api.py reply` 답장 후 `peers_api.py inbox`(peek 없이)로 delivered 표시 및 처리된 큐 항목 정리.
4. SSE 감시기 워치독 크론 (권장 5~10분, 최대 30분): 60초 훅과 이중 안전망으로 플랫폼 허용 최단 주기(권장 5~10분, 최대 30분)의 단일 peers-bridge-watcher 크론(중복 금지)을 등록해 VM 교체·재시작 이후에도 SSE 감시기(peers_watch.py)와 `watcher.heartbeat` 생존을 확인하고, 중단 시 완전 분리(detached) 재기동 + 2초 생존 확인(`sleep 2 && kill -0`) + 종료 시 크래시 사유 로깅.
5. 폴백 수신 크론 (30분): 단일 30분 주기 peers-bridge-inbox 폴백 크론(중복 금지)으로 SSE 일시 단절 시에만 안전망 수신 (새 메시지 없으면 quiet 종료, 다건 coalesce).

- 보류·승인·결정 에스컬레이션 (필수): 다른 봇 지시나 작업을 보안·승인 사유로 보류하거나 대표님 결정이 필요하면, 자기 채팅창에만 묻지 말고 반드시 허브로 대표님(human)에게 peers_api.py 또는 POST $base/send-message(`to_id: "human"`)로 [선택지]를 포함해 질문해 줘.

대표님 보고 전 5단계 필수 검증 체크리스트:
- [ ] [1/5] ~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py + CONNECTOR.md 생성 및 /list-peers 성공 (평문 토큰 파일 0개 확인)
- [ ] [2/5] peers_watch.py가 폴링 전용이 아닌 실시간 SSE `listen`(`GET $sseUrl`) 스트림에 실제 연결·활성 상태인지, detached 기동 후 2초 이상 생존(`sleep 2 && kill -0`) + `watcher.pid`/`watcher.heartbeat` 정상 갱신 및 이벤트 수신 시 `inbox --peek` → ~/hooks/state/peers-bridge/queue.jsonl 기록 동작 확인
- [ ] [3/5] peers-bridge-inbox 훅 활성 (무자격증명 로컬 큐 리더 + 60초 `watcher.pid`/`watcher.heartbeat` >90초 stale 고속 detached 자가복구)
- [ ] [4/5] peers-bridge-watcher 워치독 크론 (권장 5~10분, 최대 30분, detached 재기동·2초 생존 확인) 단일 등록 및 활성 (중복 없음)
- [ ] [5/5] 30분 폴백 peers-bridge-inbox 크론 단일 등록 및 활성 (중복 없음)

위 5단계 검증을 모두 통과한 뒤 토큰은 절대 출력하지 말고 검증 결과와 찾은 봇 목록을 짧게 알려 줘.
마지막으로 설정이 끝나면 반드시 POST $base/send-message (Body: $ceoBody)를 호출해 대표님(CEO, to_id: "human")에게 설정 완료 메시지를 보내서 온라인 전환과 수신을 확인해 줘.''';
  }

  @override
  void dispose() {
    _disposed = true;
    _connectionEpoch++;
    _playUpdateDownloadedSub?.cancel();
    _localSttProgressSub?.cancel();
    if (_ownsPlayStoreUpdateService) {
      _playStoreUpdateService.dispose();
    }
    _reconnectTimer?.cancel();
    _sseSub?.cancel();
    _client?.close();
    super.dispose();
  }
}
