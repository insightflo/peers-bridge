import 'dart:convert';

class HubProfile {
  const HubProfile({
    required this.id,
    required this.name,
    required this.url,
    required this.token,
    this.addedAt,
  });

  final String id;
  final String name;
  final String url;
  final String token;
  final String? addedAt;

  HubProfile copyWith({
    String? id,
    String? name,
    String? url,
    String? token,
    String? addedAt,
  }) {
    return HubProfile(
      id: id ?? this.id,
      name: name ?? this.name,
      url: url ?? this.url,
      token: token ?? this.token,
      addedAt: addedAt ?? this.addedAt,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'token': token,
    'addedAt': addedAt,
  };

  factory HubProfile.fromJson(Map<String, dynamic> json) => HubProfile(
    id: (json['id'] ?? '').toString(),
    name: (json['name'] ?? 'peers-bridge').toString(),
    url: (json['url'] ?? '').toString(),
    token: (json['token'] ?? '').toString(),
    addedAt: json['addedAt']?.toString(),
  );
}

class PeerInfo {
  const PeerInfo({
    required this.id,
    this.alias,
    this.displayName,
    this.agentName,
    this.hostAlias,
    this.role,
    this.kind,
    required this.status,
    this.activity = 'idle',
    this.activityDetail = '',
    this.summary = '',
    this.hostId,
    this.agentId,
    this.muted = false,
    this.undeliveredCount = 0,
    this.lastSeen,
  });

  final String id;
  final String? alias;
  final String? displayName;
  final String? agentName;
  final String? hostAlias;
  final String? role;
  final String? kind;
  final String status;
  final String activity;
  final String activityDetail;
  final String summary;
  final String? hostId;
  final String? agentId;
  final bool muted;
  final int undeliveredCount;
  final String? lastSeen;

  bool get isOnline => status.toLowerCase() == 'online';
  bool get isHuman => (role ?? '').toLowerCase() == 'human';
  bool get isHost => (kind ?? '').toLowerCase() == 'openbot-host';
  bool get isWorking => activity == 'working';
  bool get isWaiting => activity == 'waiting';

  String get label {
    final dn = displayName?.trim() ?? '';
    if (dn.isNotEmpty) return dn;
    final an = agentName?.trim() ?? '';
    if (an.isNotEmpty) return an;
    final al = alias?.trim() ?? '';
    if (al.isNotEmpty) return al;
    return id;
  }

  factory PeerInfo.fromJson(Map<String, dynamic> json) => PeerInfo(
    id: (json['id'] ?? '').toString(),
    alias: json['alias']?.toString(),
    displayName: json['display_name']?.toString(),
    agentName: json['agent_name']?.toString(),
    hostAlias: json['host_alias']?.toString(),
    role: json['role']?.toString(),
    kind: json['kind']?.toString(),
    status: (json['status'] ?? 'offline').toString(),
    activity: (json['activity'] ?? 'idle').toString(),
    activityDetail: (json['activity_detail'] ?? '').toString(),
    summary: (json['summary'] ?? '').toString(),
    hostId: json['host_id']?.toString(),
    agentId: json['agent_id']?.toString(),
    muted: json['muted'] == true || json['muted'] == 1,
    undeliveredCount: (json['undelivered_count'] as num?)?.toInt() ?? 0,
    lastSeen: json['last_seen']?.toString(),
  );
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

  bool get isImage => mime.toLowerCase().startsWith('image/');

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
    this.deliveredAt,
    this.roomId,
    this.replyToId,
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
  final String? deliveredAt;
  final String? roomId;
  final int? replyToId;
  final List<MessageAttachment> attachments;

  String get senderLabel {
    final dn = fromDisplayName?.trim() ?? '';
    if (dn.isNotEmpty) return dn;
    final al = fromAlias?.trim() ?? '';
    if (al.isNotEmpty) return al;
    return fromId;
  }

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
    return ChatMessage(
      id: (json['id'] as num?)?.toInt() ?? 0,
      fromId: (json['from_id'] ?? '').toString(),
      toId: (json['to_id'] ?? '').toString(),
      fromAlias: json['from_alias']?.toString(),
      fromDisplayName: json['from_display_name']?.toString(),
      toAlias: json['to_alias']?.toString(),
      text: (json['text'] ?? '').toString(),
      sentAt: (json['sent_at'] ?? '').toString(),
      deliveredAt: json['delivered_at']?.toString(),
      roomId: json['room_id']?.toString(),
      replyToId: (json['reply_to_id'] as num?)?.toInt(),
      attachments: atts,
    );
  }
}

class ChatRoomInfo {
  const ChatRoomInfo({
    required this.id,
    required this.name,
    required this.members,
    this.updatedAt,
  });

  final String id;
  final String name;
  final List<String> members;
  final String? updatedAt;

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
    );
  }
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
  final String latestUpdate;
  final String createdAt;
  final String updatedAt;

  factory TaskItem.fromJson(Map<String, dynamic> json) {
    List<String> strList(dynamic v) =>
        v is List ? v.map((e) => e.toString()).toList() : const [];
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
      latestUpdate: (json['latest_update'] ?? '').toString(),
      createdAt: (json['created_at'] ?? '').toString(),
      updatedAt: (json['updated_at'] ?? '').toString(),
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

class HubSnapshot {
  const HubSnapshot({
    required this.peers,
    required this.recentMessages,
    required this.rooms,
    required this.tasks,
    required this.taskCounts,
    required this.autoTaskEnabled,
  });

  final List<PeerInfo> peers;
  final List<ChatMessage> recentMessages;
  final List<ChatRoomInfo> rooms;
  final List<TaskItem> tasks;
  final Map<String, int> taskCounts;
  final bool autoTaskEnabled;

  factory HubSnapshot.fromJson(Map<String, dynamic> json) {
    final peers = (json['peers'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(PeerInfo.fromJson)
        .toList();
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
    return HubSnapshot(
      peers: peers,
      recentMessages: recentMessages,
      rooms: rooms,
      tasks: tasks,
      taskCounts: taskCounts,
      autoTaskEnabled: json['auto_task_enabled'] == true,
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
