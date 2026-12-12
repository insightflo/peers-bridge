import 'dart:convert';

/// Single source of truth for the mobile app version.
///
/// Can be overridden at build time via `--dart-define=APP_VERSION=x.y.z`;
/// keep [defaultValue] in sync with `version:` in `pubspec.yaml` (the `+N`
/// build number is intentionally omitted here). This is what `GET /api/version`
/// compares against the hub's expected `app_version` to decide
/// `app_update_available`.
const String kAppVersion = String.fromEnvironment(
  'APP_VERSION',
  defaultValue: '0.8.22',
);

/// Distribution channel injected at build time via `--dart-define=DISTRIBUTION=play`.
/// Defaults to `'direct'` (GitHub Release APK).
const String kDistributionChannel = String.fromEnvironment(
  'DISTRIBUTION',
  defaultValue: 'direct',
);

/// True when built for Google Play Store (`--dart-define=DISTRIBUTION=play`).
/// Play Store builds never prompt for or launch external APK downloads.
const bool kIsPlayStoreBuild = kDistributionChannel == 'play';

/// Official Google Play Store listing URL for Play Store app updates.
const String kPlayStoreUrl =
    'https://play.google.com/store/apps/details?id=si.insightflo.peers_bridge_mobile';

/// Public privacy policy URL linked from app settings and Play Console.
const String kPrivacyPolicyUrl =
    'https://github.com/insightflo/peers-bridge/blob/main/docs/PRIVACY_POLICY.md';

enum AuthGateType { none, cloudflareAccess, basicAuth, customProxy }

class HubProfile {
  const HubProfile({
    required this.id,
    required this.name,
    required this.url,
    required this.token,
    this.addedAt,
    this.cfAccessClientId = '',
    this.cfAccessClientSecret = '',
    this.extraHeaders = const {},
  });

  final String id;
  final String name;
  final String url;
  final String token;
  final String? addedAt;
  final String cfAccessClientId;
  final String cfAccessClientSecret;
  final Map<String, String> extraHeaders;

  Map<String, String> get serviceAuthHeaders {
    final map = <String, String>{};
    if (cfAccessClientId.trim().isNotEmpty) {
      map['CF-Access-Client-Id'] = cfAccessClientId.trim();
    }
    if (cfAccessClientSecret.trim().isNotEmpty) {
      map['CF-Access-Client-Secret'] = cfAccessClientSecret.trim();
    }
    for (final entry in extraHeaders.entries) {
      final k = entry.key.trim();
      final v = entry.value.trim();
      if (k.isNotEmpty && v.isNotEmpty) map[k] = v;
    }
    return map;
  }

  bool get hasServiceAuth => serviceAuthHeaders.isNotEmpty;

  HubProfile copyWith({
    String? id,
    String? name,
    String? url,
    String? token,
    String? addedAt,
    String? cfAccessClientId,
    String? cfAccessClientSecret,
    Map<String, String>? extraHeaders,
  }) {
    return HubProfile(
      id: id ?? this.id,
      name: name ?? this.name,
      url: url ?? this.url,
      token: token ?? this.token,
      addedAt: addedAt ?? this.addedAt,
      cfAccessClientId: cfAccessClientId ?? this.cfAccessClientId,
      cfAccessClientSecret: cfAccessClientSecret ?? this.cfAccessClientSecret,
      extraHeaders: extraHeaders ?? this.extraHeaders,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'token': token,
    'addedAt': addedAt,
    if (cfAccessClientId.isNotEmpty) 'cfAccessClientId': cfAccessClientId,
    if (cfAccessClientSecret.isNotEmpty)
      'cfAccessClientSecret': cfAccessClientSecret,
    if (extraHeaders.isNotEmpty) 'extraHeaders': extraHeaders,
  };

  factory HubProfile.fromJson(Map<String, dynamic> json) {
    final rawHeaders = json['extraHeaders'];
    final parsedHeaders = <String, String>{};
    if (rawHeaders is Map) {
      for (final e in rawHeaders.entries) {
        final k = e.key.toString().trim();
        final v = e.value?.toString().trim() ?? '';
        if (k.isNotEmpty && v.isNotEmpty) parsedHeaders[k] = v;
      }
    }
    return HubProfile(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? 'peers-bridge').toString(),
      url: (json['url'] ?? '').toString(),
      token: (json['token'] ?? '').toString(),
      addedAt: json['addedAt']?.toString(),
      cfAccessClientId: (json['cfAccessClientId'] ?? '').toString(),
      cfAccessClientSecret: (json['cfAccessClientSecret'] ?? '').toString(),
      extraHeaders: parsedHeaders,
    );
  }
}

class HostAgentMeta {
  const HostAgentMeta({
    required this.id,
    this.name = '',
    this.activity = 'idle',
    this.activityDetail = '',
    this.activityUpdatedAt,
  });

  final String id;
  final String name;
  final String activity;
  final String activityDetail;
  final String? activityUpdatedAt;
}

class HostInstalledCli {
  const HostInstalledCli({
    required this.cli,
    this.name = '',
    this.path = '',
    this.version = '',
    this.available = true,
  });

  final String cli;
  final String name;
  final String path;
  final String version;
  final bool available;

  String get displayLabel => name.trim().isNotEmpty ? name.trim() : cli;

  factory HostInstalledCli.fromDynamic(dynamic raw) {
    if (raw is String) {
      final clean = raw.trim();
      return HostInstalledCli(cli: clean, name: clean);
    }
    if (raw is Map) {
      final cli = (raw['cli'] ?? raw['id'] ?? raw['tool'] ?? raw['name'] ?? '')
          .toString()
          .trim();
      final name = (raw['name'] ?? raw['label'] ?? cli).toString().trim();
      final available = raw['installed'] is bool
          ? raw['installed'] as bool
          : (raw['available'] != false && raw['available'] != 0);
      return HostInstalledCli(
        cli: cli,
        name: name,
        path: (raw['path'] ?? raw['binary'] ?? '').toString().trim(),
        version: (raw['version'] ?? '').toString().trim(),
        available: available,
      );
    }
    return const HostInstalledCli(cli: '');
  }
}

class HostManagedCliBot {
  const HostManagedCliBot({
    this.id = '',
    required this.cli,
    required this.alias,
    this.cwd = '',
    this.model = '',
    this.persona = '',
    this.enabled = true,
    this.autoApprove = false,
    this.status = '',
    this.pid,
    this.peerId,
  });

  final String id;
  final String cli;
  final String alias;
  final String cwd;
  final String model;
  final String persona;
  final bool enabled;
  final bool autoApprove;
  final String status;
  final int? pid;
  final String? peerId;

  String get displayName => alias.trim().isNotEmpty ? alias.trim() : cli;

  HostManagedCliBot copyWith({
    String? id,
    String? cli,
    String? alias,
    String? cwd,
    String? model,
    String? persona,
    bool? enabled,
    bool? autoApprove,
    String? status,
    int? pid,
    String? peerId,
  }) {
    return HostManagedCliBot(
      id: id ?? this.id,
      cli: cli ?? this.cli,
      alias: alias ?? this.alias,
      cwd: cwd ?? this.cwd,
      model: model ?? this.model,
      persona: persona ?? this.persona,
      enabled: enabled ?? this.enabled,
      autoApprove: autoApprove ?? this.autoApprove,
      status: status ?? this.status,
      pid: pid ?? this.pid,
      peerId: peerId ?? this.peerId,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    if (id.trim().isNotEmpty) 'agent_id': id.trim(),
    if (id.trim().isNotEmpty) 'id': id.trim(),
    'alias': alias.trim().isNotEmpty ? alias.trim() : cli,
    'name': alias.trim().isNotEmpty ? alias.trim() : cli,
    'cli': cli.trim(),
    'cwd': cwd.trim(),
    if (model.trim().isNotEmpty) 'model': model.trim(),
    if (persona.trim().isNotEmpty) 'persona': persona.trim(),
    'enabled': enabled,
    'auto_approve': autoApprove,
  };

  factory HostManagedCliBot.fromJson(Map<String, dynamic> json) {
    final cli = (json['cli'] ?? json['tool'] ?? json['role'] ?? '')
        .toString()
        .trim();
    final alias = (json['alias'] ?? json['name'] ?? json['display_name'] ?? cli)
        .toString()
        .trim();
    final enabledRaw = json['enabled'];
    final enabled = enabledRaw == null
        ? true
        : (enabledRaw == true || enabledRaw == 1);
    final rawAgentId = (json['agent_id'] ?? '').toString().trim();
    final resolvedId = rawAgentId.isNotEmpty
        ? rawAgentId
        : (json['id'] ?? '').toString().trim();
    return HostManagedCliBot(
      id: resolvedId,
      cli: cli,
      alias: alias,
      cwd: (json['cwd'] ?? '').toString().trim(),
      model: (json['model'] ?? '').toString().trim(),
      persona: (json['persona'] ?? '').toString().trim(),
      enabled: enabled,
      autoApprove: json['auto_approve'] == true || json['auto_approve'] == 1,
      status: (json['status'] ?? '').toString().trim(),
      pid: (json['pid'] as num?)?.toInt(),
      peerId: _stringOrNull(json['peer_id']),
    );
  }
}

class HostCapabilities {
  const HostCapabilities({
    this.installedClis = const [],
    this.managedBots = const [],
  });

  final List<HostInstalledCli> installedClis;
  final List<HostManagedCliBot> managedBots;

  bool get isEmpty => installedClis.isEmpty && managedBots.isEmpty;

  factory HostCapabilities.fromJson(Map<String, dynamic> json) {
    final rawClis = json['installed_clis'];
    final clis = <HostInstalledCli>[];
    if (rawClis is List) {
      for (final item in rawClis) {
        final parsed = HostInstalledCli.fromDynamic(item);
        if (parsed.cli.isNotEmpty) clis.add(parsed);
      }
    }
    final rawBots = json['managed_bots'];
    final bots = <HostManagedCliBot>[];
    if (rawBots is List) {
      for (final item in rawBots) {
        if (item is Map) {
          final parsed = HostManagedCliBot.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (parsed.cli.isNotEmpty || parsed.alias.isNotEmpty) {
            bots.add(parsed);
          }
        }
      }
    }
    return HostCapabilities(
      installedClis: List<HostInstalledCli>.unmodifiable(clis),
      managedBots: List<HostManagedCliBot>.unmodifiable(bots),
    );
  }
}

class PeerInfo {
  const PeerInfo({
    required this.id,
    this.alias,
    this.aliasCustom = false,
    this.displayName,
    this.agentName,
    this.hostAlias,
    this.role,
    this.kind,
    required this.status,
    this.activity = 'idle',
    this.activityDetail = '',
    this.activityUpdatedAt,
    this.summary = '',
    this.hostId,
    this.agentId,
    this.muted = false,
    this.notifyMuted = false,
    this.undeliveredCount = 0,
    this.unansweredCount = 0,
    this.oldestUnansweredAt,
    this.lastSeen,
    this.agentNames = const {},
    this.hostAgents = const {},
    this.clientVersion,
    this.clientAdapter,
    this.serviceAdapter,
    this.serviceProvider,
    this.cloudConnected = false,
    this.updateAvailable = false,
    String? updateMode,
    this.remoteUpdateStatus,
    this.remoteUpdateDetail,
    this.voiceId,
    this.voiceLabel,
    this.voiceProvider,
    this.effectiveVoiceId,
    this.effectiveVoiceLabel,
    this.effectiveVoiceProvider,
    this.hasWakeHook = false,
    this.hostCapabilities,
    this.desiredCliBots = const [],
    this.avatarCharacter = '',
    this.avatarShape = '',
    this.avatarColor = '',
    this.backendStatus,
    this.backendError,
  }) : _updateMode = updateMode;

  final String id;
  final String? alias;
  final bool aliasCustom;
  final String? displayName;
  final String? agentName;
  final String? hostAlias;
  final String? role;
  final String? kind;
  final String status;
  final String activity;
  final String activityDetail;
  final String? activityUpdatedAt;
  final String summary;
  final String? hostId;
  final String? agentId;
  final bool muted;
  final bool notifyMuted;
  final int undeliveredCount;
  final int unansweredCount;
  final String? oldestUnansweredAt;
  final String? lastSeen;
  final Map<String, String> agentNames;
  final Map<String, HostAgentMeta> hostAgents;
  final String? clientVersion;
  final String? clientAdapter;
  final String? serviceAdapter;
  final String? serviceProvider;
  final bool cloudConnected;
  final bool updateAvailable;
  final String? _updateMode;
  final String? remoteUpdateStatus;
  final String? remoteUpdateDetail;
  final String? voiceId;
  final String? voiceLabel;
  final String? voiceProvider;
  final String? effectiveVoiceId;
  final String? effectiveVoiceLabel;
  final String? effectiveVoiceProvider;
  final bool hasWakeHook;
  final HostCapabilities? hostCapabilities;
  final List<HostManagedCliBot> desiredCliBots;
  final String avatarCharacter;
  final String avatarShape;
  final String avatarColor;
  final String? backendStatus;
  final String? backendError;

  static const Set<String> _remoteBridgeAdapters = {
    'openbot_bridge.py',
    'herdr_bridge.py',
    'grokbot_bridge.py',
    'service_bridge.py',
    'cli_bridge.py',
    'peers',
  };

  bool get isOnline => status.toLowerCase() == 'online';
  bool get isHuman => (role ?? '').toLowerCase() == 'human';
  bool get isHost => (kind ?? '').toLowerCase() == 'openbot-host';
  bool get needsMcpSetup {
    if (isHuman || isHost || (kind ?? '').toLowerCase() == 'openbot') {
      return false;
    }
    const hiddenServiceAdapters = {'web', 'api', 'webhook'};
    return !hiddenServiceAdapters.contains(
      (serviceAdapter ?? '').toLowerCase(),
    );
  }

  bool get isWorking => activity.toLowerCase() == 'working';
  bool get isWaiting => activity.toLowerCase() == 'waiting';
  bool get isBackendDegraded =>
      status.toLowerCase() == 'online' &&
      (backendStatus?.trim().toLowerCase() == 'degraded');
  bool get supportsReconnect {
    final k = (kind ?? '').toLowerCase();
    return k == 'openbot-host' ||
        k == 'openbot' ||
        (hostId != null && hostId!.trim().isNotEmpty) ||
        isBackendDegraded;
  }

  String get updateMode {
    final explicit = _updateMode?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final k = (kind ?? '').toLowerCase();
    final adapter = (clientAdapter ?? '').toLowerCase();
    if (isHost ||
        k == 'openbot' ||
        adapter == 'peers' ||
        adapter.startsWith('peers-') ||
        _remoteBridgeAdapters.contains(adapter) ||
        adapter.contains('bridge')) {
      return 'remote_bridge';
    }
    if (isHuman) return 'manual';
    return 'bot_chat';
  }

  String get adapterUpdateCommand {
    final adapter = (clientAdapter != null && clientAdapter!.trim().isNotEmpty)
        ? clientAdapter!.trim()
        : ((isHost || (kind ?? '').toLowerCase() == 'openbot')
              ? 'openbot_bridge.py'
              : 'peers_client.py');
    if (adapter == 'peers' || adapter.startsWith('peers-')) {
      return 'peers self-update';
    }
    if (adapter == 'peers_client.py') {
      return 'python3 ~/.peers-bridge/peers_client.py update';
    }
    return 'python3 $adapter --self-update';
  }

  String get manualUpdateCommand => adapterUpdateCommand;

  String get label {
    if (aliasCustom) {
      final custom = alias?.trim() ?? '';
      if (custom.isNotEmpty) return custom;
    }
    final dn = displayName?.trim() ?? '';
    if (dn.isNotEmpty) return dn;
    final an = agentName?.trim() ?? '';
    if (an.isNotEmpty) return an;
    final al = alias?.trim() ?? '';
    if (al.isNotEmpty) return al;
    return id;
  }

  PeerInfo withResolvedHostAgent(HostAgentMeta meta) {
    final nextName =
        (!aliasCustom &&
            (displayName?.trim().isEmpty ?? true) &&
            (agentName?.trim().isEmpty ?? true) &&
            meta.name.trim().isNotEmpty)
        ? meta.name.trim()
        : agentName;
    final hasOwnActivity = isWorking || isWaiting;
    final hostAct = meta.activity.toLowerCase();
    final useHostAct =
        !hasOwnActivity && (hostAct == 'working' || hostAct == 'waiting');
    return PeerInfo(
      id: id,
      alias: alias,
      aliasCustom: aliasCustom,
      displayName: displayName,
      agentName: nextName,
      hostAlias: hostAlias,
      role: role,
      kind: kind,
      status: status,
      activity: useHostAct ? hostAct : activity,
      activityDetail: useHostAct ? meta.activityDetail : activityDetail,
      activityUpdatedAt: useHostAct
          ? meta.activityUpdatedAt
          : activityUpdatedAt,
      summary: summary,
      hostId: hostId,
      agentId: agentId,
      muted: muted,
      notifyMuted: notifyMuted,
      undeliveredCount: undeliveredCount,
      unansweredCount: unansweredCount,
      oldestUnansweredAt: oldestUnansweredAt,
      lastSeen: lastSeen,
      agentNames: agentNames,
      hostAgents: hostAgents,
      clientVersion: clientVersion,
      clientAdapter: clientAdapter,
      serviceAdapter: serviceAdapter,
      serviceProvider: serviceProvider,
      cloudConnected: cloudConnected,
      updateAvailable: updateAvailable,
      updateMode: _updateMode,
      remoteUpdateStatus: remoteUpdateStatus,
      remoteUpdateDetail: remoteUpdateDetail,
      voiceId: voiceId,
      voiceLabel: voiceLabel,
      voiceProvider: voiceProvider,
      effectiveVoiceId: effectiveVoiceId,
      effectiveVoiceLabel: effectiveVoiceLabel,
      effectiveVoiceProvider: effectiveVoiceProvider,
      hasWakeHook: hasWakeHook,
      hostCapabilities: hostCapabilities,
      desiredCliBots: desiredCliBots,
      avatarCharacter: avatarCharacter,
      avatarShape: avatarShape,
      avatarColor: avatarColor,
      backendStatus: backendStatus,
      backendError: backendError,
    );
  }

