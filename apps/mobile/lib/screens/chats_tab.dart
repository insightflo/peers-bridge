import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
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
                  const Text(
                    '새 그룹방 만들기',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: '그룹방 이름',
                      hintText: '예: 배포 점검팀',
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    '초대할 봇 선택',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 8),
                  if (bots.isEmpty)
                    const Text('등록된 봇이 없습니다.')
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
                      onPressed: () async {
                        final name = nameCtrl.text.trim();
                        if (name.isEmpty || selected.isEmpty) return;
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
                      child: const Text('그룹방 생성'),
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
        const SnackBar(content: Text('새 그룹방이 생성되었습니다.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final roomIds = List<String>.from(controller.allRoomIds);
    // Keep 'all' at top, then sort rest by latest message id desc.
    roomIds.sort((a, b) {
      if (a == 'all') return -1;
      if (b == 'all') return 1;
      final ma = controller.latestMessageForRoom(a)?.id ?? 0;
      final mb = controller.latestMessageForRoom(b)?.id ?? 0;
      return mb.compareTo(ma);
    });

    return Scaffold(
      body: RefreshIndicator(
        onRefresh: controller.refresh,
        child: roomIds.isEmpty
            ? ListView(
                children: const [
                  SizedBox(height: 120),
                  Center(child: Text('연결된 대화방이 없습니다.')),
                ],
              )
            : ListView.separated(
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: roomIds.length,
                separatorBuilder: (_, _) => Divider(
                  height: 1,
                  indent: 72,
                  color: cs.outline.withValues(alpha: 0.3),
                ),
                itemBuilder: (context, index) {
                  final roomId = roomIds[index];
                  final title = controller.roomTitle(roomId);
                  final latest = controller.latestMessageForRoom(roomId);
                  final unread = controller.unreadCountForRoom(roomId);

                  final isAll = roomId == 'all';
                  final isDirect = roomId.startsWith('direct:');
                  final peer = isDirect
                      ? controller.peerById(roomId.substring(7))
                      : null;

                  final preview = latest != null
                      ? (latest.text.trim().isNotEmpty
                          ? latest.text.trim()
                          : '📎 첨부파일 ${latest.attachments.length}개')
                      : (isAll
                          ? '온라인 봇 ${controller.onlineBots.length}명에게 동시 전달'
                          : isDirect
                              ? (peer?.summary.isNotEmpty == true
                                  ? peer!.summary
                                  : '1:1 대화 시작하기')
                              : '초대된 그룹 대화방');

                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 4,
                    ),
                    leading: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        CircleAvatar(
                          radius: 23,
                          backgroundColor: isAll
                              ? cs.primary.withValues(alpha: 0.18)
                              : isDirect
                                  ? cs.secondary.withValues(alpha: 0.16)
                                  : AppColors.amber.withValues(alpha: 0.16),
                          child: Icon(
                            isAll
                                ? Icons.campaign_outlined
                                : isDirect
                                    ? Icons.smart_toy_outlined
                                    : Icons.groups_outlined,
                            color: isAll
                                ? cs.primary
                                : isDirect
                                    ? cs.secondary
                                    : AppColors.amber,
                          ),
                        ),
                        if (peer != null)
                          Positioned(
                            right: -1,
                            bottom: -1,
                            child: Container(
                              width: 12,
                              height: 12,
                              decoration: BoxDecoration(
                                color: peer.isWorking
                                    ? AppColors.cyan
                                    : peer.isOnline
                                        ? AppColors.emerald
                                        : AppColors.darkMuted,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: Theme.of(context)
                                      .scaffoldBackgroundColor,
                                  width: 2,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    title: Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 15,
                            ),
                          ),
                        ),
                        if (latest != null)
                          Text(
                            _formatTime(latest.sentAt),
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.onSurface.withValues(alpha: 0.55),
                            ),
                          ),
                      ],
                    ),
                    subtitle: Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              preview,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                color: cs.onSurface.withValues(alpha: 0.68),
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
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                unread > 99 ? '99+' : '$unread',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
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
                  );
                },
              ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _showCreateGroupDialog(context),
        icon: const Icon(Icons.group_add_outlined),
        label: const Text('새 그룹방'),
      ),
    );
  }
}
