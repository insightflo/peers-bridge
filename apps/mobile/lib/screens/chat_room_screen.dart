import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';

typedef PendingAttachmentPicker = Future<List<PendingAttachment>> Function();
typedef AttachmentLauncher = Future<bool> Function(Uri uri);

class ChatRoomScreen extends StatefulWidget {
  const ChatRoomScreen({
    super.key,
    required this.controller,
    required this.roomId,
    this.attachmentPicker,
    this.attachmentLauncher,
  });

  final HubController controller;
  final String roomId;
  final PendingAttachmentPicker? attachmentPicker;
  final AttachmentLauncher? attachmentLauncher;

  @override
  State<ChatRoomScreen> createState() => _ChatRoomScreenState();
}

class _ChatRoomScreenState extends State<ChatRoomScreen> {
  final _textCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();

  static const int _maxAttachments = 5;

  bool _sending = false;
  bool _createTask = false;
  ChatMessage? _replyTo;
  final Set<String> _mentionIds = {};
  final List<PendingAttachment> _pendingAttachments = [];

  @override
  void initState() {
    super.initState();
    widget.controller.setOpenRoom(widget.roomId);
    widget.controller.addListener(_onStateChanged);
    _scrollCtrl.addListener(_onScroll);
    widget.controller.loadRoomInitial(widget.roomId).then((_) {
      _scrollToBottom();
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onStateChanged);
    widget.controller.setOpenRoom(null);
    _scrollCtrl.dispose();
    _textCtrl.dispose();
    super.dispose();
  }

  void _onStateChanged() {
    if (mounted) setState(() {});
  }

  void _onScroll() {
    if (_scrollCtrl.hasClients && _scrollCtrl.position.pixels <= 80) {
      widget.controller.loadOlderRoomMessages(widget.roomId);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.animateTo(
          _scrollCtrl.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<List<PendingAttachment>> _defaultPickAttachments() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.any,
      allowMultiple: true,
      withData: true,
    );
    if (result == null) return const [];
    return [
      for (final file in result.files)
        if (file.bytes != null && file.bytes!.isNotEmpty)
          PendingAttachment(name: file.name, bytes: file.bytes!),
    ];
  }

  Future<void> _addAttachments() async {
    if (_sending) return;
    if (_pendingAttachments.length >= _maxAttachments) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('첨부파일은 최대 5개까지 선택할 수 있습니다.')),
      );
      return;
    }