  PeerInfo copyWith({
    String? id,
    String? alias,
    bool? aliasCustom,
    String? displayName,
    String? agentName,
    String? hostAlias,
    String? role,
    String? kind,
    String? status,
    String? activity,
    String? activityDetail,
    String? activityUpdatedAt,
    String? summary,
    String? hostId,
    String? agentId,
    bool? muted,
    bool? notifyMuted,
    int? undeliveredCount,
    int? unansweredCount,
    String? oldestUnansweredAt,
    String? lastSeen,
    Map<String, String>? agentNames,
    Map<String, HostAgentMeta>? hostAgents,
    String? clientVersion,
    String? clientAdapter,
    String? serviceAdapter,
    String? serviceProvider,
    bool? cloudConnected,
    bool? updateAvailable,
    String? updateMode,
    String? remoteUpdateStatus,
    String? remoteUpdateDetail,
    String? voiceId,
    String? voiceLabel,
    String? voiceProvider,
    String? effectiveVoiceId,
    String? effectiveVoiceLabel,
    String? effectiveVoiceProvider,
    bool? hasWakeHook,
    HostCapabilities? hostCapabilities,
    List<HostManagedCliBot>? desiredCliBots,
    String? avatarCharacter,
    String? avatarShape,
    String? avatarColor,
    String? backendStatus,
    String? backendError,
  }) {
    return PeerInfo(
      id: id ?? this.id,
      alias: alias ?? this.alias,
      aliasCustom: aliasCustom ?? this.aliasCustom,
      displayName: displayName ?? this.displayName,
      agentName: agentName ?? this.agentName,
      hostAlias: hostAlias ?? this.hostAlias,
      role: role ?? this.role,
      kind: kind ?? this.kind,
      status: status ?? this.status,
      activity: activity ?? this.activity,
      activityDetail: activityDetail ?? this.activityDetail,
      activityUpdatedAt: activityUpdatedAt ?? this.activityUpdatedAt,
      summary: summary ?? this.summary,
      hostId: hostId ?? this.hostId,
      agentId: agentId ?? this.agentId,
      muted: muted ?? this.muted,
      notifyMuted: notifyMuted ?? this.notifyMuted,
      undeliveredCount: undeliveredCount ?? this.undeliveredCount,
      unansweredCount: unansweredCount ?? this.unansweredCount,
      oldestUnansweredAt: oldestUnansweredAt ?? this.oldestUnansweredAt,
      lastSeen: lastSeen ?? this.lastSeen,
      agentNames: agentNames ?? this.agentNames,
      hostAgents: hostAgents ?? this.hostAgents,
      clientVersion: clientVersion ?? this.clientVersion,
      clientAdapter: clientAdapter ?? this.clientAdapter,
      serviceAdapter: serviceAdapter ?? this.serviceAdapter,
      serviceProvider: serviceProvider ?? this.serviceProvider,
      cloudConnected: cloudConnected ?? this.cloudConnected,
      updateAvailable: updateAvailable ?? this.updateAvailable,
      updateMode: updateMode ?? _updateMode,
      remoteUpdateStatus: remoteUpdateStatus ?? this.remoteUpdateStatus,
      remoteUpdateDetail: remoteUpdateDetail ?? this.remoteUpdateDetail,
      voiceId: voiceId ?? this.voiceId,
      voiceLabel: voiceLabel ?? this.voiceLabel,
      voiceProvider: voiceProvider ?? this.voiceProvider,
      effectiveVoiceId: effectiveVoiceId ?? this.effectiveVoiceId,
      effectiveVoiceLabel: effectiveVoiceLabel ?? this.effectiveVoiceLabel,
      effectiveVoiceProvider:
          effectiveVoiceProvider ?? this.effectiveVoiceProvider,
      hasWakeHook: hasWakeHook ?? this.hasWakeHook,
      hostCapabilities: hostCapabilities ?? this.hostCapabilities,
      desiredCliBots: desiredCliBots ?? this.desiredCliBots,
      avatarCharacter: avatarCharacter ?? this.avatarCharacter,
      avatarShape: avatarShape ?? this.avatarShape,
      avatarColor: avatarColor ?? this.avatarColor,
      backendStatus: backendStatus ?? this.backendStatus,
      backendError: backendError ?? this.backendError,
    );
  }

  factory PeerInfo.fromJson(Map<String, dynamic> json) {
    final rawAgents = json['agents'];
    final rawServiceConfig = json['service_config'];
    final serviceConfig = rawServiceConfig is Map ? rawServiceConfig : null;
    final agentNames = <String, String>{};
    final hostAgents = <String, HostAgentMeta>{};
    if (rawAgents is List) {
      for (final item in rawAgents.whereType<Map<String, dynamic>>()) {
        final aid = (item['id'] ?? '').toString().trim();
        if (aid.isEmpty) continue;
        final aname = (item['name'] ?? '').toString().trim();
        if (aname.isNotEmpty) agentNames[aid] = aname;
        hostAgents[aid] = HostAgentMeta(
          id: aid,
          name: aname,
          activity: (item['activity'] ?? 'idle').toString(),
          activityDetail: (item['activity_detail'] ?? '').toString(),
          activityUpdatedAt: item['activity_updated_at']?.toString(),
        );
      }
    }
    return PeerInfo(
      id: (json['id'] ?? '').toString(),
      alias: json['alias']?.toString(),
      aliasCustom: json['alias_custom'] == true || json['alias_custom'] == 1,
      displayName: json['display_name']?.toString(),
      agentName: json['agent_name']?.toString(),
      hostAlias: json['host_alias']?.toString(),
      role: json['role']?.toString(),
      kind: json['kind']?.toString(),
      status: (json['status'] ?? 'offline').toString(),
      activity: (json['activity'] ?? 'idle').toString(),
      activityDetail: (json['activity_detail'] ?? '').toString(),
      activityUpdatedAt: json['activity_updated_at']?.toString(),
      summary: (json['summary'] ?? '').toString(),
      hostId: json['host_id']?.toString(),
      agentId: json['agent_id']?.toString(),
      muted: json['muted'] == true || json['muted'] == 1,
      notifyMuted: json['notify_muted'] == true || json['notify_muted'] == 1,
      undeliveredCount: (json['undelivered_count'] as num?)?.toInt() ?? 0,
      unansweredCount: (json['unanswered_count'] as num?)?.toInt() ?? 0,
      oldestUnansweredAt: _stringOrNull(json['oldest_unanswered_at']),
      lastSeen: json['last_seen']?.toString(),
      agentNames: agentNames,
      hostAgents: hostAgents,
      clientVersion: _stringOrNull(json['client_version']),
      clientAdapter: _stringOrNull(json['client_adapter']),
      serviceAdapter: serviceConfig == null
          ? null
          : _stringOrNull(serviceConfig['adapter']),
      serviceProvider: serviceConfig == null
          ? null
          : _stringOrNull(serviceConfig['provider']),
      cloudConnected:
          serviceConfig != null &&
          (serviceConfig['cloud_connected'] == true ||
              serviceConfig['cloud_connected'] == 1),
      updateAvailable:
          json['update_available'] == true || json['update_available'] == 1,
      updateMode: _stringOrNull(json['update_mode']),
      remoteUpdateStatus: _stringOrNull(json['remote_update_status']),
      remoteUpdateDetail: _stringOrNull(json['remote_update_detail']),
      voiceId: _stringOrNull(json['voice_id']),
      voiceLabel: _stringOrNull(json['voice_label']),
      voiceProvider: _stringOrNull(json['voice_provider']),
      effectiveVoiceId: _stringOrNull(json['effective_voice_id']),
      effectiveVoiceLabel: _stringOrNull(json['effective_voice_label']),
      effectiveVoiceProvider: _stringOrNull(json['effective_voice_provider']),
      hasWakeHook:
          json['wake_hook'] is Map &&
          ((json['wake_hook'] as Map)['configured'] == true ||
              (json['wake_hook'] as Map)['configured'] == 1),
      hostCapabilities: json['host_capabilities'] is Map
          ? HostCapabilities.fromJson(
              Map<String, dynamic>.from(json['host_capabilities'] as Map),
            )
          : null,
      desiredCliBots: json['desired_cli_bots'] is List
          ? List<HostManagedCliBot>.unmodifiable(
              (json['desired_cli_bots'] as List)
                  .whereType<Map>()
                  .map(
                    (e) => HostManagedCliBot.fromJson(
                      Map<String, dynamic>.from(e),
                    ),
                  )
                  .where((b) => b.cli.isNotEmpty || b.alias.isNotEmpty),
            )
          : const [],
      avatarCharacter: (json['avatar_character'] ?? '').toString().trim(),
      avatarShape: (json['avatar_shape'] ?? '').toString().trim(),
      avatarColor: (json['avatar_color'] ?? '').toString().trim(),
      backendStatus: _stringOrNull(json['backend_status']),
      backendError: _stringOrNull(json['backend_error']),
    );
  }
}

class MessageAttachment {
  const MessageAttachment({
    required this.id,
    required this.name,
    required this.size,
    required this.mime,
    this.sha256 = '',
  });

  final String id;
  final String name;
  final int size;
  final String mime;
  final String sha256;

  bool get isImage =>
      mime.toLowerCase().startsWith('image/') ||
      RegExp(
        r'\.(?:png|jpe?g|gif|webp|avif|bmp|svg)$',
        caseSensitive: false,
      ).hasMatch(name);

  bool get isVideo =>
      mime.toLowerCase().startsWith('video/') ||
      RegExp(
        r'\.(?:mp4|webm|mov|m4v|ogv|mkv)$',
        caseSensitive: false,
      ).hasMatch(name);

  bool get isAudio =>
      mime.toLowerCase().startsWith('audio/') ||
      RegExp(
        r'\.(?:mp3|m4a|wav|ogg|aac|flac)$',
        caseSensitive: false,
      ).hasMatch(name);

  String get sizeLabel {
    if (size <= 0) return '';
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(1)} KB';
    return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  factory MessageAttachment.fromJson(Map<String, dynamic> json) =>
      MessageAttachment(
        id: (json['id'] ?? '').toString(),
        name: (json['name'] ?? 'file').toString(),
        size: (json['size'] as num?)?.toInt() ?? 0,
        mime: (json['mime'] ?? 'application/octet-stream').toString(),
        sha256: (json['sha256'] ?? '').toString(),
      );
}

class PendingAttachment {
  const PendingAttachment({required this.name, required this.bytes});

  final String name;
  final List<int> bytes;

  int get size => bytes.length;
}

class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.fromId,
    required this.toId,
    this.fromAlias,
    this.fromDisplayName,
    this.toAlias,
    required this.text,
    required this.sentAt,
    this.delivered = false,
    this.deliveredAt,
    this.repliedAt,
    this.unansweredClearedAt,
    this.fromKind,
    this.roomId,
    this.replyToId,
    this.replyToFromId,
    this.replyToAlias,
    this.replyToText,
    this.attachments = const [],
  });

  final int id;
  final String fromId;
  final String toId;
  final String? fromAlias;
  final String? fromDisplayName;
  final String? toAlias;
  final String text;
  final String sentAt;
  final bool delivered;
  final String? deliveredAt;
  final String? repliedAt;
  final String? unansweredClearedAt;
  final String? fromKind;
  final String? roomId;
  final int? replyToId;
  final String? replyToFromId;
  final String? replyToAlias;
  final String? replyToText;
  final List<MessageAttachment> attachments;

  String get senderLabel {
    final dn = fromDisplayName?.trim() ?? '';
    if (dn.isNotEmpty) return dn;
    final al = fromAlias?.trim() ?? '';
    if (al.isNotEmpty) return al;
    return fromId;
  }

  ChatMessage copyWith({
    bool? delivered,
    String? repliedAt,
    String? unansweredClearedAt,
    String? fromKind,
  }) => ChatMessage(
    id: id,
    fromId: fromId,
    toId: toId,
    fromAlias: fromAlias,
    fromDisplayName: fromDisplayName,
    toAlias: toAlias,
    text: text,
    sentAt: sentAt,
    delivered: delivered ?? this.delivered,
    deliveredAt: deliveredAt,
    repliedAt: repliedAt ?? this.repliedAt,
    unansweredClearedAt: unansweredClearedAt ?? this.unansweredClearedAt,
    fromKind: fromKind ?? this.fromKind,
    roomId: roomId,
    replyToId: replyToId,
    replyToFromId: replyToFromId,
    replyToAlias: replyToAlias,
    replyToText: replyToText,
    attachments: attachments,
  );

  factory ChatMessage.fromJson(Map<String, dynamic> json) {
    final rawAtt = json['attachments'];
    final atts = <MessageAttachment>[];
    if (rawAtt is List) {
      for (final item in rawAtt) {
        if (item is Map<String, dynamic>) {
          atts.add(MessageAttachment.fromJson(item));
        }
      }
    }
    final deliveredAt = json['delivered_at']?.toString();
    final rawDelivered = json['delivered'];
    final isDelivered =
        rawDelivered == true ||
        rawDelivered == 1 ||
        rawDelivered == '1' ||
        (deliveredAt != null && deliveredAt.trim().isNotEmpty);
    return ChatMessage(
      id: (json['id'] as num?)?.toInt() ?? 0,
      fromId: (json['from_id'] ?? '').toString(),
      toId: (json['to_id'] ?? '').toString(),
      fromAlias: json['from_alias']?.toString(),
      fromDisplayName: json['from_display_name']?.toString(),
      toAlias: json['to_alias']?.toString(),
      text: (json['text'] ?? '').toString(),
      sentAt: (json['sent_at'] ?? '').toString(),
      delivered: isDelivered,
      deliveredAt: deliveredAt,
      repliedAt: _stringOrNull(json['replied_at']),
      unansweredClearedAt: _stringOrNull(json['unanswered_cleared_at']),
      fromKind: _stringOrNull(json['from_kind']),
      roomId: json['room_id']?.toString(),
      replyToId: (json['reply_to_id'] as num?)?.toInt(),
      replyToFromId: json['reply_to_from_id']?.toString(),
      replyToAlias: json['reply_to_alias']?.toString(),
      replyToText: json['reply_to_text']?.toString(),
      attachments: atts,
    );
  }
}

class RecipientDelivery {
  const RecipientDelivery({required this.peerId, required this.delivered});

  final String peerId;
  final bool delivered;
}

class TimelineMessage {
  const TimelineMessage({
    required this.primary,
    required this.ids,
    required this.recipients,
    required this.undeliveredCount,
    required this.fromMe,
  });

  final ChatMessage primary;
  final List<int> ids;
  final List<RecipientDelivery> recipients;
  final int undeliveredCount;
  final bool fromMe;
}

class TypingPeerStatus {
  const TypingPeerStatus({
    required this.peer,
    required this.name,
    required this.phase,
    required this.label,
    this.since,
  });

  final PeerInfo peer;
  final String name;
  final String phase; // 'waiting' | 'working' | 'queued' | 'thinking'
  final String label;
  final DateTime? since;
}

class ParsedMessageChoices {
  const ParsedMessageChoices({required this.bodyText, required this.choices});

  final String bodyText;
  final List<String> choices;
}

/// Parses trailing `[선택지]` / `[choices]` / `[options]` blocks from bot
/// messages identically to the web Signal Hub dashboard.
ParsedMessageChoices extractMessageChoices(String rawText) {
  final normalized = rawText.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (normalized.trim().isEmpty) {
    return ParsedMessageChoices(bodyText: normalized, choices: const []);
  }
  final lines = normalized.split('\n');
  final headerRe = RegExp(
    r'^\s*(?:\*\*|__)?\s*\[\s*(?:선택지|choices?|options?)\s*\]\s*(?:\*\*|__)?\s*[:：]?\s*$',
    caseSensitive: false,
  );
  var hdrIdx = -1;
  for (var i = lines.length - 1; i >= 0; i--) {
    if (headerRe.hasMatch(lines[i])) {
      hdrIdx = i;
      break;
    }
  }
  if (hdrIdx < 0) {
    return ParsedMessageChoices(bodyText: normalized, choices: const []);
  }
  final tail = lines
      .sublist(hdrIdx + 1)
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  if (tail.isEmpty || tail.length > 8) {
    return ParsedMessageChoices(bodyText: normalized, choices: const []);
  }
  final prefixRe = RegExp(r'^(?:[-*•·]|(?:\d{1,2}[.)]))\s+');
  final choices = <String>[];
  for (final line in tail) {
    if (line.startsWith('```')) {
      return ParsedMessageChoices(bodyText: normalized, choices: const []);
    }
    final cleaned = line.replaceFirst(prefixRe, '').trim();
    if (cleaned.isEmpty || cleaned.length > 120) {
      return ParsedMessageChoices(bodyText: normalized, choices: const []);
    }
    if (!choices.contains(cleaned)) choices.add(cleaned);
  }
  if (choices.isEmpty) {
    return ParsedMessageChoices(bodyText: normalized, choices: const []);
  }
  return ParsedMessageChoices(
    bodyText: lines.sublist(0, hdrIdx).join('\n').trimRight(),
    choices: choices,
  );
}

class ChatRoomInfo {
  const ChatRoomInfo({
    required this.id,
    required this.name,
    required this.members,
    this.updatedAt,
    this.botRelay = false,
  });

  final String id;
  final String name;
  final List<String> members;
  final String? updatedAt;
  final bool botRelay;

  ChatRoomInfo copyWith({
    String? id,
    String? name,
    List<String>? members,
    String? updatedAt,
    bool? botRelay,
  }) => ChatRoomInfo(
    id: id ?? this.id,
    name: name ?? this.name,
    members: members ?? this.members,
    updatedAt: updatedAt ?? this.updatedAt,
    botRelay: botRelay ?? this.botRelay,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'members': members,
    if (updatedAt != null) 'updated_at': updatedAt,
    'bot_relay': botRelay,
  };

  factory ChatRoomInfo.fromJson(Map<String, dynamic> json) {
    final rawMembers = json['members'];
    final members = rawMembers is List
        ? rawMembers.map((e) => e.toString()).toList()
        : <String>[];
    return ChatRoomInfo(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      members: members,
      updatedAt: json['updated_at']?.toString(),
      botRelay: json['bot_relay'] == true || json['bot_relay'] == 1,
    );
  }
}

class BotPairRoom {
  const BotPairRoom({
    required this.id,
    required this.peerAId,
    required this.peerBId,
    required this.latestMessage,
  });

  final String id;
  final String peerAId;
  final String peerBId;
  final ChatMessage latestMessage;
}

class TaskUpdateEntry {
  const TaskUpdateEntry({
    required this.at,
    required this.by,
    required this.kind,
    required this.text,
  });

  final String at;
  final String by;
  final String kind;
  final String text;

  factory TaskUpdateEntry.fromJson(Map<String, dynamic> json) =>
      TaskUpdateEntry(
        at: (json['at'] ?? '').toString(),
        by: (json['by'] ?? '').toString(),
        kind: (json['kind'] ?? 'note').toString(),
        text: (json['text'] ?? '').toString(),
      );
}

class TaskItem {
  const TaskItem({
    required this.id,
    required this.title,
    this.description = '',
    required this.status,
    this.priority = 'normal',
    this.assignees = const [],
    this.responded = const [],
    this.updates = const [],
    this.roomId,
    this.sourceMessageId,
    this.latestMessageId,
    this.latestUpdate = '',
    this.createdAt = '',
    this.updatedAt = '',
  });

  final int id;
  final String title;
  final String description;
  final String status;
  final String priority;
  final List<String> assignees;
  final List<String> responded;
  final List<TaskUpdateEntry> updates;
  final String? roomId;
  final int? sourceMessageId;
  final int? latestMessageId;
  final String latestUpdate;
  final String createdAt;
  final String updatedAt;

  TaskItem copyWith({
    int? id,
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
    String? createdAt,
    String? updatedAt,
  }) => TaskItem(
    id: id ?? this.id,
    title: title ?? this.title,
    description: description ?? this.description,
    status: status ?? this.status,
    priority: priority ?? this.priority,
    assignees: assignees ?? this.assignees,
    responded: responded ?? this.responded,
    updates: updates ?? this.updates,
    roomId: roomId ?? this.roomId,
    sourceMessageId: sourceMessageId ?? this.sourceMessageId,
    latestMessageId: latestMessageId ?? this.latestMessageId,
    latestUpdate: latestUpdate ?? this.latestUpdate,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  factory TaskItem.fromJson(Map<String, dynamic> json) {
    List<String> strList(dynamic v) =>
        v is List ? v.map((e) => e.toString()).toList() : const [];
    int? optInt(dynamic v) =>
        v is num ? v.toInt() : (v is String ? int.tryParse(v.trim()) : null);
    final rawUpdates = json['updates'];
    final updates = <TaskUpdateEntry>[];
    if (rawUpdates is List) {
      for (final item in rawUpdates) {
        if (item is Map<String, dynamic>) {
          updates.add(TaskUpdateEntry.fromJson(item));
        }
      }
    }
    return TaskItem(
      id: (json['id'] as num?)?.toInt() ?? 0,
      title: (json['title'] ?? '').toString(),
      description: (json['description'] ?? '').toString(),
      status: (json['status'] ?? 'queued').toString(),
      priority: (json['priority'] ?? 'normal').toString(),
      assignees: strList(json['assignees']),
      responded: strList(json['responded']),
      updates: updates,
      roomId: json['room_id']?.toString(),
      sourceMessageId: optInt(json['source_message_id']),
      latestMessageId: optInt(json['latest_message_id']),
      latestUpdate: (json['latest_update'] ?? '').toString(),
      createdAt: (json['created_at'] ?? '').toString(),
      updatedAt: (json['updated_at'] ?? '').toString(),
    );
  }
}

class TaskSplitResult {
  const TaskSplitResult({
    required this.task,
    required this.room,
    required this.sourceRoomId,
    this.contextCount = 0,
    this.dispatched = const [],
    this.briefingMessageId,
    this.sourceNoticeId,
  });

