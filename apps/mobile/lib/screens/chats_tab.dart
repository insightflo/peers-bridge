import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/typing_dots.dart';
import 'chat_room_screen.dart';

const String _kPinnedRoomsPrefKey = 'peers_bridge.pinnedRooms';

class ChatsTab extends StatefulWidget {
  const ChatsTab({super.key, required this.controller});

  final HubController controller;

  @override
  State<ChatsTab> createState() => _ChatsTabState();
}

sealed class _ChatListEntry {
  const _ChatListEntry();
}

class _ApprovalBannerEntry extends _ChatListEntry {
  const _ApprovalBannerEntry();
}

class _SectionHeaderEntry extends _ChatListEntry {
  const _SectionHeaderEntry({
    required this.headerKey,
    required this.title,
    required this.count,
    required this.isAttention,
  });

  final Key headerKey;
  final String title;
  final int count;
  final bool isAttention;
}

class _RoomEntry extends _ChatListEntry {
  const _RoomEntry(this.roomId);
  final String roomId;
}

class _BotPairHeaderEntry extends _ChatListEntry {
  const _BotPairHeaderEntry(this.count);
  final int count;
}

class _BotPairEntry extends _ChatListEntry {
  const _BotPairEntry(this.pair);
  final BotPairRoom pair;
}

class _ChatsTabState extends State<ChatsTab> {
  final _searchCtrl = TextEditingController();
  String _filter = 'all';
  bool _sheetOpen = false;
  Set<String> _userPinnedRooms = <String>{};

