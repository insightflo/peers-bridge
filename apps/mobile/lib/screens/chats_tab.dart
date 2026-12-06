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

  String _formatTime(String iso) {
    if (iso.isEmpty) return '';
    try {
      final dt = DateTime.parse(iso).toLocal();
      final now = DateTime.now();
      if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
        return DateFormat('HH:mm').format(dt);
      }
      return DateFormat('M/d').format(dt);
    } catch (_) {
      return '';
    }
  }

  Future<void> _showCreateGroupDialog(BuildContext context) async {
    final s = AppStrings.of(context, controller);
    final nameCtrl = TextEditingController();
    final selected = <String>{};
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
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          onPressed: () {
                            setModalState(() {
                              selected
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
                            label: Text(b.label),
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
                      ],
                    ),
                  const SizedBox(height: 16),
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
            );
          },
        );
      },
    );
    nameCtrl.dispose();
    if (created == true && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(s.t('새 그룹방이 생성되었습니다.', 'Group room created.')),
        ),
      );
    }
  }

  String _avatarMonogram(String title) {
    final clean = title.trim();
    if (clean.isEmpty) return '?';
    final runes = clean.runes.toList();
    if (runes.length == 1) return String.fromCharCode(runes.first);
    final first = String.fromCharCode(runes.first);
    // Korean names (e.g. 운영봇 -> 맥대, 리서처 -> 리서처) look super sharp with 2 chars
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

    return Scaffold(
      backgroundColor: isDark ? AppColors.darkBg : AppColors.lightBg,
      body: RefreshIndicator(
        onRefresh: controller.refresh,
        child: roomIds.isEmpty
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
                padding: const EdgeInsets.fromLTRB(0, 6, 0, 84),
                itemCount: roomIds.length,
                separatorBuilder: (_, _) => Divider(
                  height: 1,
                  indent: 78,
                  endIndent: 16,
                  color: isDark
                      ? AppColors.darkBorderSubtle
                      : AppColors.lightBorder.withValues(alpha: 0.65),
                ),
                itemBuilder: (context, index) {
                  final roomId = roomIds[index];
                  final title = controller.roomTitle(roomId);
                  final memberCount = controller.roomMemberCount(roomId);
                  final latest = controller.latestMessageForRoom(roomId);
                  final unread = controller.unreadCountForRoom(roomId);
                  final typing = controller.typingPeersForRoom(roomId);

                  final isAll = roomId == 'all';
                  final isHistory = roomId == 'history';
                  final isDirect = roomId.startsWith('direct:');
                  final peer = isDirect
                      ? controller.peerById(roomId.substring(7))
                      : null;

                  final accent = isAll
                      ? AppColors.teal
                      : isHistory
                      ? AppColors.amber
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
                                  ? s.t('⏸ 일시정지됨 · 송수신 차단', '⏸ Paused · Messaging blocked')
                                  : peer?.summary.isNotEmpty == true
                                  ? peer!.summary
                                  : peer?.isOnline == true
                                  ? s.t('온라인 · 1:1 대화 가능', 'Online · Ready for 1:1 chat')
                                  : s.t('오프라인 · 메시지 큐 대기', 'Offline · Queued for delivery'))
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

                  final String? badgeLabel = peer == null
                      ? null
                      : peer.muted
                      ? s.t('일시정지', 'PAUSED')
                      : peer.isWaiting
                      ? s.t('승인대기', 'WAITING')
                      : peer.isWorking
                      ? s.t('작업중', 'WORKING')
                      : null;
                  final Color badgeColor = peer == null
                      ? AppColors.cyan
                      : peer.muted
                      ? AppColors.rose
                      : peer.isWaiting
                      ? AppColors.amber
                      : AppColors.cyan;

                  return InkWell(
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
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Container(
                                width: 48,
                                height: 48,
                                decoration: BoxDecoration(
                                  color: accent.withValues(
                                    alpha: isDark ? 0.18 : 0.14,
                                  ),
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(
                                    color: accent.withValues(
                                      alpha: isDark ? 0.48 : 0.35,
                                    ),
                                    width: 1.1,
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: isAll
                                    ? Icon(
                                        Icons.hub_outlined,
                                        color: accent,
                                        size: 22,
                                      )
                                    : isHistory
                                    ? Icon(
                                        Icons.history_rounded,
                                        color: accent,
                                        size: 22,
                                      )
                                    : !isDirect
                                    ? Icon(
                                        Icons.groups_rounded,
                                        color: accent,
                                        size: 22,
                                      )
                                    : Text(
                                        _avatarMonogram(title),
                                        style: TextStyle(
                                          color: isDark
                                              ? AppColors.darkText
                                              : accent,
                                          fontWeight: FontWeight.w700,
                                          fontSize: 15,
                                          letterSpacing: -0.3,
                                        ),
                                      ),
                              ),
                              if (peer != null)
                                Positioned(
                                  right: -2,
                                  bottom: -2,
                                  child: Container(
                                    width: 13,
                                    height: 13,
                                    decoration: BoxDecoration(
                                      color: peer.muted
                                          ? AppColors.rose
                                          : peer.isWaiting
                                          ? AppColors.amber
                                          : peer.isWorking
                                          ? AppColors.cyan
                                          : peer.isOnline
                                          ? AppColors.emerald
                                          : AppColors.darkMuted,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: isDark
                                            ? AppColors.darkBg
                                            : AppColors.lightBg,
                                        width: 2.2,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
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
                                        child: Text(
                                          badgeLabel,
                                          style: TextStyle(
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.w700,
                                            color: badgeColor,
                                          ),
                                        ),
                                      ),
                                    ],
                                    const Spacer(),
                                    if (latest != null)
                                      Text(
                                        _formatTime(latest.sentAt),
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: cs.onSurface.withValues(
                                            alpha: 0.48,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Row(
                                  children: [
                                    Expanded(
                                      child:
                                          typingPreview ??
                                          Text(
                                            preview,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13,
                                              color: cs.onSurface.withValues(
                                                alpha: 0.64,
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
        backgroundColor: isDark ? AppColors.primaryBg : AppColors.lightTeal,
        foregroundColor: isDark ? AppColors.primaryText : Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: isDark ? AppColors.primaryBorder : AppColors.lightTeal,
          ),
        ),
        onPressed: () => _showCreateGroupDialog(context),
        icon: const Icon(Icons.group_add_outlined, size: 20),
        label: Text(
          s.t('새 그룹방', 'New Group'),
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
      ),
    );
  }
}