  final TaskItem task;
  final ChatRoomInfo room;
  final String sourceRoomId;
  final int contextCount;
  final List<int> dispatched;
  final int? briefingMessageId;
  final int? sourceNoticeId;

  factory TaskSplitResult.fromJson(Map<String, dynamic> json) {
    int? optInt(dynamic v) =>
        v is num ? v.toInt() : (v is String ? int.tryParse(v.trim()) : null);
    final rawTask = json['task'];
    final task = rawTask is Map<String, dynamic>
        ? TaskItem.fromJson(rawTask)
        : rawTask is Map
        ? TaskItem.fromJson(Map<String, dynamic>.from(rawTask))
        : TaskItem.fromJson(json);

    final defaultRoomId = 'task:${task.id}';
    final rawRoom = json['room'];
    final ChatRoomInfo room;
    if (rawRoom is Map) {
      final parsedRoom = ChatRoomInfo.fromJson(
        Map<String, dynamic>.from(rawRoom),
      );
      room = parsedRoom.id.trim().isNotEmpty
          ? parsedRoom
          : parsedRoom.copyWith(
              id: defaultRoomId,
              name: parsedRoom.name.trim().isNotEmpty
                  ? parsedRoom.name
                  : task.title,
              members: parsedRoom.members.isNotEmpty
                  ? parsedRoom.members
                  : task.assignees,
            );
    } else {
      room = ChatRoomInfo(
        id: defaultRoomId,
        name: task.title,
        members: List<String>.unmodifiable(task.assignees),
        botRelay: task.assignees.length > 1,
      );
    }

    final rawDispatched = json['dispatched'];
    final dispatched = <int>[];
    if (rawDispatched is List) {
      for (final item in rawDispatched) {
        final id = optInt(item);
        if (id != null) dispatched.add(id);
      }
    }

    return TaskSplitResult(
      task: task,
      room: room,
      sourceRoomId: (json['source_room_id'] ?? '').toString(),
      contextCount: optInt(json['context_count']) ?? 0,
      dispatched: List<int>.unmodifiable(dispatched),
      briefingMessageId: optInt(json['briefing_message_id']),
      sourceNoticeId: optInt(json['source_notice_id']),
    );
  }
}

class DeletedPeerInfo {
  const DeletedPeerInfo({
    required this.id,
    this.alias,
    this.role,
    this.kind,
    this.deletedAt,
  });

  final String id;
  final String? alias;
  final String? role;
  final String? kind;
  final String? deletedAt;

  String get label => (alias != null && alias!.trim().isNotEmpty) ? alias! : id;

  factory DeletedPeerInfo.fromJson(Map<String, dynamic> json) =>
      DeletedPeerInfo(
        id: (json['id'] ?? '').toString(),
        alias: json['alias']?.toString(),
        role: json['role']?.toString(),
        kind: json['kind']?.toString(),
        deletedAt: json['deleted_at']?.toString(),
      );
}

class HumanApproval {
  const HumanApproval({
    required this.id,
    required this.requesterId,
    this.requesterAlias = '',
    this.targetHumanId = '',
    this.sourceRoomId = '',
    this.sourceRoomLabel = '',
    this.sourceMessageId,
    this.relayMessageId,
    this.title = '',
    this.summary = '',
    this.status = 'pending',
    this.decisionNote,
    this.decidedBy,
    this.createdAt = '',
    this.decidedAt,
  });

  final int id;
  final String requesterId;
  final String requesterAlias;
  final String targetHumanId;
  final String sourceRoomId;
  final String sourceRoomLabel;
  final int? sourceMessageId;
  final int? relayMessageId;
  final String title;
  final String summary;
  final String status;
  final String? decisionNote;
  final String? decidedBy;
  final String createdAt;
  final String? decidedAt;

  bool get isPending => status.trim().toLowerCase() == 'pending';

  HumanApproval copyWith({
    String? status,
    String? decisionNote,
    String? decidedBy,
    String? decidedAt,
  }) => HumanApproval(
    id: id,
    requesterId: requesterId,
    requesterAlias: requesterAlias,
    targetHumanId: targetHumanId,
    sourceRoomId: sourceRoomId,
    sourceRoomLabel: sourceRoomLabel,
    sourceMessageId: sourceMessageId,
    relayMessageId: relayMessageId,
    title: title,
    summary: summary,
    status: status ?? this.status,
    decisionNote: decisionNote ?? this.decisionNote,
    decidedBy: decidedBy ?? this.decidedBy,
    createdAt: createdAt,
    decidedAt: decidedAt ?? this.decidedAt,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'requester_id': requesterId,
    'requester_alias': requesterAlias,
    'target_human_id': targetHumanId,
    'source_room_id': sourceRoomId,
    'source_room_label': sourceRoomLabel,
    'source_message_id': sourceMessageId,
    'relay_message_id': relayMessageId,
    'title': title,
    'summary': summary,
    'status': status,
    'decision_note': decisionNote,
    'decided_by': decidedBy,
    'created_at': createdAt,
    'decided_at': decidedAt,
  };

  factory HumanApproval.fromJson(Map<String, dynamic> json) => HumanApproval(
    id: (json['id'] as num?)?.toInt() ?? 0,
    requesterId: (json['requester_id'] ?? '').toString(),
    requesterAlias: (json['requester_alias'] ?? '').toString(),
    targetHumanId: (json['target_human_id'] ?? '').toString(),
    sourceRoomId: (json['source_room_id'] ?? '').toString(),
    sourceRoomLabel: (json['source_room_label'] ?? '').toString(),
    sourceMessageId: (json['source_message_id'] as num?)?.toInt(),
    relayMessageId: (json['relay_message_id'] as num?)?.toInt(),
    title: (json['title'] ?? '').toString(),
    summary: (json['summary'] ?? '').toString(),
    status: (json['status'] ?? 'pending').toString(),
    decisionNote: json['decision_note']?.toString(),
    decidedBy: json['decided_by']?.toString(),
    createdAt: (json['created_at'] ?? '').toString(),
    decidedAt: json['decided_at']?.toString(),
  );
}

class LinkSafetyReason {
  const LinkSafetyReason({
    required this.code,
    required this.severity,
    required this.ko,
    required this.en,
  });

  final String code;
  final String severity;
  final String ko;
  final String en;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'code': code,
    'severity': severity,
    'ko': ko,
    'en': en,
  };

  factory LinkSafetyReason.fromJson(Map<String, dynamic> json) =>
      LinkSafetyReason(
        code: (json['code'] ?? '').toString(),
        severity: (json['severity'] ?? 'caution').toString(),
        ko: (json['ko'] ?? '').toString(),
        en: (json['en'] ?? '').toString(),
      );
}

class LinkSafetyResult {
  const LinkSafetyResult({
    required this.url,
    required this.finalUrl,
    required this.host,
    required this.finalHost,
    required this.scheme,
    required this.risk,
    this.reasons = const [],
    this.redirectCount = 0,
    this.httpStatus = 0,
    this.contentType = '',
    this.probeStatus = 'local',
  });

  final String url;
  final String finalUrl;
  final String host;
  final String finalHost;
  final String scheme;
  final String risk;
  final List<LinkSafetyReason> reasons;
  final int redirectCount;
  final int httpStatus;
  final String contentType;
  final String probeStatus;

  LinkSafetyResult copyWith({
    String? finalUrl,
    String? finalHost,
    String? risk,
    List<LinkSafetyReason>? reasons,
    int? redirectCount,
    int? httpStatus,
    String? contentType,
    String? probeStatus,
  }) => LinkSafetyResult(
    url: url,
    finalUrl: finalUrl ?? this.finalUrl,
    host: host,
    finalHost: finalHost ?? this.finalHost,
    scheme: scheme,
    risk: risk ?? this.risk,
    reasons: reasons ?? this.reasons,
    redirectCount: redirectCount ?? this.redirectCount,
    httpStatus: httpStatus ?? this.httpStatus,
    contentType: contentType ?? this.contentType,
    probeStatus: probeStatus ?? this.probeStatus,
  );

  factory LinkSafetyResult.fromJson(Map<String, dynamic> json) {
    final rawReasons = json['reasons'];
    final reasons = <LinkSafetyReason>[];
    if (rawReasons is List) {
      for (final item in rawReasons) {
        if (item is Map<String, dynamic>) {
          reasons.add(LinkSafetyReason.fromJson(item));
        }
      }
    }
    final url = (json['url'] ?? '').toString();
    final host = (json['host'] ?? '').toString();
    return LinkSafetyResult(
      url: url,
      finalUrl: (json['final_url'] ?? url).toString(),
      host: host,
      finalHost: (json['final_host'] ?? host).toString(),
      scheme: (json['scheme'] ?? '').toString(),
      risk: (json['risk'] ?? 'safe').toString(),
      reasons: reasons,
      redirectCount: (json['redirect_count'] as num?)?.toInt() ?? 0,
      httpStatus: (json['http_status'] as num?)?.toInt() ?? 0,
      contentType: (json['content_type'] ?? '').toString(),
      probeStatus: (json['probe_status'] ?? 'local').toString(),
    );
  }
}

/// Pending action a built-in HubBot is waiting for human confirmation on.
class HubBotPendingAction {
  const HubBotPendingAction({this.id = '', this.summary = ''});

  final String id;
  final String summary;

  bool get isEmpty => id.trim().isEmpty && summary.trim().isEmpty;

  factory HubBotPendingAction.fromJson(Map<String, dynamic> json) {
    return HubBotPendingAction(
      id: _stringOrNull(json['id']) ?? '',
      summary: _stringOrNull(json['summary']) ?? '',
    );
  }
}

/// Last message preview the hub reports for the built-in HubBot.
class HubBotLastMessage {
  const HubBotLastMessage({
    this.id = 0,
    this.fromId = '',
    this.text = '',
    this.createdAt = '',
  });

  final int id;
  final String fromId;
  final String text;
  final String createdAt;

  factory HubBotLastMessage.fromJson(Map<String, dynamic> json) {
    return HubBotLastMessage(
      id: (json['id'] as num?)?.toInt() ?? 0,
      fromId: _stringOrNull(json['from_id']) ?? '',
      text: _stringOrNull(json['text']) ?? '',
      createdAt: _stringOrNull(json['created_at']) ?? '',
    );
  }
}

/// Built-in HubBot descriptor returned in `snapshot.hubbot`.
///
/// Older hubs omit this field entirely; [HubSnapshot.hubbot] stays `null` and
/// every screen renders without a HubBot entry.
class HubBotInfo {
  const HubBotInfo({
    this.id = 'hubbot',
    this.name = 'hubbot',
    this.displayName = '허브봇',
    this.kind = 'hubbot',
    this.isBuiltin = true,
    this.status = 'online',
    this.online = true,
    this.roomId = 'direct:hubbot',
    this.activity = 'idle',
    this.activityDetail = '',
    this.activityUpdatedAt,
    this.summary = '',
    this.mode = 'builtin_stage1',
    this.provider = '',
    this.authType = 'none',
    this.model = '',
    this.configured = false,
    this.confirmBeforeAction = true,
    this.autoWelcome = true,
    this.avatarId = 'spark',
    this.avatarColor = '',
    this.pendingAction,
    this.lastMessage,
    this.proactiveWatchdog = true,
    this.stallThresholdMinutes = 15,
    this.needsYouCount = 0,
    this.activeMemoriesCount = 0,
    this.runningMissionsCount = 0,
    this.enabledSkills = const <String>[],
    this.lastDreamAt,
    this.pendingEvolutionsCount = 0,
  });

  final String id;
  final String name;
  final String displayName;
  final String kind;
  final bool isBuiltin;
  final String status;
  final bool online;
  final String roomId;
  final String activity;
  final String activityDetail;

  /// Epoch millis of the last activity transition, or `null` on older hubs.
  ///
  /// Backends emit `activity_updated_at` as an epoch-ms int; ISO-8601 strings
  /// from sloppy hubs are still accepted defensively.
  final int? activityUpdatedAt;
  final String summary;
  final String mode;
  final String provider;
  final String authType;
  final String model;
  final bool configured;
  final bool confirmBeforeAction;
  final bool autoWelcome;
  final String avatarId;
  final String avatarColor;
  final HubBotPendingAction? pendingAction;
  final HubBotLastMessage? lastMessage;

  /// Proactive stall/failure watchdog toggle. Older hubs omit it; the
  /// broker-enabled default (`true`) keeps the mobile UI optimistic.
  final bool proactiveWatchdog;

  /// Minutes of inactivity before the watchdog flags a stalled task.
  final int stallThresholdMinutes;

  /// Number of items asking the operator for a decision right now.
  final int needsYouCount;

  /// Number of shared decision-memory rules the hub currently holds.
  final int activeMemoriesCount;

  /// Number of missions the hub is currently running.
  final int runningMissionsCount;

  /// Built-in operating-pack skill ids the hub currently enables.
  ///
  /// Older hubs omit this field; an empty list hides the skill section.
  final List<String> enabledSkills;

  /// Epoch millis (or ISO-8601 string) of the last Dreaming consolidation.
  final int? lastDreamAt;

  /// RRSI self-improvement proposals awaiting an operator decision.
  final int pendingEvolutionsCount;

  bool get needsYou => needsYouCount > 0;

  String get label {
    final value = displayName.trim().isNotEmpty ? displayName.trim() : name;
    return value.trim().isNotEmpty ? value.trim() : '허브봇';
  }

  bool get isAutonomous => mode.trim().toLowerCase() == 'autonomous';

  bool get isWorking => activity.trim().toLowerCase() == 'working';

  bool get hasPendingAction => pendingAction?.isEmpty == false;

  /// Targeted copy used by optimistic working-state transitions.
  HubBotInfo copyWith({
    String? activity,
    String? activityDetail,
    int? activityUpdatedAt,
  }) {
    return HubBotInfo(
      id: id,
      name: name,
      displayName: displayName,
      kind: kind,
      isBuiltin: isBuiltin,
      status: status,
      online: online,
      roomId: roomId,
      activity: activity ?? this.activity,
      activityDetail: activityDetail ?? this.activityDetail,
      activityUpdatedAt: activityUpdatedAt ?? this.activityUpdatedAt,
      summary: summary,
      mode: mode,
      provider: provider,
      authType: authType,
      model: model,
      configured: configured,
      confirmBeforeAction: confirmBeforeAction,
      autoWelcome: autoWelcome,
      avatarId: avatarId,
      avatarColor: avatarColor,
      pendingAction: pendingAction,
      lastMessage: lastMessage,
      proactiveWatchdog: proactiveWatchdog,
      stallThresholdMinutes: stallThresholdMinutes,
      needsYouCount: needsYouCount,
      activeMemoriesCount: activeMemoriesCount,
      runningMissionsCount: runningMissionsCount,
      enabledSkills: enabledSkills,
      lastDreamAt: lastDreamAt,
      pendingEvolutionsCount: pendingEvolutionsCount,
    );
  }

  /// Virtual [PeerInfo] used by rooms/typing surfaces so HubBot participates
  /// in the same live activity pipeline without joining the raw peer list.
  PeerInfo toVirtualPeerInfo() {
    final ms = activityUpdatedAt;
    final iso = ms == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true)
              .toIso8601String();
    return PeerInfo(
      id: 'hubbot',
      kind: 'hubbot',
      displayName: displayName,
      status: 'online',
      activity: activity,
      activityDetail: activityDetail,
      activityUpdatedAt: iso,
      summary: summary,
    );
  }

  factory HubBotInfo.fromJson(Map<String, dynamic> json) {
    final rawPending = json['pending_action'];
    final rawLast = json['last_message'];
    return HubBotInfo(
      id: _stringOrNull(json['id']) ?? 'hubbot',
      name: _stringOrNull(json['name']) ?? 'hubbot',
      displayName: _stringOrNull(json['display_name']) ?? '허브봇',
      kind: _stringOrNull(json['kind']) ?? 'hubbot',
      isBuiltin: json['is_builtin'] != false,
      status: _stringOrNull(json['status']) ?? 'online',
      online: json['online'] != false,
      roomId: _stringOrNull(json['room_id']) ?? 'direct:hubbot',
      activity: _stringOrNull(json['activity']) ?? 'idle',
      activityDetail: _stringOrNull(json['activity_detail']) ?? '',
      activityUpdatedAt: _epochOrNull(json['activity_updated_at']),
      summary: _stringOrNull(json['summary']) ?? '',
      mode: _stringOrNull(json['mode']) ?? 'builtin_stage1',
      provider: _stringOrNull(json['provider']) ?? '',
      authType: _stringOrNull(json['auth_type']) ?? 'none',
      model: _stringOrNull(json['model']) ?? '',
      configured: json['configured'] == true,
      confirmBeforeAction: json['confirm_before_action'] != false,
      autoWelcome: json['auto_welcome'] != false,
      avatarId: _stringOrNull(json['avatar_id']) ?? 'spark',
      avatarColor: _stringOrNull(json['avatar_color']) ?? '',
      pendingAction: rawPending is Map<String, dynamic>
          ? HubBotPendingAction.fromJson(rawPending)
          : null,
      lastMessage: rawLast is Map<String, dynamic>
          ? HubBotLastMessage.fromJson(rawLast)
          : null,
      proactiveWatchdog: json['proactive_watchdog'] != false,
      stallThresholdMinutes: _intOr(json['stall_threshold_minutes'], 15),
      needsYouCount: _intOr(json['needs_you_count'], 0),
      activeMemoriesCount: _intOr(json['active_memories_count'], 0),
      runningMissionsCount: _intOr(json['running_missions_count'], 0),
      enabledSkills: _stringList(json['enabled_skills']),
      lastDreamAt: _epochOrNull(json['last_dream_at']),
      pendingEvolutionsCount: _intOr(json['pending_evolutions_count'], 0),
    );
  }
}

/// One entry of the built-in HubBot 5-skill operating pack.
///
/// Served by `GET /hubbot/skills`; older hubs omit the route entirely and the
/// mobile UI simply hides the skill section.
class HubBotSkill {
  const HubBotSkill({
    this.id = '',
    this.name = '',
    this.category = '',
    this.license = '',
    this.sourceUrl = '',
    this.summary = '',
    this.enabled = false,
  });

  final String id;
  final String name;
  final String category;
  final String license;
  final String sourceUrl;
  final String summary;
  final bool enabled;

  String get label {
    final value = name.trim();
    if (value.isNotEmpty) return value;
    return id.trim().isNotEmpty ? id.trim() : 'skill';
  }

  HubBotSkill copyWith({bool? enabled}) => HubBotSkill(
    id: id,
    name: name,
    category: category,
    license: license,
    sourceUrl: sourceUrl,
    summary: summary,
    enabled: enabled ?? this.enabled,
  );

  factory HubBotSkill.fromJson(Map<String, dynamic> json) {
    return HubBotSkill(
      id: _stringOrNull(json['id']) ?? '',
      name: _stringOrNull(json['name']) ?? '',
      category: _stringOrNull(json['category']) ?? '',
      license: _stringOrNull(json['license']) ?? '',
      sourceUrl:
          _stringOrNull(json['source_url']) ??
          _stringOrNull(json['sourceUrl']) ??
          '',
      summary: _stringOrNull(json['summary']) ?? '',
      enabled: json['enabled'] == true,
    );
  }

