import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../l10n/app_strings.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/typing_dots.dart';
import 'chat_room_screen.dart';

class ChatsTab extends StatelessWidget {
  const ChatsTab({super.key, required this.controller});

  final HubController controller;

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
    final nameCtrl = TextEditingController();
    final selected = <String>{};
    var botRelay = false;
    final bots = controller.botPeers;

    final created = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            return Padding(
              padding: EdgeInsets.fromLTRB(
                20,
                20,
                20,
                MediaQuery.of(ctx).viewInsets.bottom + 20,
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
                      controller: nameCtrl,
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
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                            ),
                            onPressed: () {
                              setModalState(() {
                                selected
                                  ..clear()
                                  ..addAll(
                                    bots
                                        .where((b) => b.isOnline)
                                        .map((b) => b.id),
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
                            Opacity(
                              opacity: b.isOnline ? 1.0 : 0.48,
                              child: FilterChip(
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
                                            color: AppColors.darkMuted,
                                            width: 1.6,
                                          ),
                                  ),
                                ),
                                label: Text(
                                  b.isOnline
                                      ? b.label
                                      : '${b.label} (${s.t('오프라인', 'Off')})',
                                ),
                                selected: selected.contains(b.id),
                                onSelected: (v) {
                                  setModalState(() {
                                    if (v) {
                                      selected.add(b.id);
                                    } else {
                                      selected.remove(b.id);
                                    }
                                  });
                                },
                              ),
                            ),
                        ],
                      ),
                    const SizedBox(height: 8),
                    SwitchListTile(
                      key: const ValueKey('create-room-bot-relay-switch'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      value: botRelay,
                      onChanged: (v) => setModalState(() => botRelay = v),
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
                        onPressed: selected.isEmpty
                            ? null
                            : () async {
                                final name = nameCtrl.text.trim();
                                final room = await controller.createGroupRoom(
                                  name: name,
                                  memberIds: selected.toList(),
                                  botRelay: botRelay,
                                );
                                if (!ctx.mounted) return;
                                Navigator.of(ctx).pop(true);
                                if (!context.mounted) return;
                                Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder: (_) => ChatRoomScreen(
                                      controller: controller,
                                      roomId: room.id,
                                    ),
                                  ),
                                );
                              },
                        child: Text(s.t('그룹방 생성', 'Create Group')),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    if (created == true && context.mounted) {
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
    final roomIds = List<String>.from(controller.allRoomIds);
    // Keep 'all' and 'history' at top, then sort rest by latest message id desc.
    if (roomIds.isNotEmpty && !roomIds.contains('history')) {
      roomIds.insert(1, 'history');
    }
    roomIds.sort((a, b) {
      if (a == 'all') return -1;
      if (b == 'all') return 1;
      if (a == 'history') return -1;
      if (b == 'history') return 1;
      final ma = controller.latestMessageForRoom(a)?.id ?? 0;
      final mb = controller.latestMessageForRoom(b)?.id ?? 0;
      return mb.compareTo(ma);
    });

    final botPairRooms = controller.botToBotRooms;
    final hasBotPairSection = botPairRooms.isNotEmpty;
    final pendingApprovals = controller.pendingApprovals;
    final hasPendingApprovalBanner = pendingApprovals.isNotEmpty;
    final approvalBannerCount = hasPendingApprovalBanner ? 1 : 0;
    final totalItemCount =
        roomIds.length +
        approvalBannerCount +
        (hasBotPairSection ? 1 + botPairRooms.length : 0);

    return Scaffold(
      backgroundColor: isDark ? AppColors.darkChrome : Colors.white,
      body: RefreshIndicator(
        onRefresh: controller.refresh,
        child: totalItemCount == 0
            ? ListView(
                children: [
                  const SizedBox(height: 120),
                  Center(
                    child: Text(
                      s.t('연결된 대화방이 없습니다.', 'No connected chat rooms.'),
                    ),
                  ),
                ],
              )
            : ListView.separated(
                padding: const EdgeInsets.fromLTRB(0, 4, 0, 88),
                itemCount: totalItemCount,
                separatorBuilder: (_, idx) {
                  if (hasPendingApprovalBanner && idx == 0) {
                    return const SizedBox.shrink();
                  }
                  final itemIdx = idx - approvalBannerCount;
                  if (hasBotPairSection &&
                      (itemIdx == roomIds.length - 1 ||
                          itemIdx == roomIds.length)) {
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
                  if (hasPendingApprovalBanner && index == 0) {
                    final approval = pendingApprovals.first;
                    final targetRoomId = 'direct:${approval.requesterId}';
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 7),
                      child: Material(
                        key: const ValueKey('chats-pending-approvals-banner'),
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: () {
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => ChatRoomScreen(
                                  controller: controller,
                                  roomId: targetRoomId,
                                ),
                              ),
                            );
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 13,
                              vertical: 11,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.amber.withValues(alpha: 0.13),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: AppColors.amber.withValues(alpha: 0.38),
                              ),
                            ),
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.verified_user_outlined,
                                  size: 19,
                                  color: AppColors.amber,
                                ),
                                const SizedBox(width: 9),
                                Expanded(
                                  child: Text(
                                    s.t(
                                      '🔔 승인 대기 ${pendingApprovals.length}건 · ${approval.requesterAlias}: ${approval.title}',
                                      '🔔 ${pendingApprovals.length} pending approval(s) · ${approval.requesterAlias}: ${approval.title}',
                                    ),
                                    style: const TextStyle(
                                      fontSize: 12.8,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                const Icon(
                                  Icons.chevron_right_rounded,
                                  size: 20,
                                  color: AppColors.amber,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  }
                  final itemIndex = index - approvalBannerCount;
                  if (hasBotPairSection && itemIndex == roomIds.length) {
                    return Container(
                      margin: EdgeInsets.only(top: roomIds.isNotEmpty ? 8 : 0),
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
                            color: AppColors.violet,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            s.t('봇끼리 대화', 'Bot-to-Bot Chats'),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.1,
                              color: cs.onSurface.withValues(alpha: 0.72),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.violet.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '${botPairRooms.length}',
                              style: const TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: AppColors.violet,
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  }

                  if (hasBotPairSection && itemIndex > roomIds.length) {
                    final pair = botPairRooms[itemIndex - roomIds.length - 1];
                    final latest = pair.latestMessage;
                    final title = controller.roomTitle(pair.id);
                    final peerA = controller.peerById(pair.peerAId);
                    final peerB = controller.peerById(pair.peerBId);
                    final bothOffline =
                        (peerA?.isOnline != true) && (peerB?.isOnline != true);
                    final senderPrefix =
                        '${controller.senderLabelFor(latest)}: ';
                    final preview = latest.text.trim().isNotEmpty
                        ? '$senderPrefix${latest.text.trim()}'
                        : '$senderPrefix${s.t('📎 첨부파일 ${latest.attachments.length}개', '📎 ${latest.attachments.length} attachment(s)')}';
                    return InkWell(
                      key: ValueKey('peer-room-${pair.id}'),
                      onTap: () {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => ChatRoomScreen(
                              controller: controller,
                              roomId: pair.id,
                            ),
                          ),
                        );
                      },
                      child: Opacity(
                        opacity: bothOffline ? 0.50 : 1.0,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 11,
                          ),
                          child: Row(
                            children: [
                              _buildBotPairAvatar(
                                pair.peerAId,
                                pair.peerBId,
                                isDark,
                              ),
                              const SizedBox(width: 13),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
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
                                        const Spacer(),
                                        Text(
                                          _formatTime(latest.sentAt, s),
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: cs.onSurface.withValues(
                                              alpha: 0.45,
                                            ),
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
                                        color: cs.onSurface.withValues(
                                          alpha: 0.62,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  }

                  final roomId = roomIds[itemIndex];
                  final title = controller.roomTitle(roomId);
                  final memberCount = controller.roomMemberCount(roomId);
                  final latest = controller.latestMessageForRoom(roomId);
                  final unread = controller.unreadCountForRoom(roomId);
                  final typing = controller.typingPeersForRoom(roomId);

                  final isAll = roomId == 'all';
                  final isHistory = roomId == 'history';
                  final isDirect = roomId.startsWith('direct:');
                  final isTaskTopic = roomId.startsWith('task:');
                  final peer = isDirect
                      ? controller.peerById(roomId.substring(7))
                      : null;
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
                                  ? s.t(
                                      '온라인 · 1:1 대화 가능',
                                      'Online · Ready for 1:1 chat',
                                    )
                                  : s.t(
                                      '오프라인 · 메시지 큐 대기',
                                      'Offline · Queued for delivery',
                                    ))
                            : isTaskTopic
                            ? s.t(
                                '업무 주제방 · 대화를 시작해 보세요',
                                'Task topic · Start a conversation',
                              )
                            : s.t('초대된 그룹 대화방', 'Group chat room'));

                  Widget? typingPreview;
                  if (typing.isNotEmpty) {
                    final first = typing.first;
                    final phaseColor = switch (first.phase) {
                      'waiting' => AppColors.amber,
                      'queued' => AppColors.amber,
                      'working' => AppColors.cyan,
                      _ => AppColors.teal,
                    };
                    final typingText = isDirect
                        ? switch (first.phase) {
                            'waiting' => s.t('승인 대기 중…', 'Awaiting approval…'),
                            'queued' => s.t('메시지 전달 중…', 'Delivering message…'),
                            _ => s.t('답변 입력 중…', 'Typing…'),
                          }
                        : (typing.length == 1
                              ? s.t(
                                  '${first.name} 입력 중…',
                                  '${first.name} is typing…',
                                )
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
                            ? AppColors.rose
                            : !peer.isOnline
                            ? (isDark
                                  ? AppColors.darkMuted
                                  : AppColors.lightMuted)
                            : peer.isWaiting
                            ? AppColors.amber
                            : AppColors.cyan)
                      : (isTaskTopic ? AppColors.amber : AppColors.violet);
                  final List<Color> avatarGrad = isOfflinePeer
                      ? (isDark
                            ? const [Color(0xFF475569), Color(0xFF334155)]
                            : const [Color(0xFFCBD5E1), Color(0xFF94A3B8)])
                      : [accent, Color.lerp(accent, Colors.black, 0.16)!];

                  return InkWell(
                    key: isTaskTopic
                        ? ValueKey('task-topic-row-$roomId')
                        : null,
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => ChatRoomScreen(
                            controller: controller,
                            roomId: roomId,
                          ),
                        ),
                      );
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 11,
                      ),
                      child: Row(
                        children: [
                          Opacity(
                            opacity: isOfflinePeer ? 0.48 : 1.0,
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                if (!isDirect &&
                                    !isAll &&
                                    !isHistory &&
                                    !isTaskTopic)
                                  _buildGroupMosaicAvatar(
                                    roomId,
                                    isDark,
                                    accent,
                                  )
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
                                            ? (isDark
                                                  ? AppColors.darkChrome
                                                  : Colors.white)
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
                                                              : AppColors
                                                                    .emerald)
                                                          .withValues(
                                                            alpha: 0.55,
                                                          ),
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
                                Opacity(
                                  opacity: isOfflinePeer ? 0.50 : 1.0,
                                  child: Row(
                                    children: [
                                      Flexible(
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
                                      if (peer != null &&
                                          !peer.isHuman &&
                                          peer.notifyMuted) ...[
                                        const SizedBox(width: 5),
                                        Icon(
                                          Icons.notifications_off_outlined,
                                          key: ValueKey(
                                            'chat-notify-muted-${peer.id}',
                                          ),
                                          size: 14,
                                          color: cs.onSurface.withValues(
                                            alpha: 0.48,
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
                                              alpha: 0.48,
                                            ),
                                          ),
                                        ),
                                      ],
                                      if (badgeLabel != null) ...[
                                        const SizedBox(width: 6),
                                        Container(
                                          key: isTaskTopic
                                              ? ValueKey(
                                                  'task-topic-badge-$roomId',
                                                )
                                              : null,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 5,
                                            vertical: 1,
                                          ),
                                          decoration: BoxDecoration(
                                            color: badgeColor.withValues(
                                              alpha: 0.14,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              4,
                                            ),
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
                                              Text(
                                                badgeLabel,
                                                style: TextStyle(
                                                  fontSize: 9.5,
                                                  fontWeight: FontWeight.w700,
                                                  color: badgeColor,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                      const Spacer(),
                                      if (latest != null)
                                        Text(
                                          _formatTime(latest.sentAt, s),
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: cs.onSurface.withValues(
                                              alpha: 0.45,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: Opacity(
                                        opacity: isOfflinePeer ? 0.50 : 1.0,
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
                                                  alpha: 0.62,
                                                ),
                                              ),
                                            ),
                                      ),
                                    ),
                                    if (unread > 0) ...[
                                      const SizedBox(width: 8),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 7,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: AppColors.rose,
                                          borderRadius: BorderRadius.circular(
                                            999,
                                          ),
                                        ),
                                        child: Text(
                                          unread > 99 ? '99+' : '$unread',
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w700,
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
                  );
                },
              ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'chats-new-group-fab',
        onPressed: () => _showCreateGroupDialog(context),
        icon: const Icon(Icons.group_add_outlined, size: 20),
        label: Text(s.t('새 그룹방', 'New Group')),
      ),
    );
  }
}