  HubController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _loadPinnedRooms();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadPinnedRooms() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_kPinnedRoomsPrefKey) ?? const [];
      final cleaned = saved
          .map((id) => id.trim())
          .where((id) => id.isNotEmpty && id != 'all' && id != 'history')
          .toSet();
      if (!mounted) return;
      setState(() => _userPinnedRooms = cleaned);
    } catch (_) {}
  }

  Future<void> _togglePinRoom(String roomId) async {
    if (roomId == 'all' || roomId == 'history') return;
    final s = AppStrings.of(context, controller);
    final next = Set<String>.from(_userPinnedRooms);
    final pinned = next.add(roomId);
    if (!pinned) {
      next.remove(roomId);
    }
    setState(() => _userPinnedRooms = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_kPinnedRoomsPrefKey, next.toList());
    } catch (_) {}
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(
            pinned
                ? s.t(
                    '${controller.roomTitle(roomId)} 방을 고정했습니다.',
                    'Pinned ${controller.roomTitle(roomId)}.',
                  )
                : s.t(
                    '${controller.roomTitle(roomId)} 고정을 해제했습니다.',
                    'Unpinned ${controller.roomTitle(roomId)}.',
                  ),
          ),
        ),
      );
  }

  Future<void> _handleEndToStartRoomAction(String roomId) async {
    final s = AppStrings.of(context, controller);
    final unread = controller.unreadCountForRoom(roomId);
    if (unread > 0) {
      controller.markRoomRead(roomId);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text(
              s.t(
                '${controller.roomTitle(roomId)} 읽음 처리됨',
                'Marked ${controller.roomTitle(roomId)} as read.',
              ),
            ),
          ),
        );
      return;
    }
    if (roomId.startsWith('direct:')) {
      final peer = controller.peerById(roomId.substring(7));
      if (peer != null && !peer.isHuman) {
        final next = !peer.notifyMuted;
        final ok = await controller.setPeerNotifyMuted(peer.id, next);
        if (!mounted) return;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              duration: const Duration(seconds: 2),
              content: Text(
                ok
                    ? (next
                          ? s.t(
                              '${peer.label} 알림을 껐습니다.',
                              'Muted alerts for ${peer.label}.',
                            )
                          : s.t(
                              '${peer.label} 알림을 켰습니다.',
                              'Unmuted alerts for ${peer.label}.',
                            ))
                    : s.t(
                        '알림 설정 변경에 실패했습니다.',
                        'Failed to update alert setting.',
                      ),
              ),
            ),
          );
        return;
      }
    }
    controller.markRoomRead(roomId);
  }

  Future<void> _showRoomQuickActionsSheet(
    BuildContext context,
    String roomId,
  ) async {
    if (roomId == 'all' || roomId == 'history') return;
    final s = AppStrings.of(context, controller);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final isPinned = _userPinnedRooms.contains(roomId);
    final unread = controller.unreadCountForRoom(roomId);
    final peer = roomId.startsWith('direct:')
        ? controller.peerById(roomId.substring(7))
        : null;
    final canMute = peer != null && !peer.isHuman;

    if (mounted) setState(() => _sheetOpen = true);
    try {
      await showModalBottomSheet<void>(
        context: context,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
                  child: Text(
                    controller.roomTitle(roomId),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  label: isPinned
                      ? s.t('방 고정 해제', 'Unpin room')
                      : s.t('방 상단 고정', 'Pin room'),
                  child: ListTile(
                    key: ValueKey('room-action-pin-$roomId'),
                    minTileHeight: 52,
                    leading: Icon(
                      isPinned
                          ? Icons.push_pin_outlined
                          : Icons.push_pin_rounded,
                      color: accentFg,
                    ),
                    title: Text(
                      isPinned
                          ? s.t('고정 해제', 'Unpin room')
                          : s.t('상단에 고정', 'Pin to top'),
                    ),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _togglePinRoom(roomId);
                    },
                  ),
                ),
                Semantics(
                  button: true,
                  label: s.t('읽음 처리', 'Mark as read'),
                  child: ListTile(
                    key: ValueKey('room-action-read-$roomId'),
                    minTileHeight: 52,
                    leading: Icon(
                      Icons.mark_chat_read_outlined,
                      color: isDark
                          ? AppColors.emerald
                          : AppColors.emeraldLightText,
                    ),
                    title: Text(
                      unread > 0
                          ? s.t('읽음 처리 ($unread건)', 'Mark as read ($unread)')
                          : s.t('읽음 처리', 'Mark as read'),
                    ),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      controller.markRoomRead(roomId);
                    },
                  ),
                ),
                if (canMute)
                  Semantics(
                    button: true,
                    label: peer.notifyMuted
                        ? s.t('알림 켜기', 'Unmute alerts')
                        : s.t('알림 끄기', 'Mute alerts'),
                    child: ListTile(
                      key: ValueKey('room-action-mute-$roomId'),
                      minTileHeight: 52,
                      leading: Icon(
                        peer.notifyMuted
                            ? Icons.notifications_active_outlined
                            : Icons.notifications_off_outlined,
                        color: AppColors.amberTextFor(
                          Theme.of(ctx).brightness,
                        ),
                      ),
                      title: Text(
                        peer.notifyMuted
                            ? s.t('알림 켜기', 'Unmute alerts')
                            : s.t('알림 끄기', 'Mute alerts'),
                      ),
                      onTap: () {
                        Navigator.of(ctx).pop();
                        controller.setPeerNotifyMuted(
                          peer.id,
                          !peer.notifyMuted,
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _sheetOpen = false);
    }
  }

  Future<void> _showApprovalBatchTriageSheet(BuildContext context) async {
    if (mounted) setState(() => _sheetOpen = true);
    try {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => _ApprovalBatchTriageSheet(controller: controller),
      );
    } finally {
      if (mounted) setState(() => _sheetOpen = false);
    }
  }

  String? _resolveNextUnreadRoomId(
    List<String> baseRoomIds,
    List<HumanApproval> pendingApprovals,
  ) {
    final approvalRooms = <String>{};
    for (final a in pendingApprovals) {
      final rid = a.sourceRoomId.trim().isNotEmpty
          ? a.sourceRoomId.trim()
          : 'direct:${a.requesterId}';
      if (rid.isNotEmpty && rid != 'history') {
        approvalRooms.add(rid);
      }
    }
    final candidates = <String>{...approvalRooms};
    for (final id in baseRoomIds) {
      if (id == 'history') continue;
      if (controller.unreadCountForRoom(id) > 0 ||
          controller.pendingApprovalCountForRoom(id) > 0) {
        candidates.add(id);
      }
    }
    if (candidates.isEmpty) return null;
    final sorted = candidates.toList()
      ..sort((a, b) {
        final appA =
            (approvalRooms.contains(a) ||
                    controller.pendingApprovalCountForRoom(a) > 0)
                ? 1
                : 0;
        final appB =
            (approvalRooms.contains(b) ||
                    controller.pendingApprovalCountForRoom(b) > 0)
                ? 1
                : 0;
        if (appA != appB) return appB.compareTo(appA);
        final pa = _needsYouPriority(a);
        final pb = _needsYouPriority(b);
        if (pa != pb) return pb.compareTo(pa);
        final ua = controller.unreadCountForRoom(a);
        final ub = controller.unreadCountForRoom(b);
        if (ua != ub) return ub.compareTo(ua);
        final ma = controller.latestMessageForRoom(a)?.id ?? 0;
        final mb = controller.latestMessageForRoom(b)?.id ?? 0;
        if (ma != mb) return mb.compareTo(ma);
        return a.compareTo(b);
      });
    return sorted.first;
  }

  Future<void> _confirmMarkAllRead(
    BuildContext context,
    AppStrings s,
    List<String> unreadRooms,
  ) async {
    final totalUnread = controller.totalUnreadCount;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('chats-mark-all-read-dialog'),
        title: Text(s.t('모든 대화방 읽음 처리', 'Mark All Rooms Read')),
        content: Text(
          unreadRooms.isNotEmpty
              ? s.t(
                  '안 읽은 대화방 ${unreadRooms.length}개(총 $totalUnread건)를 모두 읽음으로 표시하시겠습니까?',
                  'Mark ${unreadRooms.length} unread room(s) ($totalUnread message(s)) as read?',
                )
              : s.t(
                  '모든 대화방을 읽음으로 표시하시겠습니까?',
                  'Mark all chat rooms as read?',
                ),
        ),
        actions: [
          TextButton(
            key: const Key('chats-mark-all-read-cancel-btn'),
            style: TextButton.styleFrom(
              minimumSize: const Size(48, 48),
              visualDensity: VisualDensity.standard,
              tapTargetSize: MaterialTapTargetSize.padded,
            ),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.t('취소', 'Cancel')),
          ),
          FilledButton(
            key: const Key('chats-mark-all-read-confirm-btn'),
            style: FilledButton.styleFrom(
              minimumSize: const Size(48, 48),
              visualDensity: VisualDensity.standard,
              tapTargetSize: MaterialTapTargetSize.padded,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.t('모두 읽음', 'Mark All Read')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final targetRooms = <String>{
      ...unreadRooms,
      for (final id in controller.allRoomIds)
        if (controller.unreadCountForRoom(id) > 0) id,
    };
    for (final rid in targetRooms) {
      controller.markRoomRead(rid);
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(
            s.t(
              '대화방 ${targetRooms.length}개를 읽음 처리했습니다.',
              'Marked ${targetRooms.length} room(s) as read.',
            ),
          ),
        ),
      );
  }

  int _needsYouPriority(String roomId) {
    if (roomId == 'all' || roomId == 'history') return 0;
    if (controller.pendingApprovalCountForRoom(roomId) > 0) return 3;
    final peer = roomId.startsWith('direct:')
        ? controller.peerById(roomId.substring(7))
        : null;
    final typing = controller.typingPeersForRoom(roomId);
    if (peer?.isWaiting == true ||
        typing.any((t) => t.phase == 'waiting') ||
        controller.unansweredCountForRoom(roomId) > 0) {
      return 2;
    }
    if (controller.unreadCountForRoom(roomId) > 0) return 1;
    return 0;
  }

  bool _matchesFilter(String roomId, String filter) {
    if (filter == 'all') return true;
    if (roomId == 'all' || roomId == 'history') return false;
    return switch (filter) {
      'needs_you' => _needsYouPriority(roomId) > 0,
      'online' =>
        roomId.startsWith('direct:')
            ? (controller.peerById(roomId.substring(7))?.isOnline == true)
            : controller.roomMembers(roomId).any((m) => m.isOnline),
      'groups' => !roomId.startsWith('direct:') && !roomId.startsWith('task:'),
      'tasks' => roomId.startsWith('task:'),
      _ => true,
    };
  }

  bool _matchesSearch(String roomId, String query) {
    if (query.isEmpty) return true;
    final title = controller.roomTitle(roomId).toLowerCase();
    if (title.contains(query)) return true;
    if (roomId.toLowerCase().contains(query)) return true;
    final latest = controller.latestMessageForRoom(roomId);
    if (latest != null && latest.text.toLowerCase().contains(query)) {
      return true;
    }
    if (roomId.startsWith('direct:')) {
      final peer = controller.peerById(roomId.substring(7));
      if (peer != null) {
        final hay =
            '${peer.id} ${peer.alias ?? ''} ${peer.displayName ?? ''} ${peer.agentName ?? ''} ${peer.summary}'
                .toLowerCase();
        if (hay.contains(query)) return true;
      }
    } else {
      final info = controller.roomById(roomId);
      if (info != null && info.name.toLowerCase().contains(query)) {
        return true;
      }
    }
    return false;
  }

  String _formatTime(String iso, AppStrings s) {
    if (iso.isEmpty) return '';
    try {
      final dt = DateTime.parse(iso).toLocal();
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final target = DateTime(dt.year, dt.month, dt.day);
      final diffDays = today.difference(target).inDays;
      if (diffDays == 0) {
        final h12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
        final mm = dt.minute.toString().padLeft(2, '0');
        final isAm = dt.hour < 12;
        if (s.isEnglish) return '$h12:$mm ${isAm ? 'AM' : 'PM'}';
        return '${isAm ? '오전' : '오후'} $h12:$mm';
      }
      if (diffDays == 1) {
        return s.t('어제', 'Yesterday');
      }
      if (dt.year == now.year) {
        return s.isEnglish
            ? DateFormat('MMM d').format(dt)
            : '${dt.month}월 ${dt.day}일';
      }
      return DateFormat('yyyy.M.d').format(dt);
    } catch (_) {
      return '';
    }
  }

  Widget _buildGroupMosaicAvatar(
    String roomId,
    bool isDark,
    Color fallbackAccent,
  ) {
    final members = controller.roomMembers(roomId).take(4).toList();
    if (members.length < 2) {
      return Container(
        width: 50,
        height: 50,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              fallbackAccent,
              Color.lerp(fallbackAccent, Colors.black, 0.16)!,
            ],
          ),
          borderRadius: BorderRadius.circular(18),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.28 : 0.10),
              blurRadius: 4,
              offset: const Offset(0, 1.5),
            ),
          ],
        ),
        alignment: Alignment.center,
        child: const Icon(Icons.groups_rounded, color: Colors.white, size: 24),
      );
    }
    Widget miniTile(String label, Color color, double size, double radius) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(radius),
        ),
        alignment: Alignment.center,
        child: Text(
          _avatarMonogram(label).characters.first,
          style: TextStyle(
            color: Colors.white,
            fontSize: size * 0.48,
            fontWeight: FontWeight.w700,
            height: 1.0,
          ),
        ),
      );
    }

    return SizedBox(
      width: 50,
      height: 50,
      child: Wrap(
        spacing: 2,
        runSpacing: 2,
        alignment: WrapAlignment.center,
        runAlignment: WrapAlignment.center,
        children: [
          for (final m in members)
            miniTile(
              m.label,
              AppColors.avatarColorFor(m.id),
              members.length == 2 ? 23 : 23,
              9,
            ),
        ],
      ),
    );
  }

  Widget _buildBotPairAvatar(String peerAId, String peerBId, bool isDark) {
    final labelA = controller.peerLabelById(peerAId);
    final labelB = controller.peerLabelById(peerBId);
    final colorA = AppColors.avatarColorFor(peerAId);
    final colorB = AppColors.avatarColorFor(peerBId);
    final charA = _avatarMonogram(labelA).characters.first;
    final charB = _avatarMonogram(labelB).characters.first;
    final dividerColor = isDark ? AppColors.darkChrome : Colors.white;

    return Container(
      width: 50,
      height: 50,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.30 : 0.10),
            blurRadius: 4,
            offset: const Offset(0, 1.5),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: Row(
          children: [
            Expanded(
              child: Container(
                height: 50,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [colorA, Color.lerp(colorA, Colors.black, 0.16)!],
                  ),
                ),
                alignment: Alignment.center,
                child: Text(
                  charA,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    height: 1.0,
                  ),
                ),
              ),
            ),
            Container(width: 1.5, height: 50, color: dividerColor),
            Expanded(
              child: Container(
                height: 50,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [colorB, Color.lerp(colorB, Colors.black, 0.16)!],
                  ),
                ),
                alignment: Alignment.center,
                child: Text(
                  charB,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    height: 1.0,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showCreateGroupDialog(BuildContext context) async {
    final s = AppStrings.of(context, controller);

    if (mounted) setState(() => _sheetOpen = true);
    ChatRoomInfo? createdRoom;
    try {
      createdRoom = await showModalBottomSheet<ChatRoomInfo>(
        context: context,
        isScrollControlled: true,
        builder: (ctx) => _CreateGroupRoomSheet(controller: controller),
      );
    } finally {
      if (mounted) setState(() => _sheetOpen = false);
    }
    if (createdRoom != null && context.mounted) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ChatRoomScreen(
            controller: controller,
            roomId: createdRoom!.id,
          ),
        ),
      );
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('새 그룹방이 생성되었습니다.', 'Group room created.'))),
      );
    }
  }

  String _avatarMonogram(String title) {
    final clean = title.trim();
    if (clean.isEmpty) return '?';
    final runes = clean.runes.toList();
    if (runes.length == 1) return String.fromCharCode(runes.first);
    final first = String.fromCharCode(runes.first);
    // Korean names (e.g. 도우미 -> 도우, 리서처 -> 리서) look super sharp with 2 chars
    if (runes.first >= 0xAC00 && runes.first <= 0xD7A3) {
      return String.fromCharCodes(runes.take(2));
    }
    return first.toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = AppStrings.of(context, controller);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final amberFg = AppColors.amberTextFor(Theme.of(context).brightness);
    final mutedAlpha = isDark ? 0.72 : 0.68;
    final query = _searchCtrl.text.trim().toLowerCase();

    final baseRoomIds = List<String>.from(controller.allRoomIds);
    if (baseRoomIds.isNotEmpty && !baseRoomIds.contains('history')) {
      baseRoomIds.insert(1, 'history');
    }

    // Filter chip counts computed on full room list (excluding search so counts stay informative).
    final needsYouTotal = baseRoomIds
        .where((id) => _matchesFilter(id, 'needs_you'))
        .length;
    final onlineTotal = baseRoomIds
        .where((id) => _matchesFilter(id, 'online'))
        .length;
    final groupsTotal = baseRoomIds
        .where((id) => _matchesFilter(id, 'groups'))
        .length;
    final tasksTotal = baseRoomIds
        .where((id) => _matchesFilter(id, 'tasks'))
        .length;

    final filteredRoomIds = baseRoomIds
        .where((id) => _matchesFilter(id, _filter) && _matchesSearch(id, query))
        .toList();

    final pinnedRooms = <String>[];
    final userPinnedRooms = <String>[];
    final needsYouRooms = <String>[];
    final quietRooms = <String>[];
    for (final id in filteredRoomIds) {
      if (id == 'all' || id == 'history') {
        pinnedRooms.add(id);
      } else if (_userPinnedRooms.contains(id)) {
        userPinnedRooms.add(id);
      } else if (_needsYouPriority(id) > 0) {
        needsYouRooms.add(id);
      } else {
        quietRooms.add(id);
      }
    }
    pinnedRooms.sort((a, b) => a == 'all' ? -1 : (b == 'all' ? 1 : a.compareTo(b)));
    userPinnedRooms.sort((a, b) {
      final pa = _needsYouPriority(a);
      final pb = _needsYouPriority(b);
      if (pa != pb) return pb.compareTo(pa);
      final ma = controller.latestMessageForRoom(a)?.id ?? 0;
      final mb = controller.latestMessageForRoom(b)?.id ?? 0;
      if (ma != mb) return mb.compareTo(ma);
      return a.compareTo(b);
    });
    needsYouRooms.sort((a, b) {
      final pa = _needsYouPriority(a);
      final pb = _needsYouPriority(b);
      if (pa != pb) return pb.compareTo(pa);
      final ma = controller.latestMessageForRoom(a)?.id ?? 0;
      final mb = controller.latestMessageForRoom(b)?.id ?? 0;
      if (ma != mb) return mb.compareTo(ma);
      return a.compareTo(b);
    });
    quietRooms.sort((a, b) {
      final ma = controller.latestMessageForRoom(a)?.id ?? 0;
      final mb = controller.latestMessageForRoom(b)?.id ?? 0;
      if (ma != mb) return mb.compareTo(ma);
      return a.compareTo(b);
    });

    final botPairRooms = _filter == 'all'
        ? controller.botToBotRooms.where((pair) {
            if (query.isEmpty) return true;
            final title = controller.roomTitle(pair.id).toLowerCase();
            final text = pair.latestMessage.text.toLowerCase();
            return title.contains(query) || text.contains(query);
          }).toList()
        : const <BotPairRoom>[];

    final pendingApprovals = controller.pendingApprovals;
    final unreadRoomIds = baseRoomIds
        .where((id) => id != 'history' && controller.unreadCountForRoom(id) > 0)
        .toList();
    final nextUnreadRoomId = _resolveNextUnreadRoomId(
      baseRoomIds,
      pendingApprovals,
    );
    final showUnreadActionStrip =
        nextUnreadRoomId != null &&
        (unreadRoomIds.isNotEmpty || pendingApprovals.isNotEmpty);
    final attentionTotal =
        controller.totalUnreadCount + pendingApprovals.length;
    final showPendingApprovalBanner =
        pendingApprovals.isNotEmpty &&
        (_filter == 'all' || _filter == 'needs_you') &&
        (query.isEmpty ||
            pendingApprovals.any(
              (a) =>
                  a.title.toLowerCase().contains(query) ||
                  a.requesterAlias.toLowerCase().contains(query),
            ));

    final entries = <_ChatListEntry>[
      if (showPendingApprovalBanner) const _ApprovalBannerEntry(),
      for (final id in pinnedRooms) _RoomEntry(id),
      if (userPinnedRooms.isNotEmpty) ...[
        _SectionHeaderEntry(
          headerKey: const ValueKey('chats-pinned-header'),
          title: s.t('📌 고정됨', '📌 Pinned'),
          count: userPinnedRooms.length,
          isAttention: false,
        ),
        for (final id in userPinnedRooms) _RoomEntry(id),
      ],
      if (needsYouRooms.isNotEmpty) ...[
        _SectionHeaderEntry(
          headerKey: const ValueKey('chats-needs-you-header'),
          title: s.t('확인 필요', 'Needs You'),
          count: needsYouRooms.length,
          isAttention: true,
        ),
        for (final id in needsYouRooms) _RoomEntry(id),
      ],
      if (quietRooms.isNotEmpty) ...[
        for (final id in quietRooms) _RoomEntry(id),
      ],
      if (botPairRooms.isNotEmpty) ...[
        _BotPairHeaderEntry(botPairRooms.length),
        for (final pair in botPairRooms) _BotPairEntry(pair),
      ],
    ];

    final hasActiveFilter = _filter != 'all' || query.isNotEmpty;
    final filterOptions = [
      ('all', s.t('전체 (${baseRoomIds.length})', 'All (${baseRoomIds.length})')),
      (
        'needs_you',
        s.t('확인 필요 ($needsYouTotal)', 'Needs You ($needsYouTotal)'),
      ),
      ('online', s.t('온라인 ($onlineTotal)', 'Online ($onlineTotal)')),
      ('groups', s.t('그룹 ($groupsTotal)', 'Groups ($groupsTotal)')),
      ('tasks', s.t('업무 ($tasksTotal)', 'Tasks ($tasksTotal)')),
    ];

    return Scaffold(
      backgroundColor: isDark ? AppColors.darkChrome : Colors.white,
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 2),
            child: _sheetOpen
                ? const SizedBox(height: 36)
                : TextField(
                    key: const Key('chats-search-field'),
                    controller: _searchCtrl,
                    onChanged: (_) => setState(() {}),
                    style: const TextStyle(fontSize: 13.5),
                    decoration: InputDecoration(
                      hintText: s.t(
                        '대화방·메시지 검색…',
                        'Search chats or messages…',
                      ),
                      prefixIcon: const Icon(Icons.search_rounded, size: 18),
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 38,
                        minHeight: 36,
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(20),
                        borderSide: BorderSide(
                          color: isDark
                              ? AppColors.darkBorderSubtle
                              : AppColors.lightBorder,
                        ),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(20),
                        borderSide: const BorderSide(
                          color: AppColors.teal,
                          width: 1.4,
                        ),
                      ),
                      suffixIcon: _searchCtrl.text.isNotEmpty
                          ? IconButton(
                              key: const Key('chats-search-clear-btn'),
                              tooltip: s.t('검색어 지우기', 'Clear search'),
                              icon: const Icon(Icons.clear, size: 17),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() {});
                              },
                            )
                          : null,
                    ),
                  ),
          ),
          SizedBox(
            height: 36,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              children: [
                for (final f in filterOptions)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      key: ValueKey('chats-filter-${f.$1}'),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      showCheckmark: false,
                      shape: const StadiumBorder(),
                      label: Text(
                        f.$2,
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      selected: _filter == f.$1,
                      onSelected: (_) => setState(() => _filter = f.$1),
                    ),
                  ),
              ],
            ),
          ),
          if (showUnreadActionStrip)
            Padding(
              key: const Key('chats-unread-action-strip'),
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 2),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Semantics(
                      button: true,
                      label: s.t(
                        '다음 안 읽은 방으로 바로 이동: ${controller.roomTitle(nextUnreadRoomId)}',
                        'Jump to next unread room: ${controller.roomTitle(nextUnreadRoomId)}',
                      ),
                      child: Tooltip(
                        message: s.t(
                          '${controller.roomTitle(nextUnreadRoomId)} 바로 열기',
                          'Open ${controller.roomTitle(nextUnreadRoomId)}',
                        ),
                        child: FilledButton.tonalIcon(
                          key: const Key('chats-next-unread-btn'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                            backgroundColor: isDark
                                ? AppColors.primaryBg
                                : const Color(0xFFE0F5F1),
                            foregroundColor: isDark
                                ? AppColors.primaryText
                                : AppColors.chatUnreadLight,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                          ),
                          onPressed: () {
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => ChatRoomScreen(
                                  controller: controller,
                                  roomId: nextUnreadRoomId,
                                ),
                              ),
                            );
                          },
                          icon: const Icon(
                            Icons.mark_chat_unread_outlined,
                            size: 17,
                          ),
                          label: Text(
                            attentionTotal > 0
                                ? s.t(
                                    '다음 안 읽은 방 ($attentionTotal)',
                                    'Next Unread ($attentionTotal)',
                                  )
                                : s.t('다음 안 읽은 방', 'Next Unread'),
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: s.t('모든 대화방 읽음 처리', 'Mark all rooms as read'),
                      child: Tooltip(
                        message: s.t(
                          '안 읽은 모든 대화방을 읽음 처리합니다',
                          'Mark all unread rooms as read',
                        ),
                        child: OutlinedButton.icon(
                          key: const Key('chats-mark-all-read-btn'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                            foregroundColor: isDark
                                ? AppColors.darkText
                                : AppColors.lightText,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                          ),
                          onPressed: () =>
                              _confirmMarkAllRead(context, s, unreadRoomIds),
                          icon: const Icon(Icons.done_all_rounded, size: 17),
                          label: Text(
                            s.t('모두 읽음', 'Mark All Read'),
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: controller.refresh,
              child: entries.isEmpty
                  ? ListView(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      children: [
                        const SizedBox(height: 96),
                        Center(
                          child: Text(
                            hasActiveFilter
                                ? s.t(
                                    '조건에 맞는 대화방이 없습니다.',
                                    'No chat rooms match your filters.',
                                  )
                                : s.t(
                                    '연결된 대화방이 없습니다.',
                                    'No connected chat rooms.',
                                  ),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: cs.onSurface.withValues(alpha: mutedAlpha),
                            ),
                          ),
                        ),
                        if (hasActiveFilter) ...[
                          const SizedBox(height: 14),
                          Center(
                            child: OutlinedButton.icon(
                              key: const ValueKey('chats-reset-filters-btn'),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() => _filter = 'all');
                              },
                              icon: const Icon(Icons.filter_alt_off, size: 17),
                              label: Text(s.t('필터 초기화', 'Reset filters')),
                            ),
                          ),
                        ],
                      ],
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(0, 4, 0, 88),
                      itemCount: entries.length,
                      separatorBuilder: (_, idx) {
                        final cur = entries[idx];
                        final next = idx + 1 < entries.length
                            ? entries[idx + 1]
                            : null;
                        if (cur is _ApprovalBannerEntry ||
                            cur is _SectionHeaderEntry ||
                            cur is _BotPairHeaderEntry ||
                            next is _SectionHeaderEntry ||
                            next is _BotPairHeaderEntry) {
                          return const SizedBox.shrink();
                        }
                        return Divider(
                          height: 0.6,
                          thickness: 0.6,
                          indent: 79,
                          endIndent: 16,
                          color: isDark
                              ? AppColors.darkBorderSubtle
                              : const Color(0xFFE9EEF3),
                        );
                      },
                      itemBuilder: (context, index) {
                        final entry = entries[index];
                        switch (entry) {
                          case _ApprovalBannerEntry():
                            final approval = pendingApprovals.first;
                            final isMulti = pendingApprovals.length > 1;
                            final targetRoomId =
                                'direct:${approval.requesterId}';
                            final bannerText = s.t(
                              '🔔 승인 대기 ${pendingApprovals.length}건 · ${approval.requesterAlias}: ${approval.title}',
                              '🔔 ${pendingApprovals.length} pending approval(s) · ${approval.requesterAlias}: ${approval.title}',
                            );
                            return Padding(
                              padding: const EdgeInsets.fromLTRB(12, 8, 12, 7),
                              child: Semantics(
                                button: true,
                                label: bannerText,
                                child: Material(
                                  key: const ValueKey(
                                    'chats-pending-approvals-banner',
                                  ),
                                  color: Colors.transparent,
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(14),
                                    onTap: () {
                                      if (isMulti) {
                                        _showApprovalBatchTriageSheet(context);
                                      } else {
                                        Navigator.of(context).push(
                                          MaterialPageRoute(
                                            builder: (_) => ChatRoomScreen(
                                              controller: controller,
                                              roomId: targetRoomId,
                                            ),
                                          ),
                                        );
                                      }
                                    },
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 13,
                                        vertical: 11,
                                      ),
                                      decoration: BoxDecoration(
                                        color: AppColors.amber.withValues(
                                          alpha: 0.13,
                                        ),
                                        borderRadius: BorderRadius.circular(14),
                                        border: Border.all(
                                          color: AppColors.amber.withValues(
                                            alpha: 0.38,
                                          ),
                                        ),
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Icon(
                                                Icons.verified_user_outlined,
                                                size: 19,
                                                color: amberFg,
                                              ),
                                              const SizedBox(width: 9),
                                              Expanded(
                                                child: Text(
                                                  bannerText,
                                                  style: const TextStyle(
                                                    fontSize: 12.8,
                                                    fontWeight: FontWeight.w700,
                                                  ),
                                                ),
                                              ),
                                              Icon(
                                                Icons.chevron_right_rounded,
                                                size: 20,
                                                color: amberFg,
                                              ),
                                            ],
                                          ),
                                          if (isMulti) ...[
                                            const SizedBox(height: 8),
                                            Wrap(
                                              spacing: 8,
                                              runSpacing: 6,
                                              children: [
                                                FilledButton.tonalIcon(
                                                  key: const ValueKey(
                                                    'chats-triage-all-approvals-btn',
                                                  ),
                                                  style: FilledButton.styleFrom(
                                                    minimumSize: const Size(
                                                      48,
                                                      48,
                                                    ),
                                                    visualDensity:
                                                        VisualDensity.standard,
                                                    foregroundColor: amberFg,
                                                  ),
                                                  onPressed: () =>
                                                      _showApprovalBatchTriageSheet(
                                                        context,
                                                      ),
                                                  icon: const Icon(
                                                    Icons.checklist_rounded,
                                                    size: 17,
                                                  ),
                                                  label: Text(
                                                    s.t(
                                                      '전체 처리 (${pendingApprovals.length})',
                                                      'Triage All (${pendingApprovals.length})',
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          case _SectionHeaderEntry(
                            :final headerKey,
                            :final title,
                            :final count,
                            :final isAttention,
                          ):
                            final headerAccent = isAttention
                                ? amberFg
                                : cs.onSurface.withValues(alpha: mutedAlpha);
                            return Padding(
                              key: headerKey,
                              padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
                              child: Row(
                                children: [
                                  if (isAttention) ...[
                                    Icon(
                                      Icons.priority_high_rounded,
                                      size: 14,
                                      color: amberFg,
                                    ),
                                    const SizedBox(width: 5),
                                  ],
                                  Text(
                                    title,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.1,
                                      color: headerAccent,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color:
                                          (isAttention
                                                  ? AppColors.amber
                                                  : cs.onSurface)
                                              .withValues(alpha: 0.14),
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      '$count',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                        color: headerAccent,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          case _BotPairHeaderEntry(:final count):
                            final violetFg = isDark
                                ? AppColors.violet
                                : AppColors.violetLightText;
                            return Container(
                              margin: EdgeInsets.only(
                                top: filteredRoomIds.isNotEmpty ? 8 : 0,
                              ),
                              padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                              decoration: BoxDecoration(
                                border: Border(
                                  top: BorderSide(
                                    color: isDark
                                        ? AppColors.darkBorder
                                        : const Color(0xFFE2E8F0),
                                    width: 0.8,
                                  ),
                                ),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.swap_horiz_rounded,
                                    size: 15,
                                    color: violetFg,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    s.t('봇끼리 대화', 'Bot-to-Bot Chats'),
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.1,
                                      color: cs.onSurface.withValues(
                                        alpha: mutedAlpha,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: AppColors.violet.withValues(
                                        alpha: 0.14,
                                      ),
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      '$count',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                        color: violetFg,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          case _BotPairEntry(:final pair):
                            return _buildBotPairRow(
                              context,
                              cs,
                              s,
                              isDark,
                              mutedAlpha,
                              pair,
                            );
                          case _RoomEntry(:final roomId):
                            return _buildRoomRow(
                              context,
                              cs,
                              s,
                              isDark,
                              amberFg,
                              mutedAlpha,
                              roomId,
                            );
                        }
                      },
                    ),
            ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'chats-new-group-fab',
        onPressed: () => _showCreateGroupDialog(context),
        icon: const Icon(Icons.group_add_outlined, size: 20),
        label: Text(s.t('새 그룹방', 'New Group')),
      ),
    );
  }

  Widget _buildBotPairRow(
    BuildContext context,
    ColorScheme cs,
    AppStrings s,
    bool isDark,
    double mutedAlpha,
    BotPairRoom pair,
  ) {
    final latest = pair.latestMessage;
    final title = controller.roomTitle(pair.id);
    final peerA = controller.peerById(pair.peerAId);
    final peerB = controller.peerById(pair.peerBId);
    final bothOffline = (peerA?.isOnline != true) && (peerB?.isOnline != true);
    final senderPrefix = '${controller.senderLabelFor(latest)}: ';
    final preview = latest.text.trim().isNotEmpty
        ? '$senderPrefix${latest.text.trim()}'
        : '$senderPrefix${s.t('📎 첨부파일 ${latest.attachments.length}개', '📎 ${latest.attachments.length} attachment(s)')}';
    return Semantics(
      button: true,
      label: '$title, $preview',
      child: InkWell(
        key: ValueKey('peer-room-${pair.id}'),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  ChatRoomScreen(controller: controller, roomId: pair.id),
            ),
          );
        },
        child: Opacity(
          opacity: bothOffline ? 0.60 : 1.0,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            child: Row(
              children: [
                _buildBotPairAvatar(pair.peerAId, pair.peerBId, isDark),
                const SizedBox(width: 13),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 15,
                                letterSpacing: -0.2,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            _formatTime(latest.sentAt, s),
                            style: TextStyle(
                              fontSize: 11,
                              color: cs.onSurface.withValues(alpha: mutedAlpha),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        preview,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.8,
                          height: 1.32,
                          color: cs.onSurface.withValues(alpha: mutedAlpha),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildRoomRow(
    BuildContext context,
    ColorScheme cs,
    AppStrings s,
    bool isDark,
    Color amberFg,
    double mutedAlpha,
    String roomId,
  ) {
    final title = controller.roomTitle(roomId);
    final memberCount = controller.roomMemberCount(roomId);
    final latest = controller.latestMessageForRoom(roomId);
    final unread = controller.unreadCountForRoom(roomId);
    final typing = controller.typingPeersForRoom(roomId);

    final isAll = roomId == 'all';
    final isHistory = roomId == 'history';
    final isDirect = roomId.startsWith('direct:');
    final isTaskTopic = roomId.startsWith('task:');
    final peer = isDirect ? controller.peerById(roomId.substring(7)) : null;
    final roomInfo = (!isDirect && !isAll && !isHistory)
        ? controller.roomById(roomId)
        : null;
    final isBotRelayGroup = roomInfo?.botRelay == true;

    final accent = isAll
        ? AppColors.teal
        : isHistory
        ? AppColors.amber
        : isTaskTopic
        ? const Color(0xFF4F46E5)
        : isDirect
        ? AppColors.avatarColorFor(peer?.id ?? roomId)
        : AppColors.cyan;

    final String? latestSenderPrefix =
        (!isDirect &&
            !isHistory &&
            latest != null &&
            !controller.isMySender(latest.fromId))
        ? '${controller.senderLabelFor(latest)}: '
        : null;

    final preview = isHistory
        ? s.t(
            '모든 대화방 통합 기록 (읽기 전용)',
            'Unified feed across all rooms (read-only)',
          )
        : latest != null
        ? (latest.text.trim().isNotEmpty
              ? '${latestSenderPrefix ?? ''}${latest.text.trim()}'
              : '${latestSenderPrefix ?? ''}${s.t('📎 첨부파일 ${latest.attachments.length}개', '📎 ${latest.attachments.length} attachment(s)')}')
        : (isAll
              ? s.t(
                  '온라인 봇 ${controller.onlineBots.length}명에게 동시 전달',
                  'Broadcast to ${controller.onlineBots.length} online bot(s)',
                )
              : isDirect
              ? (peer?.muted == true
                    ? s.t(
                        '⏸ 일시정지됨 · 송수신 차단',
                        '⏸ Paused · Messaging blocked',
                      )
                    : peer?.summary.isNotEmpty == true
                    ? peer!.summary
                    : peer?.isOnline == true
                    ? s.t('온라인 · 1:1 대화 가능', 'Online · Ready for 1:1 chat')
                    : s.t('오프라인 · 메시지 큐 대기', 'Offline · Queued for delivery'))
              : isTaskTopic
              ? s.t('업무 주제방 · 대화를 시작해 보세요', 'Task topic · Start a conversation')
              : s.t('초대된 그룹 대화방', 'Group chat room'));

    Widget? typingPreview;
    if (typing.isNotEmpty) {
      final first = typing.first;
      final phaseColor = switch (first.phase) {
        'waiting' || 'queued' => amberFg,
        'working' => isDark ? AppColors.cyan : AppColors.cyanLightText,
        _ => isDark ? AppColors.teal : AppColors.lightTeal,
      };
      final typingText = isDirect
          ? switch (first.phase) {
              'waiting' => s.t('승인 대기 중…', 'Awaiting approval…'),
              'queued' => s.t('메시지 전달 중…', 'Delivering message…'),
              _ => s.t('답변 입력 중…', 'Typing…'),
            }
          : (typing.length == 1
                ? s.t('${first.name} 입력 중…', '${first.name} is typing…')
                : s.t(
                    '${first.name} 외 ${typing.length - 1}명 입력 중…',
                    '${first.name} +${typing.length - 1} typing…',
                  ));
      typingPreview = Row(
        children: [
          TypingDots(color: phaseColor, size: 4),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              typingText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: phaseColor,
              ),
            ),
          ),
        ],
      );
    }

    final isOfflinePeer = peer != null && !peer.isOnline;
    final String? badgeLabel = peer != null
        ? (peer.muted
              ? s.t('일시정지', 'PAUSED')
              : !peer.isOnline
              ? s.t('오프라인', 'OFFLINE')
              : peer.isWaiting
              ? s.t('승인대기', 'WAITING')
              : peer.isWorking
              ? s.t('작업중', 'WORKING')
              : null)
        : (isTaskTopic
              ? s.t('업무 주제방', 'Task topic')
              : isBotRelayGroup
              ? s.t('봇 단톡', 'Bot Group')
              : null);
    final Color badgeColor = peer != null
        ? (peer.muted
              ? (isDark ? AppColors.rose : AppColors.roseLightText)
              : !peer.isOnline
              ? (isDark ? AppColors.darkSoft : AppColors.slateLightText)
              : peer.isWaiting
              ? amberFg
              : (isDark ? AppColors.cyan : AppColors.cyanLightText))
        : (isTaskTopic
              ? amberFg
              : (isDark ? AppColors.violet : AppColors.violetLightText));
    final List<Color> avatarGrad = isOfflinePeer
        ? (isDark
              ? const [Color(0xFF475569), Color(0xFF334155)]
              : const [Color(0xFFCBD5E1), Color(0xFF94A3B8)])
        : [accent, Color.lerp(accent, Colors.black, 0.16)!];

    final isUserPinned =
        !isAll && !isHistory && _userPinnedRooms.contains(roomId);
    final pinColor = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final semanticsParts = <String>[
      title,
      if (isUserPinned) s.t('고정됨', 'Pinned'),
      ?badgeLabel,
      if (unread > 0) s.t('읽지 않은 메시지 $unread건', '$unread unread'),
      preview,
    ];

    final rowWidget = Semantics(
      button: true,
      label: semanticsParts.join(', '),
      child: InkWell(
        key: isTaskTopic
            ? ValueKey('task-topic-row-$roomId')
            : ValueKey('chat-room-row-$roomId'),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  ChatRoomScreen(controller: controller, roomId: roomId),
            ),
          );
        },
        onLongPress: (isAll || isHistory)
            ? null
            : () => _showRoomQuickActionsSheet(context, roomId),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
          child: Row(
            children: [
              Opacity(
                opacity: isOfflinePeer ? 0.56 : 1.0,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    if (!isDirect && !isAll && !isHistory && !isTaskTopic)
                      _buildGroupMosaicAvatar(roomId, isDark, accent)
                    else
                      Container(
                        width: 50,
                        height: 50,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: avatarGrad,
                          ),
                          borderRadius: BorderRadius.circular(18),
                          boxShadow: isOfflinePeer
                              ? const []
                              : [
                                  BoxShadow(
                                    color: Colors.black.withValues(
                                      alpha: isDark ? 0.30 : 0.10,
                                    ),
                                    blurRadius: 4,
                                    offset: const Offset(0, 1.5),
                                  ),
                                ],
                        ),
                        alignment: Alignment.center,
                        child: isAll
                            ? const Icon(
                                Icons.hub_rounded,
                                color: Colors.white,
                                size: 24,
                              )
                            : isHistory
                            ? const Icon(
                                Icons.history_rounded,
                                color: Colors.white,
                                size: 24,
                              )
                            : isTaskTopic
                            ? const Icon(
                                Icons.assignment_outlined,
                                color: Colors.white,
                                size: 24,
                              )
                            : Text(
                                _avatarMonogram(title),
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 15.5,
                                  letterSpacing: -0.3,
                                ),
                              ),
                      ),
                    if (peer != null)
                      Positioned(
                        right: -2,
                        bottom: -2,
                        child: Container(
                          width: 14,
                          height: 14,
                          decoration: BoxDecoration(
                            color: peer.muted
                                ? AppColors.rose
                                : !peer.isOnline
                                ? (isDark ? AppColors.darkChrome : Colors.white)
                                : peer.isWaiting
                                ? AppColors.amber
                                : peer.isWorking
                                ? AppColors.cyan
                                : AppColors.emerald,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: !peer.isOnline && !peer.muted
                                  ? AppColors.darkMuted
                                  : (isDark
                                        ? AppColors.darkChrome
                                        : Colors.white),
                              width: 2.4,
                            ),
                            boxShadow: peer.isOnline && !peer.muted
                                ? [
                                    BoxShadow(
                                      color:
                                          (peer.isWaiting
                                                  ? AppColors.amber
                                                  : peer.isWorking
                                                  ? AppColors.cyan
                                                  : AppColors.emerald)
                                              .withValues(alpha: 0.55),
                                      blurRadius: 5,
                                    ),
                                  ]
                                : const [],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Row(
                            children: [
                              Flexible(
                                flex: 2,
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 15,
                                    letterSpacing: -0.2,
                                    color: isOfflinePeer
                                        ? cs.onSurface.withValues(
                                            alpha: mutedAlpha,
                                          )
                                        : null,
                                  ),
                                ),
                              ),
                              if (isUserPinned) ...[
                                const SizedBox(width: 5),
                                Semantics(
                                  label: s.t('고정됨', 'Pinned'),
                                  child: Icon(
                                    Icons.push_pin_rounded,
                                    key: ValueKey('chat-pinned-badge-$roomId'),
                                    size: 14,
                                    color: pinColor,
                                  ),
                                ),
                              ],
                              if (peer != null &&
                                  !peer.isHuman &&
                                  peer.notifyMuted) ...[
                                const SizedBox(width: 5),
                                Icon(
                                  Icons.notifications_off_outlined,
                                  key: ValueKey('chat-notify-muted-${peer.id}'),
                                  size: 14,
                                  color: cs.onSurface.withValues(
                                    alpha: mutedAlpha,
                                  ),
                                ),
                              ],
                              if (!isDirect && memberCount > 0) ...[
                                const SizedBox(width: 6),
                                Text(
                                  '$memberCount',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurface.withValues(
                                      alpha: mutedAlpha,
                                    ),
                                  ),
                                ),
                              ],
                              if (badgeLabel != null) ...[
                                const SizedBox(width: 6),
                                Flexible(
                                  flex: 1,
                                  child: Container(
                                    key: isTaskTopic
                                        ? ValueKey('task-topic-badge-$roomId')
                                        : null,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: badgeColor.withValues(alpha: 0.14),
                                      borderRadius: BorderRadius.circular(4),
                                      border: Border.all(
                                        color: badgeColor.withValues(
                                          alpha: 0.45,
                                        ),
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (isTaskTopic) ...[
                                          Icon(
                                            Icons.assignment_outlined,
                                            size: 10.5,
                                            color: badgeColor,
                                          ),
                                          const SizedBox(width: 3),
                                        ],
                                        Flexible(
                                          child: Text(
                                            badgeLabel,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 9.5,
                                              fontWeight: FontWeight.w700,
                                              color: badgeColor,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (latest != null) ...[
                          const SizedBox(width: 6),
                          Text(
                            _formatTime(latest.sentAt, s),
                            style: TextStyle(
                              fontSize: 11,
                              color: cs.onSurface.withValues(alpha: mutedAlpha),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child:
                              typingPreview ??
                              Text(
                                preview,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.8,
                                  height: 1.32,
                                  color: cs.onSurface.withValues(
                                    alpha: mutedAlpha,
                                  ),
                                ),
                              ),
                        ),
                        if (unread > 0) ...[
                          const SizedBox(width: 8),
                          Container(
                            key: ValueKey('chat-unread-badge-$roomId'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: isDark
                                  ? AppColors.unreadBadgeDarkBg
                                  : AppColors.roseLightText,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              unread > 99 ? '99+' : '$unread',
                              style: const TextStyle(
                                color: AppColors.unreadBadgeDarkFg,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );

    if (isAll || isHistory) {
      return rowWidget;
    }

    final endToStartIsMute =
        unread == 0 && isDirect && peer != null && !peer.isHuman;
    final endToStartLabel = unread > 0
        ? s.t('읽음', 'Mark read')
        : endToStartIsMute
        ? (peer.notifyMuted
              ? s.t('알림 켜기', 'Unmute')
              : s.t('알림 끄기', 'Mute'))
        : s.t('읽음', 'Read');
    final endToStartIcon = unread > 0
        ? Icons.mark_chat_read_outlined
        : endToStartIsMute
        ? (peer.notifyMuted
              ? Icons.notifications_active_outlined
              : Icons.notifications_off_outlined)
        : Icons.done_all_rounded;

    return Dismissible(
      key: ValueKey('chat-room-dismissible-$roomId'),
      direction: DismissDirection.horizontal,
      confirmDismiss: (direction) async {
        if (direction == DismissDirection.startToEnd) {
          await _togglePinRoom(roomId);
        } else if (direction == DismissDirection.endToStart) {
          await _handleEndToStartRoomAction(roomId);
        }
        return false;
      },
      background: Container(
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        color: isDark ? AppColors.primaryBg : AppColors.chatUnreadLight,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isUserPinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
              color: isDark ? AppColors.primaryText : Colors.white,
              size: 20,
            ),
            const SizedBox(width: 8),
            Text(
              isUserPinned ? s.t('고정 해제', 'Unpin') : s.t('고정', 'Pin'),
              style: TextStyle(
                color: isDark ? AppColors.primaryText : Colors.white,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
      secondaryBackground: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        color: endToStartIsMute
            ? (isDark ? AppColors.darkCard : AppColors.amberLightText)
            : (isDark ? AppColors.primaryBg : AppColors.emeraldLightText),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              endToStartLabel,
              style: TextStyle(
                color: isDark ? AppColors.darkText : Colors.white,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 8),
            Icon(
              endToStartIcon,
              color: isDark ? AppColors.darkText : Colors.white,
              size: 20,
            ),
          ],
        ),
      ),
      child: rowWidget,
    );
  }
}

class _ApprovalBatchTriageSheet extends StatefulWidget {
  const _ApprovalBatchTriageSheet({required this.controller});

  final HubController controller;

  @override
  State<_ApprovalBatchTriageSheet> createState() =>
      _ApprovalBatchTriageSheetState();
}

class _ApprovalBatchTriageSheetState extends State<_ApprovalBatchTriageSheet> {
  final Map<int, TextEditingController> _noteControllers =
      <int, TextEditingController>{};
  final Set<int> _busyIds = <int>{};
  final Map<int, String> _errors = <int, String>{};

  TextEditingController _noteCtrlFor(int approvalId) =>
      _noteControllers.putIfAbsent(approvalId, TextEditingController.new);

  @override
  void dispose() {
    for (final ctrl in _noteControllers.values) {
      ctrl.dispose();
    }
    super.dispose();
  }

  Future<void> _decide(
    HumanApproval approval,
    String decision,
    AppStrings s,
  ) async {
    if (_busyIds.contains(approval.id)) return;
    final note = _noteCtrlFor(approval.id).text.trim();
    if (decision == 'revised' && note.isEmpty) {
      setState(() {
        _errors[approval.id] = s.t(
          '수정 지시에는 메모를 입력해야 합니다.',
          'A note is required when requesting revisions.',
        );
      });
      return;
    }
    setState(() {
      _busyIds.add(approval.id);
      _errors.remove(approval.id);
    });
    try {
      await widget.controller.decideApproval(
        approval.id,
        decision: decision,
        note: note.isEmpty ? null : note,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text(
              switch (decision) {
                'approved' => s.t(
                  '#${approval.id} 승인 완료',
                  'Approved #${approval.id}.',
                ),
                'rejected' => s.t(
                  '#${approval.id} 거절 완료',
                  'Rejected #${approval.id}.',
                ),
                _ => s.t(
                  '#${approval.id} 수정 지시 전송됨',
                  'Requested revision for #${approval.id}.',
                ),
              },
            ),
          ),
        );
    } catch (e) {
      if (!mounted) return;
      setState(() => _errors[approval.id] = '$e');
    } finally {
      if (mounted) setState(() => _busyIds.remove(approval.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);
    final amberFg = AppColors.amberTextFor(Theme.of(context).brightness);
    final roseFg = isDark ? AppColors.rose : AppColors.roseLightText;
    final approveBg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final approveFg = isDark ? AppColors.darkBg : Colors.white;

    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final pending = widget.controller.pendingApprovals;
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.82,
          minChildSize: 0.45,
          maxChildSize: 0.95,
          builder: (context, scrollController) => Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.of(context).viewInsets.bottom,
            ),
            child: ListView(
              key: const ValueKey('approval-batch-triage-sheet'),
              controller: scrollController,
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 24),
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.verified_user_outlined,
                      size: 20,
                      color: amberFg,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        s.t(
                          '승인 대기 일괄 처리 (${pending.length})',
                          'Batch Approval Triage (${pending.length})',
                        ),
                        style: const TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      style: IconButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                      ),
                      tooltip: s.t('닫기', 'Close'),
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (pending.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 32),
                    child: Column(
                      children: [
                        Icon(
                          Icons.check_circle_outline_rounded,
                          size: 36,
                          color: isDark
                              ? AppColors.emerald
                              : AppColors.emeraldLightText,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          s.t(
                            '대기 중인 승인 요청을 모두 처리했습니다.',
                            'All pending approvals have been resolved.',
                          ),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: mutedColor),
                        ),
                        const SizedBox(height: 14),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                          ),
                          onPressed: () => Navigator.of(context).pop(),
                          child: Text(s.t('닫기', 'Done')),
                        ),
                      ],
                    ),
                  )
                else
                  for (final approval in pending) ...[
                    Builder(
                      builder: (context) {
                        final noteCtrl = _noteCtrlFor(approval.id);
                        final hasNote = noteCtrl.text.trim().isNotEmpty;
                        final isBusy = _busyIds.contains(approval.id);
                        final err = _errors[approval.id];
                        return Card(
                          key: ValueKey('batch-approval-card-${approval.id}'),
                          margin: const EdgeInsets.only(bottom: 12),
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: AppColors.amber.withValues(
                                          alpha: 0.14,
                                        ),
                                        borderRadius: BorderRadius.circular(
                                          999,
                                        ),
                                      ),
                                      child: Text(
                                        approval.requesterAlias.isNotEmpty
                                            ? approval.requesterAlias
                                            : approval.requesterId,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w700,
                                          color: amberFg,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      '#${approval.id}',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontFamily: 'monospace',
                                        color: mutedColor,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  approval.title,
                                  style: const TextStyle(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                if (approval.summary.trim().isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    approval.summary,
                                    style: TextStyle(
                                      fontSize: 12.8,
                                      color: mutedColor,
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 10),
                                TextField(
                                  key: ValueKey(
                                    'batch-approval-note-${approval.id}',
                                  ),
                                  controller: noteCtrl,
                                  enabled: !isBusy,
                                  onChanged: (_) => setState(() {}),
                                  decoration: InputDecoration(
                                    isDense: true,
                                    labelText: s.t(
                                      '메모 (수정 지시 시 필수)',
                                      'Note (required for Revise)',
                                    ),
                                  ),
                                ),
                                if (!hasNote) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    s.t(
                                      '수정 지시 버튼을 활성화하려면 메모를 입력하세요.',
                                      'Enter a note to enable Revise.',
                                    ),
                                    key: ValueKey(
                                      'batch-approval-revise-hint-${approval.id}',
                                    ),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: mutedColor,
                                    ),
                                  ),
                                ],
                                if (err != null) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    err,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: roseFg,
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 10),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    FilledButton.icon(
                                      key: ValueKey(
                                        'batch-approval-approve-${approval.id}',
                                      ),
                                      style: FilledButton.styleFrom(
                                        minimumSize: const Size(48, 48),
                                        visualDensity: VisualDensity.standard,
                                        backgroundColor: approveBg,
                                        foregroundColor: approveFg,
                                      ),
                                      onPressed: isBusy
                                          ? null
                                          : () => _decide(
                                              approval,
                                              'approved',
                                              s,
                                            ),
                                      icon: const Icon(
                                        Icons.check_rounded,
                                        size: 17,
                                      ),
                                      label: Text(s.t('승인', 'Approve')),
                                    ),
                                    OutlinedButton.icon(
                                      key: ValueKey(
                                        'batch-approval-reject-${approval.id}',
                                      ),
                                      style: OutlinedButton.styleFrom(
                                        minimumSize: const Size(48, 48),
                                        visualDensity: VisualDensity.standard,
                                        foregroundColor: roseFg,
                                      ),
                                      onPressed: isBusy
                                          ? null
                                          : () => _decide(
                                              approval,
                                              'rejected',
                                              s,
                                            ),
                                      icon: const Icon(
                                        Icons.close_rounded,
                                        size: 17,
                                      ),
                                      label: Text(s.t('거절', 'Reject')),
                                    ),
                                    OutlinedButton.icon(
                                      key: ValueKey(
                                        'batch-approval-revise-${approval.id}',
                                      ),
                                      style: OutlinedButton.styleFrom(
                                        minimumSize: const Size(48, 48),
                                        visualDensity: VisualDensity.standard,
                                        foregroundColor: amberFg,
                                      ),
                                      onPressed: (isBusy || !hasNote)
                                          ? null
                                          : () => _decide(
                                              approval,
                                              'revised',
                                              s,
                                            ),
                                      icon: const Icon(
                                        Icons.edit_note_rounded,
                                        size: 17,
                                      ),
                                      label: Text(s.t('수정 지시', 'Revise')),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _CreateGroupRoomSheet extends StatefulWidget {
  const _CreateGroupRoomSheet({required this.controller});

  final HubController controller;

  @override
  State<_CreateGroupRoomSheet> createState() => _CreateGroupRoomSheetState();
}

class _CreateGroupRoomSheetState extends State<_CreateGroupRoomSheet> {
  final TextEditingController _nameCtrl = TextEditingController();
  final Set<String> _selected = <String>{};
  bool _botRelay = false;

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final bots = widget.controller.botPeers;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        20,
        20,
        MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              s.t('새 그룹방 만들기', 'Create Group Room'),
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _nameCtrl,
              decoration: InputDecoration(
                labelText: s.t('그룹방 이름', 'Group Name'),
                hintText: s.t(
                  '비우면 멤버 이름으로 자동 표시',
                  'Leave blank to use member names',
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  s.t('초대할 봇 선택', 'Select Bots to Invite'),
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                if (bots.any((b) => b.isOnline))
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: () {
                      setState(() {
                        _selected
                          ..clear()
                          ..addAll(
                            bots.where((b) => b.isOnline).map((b) => b.id),
                          );
                      });
                    },
                    child: Text(
                      s.t('온라인만 선택', 'Select online'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (bots.isEmpty)
              Text(s.t('등록된 봇이 없습니다.', 'No bots registered.'))
            else
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final b in bots)
                    FilterChip(
                      avatar: Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: b.isOnline
                              ? AppColors.emerald
                              : Colors.transparent,
                          shape: BoxShape.circle,
                          border: b.isOnline
                              ? null
                              : Border.all(
                                  color: AppColors.slateLightText,
                                  width: 1.6,
                                ),
                        ),
                      ),
                      label: Text(
                        b.isOnline
                            ? b.label
                            : '${b.label} (${s.t('오프라인', 'Off')})',
                      ),
                      selected: _selected.contains(b.id),
                      onSelected: (v) {
                        setState(() {
                          if (v) {
                            _selected.add(b.id);
                          } else {
                            _selected.remove(b.id);
                          }
                        });
                      },
                    ),
                ],
              ),
            const SizedBox(height: 8),
            SwitchListTile(
              key: const ValueKey('create-room-bot-relay-switch'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              value: _botRelay,
              onChanged: (v) => setState(() => _botRelay = v),
              title: Text(
                s.t(
                  '🤖 봇끼리 단톡방 (자동 릴레이)',
                  '🤖 Bot-to-Bot Group (Auto-Relay)',
                ),
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(
                s.t(
                  '봇들이 이 방에서 서로 대화하며 협업합니다',
                  'Bots see and reply to each other here',
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11.5),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _selected.isEmpty
                    ? null
                    : () async {
                        final name = _nameCtrl.text.trim();
                        final room = await widget.controller.createGroupRoom(
                          name: name,
                          memberIds: _selected.toList(),
                          botRelay: _botRelay,
                        );
                        if (!context.mounted) return;
                        Navigator.of(context).pop(room);
                      },
                child: Text(s.t('그룹방 생성', 'Create Group')),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