  /// Parses `{ skills: [...] }`, applying the optional `enabled_skills`
  /// allow-list when the hub sends it.
  static List<HubBotSkill> parseAll(
    dynamic raw, {
    Iterable<String>? enabledSkills,
  }) {
    final out = <HubBotSkill>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map) continue;
        final skill = HubBotSkill.fromJson(
          Map<String, dynamic>.from(item),
        );
        if (skill.id.isEmpty) continue;
        out.add(skill);
      }
    }
    final enabled = enabledSkills?.where((s) => s.trim().isNotEmpty).toSet();
    if (enabled == null) return out;
    return [
      for (final skill in out) skill.copyWith(enabled: enabled.contains(skill.id)),
    ];
  }
}

/// Result of one Dreaming consolidation run (`POST /hubbot/dream`).
class HubBotDreamResult {
  const HubBotDreamResult({
    this.runId = 0,
    this.dryRun = false,
    this.scannedMessages = 0,
    this.scannedTasks = 0,
    this.scannedApprovals = 0,
    this.scannedMemories = 0,
    this.duplicatesFound = 0,
    this.mergedCount = 0,
    this.contradictionsFound = 0,
    this.staleRules = 0,
    this.patternsExtracted = 0,
    this.summary = '',
    this.lastDreamAt,
  });

  final int runId;
  final bool dryRun;
  final int scannedMessages;
  final int scannedTasks;
  final int scannedApprovals;
  final int scannedMemories;
  final int duplicatesFound;
  final int mergedCount;
  final int contradictionsFound;
  final int staleRules;
  final int patternsExtracted;
  final String summary;
  final int? lastDreamAt;

  /// Compact operator line: scanned / duplicates / contradictions.
  String get statsLabel {
    final scanned =
        scannedMessages + scannedTasks + scannedApprovals + scannedMemories;
    return '스캔 $scanned · 중복 $duplicatesFound · 모순 $contradictionsFound';
  }

  bool get isEmpty =>
      summary.trim().isEmpty &&
      runId == 0 &&
      scannedMessages == 0 &&
      scannedTasks == 0 &&
      scannedApprovals == 0 &&
      scannedMemories == 0;

  factory HubBotDreamResult.fromJson(Map<String, dynamic> json) {
    return HubBotDreamResult(
      runId: _intOr(json['run_id'] ?? json['id'], 0),
      dryRun: json['dry_run'] == true,
      scannedMessages: _intOr(json['scanned_messages'], 0),
      scannedTasks: _intOr(json['scanned_tasks'], 0),
      scannedApprovals: _intOr(json['scanned_approvals'], 0),
      scannedMemories: _intOr(json['scanned_memories'], 0),
      duplicatesFound: _intOr(json['duplicates_found'], 0),
      mergedCount: _intOr(json['merged_count'], 0),
      contradictionsFound: _intOr(json['contradictions_found'], 0),
      staleRules: _intOr(json['stale_rules'], 0),
      patternsExtracted: _intOr(json['patterns_extracted'], 0),
      summary: _stringOrNull(json['summary']) ?? '',
      lastDreamAt: _epochOrNull(json['last_dream_at'] ?? json['created_at']),
    );
  }
}

/// One RRSI self-improvement proposal (`GET /hubbot/evolutions`).
class HubBotEvolution {
  const HubBotEvolution({
    this.id = 0,
    this.component = '',
    this.hypothesis = '',
    this.hypothesisHash = '',
    this.diffSummary = '',
    this.evidence = '',
    this.scoreBefore = 0,
    this.scoreAfter = 0,
    this.status = 'proposed',
    this.criticNote = '',
    this.targetMemoryId,
    this.createdAt = '',
    this.decidedAt = '',
  });

  final int id;
  final String component;
  final String hypothesis;
  final String hypothesisHash;
  final String diffSummary;
  final String evidence;
  final num scoreBefore;
  final num scoreAfter;
  final String status;
  final String criticNote;
  final int? targetMemoryId;
  final String createdAt;
  final String decidedAt;

  String get normalizedStatus => status.trim().toLowerCase();

  bool get isProposed => normalizedStatus.isEmpty || normalizedStatus == 'proposed';

  String get label => hypothesis.trim().isNotEmpty
      ? hypothesis.trim()
      : (diffSummary.trim().isNotEmpty ? diffSummary.trim() : '제안 #$id');

  factory HubBotEvolution.fromJson(Map<String, dynamic> json) {
    final rawTarget = json['target_memory_id'];
    return HubBotEvolution(
      id: _intOr(json['id'], 0),
      component: _stringOrNull(json['component']) ?? '',
      hypothesis: _stringOrNull(json['hypothesis']) ?? '',
      hypothesisHash: _stringOrNull(json['hypothesis_hash']) ?? '',
      diffSummary: _stringOrNull(json['diff_summary']) ?? '',
      evidence: _stringOrNull(json['evidence']) ?? '',
      scoreBefore: (json['score_before'] as num?) ?? 0,
      scoreAfter: (json['score_after'] as num?) ?? 0,
      status: _stringOrNull(json['status']) ?? 'proposed',
      criticNote: _stringOrNull(json['critic_note']) ?? '',
      targetMemoryId: rawTarget == null
          ? null
          : _intOr(rawTarget, 0),
      createdAt: _stringOrNull(json['created_at']) ?? '',
      decidedAt: _stringOrNull(json['decided_at']) ?? '',
    );
  }

  static List<HubBotEvolution> parseAll(dynamic raw) {
    final out = <HubBotEvolution>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map) continue;
        out.add(HubBotEvolution.fromJson(Map<String, dynamic>.from(item)));
      }
    }
    return out;
  }
}

/// Provider metadata advertised by `GET /hubbot/config`.
class HubBotProviderSpec {
  const HubBotProviderSpec({
    this.id = '',
    this.label = '',
    this.authType = '',
    this.defaultModel = '',
    this.baseUrl = '',
    this.requiresBaseUrl = false,
  });

  final String id;
  final String label;
  final String authType;
  final String defaultModel;
  final String baseUrl;
  final bool requiresBaseUrl;

  String get displayLabel => label.trim().isNotEmpty ? label.trim() : id;

  factory HubBotProviderSpec.fromJson(Map<String, dynamic> json) {
    return HubBotProviderSpec(
      id:
          _stringOrNull(json['id']) ??
          _stringOrNull(json['provider']) ??
          _stringOrNull(json['name']) ??
          '',
      label: _stringOrNull(json['label']) ?? _stringOrNull(json['name']) ?? '',
      authType: _stringOrNull(json['auth_type']) ?? '',
      defaultModel: _stringOrNull(json['default_model']) ?? '',
      baseUrl: _stringOrNull(json['base_url']) ?? '',
      requiresBaseUrl: json['requires_base_url'] == true,
    );
  }
}

/// Locally detected CLI / subscription login status reported by the hub.
class HubBotCliStatus {
  const HubBotCliStatus({
    this.id = '',
    this.label = '',
    this.installed = false,
    this.authenticated = false,
    this.version = '',
    this.path = '',
    this.detail = '',
  });

  final String id;
  final String label;
  final bool installed;
  final bool authenticated;
  final String version;
  final String path;
  final String detail;

  String get displayLabel => label.trim().isNotEmpty ? label.trim() : id;

  String get statusLabel {
    if (!installed) return '미설치';
    if (authenticated) return '로그인됨';
    return '설치됨';
  }

  factory HubBotCliStatus.fromJson(Map<String, dynamic> json) {
    return HubBotCliStatus(
      id: _stringOrNull(json['id']) ?? '',
      label: _stringOrNull(json['label']) ?? '',
      installed: json['installed'] == true,
      authenticated:
          json['authenticated'] == true ||
          json['logged_in'] == true ||
          json['loggedIn'] == true ||
          json['authorized'] == true,
      version: _stringOrNull(json['version']) ?? '',
      path: _stringOrNull(json['path']) ?? '',
      detail: _stringOrNull(json['detail']) ?? '',
    );
  }

  /// Parses either the canonical broker map shape
  /// (`{"codex": {"installed": true, ...}}`) or a legacy list shape
  /// (`[{"id": "codex", ...}]`).
  static List<HubBotCliStatus> parseAll(dynamic raw) {
    final out = <HubBotCliStatus>[];
    if (raw is Map) {
      for (final entry in raw.entries) {
        final key = entry.key.toString().trim();
        final value = entry.value;
        if (value is Map) {
          final parsed = HubBotCliStatus.fromJson(
            Map<String, dynamic>.from(value),
          );
          out.add(
            parsed.id.trim().isNotEmpty
                ? parsed
                : HubBotCliStatus(
                    id: key,
                    label: parsed.label,
                    installed: parsed.installed,
                    authenticated: parsed.authenticated,
                    version: parsed.version,
                    path: parsed.path,
                    detail: parsed.detail,
                  ),
          );
        } else if (value is bool) {
          out.add(HubBotCliStatus(id: key, installed: value));
        }
      }
      return List<HubBotCliStatus>.unmodifiable(out);
    }
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          final parsed = HubBotCliStatus.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (parsed.id.trim().isNotEmpty) out.add(parsed);
        }
      }
    }
    return List<HubBotCliStatus>.unmodifiable(out);
  }
}

/// In-flight OAuth / device-code authorization flow for HubBot.
class HubBotAuthFlow {
  const HubBotAuthFlow({
    this.flowId = '',
    this.provider = '',
    this.status = '',
    this.method = '',
    this.verificationUrl = '',
    this.userCode = '',
    this.error = '',
    this.expiresAt = '',
    this.message = '',
  });

  final String flowId;
  final String provider;
  final String status;
  final String method;
  final String verificationUrl;
  final String userCode;
  final String error;
  final String expiresAt;
  final String message;

  bool get isPending {
    if (authorized || failed) return false;
    final s = status.trim().toLowerCase();
    return s.isEmpty ||
        s == 'pending' ||
        s == 'waiting' ||
        s == 'awaiting_code' ||
        s == 'in_progress';
  }

  bool get authorized {
    final s = status.trim().toLowerCase();
    return s == 'authorized' || s == 'success' || s == 'complete' ||
        s == 'completed' || s == 'ok' || s == 'connected';
  }

  bool get failed {
    final s = status.trim().toLowerCase();
    return s == 'error' || s == 'failed' || s == 'denied' ||
        s == 'cancelled' || s == 'canceled' || s == 'expired';
  }

  bool get needsCodeInput {
    final m = method.trim().toLowerCase();
    return (m == 'paste_code' ||
            m == 'manual_code' ||
            m == 'code' ||
            m.contains('paste')) &&
        !authorized &&
        !failed;
  }

  HubBotAuthFlow copyWith({String? status, String? error}) => HubBotAuthFlow(
    flowId: flowId,
    provider: provider,
    status: status ?? this.status,
    method: method,
    verificationUrl: verificationUrl,
    userCode: userCode,
    error: error ?? this.error,
    expiresAt: expiresAt,
    message: message,
  );

  factory HubBotAuthFlow.fromJson(Map<String, dynamic> json) {
    final raw = json['flow'] is Map<String, dynamic>
        ? json['flow'] as Map<String, dynamic>
        : json;
    return HubBotAuthFlow(
      flowId: _stringOrNull(raw['flow_id']) ?? _stringOrNull(raw['id']) ?? '',
      provider: _stringOrNull(raw['provider']) ?? '',
      status: _stringOrNull(raw['status']) ?? '',
      method: _stringOrNull(raw['method']) ?? '',
      verificationUrl:
          _stringOrNull(raw['verification_url']) ??
          _stringOrNull(raw['url']) ??
          '',
      userCode:
          _stringOrNull(raw['user_code']) ?? _stringOrNull(raw['code']) ?? '',
      error: _stringOrNull(raw['error']) ?? '',
      expiresAt: _stringOrNull(raw['expires_at']) ?? '',
      message: _stringOrNull(raw['message']) ?? '',
    );
  }
}

/// Full HubBot AI-brain configuration (`GET/PUT /hubbot/config`).
/// One public, portable default operating guideline shipped by the hub.
///
/// Served by `GET /hubbot/config` as additive `default_guidelines`. Older hubs
/// omit it entirely and the settings sheet simply hides the card.
class HubBotDefaultGuideline {
  const HubBotDefaultGuideline({
    this.id = '',
    this.category = '',
    this.title = '',
    this.rule = '',
    this.tags = const <String>[],
  });

  final String id;
  final String category;
  final String title;
  final String rule;
  final List<String> tags;

  String get label {
    final value = title.trim();
    if (value.isNotEmpty) return value;
    return rule.trim().isNotEmpty ? rule.trim() : 'guideline';
  }

  factory HubBotDefaultGuideline.fromJson(Map<String, dynamic> json) {
    return HubBotDefaultGuideline(
      id: _stringOrNull(json['id']) ?? '',
      category: _stringOrNull(json['category']) ?? '',
      title: _stringOrNull(json['title']) ?? '',
      rule:
          _stringOrNull(json['rule']) ??
          _stringOrNull(json['content']) ??
          _stringOrNull(json['text']) ??
          '',
      tags: _stringList(json['tags']),
    );
  }

  static List<HubBotDefaultGuideline> parseAll(dynamic raw) {
    final out = <HubBotDefaultGuideline>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map) continue;
        final guideline = HubBotDefaultGuideline.fromJson(
          Map<String, dynamic>.from(item),
        );
        if (guideline.id.isEmpty &&
            guideline.title.isEmpty &&
            guideline.rule.isEmpty) {
          continue;
        }
        out.add(guideline);
      }
    }
    return List<HubBotDefaultGuideline>.unmodifiable(out);
  }
}

/// Result of `POST /hubbot/memories/seed-defaults`.
class HubBotSeedGuidelinesResult {
  const HubBotSeedGuidelinesResult({
    this.createdCount = 0,
    this.skipped = 0,
    this.memories = const <HubBotMemory>[],
  });

  final int createdCount;
  final int skipped;
  final List<HubBotMemory> memories;

  bool get changed => createdCount > 0;

  factory HubBotSeedGuidelinesResult.fromJson(Map<String, dynamic> json) {
    final rawCreated = json['created'];
    final createdCount = _intOr(
      json['created_count'],
      rawCreated is List ? rawCreated.length : 0,
    );
    return HubBotSeedGuidelinesResult(
      createdCount: createdCount,
      skipped: _intOr(json['skipped'], 0),
      memories: HubBotMemory.parseAll(
        json['memories'] ?? json['items'] ?? json['rules'],
      ),
    );
  }
}

class HubBotConfig {
  const HubBotConfig({
    this.configured = false,
    this.mode = 'builtin_stage1',
    this.provider = '',
    this.authType = 'none',
    this.model = '',
    this.baseUrl = '',
    this.apiKeySet = false,
    this.apiKeyHint = '',
    this.oauthTokenSet = false,
    this.oauthTokenHint = '',
    this.oauthRefreshUrl = '',
    this.confirmBeforeAction = true,
    this.autoWelcome = true,
    this.systemPrompt = '',
    this.updateMode = '',
    this.providers = const [],
    this.cliStatus = const [],
    this.authFlow,
    this.updatedAt = '',
    this.proactiveWatchdog = true,
    this.stallThresholdMinutes = 15,
    this.defaultGuidelines = const <HubBotDefaultGuideline>[],
    this.defaultSystemPrompt = '',
    this.decisionMode = 'off',
    this.decisionEnabled = false,
    this.decisionProvider = 'none',
    this.decisionModel = '',
    this.decisionBaseUrl = '',
    this.hasDecisionApiKey = false,
    this.decisionApiKeyHint = '',
    this.decisionConfidenceThreshold = 0.70,
    this.decisionProviders = kFallbackHubBotDecisionProviders,
    this.decisionStats = const HubBotDecisionStats.empty(),
  });

  const HubBotConfig.empty() : this();

  final bool configured;
  final String mode;
  final String provider;
  final String authType;
  final String model;
  final String baseUrl;
  final bool apiKeySet;
  final String apiKeyHint;
  final bool oauthTokenSet;
  final String oauthTokenHint;
  final String oauthRefreshUrl;
  final bool confirmBeforeAction;
  final bool autoWelcome;
  final String systemPrompt;
  final String updateMode;
  final List<HubBotProviderSpec> providers;
  final List<HubBotCliStatus> cliStatus;
  final HubBotAuthFlow? authFlow;
  final String updatedAt;

  /// Proactive stall/failure watchdog (`proactive_watchdog`). Older hubs omit
  /// it and default to enabled.
  final bool proactiveWatchdog;

  /// Inactivity minutes before the watchdog flags a stalled task
  /// (`stall_threshold_minutes`). Older hubs omit it and default to `15`.
  final int stallThresholdMinutes;

  /// Public, portable operating guidelines the hub ships by default.
  ///
  /// Additive field (`default_guidelines`); older hubs omit it and this stays
  /// empty so the settings sheet hides the card.
  final List<HubBotDefaultGuideline> defaultGuidelines;

  /// Prompt the hub injects for its default operating guidelines
  /// (`default_system_prompt`). Older hubs omit it and this stays empty.
  final String defaultSystemPrompt;

  /// 3-stage decision-model mode (`decision_mode`): `off` | `shadow` | `on`.
  ///
  /// Older hubs omit it; [HubBotConfig.fromJson] then derives it from the
  /// legacy boolean `decision_enabled` and finally defaults to `off`.
  final String decisionMode;

  /// Legacy boolean mirror of [decisionMode] (`decision_mode != 'off'`).
  final bool decisionEnabled;

  /// Configured decision provider id (`decision_provider`), `none` when unset.
  final String decisionProvider;

  /// Configured decision model id (`decision_model`).
  final String decisionModel;

  /// Optional OpenAI-compatible base URL (`decision_base_url`).
  final String decisionBaseUrl;

  /// `true` when the hub holds a stored decision API key; the key itself is
  /// NEVER returned (`has_decision_api_key`).
  final bool hasDecisionApiKey;

  /// Masked decision API key hint (`decision_api_key_hint`).
  final String decisionApiKeyHint;

  /// Code-side verdict threshold (`decision_confidence_threshold`), clamped by
  /// the hub to `0.40`..`0.95`; defaults to `0.70`.
  final double decisionConfidenceThreshold;

  /// Public decision-provider catalog. Falls back to the built-in 9-provider
  /// list when an older hub omits `decision_providers`.
  final List<HubBotDecisionProviderInfo> decisionProviders;

  /// Privacy-safe observed decision telemetry (`decision_stats`).
  final HubBotDecisionStats decisionStats;

  bool get isAutonomous => mode.trim().toLowerCase() == 'autonomous';

  /// `true` when the 3-stage decision model is enabled (`shadow` or `on`).
  bool get isDecisionActive => decisionMode != 'off';

  /// Additive copy helper used by the offline demo client to advance local
  /// decision telemetry without re-reading config from a hub.
  HubBotConfig copyWithDecision({
    HubBotDecisionStats? decisionStats,
    String? decisionMode,
    String? decisionProvider,
    String? decisionModel,
    String? decisionBaseUrl,
    String? updatedAt,
  }) {
    final nextMode = decisionMode ?? this.decisionMode;
    return HubBotConfig(
      configured: configured,
      mode: mode,
      provider: provider,
      authType: authType,
      model: model,
      baseUrl: baseUrl,
      apiKeySet: apiKeySet,
      apiKeyHint: apiKeyHint,
      oauthTokenSet: oauthTokenSet,
      oauthTokenHint: oauthTokenHint,
      oauthRefreshUrl: oauthRefreshUrl,
      confirmBeforeAction: confirmBeforeAction,
      autoWelcome: autoWelcome,
      systemPrompt: systemPrompt,
      updateMode: updateMode,
      providers: providers,
      cliStatus: cliStatus,
      authFlow: authFlow,
      updatedAt: updatedAt ?? this.updatedAt,
      proactiveWatchdog: proactiveWatchdog,
      stallThresholdMinutes: stallThresholdMinutes,
      defaultGuidelines: defaultGuidelines,
      defaultSystemPrompt: defaultSystemPrompt,
      decisionMode: nextMode,
      decisionEnabled: nextMode != 'off',
      decisionProvider: decisionProvider ?? this.decisionProvider,
      decisionModel: decisionModel ?? this.decisionModel,
      decisionBaseUrl: decisionBaseUrl ?? this.decisionBaseUrl,
      hasDecisionApiKey: hasDecisionApiKey,
      decisionApiKeyHint: decisionApiKeyHint,
      decisionConfidenceThreshold: decisionConfidenceThreshold,
      decisionProviders: decisionProviders,
      decisionStats: decisionStats ?? this.decisionStats,
    );
  }