    List<PendingAttachment> picked;
    try {
      picked = await (widget.attachmentPicker ?? _defaultPickAttachments)();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('파일을 열 수 없습니다: $e')));
      return;
    }
    if (!mounted) return;

    final usable = picked.where((item) => item.bytes.isNotEmpty).toList();
    if (usable.isEmpty) return;
    final remaining = _maxAttachments - _pendingAttachments.length;
    final accepted = usable.take(remaining).toList();
    setState(() => _pendingAttachments.addAll(accepted));
    if (usable.length > accepted.length) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('첨부파일은 최대 5개까지 선택할 수 있습니다.')),
      );
    }
  }

  Future<void> _openAttachment(MessageAttachment att) async {
    final rawUrl = widget.controller.client?.attachmentUrl(
      att.id,
      inline: false,
    );
    if (rawUrl == null) return;
    final launcher =
        widget.attachmentLauncher ??
        (uri) => launchUrl(uri, mode: LaunchMode.externalApplication);
    var opened = false;
    try {
      opened = await launcher(Uri.parse(rawUrl));
    } catch (_) {}
    if (!mounted || opened) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('첨부파일을 열 수 없습니다: ${att.name}')));
  }

  Future<void> _send() async {
    final text = _textCtrl.text.trim();
    if ((text.isEmpty && _pendingAttachments.isEmpty) || _sending) return;
    final attachments = List<PendingAttachment>.unmodifiable(
      _pendingAttachments,
    );
    setState(() => _sending = true);
    try {
      await widget.controller.sendRoomMessage(
        roomId: widget.roomId,
        text: text,
        replyToId: _replyTo?.id,
        createTask: _createTask,
        mentionPeerIds: _mentionIds.isEmpty ? null : _mentionIds.toList(),
        attachments: attachments.isEmpty ? null : attachments,
      );
      _textCtrl.clear();
      setState(() {
        _replyTo = null;
        _createTask = false;
        _mentionIds.clear();
        _pendingAttachments.clear();
      });
      _scrollToBottom();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('전송 실패: $e')));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  String _formatClock(String iso) {
    try {
      return DateFormat('HH:mm').format(DateTime.parse(iso).toLocal());
    } catch (_) {
      return '';
    }
  }

  List<PeerInfo> _mentionableBots() {
    if (widget.roomId.startsWith('direct:')) return const [];
    if (widget.roomId == 'all') return controllerBots();
    final room = widget.controller.rooms
        .where((r) => r.id == widget.roomId)
        .firstOrNull;
    if (room == null) return controllerBots();
    return room.members
        .map(widget.controller.peerById)
        .whereType<PeerInfo>()
        .toList();
  }

  List<PeerInfo> controllerBots() => widget.controller.botPeers;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final messages = widget.controller.messagesForRoom(widget.roomId);
    final loading = widget.controller.isLoadingRoom(widget.roomId);
    final myId = widget.controller.mePeer?.id;
    final mentionBots = _mentionableBots();
    final msgById = <int, ChatMessage>{for (final m in messages) m.id: m};
    final canSend =
        !_sending &&
        (_textCtrl.text.trim().isNotEmpty || _pendingAttachments.isNotEmpty);

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.controller.roomTitle(widget.roomId),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            Text(
              widget.roomId == 'all'
                  ? '온라인 봇 ${widget.controller.onlineBots.length}명'
                  : widget.roomId.startsWith('direct:')
                  ? (widget.controller
                                .peerById(widget.roomId.substring(7))
                                ?.isOnline ==
                            true
                        ? '온라인'
                        : '오프라인')
                  : '그룹 대화방',
              style: TextStyle(
                fontSize: 11,
                color: cs.onSurface.withValues(alpha: 0.6),
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '새로고침',
            icon: const Icon(Icons.refresh),
            onPressed: () => widget.controller.loadRoomInitial(widget.roomId),
          ),
        ],
      ),
      body: Column(
        children: [
          if (loading && messages.isEmpty)
            const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: messages.isEmpty
                ? Center(
                    child: Text(
                      '아직 대화가 없습니다.\n아래에서 봇에게 첫 메시지를 보내보세요!',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: cs.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: _scrollCtrl,
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 16),
                    itemCount: messages.length + (loading ? 1 : 0),
                    itemBuilder: (context, idx) {
                      if (loading && idx == 0) {
                        return const Padding(
                          padding: EdgeInsets.symmetric(vertical: 10),
                          child: Center(
                            child: SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                        );
                      }
                      final m = messages[loading ? idx - 1 : idx];
                      final isMine =
                          m.fromId == myId || m.fromId == 'dashboard';
                      final quoted = m.replyToId != null
                          ? msgById[m.replyToId!]
                          : null;

                      final bubbleBg = isMine
                          ? AppColors.kakaoYellow
                          : (isDark ? const Color(0xFF232C3D) : Colors.white);
                      final bubbleFg = isMine
                          ? const Color(0xFF191919)
                          : (isDark
                                ? AppColors.darkText
                                : const Color(0xFF111827));

                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Column(
                          crossAxisAlignment: isMine
                              ? CrossAxisAlignment.end
                              : CrossAxisAlignment.start,
                          children: [
                            if (!isMine)
                              Padding(
                                padding: const EdgeInsets.only(
                                  left: 4,
                                  bottom: 3,
                                ),
                                child: Text(
                                  m.senderLabel,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurface.withValues(alpha: 0.72),
                                  ),
                                ),
                              ),
                            Row(
                              mainAxisAlignment: isMine
                                  ? MainAxisAlignment.end
                                  : MainAxisAlignment.start,
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                if (isMine)
                                  Padding(
                                    padding: const EdgeInsets.only(
                                      right: 6,
                                      bottom: 2,
                                    ),
                                    child: Text(
                                      _formatClock(m.sentAt),
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        color: cs.onSurface.withValues(
                                          alpha: 0.5,
                                        ),
                                      ),
                                    ),
                                  ),
                                Flexible(
                                  child: GestureDetector(
                                    onLongPress: () =>
                                        _showMessageActions(context, m),
                                    child: Container(
                                      constraints: BoxConstraints(
                                        maxWidth:
                                            MediaQuery.of(context).size.width *
                                            0.74,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 9,
                                      ),
                                      decoration: BoxDecoration(
                                        color: bubbleBg,
                                        borderRadius: BorderRadius.only(
                                          topLeft: const Radius.circular(14),
                                          topRight: const Radius.circular(14),
                                          bottomLeft: Radius.circular(
                                            isMine ? 14 : 4,
                                          ),
                                          bottomRight: Radius.circular(
                                            isMine ? 4 : 14,
                                          ),
                                        ),
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (quoted != null)
                                            Container(
                                              margin: const EdgeInsets.only(
                                                bottom: 6,
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 8,
                                                    vertical: 4,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: Colors.black.withValues(
                                                  alpha: 0.08,
                                                ),
                                                borderRadius:
                                                    BorderRadius.circular(8),
                                              ),
                                              child: Text(
                                                '↪ ${quoted.senderLabel}: ${quoted.text}',
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  color: bubbleFg.withValues(
                                                    alpha: 0.8,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          if (m.text.trim().isNotEmpty)
                                            SelectableText(
                                              m.text,
                                              style: TextStyle(
                                                fontSize: 14,
                                                height: 1.4,
                                                color: bubbleFg,
                                              ),
                                            ),
                                          for (final att in m.attachments)
                                            Padding(
                                              padding: const EdgeInsets.only(
                                                top: 6,
                                              ),
                                              child: _buildAttachment(
                                                context,
                                                att,
                                                bubbleFg,
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                                if (!isMine)
                                  Padding(
                                    padding: const EdgeInsets.only(
                                      left: 6,
                                      bottom: 2,
                                    ),
                                    child: Text(
                                      _formatClock(m.sentAt),
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        color: cs.onSurface.withValues(
                                          alpha: 0.5,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          if (mentionBots.isNotEmpty)
            SizedBox(
              height: 38,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                children: [
                  for (final bot in mentionBots)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: FilterChip(
                        visualDensity: VisualDensity.compact,
                        label: Text(
                          '@${bot.label}',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        selected: _mentionIds.contains(bot.id),
                        onSelected: (v) {
                          setState(() {
                            if (v) {
                              _mentionIds.add(bot.id);
                            } else {
                              _mentionIds.remove(bot.id);
                            }
                          });
                        },
                      ),
                    ),
                ],
              ),
            ),
          if (_replyTo != null)
            Container(
              color: cs.surface,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: Row(
                children: [
                  Icon(Icons.reply, size: 16, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${_replyTo!.senderLabel}: ${_replyTo!.text}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 16),
                    onPressed: () => setState(() => _replyTo = null),
                  ),
                ],
              ),
            ),
          SafeArea(
            top: false,
            child: Container(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
              decoration: BoxDecoration(
                color: cs.surface,
                border: Border(
                  top: BorderSide(color: cs.outline.withValues(alpha: 0.4)),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_pendingAttachments.isNotEmpty)
                    SizedBox(
                      height: 42,
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Row(
                          children: [
                            for (
                              var index = 0;
                              index < _pendingAttachments.length;
                              index++
                            )
                              Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: InputChip(
                                  visualDensity: VisualDensity.compact,
                                  avatar: const Icon(
                                    Icons.insert_drive_file_outlined,
                                    size: 16,
                                  ),
                                  label: ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 150,
                                    ),
                                    child: Text(
                                      _pendingAttachments[index].name,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  deleteIcon: const Icon(Icons.close, size: 16),
                                  onDeleted: _sending
                                      ? null
                                      : () => setState(
                                          () => _pendingAttachments.removeAt(
                                            index,
                                          ),
                                        ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  Row(
                    children: [
                      IconButton(
                        tooltip: '사진·파일 첨부',
                        onPressed: _sending ? null : _addAttachments,
                        icon: const Icon(Icons.attach_file),
                      ),
                      IconButton(
                        tooltip: '업무 현황판에 자동 등록(📌)',
                        onPressed: () =>
                            setState(() => _createTask = !_createTask),
                        icon: Icon(
                          _createTask
                              ? Icons.push_pin
                              : Icons.push_pin_outlined,
                          color: _createTask ? AppColors.amber : null,
                        ),
                      ),
                      Expanded(
                        child: TextField(
                          controller: _textCtrl,
                          minLines: 1,
                          maxLines: 4,
                          textInputAction: TextInputAction.send,
                          onChanged: (_) => setState(() {}),
                          onSubmitted: (_) => _send(),
                          decoration: InputDecoration(
                            hintText: _createTask
                                ? '📌 업무로 보낼 지시 입력…'
                                : '메시지 입력…',
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      FilledButton(
                        onPressed: canSend ? _send : null,
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                        ),
                        child: _sending
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.send, size: 18),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAttachment(
    BuildContext context,
    MessageAttachment att,
    Color fg,
  ) {
    final url = widget.controller.client?.attachmentUrl(att.id);
    final imgHeaders = widget.controller.client?.imageHeaders;
    if (att.isImage && url != null) {
      return GestureDetector(
        onTap: () {
          showDialog<void>(
            context: context,
            builder: (_) => Dialog(
              backgroundColor: Colors.black,
              child: InteractiveViewer(
                child: Image.network(url, headers: imgHeaders),
              ),
            ),
          );
        },
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Image.network(
            url,
            headers: imgHeaders,
            height: 170,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => Text(
              '🖼 ${att.name}',
              style: TextStyle(fontSize: 12, color: fg),
            ),
          ),
        ),
      );
    }
    final downloadUrl = widget.controller.client?.attachmentUrl(
      att.id,
      inline: false,
    );
    return GestureDetector(
      onTap: downloadUrl == null ? null : () => _openAttachment(att),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.insert_drive_file_outlined, size: 15, color: fg),
            const SizedBox(width: 5),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 190),
              child: Text(
                att.name,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: fg),
              ),
            ),
            const SizedBox(width: 5),
            Icon(
              Icons.open_in_new,
              size: 13,
              color: fg.withValues(alpha: 0.75),
            ),
          ],
        ),
      ),
    );
  }

  void _showMessageActions(BuildContext context, ChatMessage m) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.reply),
              title: const Text('인용 답장'),
              onTap: () {
                Navigator.of(ctx).pop();
                setState(() => _replyTo = m);
              },
            ),
            ListTile(
              leading: const Icon(Icons.copy),
              title: const Text('텍스트 복사'),
              onTap: () {
                Clipboard.setData(ClipboardData(text: m.text));
                Navigator.of(ctx).pop();
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('복사되었습니다.')));
              },
            ),
            ListTile(
              leading: const Icon(Icons.push_pin_outlined),
              title: const Text('업무 현황판에 등록'),
              onTap: () async {
                Navigator.of(ctx).pop();
                await widget.controller.createTask(
                  title: m.text.trim().isNotEmpty ? m.text.trim() : '메시지 업무',
                  dispatch: false,
                );
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('업무 현황판에 등록했습니다.')),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