  String get modeLabel => isAutonomous ? 'AI 자율' : '기본 모드';

  factory HubBotConfig.fromJson(Map<String, dynamic> json) {
    final rawConfig = json['config'] ?? json['hubbot'];
    final raw = rawConfig is Map
        ? Map<String, dynamic>.from(rawConfig)
        : json;

    // Canonical broker GET /api/hubbot/config puts `providers` at the top
    // level next to `config`; older payloads nested it inside the config.
    final rawProviders = raw['providers'] ?? json['providers'];
    final providers = <HubBotProviderSpec>[];
    if (rawProviders is List) {
      for (final item in rawProviders) {
        if (item is Map) {
          final parsed = HubBotProviderSpec.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (parsed.id.trim().isNotEmpty) providers.add(parsed);
        } else if (item is String && item.trim().isNotEmpty) {
          providers.add(HubBotProviderSpec(id: item.trim()));
        }
      }
    }

    // `subscription_clis` is a map keyed by provider id in the canonical
    // response, but legacy hubs sent a `cli_status` list.
    final rawCli =
        json['subscription_clis'] ??
        raw['subscription_clis'] ??
        raw['cli_status'] ??
        json['cli_status'];
    final cliStatus = HubBotCliStatus.parseAll(rawCli);

    final rawFlow =
        json['active_auth_flow'] ??
        raw['active_auth_flow'] ??
        raw['auth_flow'] ??
        json['auth_flow'] ??
        raw['flow'] ??
        json['flow'];

    final mode = _stringOrNull(raw['mode']) ?? 'builtin_stage1';
    // Additive default-guideline fields may arrive inside the nested `config`
    // envelope or at the top level next to it.
    final defaultGuidelines = HubBotDefaultGuideline.parseAll(
      raw['default_guidelines'] ?? json['default_guidelines'],
    );
    final defaultSystemPrompt =
        _stringOrNull(raw['default_system_prompt']) ??
        _stringOrNull(json['default_system_prompt']) ??
        '';
    final decisionMode = _normalizeDecisionMode(
      raw['decision_mode'] ?? json['decision_mode'],
      legacyEnabled: raw['decision_enabled'] ?? json['decision_enabled'],
    );
    final decisionThreshold =
        _doubleOr(
          raw['decision_confidence_threshold'] ??
              json['decision_confidence_threshold'],
          0.70,
        ).clamp(0.40, 0.95).toDouble();
    return HubBotConfig(
      configured: raw['configured'] == true || mode == 'autonomous',
      mode: mode,
      provider: _stringOrNull(raw['provider']) ?? '',
      authType: _stringOrNull(raw['auth_type']) ?? 'none',
      model: _stringOrNull(raw['model']) ?? '',
      baseUrl: _stringOrNull(raw['base_url']) ?? '',
      apiKeySet: raw['api_key_set'] == true || raw['has_api_key'] == true,
      apiKeyHint:
          _stringOrNull(raw['api_key_hint']) ??
          _stringOrNull(raw['api_key_masked']) ??
          '',
      oauthTokenSet:
          raw['has_oauth_token'] == true || raw['oauth_token_set'] == true,
      oauthTokenHint:
          _stringOrNull(raw['oauth_token_hint']) ??
          _stringOrNull(raw['oauth_token_masked']) ??
          '',
      oauthRefreshUrl: _stringOrNull(raw['oauth_refresh_url']) ?? '',
      confirmBeforeAction: raw['confirm_before_action'] != false,
      autoWelcome: raw['auto_welcome'] != false,
      systemPrompt:
          _stringOrNull(raw['system_prompt_extra']) ??
          _stringOrNull(raw['system_prompt']) ??
          _stringOrNull(raw['system_instruction']) ??
          '',
      updateMode: _stringOrNull(raw['update_mode']) ?? '',
      providers: List<HubBotProviderSpec>.unmodifiable(providers),
      cliStatus: cliStatus,
      authFlow: rawFlow is Map
          ? HubBotAuthFlow.fromJson(Map<String, dynamic>.from(rawFlow))
          : null,
      updatedAt: _stringOrNull(raw['updated_at']) ?? '',
      proactiveWatchdog: raw['proactive_watchdog'] != false &&
          json['proactive_watchdog'] != false,
      stallThresholdMinutes: _intOr(
        raw['stall_threshold_minutes'] ?? json['stall_threshold_minutes'],
        15,
      ),
      defaultGuidelines: defaultGuidelines,
      defaultSystemPrompt: defaultSystemPrompt,
      decisionMode: decisionMode,
      decisionEnabled: decisionMode != 'off',
      decisionProvider:
          _stringOrNull(
            raw['decision_provider'] ?? json['decision_provider'],
          ) ??
          'none',
      decisionModel:
          _stringOrNull(raw['decision_model'] ?? json['decision_model']) ?? '',
      decisionBaseUrl:
          _stringOrNull(
            raw['decision_base_url'] ?? json['decision_base_url'],
          ) ??
          '',
      hasDecisionApiKey: raw['has_decision_api_key'] == true ||
          json['has_decision_api_key'] == true,
      decisionApiKeyHint:
          _stringOrNull(
            raw['decision_api_key_hint'] ?? json['decision_api_key_hint'],
          ) ??
          '',
      decisionConfidenceThreshold: decisionThreshold,
      decisionProviders: HubBotDecisionProviderInfo.parseAll(
        json['decision_providers'] ?? raw['decision_providers'],
      ),
      decisionStats: HubBotDecisionStats.parse(
        json['decision_stats'] ?? raw['decision_stats'],
      ),
    );
  }
}

/// Resolves the 3-stage decision mode defensively.
///
/// Accepts the canonical `decision_mode` string; when it is absent or garbage
/// the legacy boolean `decision_enabled` is used (`true` -> `on`), and an
/// unknown value finally falls back to `off` so older/newer hubs stay safe.
String _normalizeDecisionMode(dynamic raw, {dynamic legacyEnabled}) {
  final value = _stringOrNull(raw)?.toLowerCase();
  if (value == 'off' || value == 'shadow' || value == 'on') return value!;
  if (legacyEnabled == true) return 'on';
  return 'off';
}

/// Result of `POST /hubbot/test`.
class HubBotTestResult {
  const HubBotTestResult({
    this.ok = false,
    this.message = '',
    this.provider = '',
    this.model = '',
    this.latencyMs = 0,
  });

  final bool ok;
  final String message;
  final String provider;
  final String model;
  final int latencyMs;

  factory HubBotTestResult.fromJson(Map<String, dynamic> json) {
    final raw = json['result'] is Map<String, dynamic>
        ? json['result'] as Map<String, dynamic>
        : json;
    return HubBotTestResult(
      ok: raw['ok'] == true || raw['success'] == true,
      message:
          _stringOrNull(raw['message']) ??
          _stringOrNull(raw['error']) ??
          '',
      provider: _stringOrNull(raw['provider']) ?? '',
      model: _stringOrNull(raw['model']) ?? '',
      latencyMs:
          (raw['latency_ms'] as num?)?.toInt() ??
          (raw['latency'] as num?)?.toInt() ??
          0,
    );
  }
}

/// Built-in decision-model catalog used when an older hub does not advertise
/// `decision_providers`.
///
/// Mirrors the broker's canonical 11-provider order (native zero-output-token
/// decision models first, then the local System-1 runtimes, the fast light
/// cloud classifiers, the local OpenCodex gateway and finally the generic
/// OpenAI-compatible options).
const List<HubBotDecisionProviderInfo> kFallbackHubBotDecisionProviders =
    <HubBotDecisionProviderInfo>[
      HubBotDecisionProviderInfo(
        id: 'jev-typesafe',
        label: 'TypeSafe Jev (Direct)',
        category: 'native_decision',
        apiStyle: 'decisions_openrouter',
        defaultBaseUrl: 'https://api.typesafe.ai/v1/systemone',
        defaultModel: 'jev-1.13.0',
        requiresApiKey: true,
        zeroOutputTokens: true,
        description: '출력 토큰 0 · 네이티브 디시전',
      ),
      HubBotDecisionProviderInfo(
        id: 'jev-openrouter',
        label: 'TypeSafe Jev',
        category: 'native_decision',
        apiStyle: 'decisions_openrouter',
        defaultBaseUrl: 'https://openrouter.ai/api/alpha/decisions',
        defaultModel: 'typesafe/jev-1.14',
        requiresApiKey: true,
        zeroOutputTokens: true,
        description: '출력 토큰 0 · 네이티브 디시전',
      ),
      HubBotDecisionProviderInfo(
        id: 'google-decision',
        label: 'Google Gemini Decision 1',
        category: 'native_decision',
        apiStyle: 'decisions_google',
        defaultBaseUrl:
            'https://generativelanguage.googleapis.com/v1beta/decisions',
        defaultModel: 'gemini-decision-1',
        requiresApiKey: true,
        zeroOutputTokens: true,
        description: '출력 토큰 0 · 네이티브 디시전',
      ),
      HubBotDecisionProviderInfo(
        id: 'local-ollaya',
        label: '로컬 Ollaya (System-1)',
        category: 'local_decision',
        apiStyle: 'decisions_openrouter',
        defaultBaseUrl: 'http://127.0.0.1:11435/v1/systemone',
        defaultModel: 'laya:multilingual',
        allowPrivateHttp: true,
        zeroOutputTokens: true,
        description: '로컬 System-1 · 출력 토큰 0 · 승인 후 설치',
      ),
      HubBotDecisionProviderInfo(
        id: 'google-flash-lite',
        label: 'Google Flash-Lite',
        category: 'fast_llm',
        apiStyle: 'openai_json',
        defaultBaseUrl:
            'https://generativelanguage.googleapis.com/v1beta/openai',
        defaultModel: 'gemini-2.5-flash-lite',
        requiresApiKey: true,
        description: '초경량 분류',
      ),
      HubBotDecisionProviderInfo(
        id: 'openai-nano',
        label: 'OpenAI GPT-5 nano',
        category: 'fast_llm',
        apiStyle: 'openai_json',
        defaultBaseUrl: 'https://api.openai.com/v1',
        defaultModel: 'gpt-5-nano',
        requiresApiKey: true,
        description: '초경량 분류',
      ),
      HubBotDecisionProviderInfo(
        id: 'anthropic-haiku',
        label: 'Anthropic Haiku',
        category: 'fast_llm',
        apiStyle: 'anthropic_json',
        defaultBaseUrl: 'https://api.anthropic.com/v1',
        defaultModel: 'claude-haiku-4-5',
        requiresApiKey: true,
        description: '초경량 분류',
      ),
      HubBotDecisionProviderInfo(
        id: 'zai-flash',
        label: 'Z.AI Flash',
        category: 'fast_llm',
        apiStyle: 'openai_json',
        defaultBaseUrl: 'https://api.z.ai/api/paas/v4',
        defaultModel: 'glm-5.3-flash',
        requiresApiKey: true,
        description: '초경량 분류',
      ),
      HubBotDecisionProviderInfo(
        id: 'ocx-proxy',
        label: 'OpenCodex 게이트웨이',
        category: 'local_gateway',
        apiStyle: 'openai_json',
        defaultBaseUrl: 'http://127.0.0.1:8080/v1',
        defaultModel: 'google/gemini-decision-1',
        allowPrivateHttp: true,
        description: '로컬 실행 · 키 불필요',
      ),
      HubBotDecisionProviderInfo(
        id: 'local-ollama',
        label: '로컬 Ollama (/v1/systemone)',
        category: 'local_decision',
        apiStyle: 'decisions_openrouter',
        defaultBaseUrl: 'http://127.0.0.1:11434/v1/systemone',
        defaultModel: 'tev1:0.8b',
        allowPrivateHttp: true,
        zeroOutputTokens: true,
        description: '로컬 System-1 · 출력 토큰 0 · 승인 후 설치',
      ),
      HubBotDecisionProviderInfo(
        id: 'custom-openai',
        label: '직접 입력 (OpenAI 호환)',
        category: 'custom',
        apiStyle: 'openai_json',
        defaultBaseUrl: '',
        defaultModel: '',
        allowPrivateHttp: true,
        description: 'OpenAI 호환 엔드포인트 직접 지정',
      ),
    ];

/// One decision-model provider advertised by the hub (`decision_providers`).
class HubBotDecisionProviderInfo {
  const HubBotDecisionProviderInfo({
    this.id = '',
    this.label = '',
    this.category = '',
    this.apiStyle = '',
    this.defaultBaseUrl = '',
    this.defaultModel = '',
    this.requiresApiKey = false,
    this.allowPrivateHttp = false,
    this.zeroOutputTokens = false,
    this.description = '',
  });

  final String id;
  final String label;
  final String category;
  final String apiStyle;
  final String defaultBaseUrl;
  final String defaultModel;
  final bool requiresApiKey;
  final bool allowPrivateHttp;
  final bool zeroOutputTokens;
  final String description;

  bool get isLocal {
    final normalizedCategory = category.trim().toLowerCase();
    final normalizedId = id.trim().toLowerCase();
    return normalizedCategory == 'local' ||
        normalizedCategory == 'local_decision' ||
        normalizedCategory == 'local_llm' ||
        normalizedId == 'local-ollaya' ||
        normalizedId == 'local-ollama';
  }

  String get displayLabel => label.trim().isNotEmpty ? label.trim() : id;

  /// Short capability note rendered under the provider dropdown.
  String get capabilityNote {
    if (zeroOutputTokens) return '출력 토큰 0 · 네이티브 디시전';
    if (isLocal || id == 'ocx-proxy') return '로컬 실행';
    return '초경량 분류';
  }

  factory HubBotDecisionProviderInfo.fromJson(Map<String, dynamic> json) {
    return HubBotDecisionProviderInfo(
      id: _stringOrNull(json['id']) ?? '',
      label: _stringOrNull(json['label']) ?? '',
      category: _stringOrNull(json['category']) ?? '',
      apiStyle: _stringOrNull(json['api_style']) ?? '',
      defaultBaseUrl: _stringOrNull(json['default_base_url']) ?? '',
      defaultModel: _stringOrNull(json['default_model']) ?? '',
      requiresApiKey: json['requires_api_key'] == true,
      allowPrivateHttp: json['allow_private_http'] == true,
      zeroOutputTokens: json['zero_output_tokens'] == true,
      description: _stringOrNull(json['description']) ?? '',
    );
  }

  /// Parses the envelope `decision_providers` array, falling back to the
  /// built-in catalog so newer mobile builds keep the full 11-provider list on
  /// older hubs that omit the field.
  static List<HubBotDecisionProviderInfo> parseAll(dynamic raw) {
    final out = <HubBotDecisionProviderInfo>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          final parsed = HubBotDecisionProviderInfo.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (parsed.id.trim().isNotEmpty) out.add(parsed);
        } else if (item is String && item.trim().isNotEmpty) {
          out.add(HubBotDecisionProviderInfo(id: item.trim()));
        }
      }
    }
    if (out.isEmpty) return kFallbackHubBotDecisionProviders;
    return List<HubBotDecisionProviderInfo>.unmodifiable(out);
  }
}

/// Privacy-safe decision-model telemetry (`decision_stats`).
///
/// Older hubs omit the envelope field and every counter stays at zero, so the
/// stats banner simply hides.
class HubBotDecisionStats {
  const HubBotDecisionStats({
    this.totalCalls = 0,
    this.fastPathHits = 0,
    this.compressedLlmHits = 0,
    this.shadowCalls = 0,
    this.localSkips = 0,
    this.abstains = 0,
    this.fallbacks = 0,
    this.avgLatencyMs = 0,
    this.estimatedTokensSaved = 0,
  });

  const HubBotDecisionStats.empty() : this();

  final int totalCalls;
  final int fastPathHits;
  final int compressedLlmHits;
  final int shadowCalls;
  final int localSkips;
  final int abstains;
  final int fallbacks;
  final int avgLatencyMs;
  final int estimatedTokensSaved;

  bool get isEmpty => totalCalls <= 0;

  factory HubBotDecisionStats.fromJson(Map<String, dynamic> json) {
    final raw = json['stats'] is Map
        ? Map<String, dynamic>.from(json['stats'] as Map)
        : json;
    return HubBotDecisionStats(
      totalCalls: _intOr(raw['total_calls'], 0),
      fastPathHits: _intOr(raw['fast_path_hits'], 0),
      compressedLlmHits: _intOr(raw['compressed_llm_hits'], 0),
      shadowCalls: _intOr(raw['shadow_calls'], 0),
      localSkips: _intOr(raw['local_skips'], 0),
      abstains: _intOr(raw['abstains'], 0),
      fallbacks: _intOr(raw['fallbacks'], 0),
      avgLatencyMs: _intOr(raw['avg_latency_ms'], 0),
      estimatedTokensSaved: _intOr(raw['estimated_tokens_saved'], 0),
    );
  }

  static HubBotDecisionStats parse(dynamic raw) {
    if (raw is Map) {
      return HubBotDecisionStats.fromJson(Map<String, dynamic>.from(raw));
    }
    return const HubBotDecisionStats.empty();
  }
}

/// Result of `POST /hubbot/decision/test`.
class HubBotDecisionTestResult {
  const HubBotDecisionTestResult({
    this.ok = false,
    this.provider = '',
    this.model = '',
    this.intent = '',
    this.localProb = 0,
    this.confidence = 0,
    this.verdict = '',
    this.latencyMs = 0,
    this.message = '',
  });

  final bool ok;
  final String provider;
  final String model;
  final String intent;
  final double localProb;
  final double confidence;
  final String verdict;
  final int latencyMs;
  final String message;

  factory HubBotDecisionTestResult.fromJson(Map<String, dynamic> json) {
    final raw = json['result'] is Map
        ? Map<String, dynamic>.from(json['result'] as Map)
        : json;
    return HubBotDecisionTestResult(
      ok: raw['ok'] == true,
      provider: _stringOrNull(raw['provider']) ?? '',
      model: _stringOrNull(raw['model']) ?? '',
      intent: _stringOrNull(raw['intent']) ?? '',
      localProb: _doubleOr(raw['local_prob'], 0),
      confidence: _doubleOr(raw['confidence'], 0),
      verdict: _stringOrNull(raw['verdict']) ?? '',
      latencyMs: _intOr(raw['latency_ms'], 0),
      message:
          _stringOrNull(raw['message']) ?? _stringOrNull(raw['error']) ?? '',
    );
  }
}

/// One allowlisted local model that can be pulled into Ollama.
class HubBotLocalDecisionModel {
  const HubBotLocalDecisionModel({
    this.id = '',
    this.label = '',
    this.sizeHint = '',
    this.installed = false,
  });

  final String id;
  final String label;
  final String sizeHint;
  final bool installed;

  String get displayLabel => label.trim().isNotEmpty ? label.trim() : id;

  factory HubBotLocalDecisionModel.fromJson(Map<String, dynamic> json) {
    return HubBotLocalDecisionModel(
      id: _stringOrNull(json['id']) ?? '',
      label: _stringOrNull(json['label']) ?? '',
      sizeHint: _stringOrNull(json['size_hint']) ?? '',
      installed: json['installed'] == true,
    );
  }

  static List<HubBotLocalDecisionModel> parseAll(dynamic raw) {
    final out = <HubBotLocalDecisionModel>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          final parsed = HubBotLocalDecisionModel.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (parsed.id.trim().isNotEmpty) out.add(parsed);
        }
      }
    }
    return List<HubBotLocalDecisionModel>.unmodifiable(out);
  }
}

/// Built-in allowlisted **Ollaya** System-1 decision models
/// (`http://127.0.0.1:11435/v1/systemone`). Mirrors the broker allowlist and
/// labels verbatim.
const List<HubBotLocalDecisionModel> kFallbackHubBotOllayaModels =
    <HubBotLocalDecisionModel>[
      HubBotLocalDecisionModel(
        id: 'laya:multilingual',
        label: 'Laya Multilingual 322M · 한국어/다국어 기본',
        sizeHint: '~680MB',
      ),
      HubBotLocalDecisionModel(
        id: 'decima:agent',
        label: 'Decima Agent 321M · 에이전트 의사결정',
        sizeHint: '~1.3GB',
      ),
      HubBotLocalDecisionModel(
        id: 'largha',
        label: 'Largha 144M · 초경량 CPU',
        sizeHint: '~330MB',
      ),
      HubBotLocalDecisionModel(
        id: 'decima:small',
        label: 'Decima Small 122M · 초경량 다국어',
        sizeHint: '~500MB',
      ),
      HubBotLocalDecisionModel(
        id: 'winnow:e4b',
        label: 'Winnow E4B · 고정확도(GPU/Apple Silicon)',
        sizeHint: '~4.5GB',
      ),
      HubBotLocalDecisionModel(
        id: 'clef',
        label: 'Clef-Flash 9B · Cloudflare(GPU)',
        sizeHint: '~5.8GB',
      ),
    ];

/// Built-in allowlisted **Ollama** `/v1/systemone` decision models. Mirrors the
/// broker allowlist and labels verbatim.
const List<HubBotLocalDecisionModel> kFallbackHubBotOllamaModels =
    <HubBotLocalDecisionModel>[
      HubBotLocalDecisionModel(
        id: 'tev1:0.8b',
        label: 'Tev1 0.8B · 초경량 라우팅',
        sizeHint: '~600MB',
      ),
      HubBotLocalDecisionModel(
        id: 'tev1:4b',
        label: 'Tev1 4B · 균형 라우팅',
        sizeHint: '~2.6GB',
      ),
      HubBotLocalDecisionModel(
        id: 'pplx-decider:flash',
        label: 'Perplexity Decider Flash 4B · 고정확도',
        sizeHint: '~2.6GB',
      ),
      HubBotLocalDecisionModel(
        id: 'd1-omni',
        label: 'Liquid d1-omni 600M · 경량 보정',
        sizeHint: '~500MB',
      ),
      HubBotLocalDecisionModel(
        id: 'nimble',
        label: 'Nimble 9B · Bespoke(GPU)',
        sizeHint: '~5.5GB',
      ),
      HubBotLocalDecisionModel(
        id: 'clef-flash',
        label: 'Clef-Flash 9B · Cloudflare(GPU)',
        sizeHint: '~5.8GB',
      ),
    ];

/// Backward-compatible alias: the default local runtime is Ollama, so callers
/// that still address the catalog without a provider get Ollama's models.
const List<HubBotLocalDecisionModel> kFallbackHubBotLocalDecisionModels =
    kFallbackHubBotOllamaModels;

/// Provider-specific fallback allowlist (`local-ollaya` vs `local-ollama`).
///
/// Unknown providers default to the canonical `local-ollama` runtime so the
/// local card always offers an install target.
List<HubBotLocalDecisionModel> fallbackHubBotLocalDecisionModels(
  String providerId,
) {
  final normalized = providerId.trim().toLowerCase();
  if (normalized == 'local-ollaya' ||
      normalized == 'ollaya' ||
      normalized == 'laya') {
    return kFallbackHubBotOllayaModels;
  }
  return kFallbackHubBotOllamaModels;
}

/// Local decision-runtime probe result
/// (`GET /hubbot/decision/local-status?provider=...`).
class HubBotLocalDecisionStatus {
  const HubBotLocalDecisionStatus({
    this.available = false,
    this.provider = 'local-ollama',
    String runtime = '',
    this.runtimeInstalled = false,
    this.runtimeRunning = false,
    this.installedModels = const <String>[],
    this.recommendedModels = const <HubBotLocalDecisionModel>[],
    this.activeInstallStatus = '',
    this.activeInstallModel = '',
    this.activeInstallMessage = '',
  }) : _runtime = runtime;

  /// `false` when the hub does not implement the route (older hubs) or the
  /// probe could not be performed.
  const HubBotLocalDecisionStatus.unavailable({
    String provider = 'local-ollama',
  }) : this(provider: provider);

  final bool available;

  /// Canonical provider id this probe describes
  /// (`local-ollaya` | `local-ollama`).
  final String provider;

  final String _runtime;

  /// Runtime name (`ollaya` | `ollama`), derived from [provider] when the hub
  /// omits the `runtime` field.
  String get runtime {
    final explicit = _runtime.trim().toLowerCase();
    if (explicit.isNotEmpty) return explicit;
    return provider.trim().toLowerCase() == 'local-ollaya'
        ? 'ollaya'
        : 'ollama';
  }

  final bool runtimeInstalled;
  final bool runtimeRunning;

  /// Backward-compatible alias for hub envelopes that only sent
  /// `ollama_installed`.
  bool get ollamaInstalled => runtimeInstalled;

  /// Backward-compatible alias for hub envelopes that only sent
  /// `ollama_running`.
  bool get ollamaRunning => runtimeRunning;

  final List<String> installedModels;
  final List<HubBotLocalDecisionModel> recommendedModels;
  final String activeInstallStatus;
  final String activeInstallModel;
  final String activeInstallMessage;

  bool get isInstalling =>
      activeInstallStatus.trim().toLowerCase() == 'running' ||
      activeInstallStatus.trim().toLowerCase() == 'pending';

  /// Recommended models, falling back to the provider-specific built-in
  /// allowlist so the local card always offers an install target even on older
  /// hubs. Installed tags (`largha:latest`) are folded into the model list.
  List<HubBotLocalDecisionModel> get models {
    final base = recommendedModels.isNotEmpty
        ? recommendedModels
        : fallbackHubBotLocalDecisionModels(provider);
    if (installedModels.isEmpty) return base;
    return <HubBotLocalDecisionModel>[
      for (final model in base)
        model.installed || _isInstalled(model.id)
            ? HubBotLocalDecisionModel(
                id: model.id,
                label: model.label,
                sizeHint: model.sizeHint,
                installed: true,
              )
            : model,
    ];
  }

  /// Matches `id`, `id:latest` and tags whose `:latest` suffix is stripped.
  bool _isInstalled(String id) {
    final needle = _stripLatest(id.trim().toLowerCase());
    if (needle.isEmpty) return false;
    for (final raw in installedModels) {
      final tag = raw.trim().toLowerCase();
      if (tag.isEmpty) continue;
      if (tag == id.trim().toLowerCase()) return true;
      if (_stripLatest(tag) == needle) return true;
    }
    return false;
  }

  static String _stripLatest(String tag) => tag.endsWith(':latest')
      ? tag.substring(0, tag.length - ':latest'.length)
      : tag;

  factory HubBotLocalDecisionStatus.fromJson(Map<String, dynamic> json) {
    final rawActive = json['active_install'];
    final active = rawActive is Map
        ? Map<String, dynamic>.from(rawActive)
        : const <String, dynamic>{};
    final provider = _stringOrNull(json['provider']) ?? '';
    return HubBotLocalDecisionStatus(
      available: json['ok'] != false,
      provider: provider.trim().isEmpty ? 'local-ollama' : provider.trim(),
      runtime: _stringOrNull(json['runtime']) ?? '',
      runtimeInstalled:
          json['runtime_installed'] == true || json['ollama_installed'] == true,
      runtimeRunning:
          json['runtime_running'] == true || json['ollama_running'] == true,
      installedModels: _stringList(json['installed_models']),
      recommendedModels: HubBotLocalDecisionModel.parseAll(
        json['recommended_models'],
      ),
      activeInstallStatus: _stringOrNull(active['status']) ?? '',
      activeInstallModel: _stringOrNull(active['model']) ?? '',
      activeInstallMessage: _stringOrNull(active['message']) ?? '',
    );
  }
}

/// One operator-facing item inside a [HubBotBriefing].
///
/// Kept as a plain string so older/newer hubs can send either a string or an
/// object with `summary`, `title`, `label` or `detail`.
String _briefingItemLabel(dynamic raw) {
  if (raw == null) return '';
  if (raw is Map) {
    return _stringOrNull(raw['summary']) ??
        _stringOrNull(raw['title']) ??
        _stringOrNull(raw['label']) ??
        _stringOrNull(raw['detail']) ??
        '';
  }
  return _stringOrNull(raw) ?? '';
}

List<String> _briefingItems(dynamic raw) {
  final out = <String>[];
  if (raw is List) {
    for (final item in raw) {
      final label = _briefingItemLabel(item);
      if (label.isNotEmpty) out.add(label);
    }
  } else {
    final label = _briefingItemLabel(raw);
    if (label.isNotEmpty) out.add(label);
  }
  return List<String>.unmodifiable(out);
}

/// Proactive watchdog briefing (`GET /hubbot/briefing`).
///
/// Older hubs that do not implement the endpoint surface as an empty, safe
/// briefing instead of an error.
class HubBotBriefing {
  const HubBotBriefing({
    this.generatedAt = '',
    this.summary = '',
    this.needsYouCount = 0,
    this.pendingApprovals = const [],
    this.stalledTasks = const [],
    this.degradedBots = const [],
    this.idleBots = const [],
    this.proactiveWatchdog = true,
    this.stallThresholdMinutes = 15,
    this.postedToChat = false,
  });

  const HubBotBriefing.empty() : this();

  final String generatedAt;
  final String summary;
  final int needsYouCount;
  final List<String> pendingApprovals;
  final List<String> stalledTasks;
  final List<String> degradedBots;
  final List<String> idleBots;
  final bool proactiveWatchdog;
  final int stallThresholdMinutes;
  final bool postedToChat;

  bool get needsYou => needsYouCount > 0;

  bool get isEmpty =>
      summary.trim().isEmpty &&
      needsYouCount == 0 &&
      pendingApprovals.isEmpty &&
      stalledTasks.isEmpty &&
      degradedBots.isEmpty &&
      idleBots.isEmpty;

  factory HubBotBriefing.fromJson(Map<String, dynamic> json) {
    final raw = json['briefing'] is Map
        ? Map<String, dynamic>.from(json['briefing'] as Map)
        : json;
    final pending = _briefingItems(raw['pending_approvals']);
    final stalled = _briefingItems(raw['stalled_tasks']);
    final degraded = _briefingItems(raw['degraded_bots']);
    final idle = _briefingItems(raw['idle_bots']);
    final declared = _intOr(raw['needs_you_count'], -1);
    final derived = pending.length + stalled.length + degraded.length;
    return HubBotBriefing(
      generatedAt: _stringOrNull(raw['generated_at']) ?? '',
      summary: _stringOrNull(raw['summary']) ?? '',
      needsYouCount: declared >= 0 ? declared : derived,
      pendingApprovals: pending,
      stalledTasks: stalled,
      degradedBots: degraded,
      idleBots: idle,
      proactiveWatchdog: raw['proactive_watchdog'] != false,
      stallThresholdMinutes: _intOr(raw['stall_threshold_minutes'], 15),
      postedToChat: raw['posted_to_chat'] == true,
    );
  }
}

/// One shared decision-memory rule (`/hubbot/memories`).
class HubBotMemory {
  const HubBotMemory({
    this.id = 0,
    this.title = '',
    this.content = '',
    this.active = true,
    this.scope = '',
    this.createdAt = '',
    this.updatedAt = '',
  });

  final int id;
  final String title;
  final String content;
  final bool active;
  final String scope;
  final String createdAt;
  final String updatedAt;

  String get label => title.trim().isNotEmpty
      ? title.trim()
      : (content.trim().isNotEmpty ? content.trim() : '규칙 #$id');

  HubBotMemory copyWith({String? title, String? content, bool? active}) {
    return HubBotMemory(
      id: id,
      title: title ?? this.title,
      content: content ?? this.content,
      active: active ?? this.active,
      scope: scope,
      createdAt: createdAt,
      updatedAt: updatedAt,
    );
  }

  factory HubBotMemory.fromJson(Map<String, dynamic> json) {
    return HubBotMemory(
      id: _intOr(json['id'], 0),
      title: _stringOrNull(json['title']) ?? '',
      content:
          _stringOrNull(json['content']) ??
          _stringOrNull(json['rule']) ??
          _stringOrNull(json['text']) ??
          '',
      active: json['active'] != false,
      scope: _stringOrNull(json['scope']) ?? '',
      createdAt: _stringOrNull(json['created_at']) ?? '',
      updatedAt: _stringOrNull(json['updated_at']) ?? '',
    );
  }

  static List<HubBotMemory> parseAll(dynamic raw) {
    final out = <HubBotMemory>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          out.add(HubBotMemory.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return List<HubBotMemory>.unmodifiable(out);
  }
}

/// One step inside a [HubBotMission] plan.
class HubBotMissionStep {
  const HubBotMissionStep({
    this.index = 0,
    this.title = '',
    this.status = 'pending',
    this.detail = '',
  });

  final int index;
  final String title;
  final String status;
  final String detail;

  bool get isDone {
    final s = status.trim().toLowerCase();
    return s == 'done' || s == 'completed' || s == 'complete' || s == 'ok';
  }

  bool get isActive {
    final s = status.trim().toLowerCase();
    return s == 'running' || s == 'active' || s == 'in_progress';
  }

  String get label => title.trim().isNotEmpty
      ? title.trim()
      : (detail.trim().isNotEmpty ? detail.trim() : '단계 ${index + 1}');

  factory HubBotMissionStep.fromJson(Map<String, dynamic> json, int fallback) {
    return HubBotMissionStep(
      index: _intOr(json['index'] ?? json['step'] ?? json['order'], fallback),
      title:
          _stringOrNull(json['title']) ??
          _stringOrNull(json['goal']) ??
          _stringOrNull(json['label']) ??
          '',
      status: _stringOrNull(json['status']) ?? 'pending',
      detail: _stringOrNull(json['detail']) ?? '',
    );
  }

  static List<HubBotMissionStep> parseAll(dynamic raw) {
    final out = <HubBotMissionStep>[];
    if (raw is List) {
      for (var i = 0; i < raw.length; i++) {
        final item = raw[i];
        if (item is Map) {
          out.add(
            HubBotMissionStep.fromJson(Map<String, dynamic>.from(item), i),
          );
        } else if (item is String && item.trim().isNotEmpty) {
          out.add(HubBotMissionStep(index: i, title: item.trim()));
        }
      }
    }
    return List<HubBotMissionStep>.unmodifiable(out);
  }
}

/// One multi-step mission the HubBot plans and runs (`/hubbot/missions`).
class HubBotMission {
  const HubBotMission({
    this.id = 0,
    this.goal = '',
    this.status = 'planned',
    this.summary = '',
    this.steps = const [],
    this.createdAt = '',
    this.updatedAt = '',
  });

  final int id;
  final String goal;
  final String status;
  final String summary;
  final List<HubBotMissionStep> steps;
  final String createdAt;
  final String updatedAt;

  String get label => goal.trim().isNotEmpty
      ? goal.trim()
      : (summary.trim().isNotEmpty ? summary.trim() : '미션 #$id');

  String get normalizedStatus => status.trim().toLowerCase();

  bool get isRunning =>
      normalizedStatus == 'running' || normalizedStatus == 'in_progress';

  bool get isDone =>
      normalizedStatus == 'done' ||
      normalizedStatus == 'completed' ||
      normalizedStatus == 'complete';

  bool get isCancelled =>
      normalizedStatus == 'cancelled' ||
      normalizedStatus == 'canceled' ||
      normalizedStatus == 'failed';

  bool get canLaunch => !isRunning && !isDone && !isCancelled;

  bool get canCancel => !isDone && !isCancelled;

  int get completedSteps => steps.where((s) => s.isDone).length;

  double get progress =>
      steps.isEmpty ? (isDone ? 1 : 0) : completedSteps / steps.length;

  String get statusLabel {
    switch (normalizedStatus) {
      case 'running':
      case 'in_progress':
        return '진행 중';
      case 'done':
      case 'completed':
      case 'complete':
        return '완료';
      case 'cancelled':
      case 'canceled':
        return '취소됨';
      case 'failed':
        return '실패';
      case 'planned':
      case 'pending':
      case 'queued':
        return '계획됨';
      default:
        return status.trim().isEmpty ? '계획됨' : status.trim();
    }
  }

  factory HubBotMission.fromJson(Map<String, dynamic> json) {
    return HubBotMission(
      id: _intOr(json['id'], 0),
      goal:
          _stringOrNull(json['goal']) ??
          _stringOrNull(json['title']) ??
          '',
      status: _stringOrNull(json['status']) ?? 'planned',
      summary: _stringOrNull(json['summary']) ?? '',
      steps: HubBotMissionStep.parseAll(
        json['steps'] ?? json['plan'] ?? json['items'],
      ),
      createdAt: _stringOrNull(json['created_at']) ?? '',
      updatedAt: _stringOrNull(json['updated_at']) ?? '',
    );
  }

  static List<HubBotMission> parseAll(dynamic raw) {
    final out = <HubBotMission>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          out.add(HubBotMission.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return List<HubBotMission>.unmodifiable(out);
  }
}

/// Localized short names for weekday integers (Sun = 0 .. Sat = 6).
const _routineDayLabelsKo = <String>['일', '월', '화', '수', '목', '금', '토'];
const _routineDayLabelsEn = <String>[
  'Sun',
  'Mon',
  'Tue',
  'Wed',
  'Thu',
  'Fri',
  'Sat',
];

/// One recorded execution of a [HubBotRoutine].
///
/// Mirrors the shared `hubbot_routine_runs` contract so the mobile card can show
/// "when / what happened / was the user notified" without a second request.
class HubBotRoutineRun {
  const HubBotRoutineRun({
    this.id = 0,
    this.routineId = 0,
    this.trigger = 'schedule',
    this.status = 'ok',
    this.notified = false,
    this.actions = const <String>[],
    this.summary = '',
    this.startedAt = 0,
    this.finishedAt = 0,
  });

  final int id;
  final int routineId;

  /// `'schedule'` for autonomous ticks, `'manual'` for "지금 실행".
  final String trigger;

  /// `'ok' | 'silent' | 'error'`.
  final String status;
  final bool notified;
  final List<String> actions;
  final String summary;
  final int startedAt;
  final int finishedAt;

  String get normalizedStatus => status.trim().toLowerCase();

  bool get isError => normalizedStatus == 'error';

  bool get isSilent => normalizedStatus == 'silent';

  bool get isManual => trigger.trim().toLowerCase() == 'manual';

  bool get hasSummary => summary.trim().isNotEmpty;

  /// `수동 · ok · 알림` style one-liner for the routine card history row.
  String historyLabel(bool isKo) {
    final triggerLabel = isManual
        ? (isKo ? '수동' : 'Manual')
        : (isKo ? '예약' : 'Scheduled');
    final statusLabel = switch (normalizedStatus) {
      'ok' => isKo ? '성공' : 'OK',
      'silent' => isKo ? '조용히 넘김' : 'Silent',
      'error' => isKo ? '오류' : 'Error',
      _ => status.trim().isEmpty ? '-' : status.trim(),
    };
    final notifiedLabel = notified
        ? (isKo ? '알림' : 'notified')
        : (isKo ? '무알림' : 'quiet');
    return '$triggerLabel · $statusLabel · $notifiedLabel';
  }

  factory HubBotRoutineRun.fromJson(Map<String, dynamic> json) {
    return HubBotRoutineRun(
      id: _intOr(json['id'], 0),
      routineId: _intOr(json['routine_id'] ?? json['routineId'], 0),
      trigger: _stringOrNull(json['trigger']) ?? 'schedule',
      status: _stringOrNull(json['status']) ?? 'ok',
      notified: _boolOr(json['notified'], false),
      actions: _routineActions(json['actions'] ?? json['actions_json']),
      summary: _stringOrNull(json['summary']) ?? '',
      startedAt: _intOr(json['started_at'] ?? json['startedAt'], 0),
      finishedAt: _intOr(json['finished_at'] ?? json['finishedAt'], 0),
    );
  }

  static List<HubBotRoutineRun> parseAll(dynamic raw) {
    final out = <HubBotRoutineRun>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          out.add(HubBotRoutineRun.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return List<HubBotRoutineRun>.unmodifiable(out);
  }
}

/// A time-scheduled autonomous HubBot routine (`/hubbot/routines`).
///
/// Built on the shared contract consumed by mobile, web and the broker:
/// `schedule_kind` (`interval` | `daily` | `weekly`), `notify_policy`
/// (`changes_only` | `always` | `on_blocker`) and the pre-approval switch
/// `allow_bot_outreach`.
class HubBotRoutine {
  const HubBotRoutine({
    this.id = 0,
    this.title = '',
    this.prompt = '',
    this.scheduleKind = 'interval',
    this.intervalMinutes = 120,
    this.timeOfDay = '09:00',
    this.daysOfWeek = const <int>[],
    this.timezone = 'Asia/Seoul',
    this.notifyPolicy = 'changes_only',
    this.allowBotOutreach = true,
    this.quietHoursStart = '',
    this.quietHoursEnd = '',
    this.enabled = true,
    this.nextRunAt = 0,
    this.lastRunAt = 0,
    this.lastStatus = 'idle',
    this.lastSummary = '',
    this.runCount = 0,
    this.consecutiveFailures = 0,
    this.createdAt = 0,
    this.updatedAt = 0,
    this.recentRuns = const <HubBotRoutineRun>[],
  });

  final int id;
  final String title;
  final String prompt;
  final String scheduleKind;
  final int intervalMinutes;
  final String timeOfDay;
  final List<int> daysOfWeek;
  final String timezone;
  final String notifyPolicy;
  final bool allowBotOutreach;
  final String quietHoursStart;
  final String quietHoursEnd;
  final bool enabled;

  /// Epoch millis; `0` means "not scheduled" (disabled routine).
  final int nextRunAt;
  final int lastRunAt;
  final String lastStatus;
  final String lastSummary;
  final int runCount;
  final int consecutiveFailures;
  final int createdAt;
  final int updatedAt;
  final List<HubBotRoutineRun> recentRuns;

  String get label => title.trim().isNotEmpty ? title.trim() : '루틴 #$id';

  String get normalizedScheduleKind => scheduleKind.trim().toLowerCase();

  String get normalizedLastStatus => lastStatus.trim().toLowerCase();

  bool get isRunning => normalizedLastStatus == 'running';

  bool get hasError => normalizedLastStatus == 'error';

  bool get isWeekly => normalizedScheduleKind == 'weekly';

  bool get isDaily => normalizedScheduleKind == 'daily';

  bool get isInterval => !isWeekly && !isDaily;

  /// `활성` / `일시정지` / `실행 중` / `오류` badge text.
  String statusLabel(bool isKo) {
    if (isRunning) return isKo ? '실행 중' : 'Running';
    if (!enabled) return isKo ? '일시정지' : 'Paused';
    if (hasError) return isKo ? '오류' : 'Error';
    return isKo ? '활성' : 'Active';
  }

  /// `변경 시만` / `항상` / `막힘 시만` notify-policy label.
  String notifyPolicyLabel(bool isKo) {
    return switch (notifyPolicy.trim().toLowerCase()) {
      'always' => isKo ? '항상' : 'Always',
      'on_blocker' => isKo ? '막힘 시만' : 'On blocker',
      _ => isKo ? '변경 시만' : 'Changes only',
    };
  }

  /// Human schedule line, e.g. `2시간마다` / `Every 2h`,
  /// `매일 09:00` / `Daily 09:00`,
  /// `매주 월·수·금 09:00` / `Weekly Mon·Wed·Fri 09:00`.
  String scheduleLabel(bool isKo) {
    final time = timeOfDay.trim().isEmpty ? '09:00' : timeOfDay.trim();
    if (isWeekly) {
      final days = daysOfWeek.where((d) => d >= 0 && d <= 6).toSet().toList()
        ..sort();
      if (days.isEmpty) {
        return isKo ? '매주 $time' : 'Weekly $time';
      }
      final labels = isKo ? _routineDayLabelsKo : _routineDayLabelsEn;
      final joined = days.map((d) => labels[d]).join('·');
      return isKo ? '매주 $joined $time' : 'Weekly $joined $time';
    }
    if (isDaily) {
      return isKo ? '매일 $time' : 'Daily $time';
    }
    final minutes = intervalMinutes <= 0 ? 120 : intervalMinutes;
    if (minutes % 60 == 0) {
      final hours = minutes ~/ 60;
      return isKo ? '$hours시간마다' : 'Every ${hours}h';
    }
    return isKo ? '$minutes분마다' : 'Every ${minutes}m';
  }

  HubBotRoutine copyWith({
    String? title,
    String? prompt,
    String? scheduleKind,
    int? intervalMinutes,
    String? timeOfDay,
    List<int>? daysOfWeek,
    String? timezone,
    String? notifyPolicy,
    bool? allowBotOutreach,
    String? quietHoursStart,
    String? quietHoursEnd,
    bool? enabled,
    int? nextRunAt,
    int? lastRunAt,
    String? lastStatus,
    String? lastSummary,
    int? runCount,
    int? consecutiveFailures,
    int? updatedAt,
    List<HubBotRoutineRun>? recentRuns,
  }) {
    return HubBotRoutine(
      id: id,
      title: title ?? this.title,
      prompt: prompt ?? this.prompt,
      scheduleKind: scheduleKind ?? this.scheduleKind,
      intervalMinutes: intervalMinutes ?? this.intervalMinutes,
      timeOfDay: timeOfDay ?? this.timeOfDay,
      daysOfWeek: daysOfWeek ?? this.daysOfWeek,
      timezone: timezone ?? this.timezone,
      notifyPolicy: notifyPolicy ?? this.notifyPolicy,
      allowBotOutreach: allowBotOutreach ?? this.allowBotOutreach,
      quietHoursStart: quietHoursStart ?? this.quietHoursStart,
      quietHoursEnd: quietHoursEnd ?? this.quietHoursEnd,
      enabled: enabled ?? this.enabled,
      nextRunAt: nextRunAt ?? this.nextRunAt,
      lastRunAt: lastRunAt ?? this.lastRunAt,
      lastStatus: lastStatus ?? this.lastStatus,
      lastSummary: lastSummary ?? this.lastSummary,
      runCount: runCount ?? this.runCount,
      consecutiveFailures: consecutiveFailures ?? this.consecutiveFailures,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      recentRuns: recentRuns ?? this.recentRuns,
    );
  }

  factory HubBotRoutine.fromJson(Map<String, dynamic> json) {
    final rawDays = json['days_of_week'] ?? json['daysOfWeek'];
    return HubBotRoutine(
      id: _intOr(json['id'], 0),
      title: _stringOrNull(json['title']) ?? '',
      prompt: _stringOrNull(json['prompt']) ?? '',
      scheduleKind: _stringOrNull(json['schedule_kind']) ?? 'interval',
      intervalMinutes: _intOr(json['interval_minutes'], 120),
      timeOfDay: _stringOrNull(json['time_of_day']) ?? '09:00',
      daysOfWeek: _routineDays(rawDays),
      timezone: _stringOrNull(json['timezone']) ?? 'Asia/Seoul',
      notifyPolicy: _stringOrNull(json['notify_policy']) ?? 'changes_only',
      allowBotOutreach: _boolOr(json['allow_bot_outreach'], true),
      quietHoursStart: _stringOrNull(json['quiet_hours_start']) ?? '',
      quietHoursEnd: _stringOrNull(json['quiet_hours_end']) ?? '',
      enabled: _boolOr(json['enabled'], true),
      nextRunAt: _intOr(json['next_run_at'], 0),
      lastRunAt: _intOr(json['last_run_at'], 0),
      lastStatus: _stringOrNull(json['last_status']) ?? 'idle',
      lastSummary: _stringOrNull(json['last_summary']) ?? '',
      runCount: _intOr(json['run_count'], 0),
      consecutiveFailures: _intOr(json['consecutive_failures'], 0),
      createdAt: _intOr(json['created_at'], 0),
      updatedAt: _intOr(json['updated_at'], 0),
      recentRuns: HubBotRoutineRun.parseAll(
        json['recent_runs'] ?? json['runs'],
      ),
    );
  }

  static List<HubBotRoutine> parseAll(dynamic raw) {
    final out = <HubBotRoutine>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          out.add(HubBotRoutine.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return List<HubBotRoutine>.unmodifiable(out);
  }
}

/// Reads a routine `days_of_week` payload (ints, numeric strings or names).
List<int> _routineDays(dynamic raw) {
  final out = <int>{};
  void addValue(dynamic value) {
    if (value == null) return;
    if (value is int) {
      if (value >= 0 && value <= 6) out.add(value);
      return;
    }
    if (value is num) return addValue(value.toInt());
    final text = value.toString().trim().toLowerCase();
    if (text.isEmpty) return;
    final asInt = int.tryParse(text);
    if (asInt != null) return addValue(asInt);
    const names = <String, int>{
      'sun': 0,
      'sunday': 0,
      '일': 0,
      'mon': 1,
      'monday': 1,
      '월': 1,
      'tue': 2,
      'tues': 2,
      'tuesday': 2,
      '화': 2,
      'wed': 3,
      'wednesday': 3,
      '수': 3,
      'thu': 4,
      'thur': 4,
      'thurs': 4,
      'thursday': 4,
      '목': 4,
      'fri': 5,
      'friday': 5,
      '금': 5,
      'sat': 6,
      'saturday': 6,
      '토': 6,
    };
    final resolved = names[text];
    if (resolved != null) out.add(resolved);
  }

  if (raw is List) {
    for (final item in raw) {
      addValue(item);
    }
  } else if (raw is String) {
    for (final part in raw.split(',')) {
      addValue(part);
    }
  } else {
    addValue(raw);
  }
  final sorted = out.toList()..sort();
  return List<int>.unmodifiable(sorted);
}

/// Normalizes routine `actions` (list of names or of action objects).
List<String> _routineActions(dynamic raw) {
  final out = <String>[];
  dynamic source = raw;
  if (raw is String) {
    final text = raw.trim();
    if (text.isEmpty) return const <String>[];
    try {
      source = jsonDecode(text);
    } catch (_) {
      return List<String>.unmodifiable([text]);
    }
  }
  if (source is List) {
    for (final item in source) {
      if (item is Map) {
        final label =
            _stringOrNull(item['action']) ??
            _stringOrNull(item['tool']) ??
            _stringOrNull(item['name']);
        if (label != null) out.add(label);
        continue;
      }
      final text = item?.toString().trim() ?? '';
      if (text.isNotEmpty) out.add(text);
    }
  }
  return List<String>.unmodifiable(out);
}

class HubSnapshot {
  const HubSnapshot({
    required this.peers,
    required this.recentMessages,
    required this.rooms,
    required this.tasks,
    required this.taskCounts,
    required this.autoTaskEnabled,
    this.approvals = const [],
    this.pendingApprovalsCount = 0,
    this.hubbot,
  });

  final List<PeerInfo> peers;
  final List<ChatMessage> recentMessages;
  final List<ChatRoomInfo> rooms;
  final List<TaskItem> tasks;
  final Map<String, int> taskCounts;
  final bool autoTaskEnabled;
  final List<HumanApproval> approvals;
  final int pendingApprovalsCount;

  /// Built-in HubBot descriptor. `null` on older hubs that omit `hubbot`.
  final HubBotInfo? hubbot;

  factory HubSnapshot.fromJson(Map<String, dynamic> json) {
    final rawPeers = (json['peers'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(PeerInfo.fromJson)
        .toList();
    final hostsById = <String, PeerInfo>{
      for (final p in rawPeers)
        if (p.hostAgents.isNotEmpty) p.id: p,
    };
    final peers = rawPeers.map((p) {
      if (p.hostId != null && p.agentId != null) {
        final meta = hostsById[p.hostId]?.hostAgents[p.agentId];
        if (meta != null) {
          return p.withResolvedHostAgent(meta);
        }
      }
      return p;
    }).toList();
    final recentMessages = (json['recent_messages'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(ChatMessage.fromJson)
        .toList();
    final rooms = (json['rooms'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(ChatRoomInfo.fromJson)
        .toList();
    final tasks = (json['tasks'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(TaskItem.fromJson)
        .toList();
    final rawCounts = json['task_counts'];
    final taskCounts = <String, int>{};
    if (rawCounts is Map) {
      for (final entry in rawCounts.entries) {
        taskCounts[entry.key.toString()] = (entry.value as num?)?.toInt() ?? 0;
      }
    }
    final approvals = (json['approvals'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(HumanApproval.fromJson)
        .toList();
    final pendingFromJson = (json['pending_approvals_count'] as num?)?.toInt();
    final rawHubBot = json['hubbot'];
    return HubSnapshot(
      peers: peers,
      recentMessages: recentMessages,
      rooms: rooms,
      tasks: tasks,
      taskCounts: taskCounts,
      autoTaskEnabled: json['auto_task_enabled'] == true,
      approvals: approvals,
      pendingApprovalsCount:
          pendingFromJson ?? approvals.where((a) => a.isPending).length,
      hubbot: rawHubBot is Map<String, dynamic>
          ? HubBotInfo.fromJson(rawHubBot)
          : null,
    );
  }
}

class MessagePage {
  const MessagePage({
    required this.messages,
    required this.hasMore,
    this.nextBeforeId,
  });

  final List<ChatMessage> messages;
  final bool hasMore;
  final int? nextBeforeId;
}

class SseEvent {
  const SseEvent({required this.event, required this.data});
  final String event;
  final String data;

  Map<String, dynamic>? get jsonData {
    try {
      final decoded = jsonDecode(data);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }
}

/// Latest GitHub release published for the project, as reported by the hub
/// (`GET /api/version` → `latest_release`). All fields are optional because the
/// hub may have no network access to GitHub or the release may be missing.
class ReleaseInfo {
  const ReleaseInfo({
    this.version = '',
    this.tag = '',
    this.htmlUrl,
    this.apkUrl,
    this.publishedAt,
    this.notes,
  });

  final String version;
  final String tag;
  final String? htmlUrl;
  final String? apkUrl;
  final String? publishedAt;
  final String? notes;

  /// Display label: prefers a non-empty `version`, then falls back to `tag`.
  String get label {
    final v = version.trim();
    if (v.isNotEmpty) return v;
    final t = tag.trim();
    if (t.isNotEmpty) return t;
    return '';
  }

  /// Best URL to open for download: APK asset first, release page second.
  String? get downloadUrl {
    final apk = apkUrl?.trim() ?? '';
    if (apk.isNotEmpty) return apk;
    final html = htmlUrl?.trim() ?? '';
    if (html.isNotEmpty) return html;
    return null;
  }

  factory ReleaseInfo.fromJson(Map<String, dynamic> json) => ReleaseInfo(
    version: _stringOrNull(json['version']) ?? '',
    tag: _stringOrNull(json['tag']) ?? '',
    htmlUrl: _stringOrNull(json['html_url']),
    apkUrl: _stringOrNull(json['apk_url']),
    publishedAt: _stringOrNull(json['published_at']),
    notes: _stringOrNull(json['notes']),
  );
}

/// Snapshot of `GET /api/version` on the hub. Mirrors the server contract
/// field-for-field so the UI can reason about app/server update parity.
///
/// Every field tolerates absence or wrong type so an older hub that does not
/// implement the endpoint never crashes the app (it simply reads as
/// "unknown / up to date").
class VersionInfo {
  const VersionInfo({
    this.serverVersion = '',
    this.appVersion = '',
    this.repo = '',
    this.latestRelease,
    this.checkedAt,
    this.checkError,
    this.serverUpdateAvailable = false,
    this.appUpdateAvailable = false,
    this.versionMismatch = false,
    this.updateAvailable = false,
    this.deployMode = '',
    this.selfUpdateEnabled = false,
    this.updateCommand = '',
    this.updating = false,
  });

  final String serverVersion;
  final String appVersion;
  final String repo;
  final ReleaseInfo? latestRelease;
  final String? checkedAt;
  final String? checkError;
  final bool serverUpdateAvailable;
  final bool appUpdateAvailable;
  final bool versionMismatch;
  final bool updateAvailable;
  final String deployMode;
  final bool selfUpdateEnabled;
  final String updateCommand;
  final bool updating;

  factory VersionInfo.fromJson(Map<String, dynamic> json) {
    final rawRelease = json['latest_release'];
    return VersionInfo(
      serverVersion: _stringOrNull(json['server_version']) ?? '',
      appVersion: _stringOrNull(json['app_version']) ?? '',
      repo: _stringOrNull(json['repo']) ?? '',
      latestRelease: rawRelease is Map<String, dynamic>
          ? ReleaseInfo.fromJson(rawRelease)
          : null,
      checkedAt: _stringOrNull(json['checked_at']),
      checkError: _stringOrNull(json['check_error']),
      serverUpdateAvailable: json['server_update_available'] == true,
      appUpdateAvailable: json['app_update_available'] == true,
      versionMismatch: json['version_mismatch'] == true,
      updateAvailable: json['update_available'] == true,
      deployMode: _stringOrNull(json['deploy_mode']) ?? '',
      selfUpdateEnabled: json['self_update_enabled'] == true,
      updateCommand: _stringOrNull(json['update_command']) ?? '',
      updating: json['updating'] == true,
    );
  }
}

/// Result of `POST /api/system/update`. On failure the hub answers with a JSON
/// body shaped `{ok: false, error, message, update_command}` and a 4xx status;
/// we surface that as a normal `ok: false` result instead of throwing so the
/// UI can show the manual command fallback.
class ServerUpdateResult {
  const ServerUpdateResult({
    required this.ok,
    this.status = '',
    this.message = '',
    this.output = '',
    this.updateCommand = '',
    this.error,
  });

  final bool ok;
  final String status;
  final String message;
  final String output;
  final String updateCommand;
  final String? error;

  factory ServerUpdateResult.fromJson(Map<String, dynamic> json, {bool? ok}) =>
      ServerUpdateResult(
        ok: ok ?? json['ok'] == true,
        status: _stringOrNull(json['status']) ?? '',
        message: _stringOrNull(json['message']) ?? '',
        output: _stringOrNull(json['output']) ?? '',
        updateCommand: _stringOrNull(json['update_command']) ?? '',
        error: _stringOrNull(json['error']),
      );
}

/// Result of `POST /api/peers/<id>/update`. Remote-bridge updates report a
/// queued/updating lifecycle, while bot-chat updates may also carry the room
/// and message used to ask the bot.
class PeerUpdateResult {
  const PeerUpdateResult({
    required this.ok,
    this.mode = '',
    this.status = '',
    this.detail,
    this.targetId,
    this.roomId,
    this.messageId,
  });

  final bool ok;
  final String mode;
  final String status;
  final String? detail;
  final String? targetId;
  final String? roomId;
  final int? messageId;

  factory PeerUpdateResult.fromJson(Map<String, dynamic> json, {bool? ok}) {
    final rawMessageId = json['message_id'];
    final messageId = rawMessageId is num
        ? rawMessageId.toInt()
        : int.tryParse((rawMessageId ?? '').toString());
    return PeerUpdateResult(
      ok: ok ?? json['ok'] == true,
      mode: _stringOrNull(json['mode']) ?? '',
      status: _stringOrNull(json['status']) ?? '',
      detail: _stringOrNull(json['detail'] ?? json['message']),
      targetId:
          _stringOrNull(json['target_id']) ?? _stringOrNull(json['peer_id']),
      roomId: _stringOrNull(json['room_id']),
      messageId: messageId,
    );
  }
}

/// Result of `POST /peers/<id>/reconnect` (with `/api/peers/<id>/reconnect`
/// fallback on 404/405). Used for one-tap backend connection probes (`probe`)
/// and bridge process restarts (`restart`).
class PeerReconnectResult {
  const PeerReconnectResult({
    required this.ok,
    this.targetId,
    this.mode = 'probe',
    this.deliveredVia,
    this.error,
  });

  final bool ok;
  final String? targetId;
  final String mode;
  final String? deliveredVia;
  final String? error;

  factory PeerReconnectResult.fromJson(
    Map<String, dynamic> json, {
    bool? ok,
    String? fallbackTargetId,
    String fallbackMode = 'probe',
  }) {
    return PeerReconnectResult(
      ok: ok ?? json['ok'] == true,
      targetId:
          _stringOrNull(json['target_id']) ??
          _stringOrNull(json['peer_id']) ??
          fallbackTargetId,
      mode: _stringOrNull(json['mode']) ?? fallbackMode,
      deliveredVia: _stringOrNull(json['delivered_via']),
      error: _stringOrNull(json['error'] ?? json['message'] ?? json['detail']),
    );
  }
}

const Object _telephonyCopySentinel = Object();

/// Telephony bridge configuration returned by `GET /api/telephony/config`.
///
/// [revealedSecret] is intentionally ephemeral: it is populated only by a
/// save/rotate response or an explicit reveal request and is never expected
/// to be present in ordinary GET responses.
class TelephonyConfig {
  const TelephonyConfig({
    this.enabled = false,
    this.configured = false,
    this.hasSecret = false,
    this.secretMasked = '',
    this.secretSource = '',
    this.webhookUrl = '',
    this.mcpUrl = '',
    this.defaultPeerId = '',
    this.maxPerHour = 60,
    this.allowedNumbers = const <String>[],
    this.mcpAllowedHostsConfigured = false,
    this.deliveriesLastHour = 0,
    this.updatedAt = '',
    this.revealedSecret,
  });

  const TelephonyConfig.empty() : this();

  final bool enabled;
  final bool configured;
  final bool hasSecret;
  final String secretMasked;
  final String secretSource;
  final String webhookUrl;
  final String mcpUrl;
  final String defaultPeerId;
  final int maxPerHour;
  final List<String> allowedNumbers;
  final bool mcpAllowedHostsConfigured;
  final int deliveriesLastHour;
  final String updatedAt;
  final String? revealedSecret;

  TelephonyConfig copyWith({
    bool? enabled,
    bool? configured,
    bool? hasSecret,
    String? secretMasked,
    String? secretSource,
    String? webhookUrl,
    String? mcpUrl,
    String? defaultPeerId,
    int? maxPerHour,
    List<String>? allowedNumbers,
    bool? mcpAllowedHostsConfigured,
    int? deliveriesLastHour,
    String? updatedAt,
    Object? revealedSecret = _telephonyCopySentinel,
  }) {
    return TelephonyConfig(
      enabled: enabled ?? this.enabled,
      configured: configured ?? this.configured,
      hasSecret: hasSecret ?? this.hasSecret,
      secretMasked: secretMasked ?? this.secretMasked,
      secretSource: secretSource ?? this.secretSource,
      webhookUrl: webhookUrl ?? this.webhookUrl,
      mcpUrl: mcpUrl ?? this.mcpUrl,
      defaultPeerId: defaultPeerId ?? this.defaultPeerId,
      maxPerHour: maxPerHour ?? this.maxPerHour,
      allowedNumbers: allowedNumbers ?? this.allowedNumbers,
      mcpAllowedHostsConfigured:
          mcpAllowedHostsConfigured ?? this.mcpAllowedHostsConfigured,
      deliveriesLastHour: deliveriesLastHour ?? this.deliveriesLastHour,
      updatedAt: updatedAt ?? this.updatedAt,
      revealedSecret: identical(revealedSecret, _telephonyCopySentinel)
          ? this.revealedSecret
          : revealedSecret as String?,
    );
  }

  factory TelephonyConfig.fromJson(Map<String, dynamic> json) {
    int parseInt(dynamic raw, int fallback) {
      if (raw is num) return raw.toInt();
      return int.tryParse((raw ?? '').toString()) ?? fallback;
    }

    final rawAllowed = json['allowed_numbers'];
    var allowedNumbers = const <String>[];
    if (rawAllowed is List) {
      allowedNumbers = rawAllowed
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    } else if (rawAllowed is String && rawAllowed.trim().isNotEmpty) {
      allowedNumbers = rawAllowed
          .split(RegExp(r'[\s,]+'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    }

    return TelephonyConfig(
      enabled: json['enabled'] == true,
      configured: json['configured'] == true,
      hasSecret: json['has_secret'] == true,
      secretMasked: _stringOrNull(json['secret_masked']) ?? '',
      secretSource: _stringOrNull(json['secret_source']) ?? '',
      webhookUrl: _stringOrNull(json['webhook_url']) ?? '',
      mcpUrl: _stringOrNull(json['mcp_url']) ?? '',
      defaultPeerId: _stringOrNull(json['default_peer_id']) ?? '',
      maxPerHour: parseInt(json['max_per_hour'], 60),
      allowedNumbers: allowedNumbers,
      mcpAllowedHostsConfigured: json['mcp_allowed_hosts_configured'] == true,
      deliveriesLastHour: parseInt(json['deliveries_last_hour'], 0),
      updatedAt: _stringOrNull(json['updated_at']) ?? '',
      revealedSecret: _stringOrNull(json['webhook_secret']),
    );
  }
}

/// Voice STT & TTS capability returned by `GET /api/voice/config`.
class VoiceSttConfig {
  const VoiceSttConfig({
    this.provider = 'none',
    this.directSttEnabled = false,
    this.directProvider = 'deepgram',
    this.directApiKeySet = false,
    this.directApiKeyHint = '',
    this.directModel = 'nova-3',
    this.ttsProvider = 'device',
    this.ttsEnabled = false,
    this.ttsApiKeySet = false,
    this.ttsApiKeyHint = '',
    this.ttsReusingSttKey = false,
    this.ttsModel = '',
    this.ttsVoice = '',
    this.livekitEnabled = false,
    this.workerOnline = false,
    this.url = '',
    this.model = 'deepgram/nova-3',
    this.language = 'ko',
    this.agentName = 'peers-stt',
    this.apiKeySet = false,
    this.apiSecretSet = false,
    this.apiKeyHint = '',
    this.source = 'none',
  });

  final String
  provider; // 'deepgram' | 'elevenlabs' | 'openai' | 'groq' | 'livekit' | 'none'
  final bool directSttEnabled;
  final String directProvider; // 'deepgram' | 'elevenlabs' | 'openai' | 'groq'
  final bool directApiKeySet;
  final String directApiKeyHint;
  final String directModel;
  final String
  ttsProvider; // 'device' | 'openai' | 'elevenlabs' | 'google' | 'deepgram'
  final bool ttsEnabled;
  final bool ttsApiKeySet;
  final String ttsApiKeyHint;
  final bool ttsReusingSttKey;
  final String ttsModel;
  final String ttsVoice;
  final bool livekitEnabled;
  final bool workerOnline;
  final String url;
  final String model;
  final String language;
  final String agentName;
  final bool apiKeySet;
  final bool apiSecretSet;
  final String apiKeyHint;
  final String source;

  bool get hasCloudStt => directSttEnabled || livekitEnabled;

  String get shortLabel {
    final p = provider != 'none'
        ? provider
        : (directSttEnabled
              ? directProvider
              : (livekitEnabled ? 'livekit' : 'none'));
    switch (p) {
      case 'deepgram':
        return 'Nova-3';
      case 'elevenlabs':
        return 'Scribe';
      case 'groq':
        return 'Groq';
      case 'openai':
        return 'Whisper';
      case 'livekit':
        final m = model.toLowerCase();
        if (m.startsWith('elevenlabs/') || m.startsWith('scribe_')) {
          return 'Scribe';
        }
        return 'Nova-3';
      default:
        return '기본';
    }
  }

  String get ttsShortLabel {
    switch (ttsProvider) {
      case 'openai':
        return 'OpenAI TTS';
      case 'elevenlabs':
        return 'ElevenLabs';
      case 'google':
        return 'Google TTS';
      case 'deepgram':
        return 'Deepgram Aura';
      default:
        return '내장 TTS';
    }
  }

  factory VoiceSttConfig.fromJson(Map<String, dynamic> json) {
    final directEnabled = json['direct_stt_enabled'] == true;
    final lkEnabled = json['livekit_enabled'] == true;
    final directProv = _stringOrNull(json['direct_provider']) ?? 'deepgram';
    final rawProv = _stringOrNull(json['provider']);
    final resolvedProv =
        rawProv ??
        (directEnabled ? directProv : (lkEnabled ? 'livekit' : 'none'));
    return VoiceSttConfig(
      provider: resolvedProv,
      directSttEnabled: directEnabled,
      directProvider: directProv,
      directApiKeySet: json['direct_api_key_set'] == true,
      directApiKeyHint: _stringOrNull(json['direct_api_key_hint']) ?? '',
      directModel: _stringOrNull(json['direct_model']) ?? 'nova-3',
      ttsProvider: _stringOrNull(json['tts_provider']) ?? 'device',
      ttsEnabled: json['tts_enabled'] == true,
      ttsApiKeySet: json['tts_api_key_set'] == true,
      ttsApiKeyHint: _stringOrNull(json['tts_api_key_hint']) ?? '',
      ttsReusingSttKey: json['tts_reusing_stt_key'] == true,
      ttsModel: _stringOrNull(json['tts_model']) ?? '',
      ttsVoice: _stringOrNull(json['tts_voice']) ?? '',
      livekitEnabled: lkEnabled,
      workerOnline: json['worker_online'] == true,
      url: _stringOrNull(json['url']) ?? '',
      model: _stringOrNull(json['model']) ?? 'deepgram/nova-3',
      language: _stringOrNull(json['language']) ?? 'ko',
      agentName: _stringOrNull(json['agent_name']) ?? 'peers-stt',
      apiKeySet: json['api_key_set'] == true,
      apiSecretSet: json['api_secret_set'] == true,
      apiKeyHint: _stringOrNull(json['api_key_hint']) ?? '',
      source: _stringOrNull(json['source']) ?? 'none',
    );
  }
}

/// Diagnostic result returned by `POST /api/voice/test`.
class VoiceTestResult {
  const VoiceTestResult({
    required this.ok,
    this.serverAuthOk = false,
    this.workerOnline = false,
    this.provider = '',
    this.latencyMs = 0,
    this.agentName = 'peers-stt',
    this.model = 'deepgram/nova-3',
    this.detail = '',
  });

  final bool ok;
  final bool serverAuthOk;
  final bool workerOnline;
  final String provider;
  final int latencyMs;
  final String agentName;
  final String model;
  final String detail;

  factory VoiceTestResult.fromJson(Map<String, dynamic> json) =>
      VoiceTestResult(
        ok: json['ok'] == true,
        serverAuthOk: json['server_auth_ok'] == true,
        workerOnline: json['worker_online'] == true,
        provider: _stringOrNull(json['provider']) ?? '',
        latencyMs: (json['latency_ms'] as num?)?.toInt() ?? 0,
        agentName: _stringOrNull(json['agent_name']) ?? 'peers-stt',
        model: _stringOrNull(json['model']) ?? 'deepgram/nova-3',
        detail: _stringOrNull(json['detail']) ?? '',
      );
}

/// Short-lived LiveKit JWT token returned by `POST /api/voice/token`.
class LiveKitVoiceToken {
  const LiveKitVoiceToken({
    required this.url,
    required this.token,
    required this.room,
    this.model = 'deepgram/nova-3',
    this.language = 'ko',
  });

  final String url;
  final String token;
  final String room;
  final String model;
  final String language;

  factory LiveKitVoiceToken.fromJson(Map<String, dynamic> json) =>
      LiveKitVoiceToken(
        url: _stringOrNull(json['url']) ?? '',
        token: _stringOrNull(json['token']) ?? '',
        room: _stringOrNull(json['room']) ?? '',
        model: _stringOrNull(json['model']) ?? 'deepgram/nova-3',
        language: _stringOrNull(json['language']) ?? 'ko',
      );
}

/// A selectable TTS / call voice entry from `GET /api/voice/voices`.
class VoiceOption {
  const VoiceOption({
    required this.id,
    required this.name,
    this.labelKo = '',
    this.labelEn = '',
    this.category = 'preset',
    this.gender,
    this.previewUrl,
  });

  final String id;
  final String name;
  final String labelKo;
  final String labelEn;
  final String category;
  final String? gender;
  final String? previewUrl;

  String displayLabel({bool isEnglish = false}) {
    final primary = isEnglish ? labelEn.trim() : labelKo.trim();
    if (primary.isNotEmpty) return primary;
    final secondary = isEnglish ? labelKo.trim() : labelEn.trim();
    if (secondary.isNotEmpty) return secondary;
    return name.trim().isNotEmpty ? name.trim() : id;
  }

  factory VoiceOption.fromJson(Map<String, dynamic> json) => VoiceOption(
    id: _stringOrNull(json['id']) ?? '',
    name: _stringOrNull(json['name']) ?? '',
    labelKo: _stringOrNull(json['label_ko']) ?? '',
    labelEn: _stringOrNull(json['label_en']) ?? '',
    category: _stringOrNull(json['category']) ?? 'preset',
    gender: _stringOrNull(json['gender']),
    previewUrl: _stringOrNull(json['preview_url']),
  );
}

/// Catalog of preset and custom TTS voices returned by `GET /api/voice/voices`.
class VoiceCatalog {
  const VoiceCatalog({
    this.provider = 'device',
    this.ttsEnabled = false,
    this.presets = const [],
    this.customVoices = const [],
    this.libraryError,
  });

  final String provider;
  final bool ttsEnabled;
  final List<VoiceOption> presets;
  final List<VoiceOption> customVoices;
  final String? libraryError;

  List<VoiceOption> get allVoices {
    final seen = <String>{};
    final out = <VoiceOption>[];
    for (final v in [...presets, ...customVoices]) {
      if (v.id.isNotEmpty && seen.add(v.id)) {
        out.add(v);
      }
    }
    return out;
  }

  factory VoiceCatalog.fromJson(Map<String, dynamic> json) {
    List<VoiceOption> parseList(dynamic raw) {
      if (raw is! List) return const [];
      return raw
          .whereType<Map<String, dynamic>>()
          .map(VoiceOption.fromJson)
          .where((v) => v.id.isNotEmpty)
          .toList();
    }

    return VoiceCatalog(
      provider: _stringOrNull(json['provider']) ?? 'device',
      ttsEnabled: json['tts_enabled'] == true,
      presets: parseList(json['presets']),
      customVoices: parseList(json['custom_voices']),
      libraryError: _stringOrNull(json['library_error']),
    );
  }
}

/// Voice call session token returned by `POST /api/voice/call/token`.
class VoiceCallToken {
  const VoiceCallToken({
    this.mode = 'turn',
    this.livekitEnabled = false,
    this.workerOnline = false,
    this.ttsEnabled = false,
    this.url = '',
    this.token = '',
    this.room = '',
    this.identity = '',
    this.peerId = '',
    this.peerLabel = '',
    this.humanId = '',
    this.chatRoomId = '',
    this.voiceId = '',
    this.voiceLabel = '',
    this.voiceProvider = 'device',
    this.language = 'ko',
    this.expiresAt,
  });

  final String mode; // 'livekit' | 'turn'
  final bool livekitEnabled;
  final bool workerOnline;
  final bool ttsEnabled;
  final String url;
  final String token;
  final String room;
  final String identity;
  final String peerId;
  final String peerLabel;
  final String humanId;
  final String chatRoomId;
  final String voiceId;
  final String voiceLabel;
  final String voiceProvider;
  final String language;
  final String? expiresAt;

  bool get isLiveKit =>
      mode == 'livekit' &&
      livekitEnabled &&
      url.trim().isNotEmpty &&
      token.trim().isNotEmpty;

  factory VoiceCallToken.fromJson(Map<String, dynamic> json) => VoiceCallToken(
    mode: _stringOrNull(json['mode']) ?? 'turn',
    livekitEnabled: json['livekit_enabled'] == true,
    workerOnline: json['worker_online'] == true,
    ttsEnabled: json['tts_enabled'] == true,
    url: _stringOrNull(json['url']) ?? '',
    token: _stringOrNull(json['token']) ?? '',
    room: _stringOrNull(json['room']) ?? '',
    identity: _stringOrNull(json['identity']) ?? '',
    peerId: _stringOrNull(json['peer_id']) ?? '',
    peerLabel: _stringOrNull(json['peer_label']) ?? '',
    humanId: _stringOrNull(json['human_id']) ?? '',
    chatRoomId: _stringOrNull(json['chat_room_id']) ?? '',
    voiceId: _stringOrNull(json['voice_id']) ?? '',
    voiceLabel: _stringOrNull(json['voice_label']) ?? '',
    voiceProvider: _stringOrNull(json['voice_provider']) ?? 'device',
    language: _stringOrNull(json['language']) ?? 'ko',
    expiresAt: _stringOrNull(json['expires_at']),
  );
}

/// Reads `value` as a non-empty string, or `null` when it is absent/blank.
///
/// Numeric versions like `2` from a sloppy JSON encoder are stringified rather
/// than dropped, but `null` and `''` both normalize to `null` so nullable
/// fields (e.g. `check_error`) behave as "not set".
String? _stringOrNull(dynamic value) {
  if (value == null) return null;
  final s = value.toString().trim();
  return s.isEmpty ? null : s;
}

/// Defensive string-list parsing for optional string arrays.
List<String> _stringList(dynamic value) {
  if (value is List) {
    final out = <String>[];
    for (final item in value) {
      if (item == null) continue;
      final s = item.toString().trim();
      if (s.isNotEmpty) out.add(s);
    }
    return List<String>.unmodifiable(out);
  }
  if (value is String) {
    final parts = value
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    return List<String>.unmodifiable(parts);
  }
  return const <String>[];
}

/// Epoch-millis parsing that also accepts ISO-8601 timestamps.
int? _epochOrNull(dynamic value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    final asInt = int.tryParse(trimmed);
    if (asInt != null) return asInt;
    final parsed = DateTime.tryParse(trimmed);
    if (parsed != null) return parsed.millisecondsSinceEpoch;
  }
  return null;
}

/// Defensive double parsing that never throws on garbage hub payloads.
double _doubleOr(dynamic value, double fallback) {
  if (value is double) return value;
  if (value is num) return value.toDouble();
  if (value is String) {
    final parsed = double.tryParse(value.trim());
    if (parsed != null) return parsed;
  }
  return fallback;
}

/// Defensive bool parsing that never throws on garbage hub payloads.
///
/// SQLite-backed broker fields arrive as `1`/`0`, `'true'`/`'false'` or real
/// booleans depending on the encoder, so all of them normalize here.
bool _boolOr(dynamic value, bool fallback) {
  if (value == null) return fallback;
  if (value is bool) return value;
  if (value is num) return value != 0;
  final text = value.toString().trim().toLowerCase();
  if (text.isEmpty) return fallback;
  if (text == 'true' || text == '1' || text == 'yes' || text == 'on') {
    return true;
  }
  if (text == 'false' || text == '0' || text == 'no' || text == 'off') {
    return false;
  }
  return fallback;
}

/// Defensive int parsing that never throws on garbage hub payloads.
int _intOr(dynamic value, int fallback) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) {
    final parsed = int.tryParse(value.trim());
    if (parsed != null) return parsed;
    final asNum = num.tryParse(value.trim());
    if (asNum != null) return asNum.toInt();
  }
  return fallback;
}
