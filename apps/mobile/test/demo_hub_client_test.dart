import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

void main() {
  group('Demo hub constants and helpers', () {
    test('createDemoHubConfig returns expected demo profile', () {
      final ko = createDemoHubConfig(korean: true);
      expect(ko.id, kDemoHubId);
      expect(ko.url, kDemoHubUrl);
      expect(ko.name, contains('데모'));
      expect(isDemoHub(ko), isTrue);

      final en = createDemoHubConfig(korean: false);
      expect(en.id, kDemoHubId);
      expect(en.url, kDemoHubUrl);
      expect(en.name, contains('Demo'));
      expect(isDemoHub(en), isTrue);

      final real = const HubProfile(
        id: 'hub_1',
        name: 'My Hub',
        url: 'https://hub.example.com',
        token: 'tok',
      );
      expect(isDemoHub(real), isFalse);
      expect(isDemoHub(null), isFalse);
    });
  });

  group('DemoHubApiClient seeded state & read-only APIs', () {
    late DemoHubApiClient client;

    setUp(() {
      client = DemoHubApiClient(replyDelay: const Duration(milliseconds: 20));
    });

    tearDown(() {
      client.close();
    });

    test('health, connection test, version, and voice APIs work offline', () async {
      final health = await client.checkHealth();
      expect(health['ok'], isTrue);
      expect(health['version'], kAppVersion);
      expect(health['peers'], 4);

      final conn = await client.testConnection();
      expect(conn.ok, isTrue);
      expect(conn.peerCount, 4);

      final version = await client.fetchVersionInfo();
      expect(version.serverVersion, kAppVersion);
      expect(version.updateAvailable, isFalse);
      expect(version.deployMode, 'demo');

      expect(await client.fetchLatestRelease(), isNull);

      final updateRes = await client.triggerServerUpdate();
      expect(updateRes.ok, isFalse);
      expect(updateRes.error, 'demo_mode');

      final voiceCfg = await client.fetchVoiceConfig();
      expect(voiceCfg.source, 'demo');
      expect(voiceCfg.ttsProvider, 'device');

      final catalog = await client.fetchVoiceCatalog();
      expect(catalog.presets.length, greaterThanOrEqualTo(3));
      expect((await client.fetchVoiceVoices()).presets.length, catalog.presets.length);

      final callTok = await client.requestVoiceCallToken('scout');
      expect(callTok.mode, 'turn');
      expect(callTok.peerId, 'scout');
      expect(callTok.chatRoomId, 'direct:scout');

      expect(client.baseUrl, kDemoHubUrl);
      expect(client.imageHeaders, isEmpty);
      expect(
        client.attachmentUrl('demo_att_checklist'),
        '$kDemoHubUrl/attachments/demo_att_checklist?inline=1',
      );
    });

    test('snapshot contains peers, group room, quick-reply choices, attachment, and tasks', () async {
      final snap = await client.fetchSnapshot();

      expect(snap.peers.length, 4);
      final me = snap.peers.firstWhere((p) => p.id == 'me');
      final scout = snap.peers.firstWhere((p) => p.id == 'scout');
      final builder = snap.peers.firstWhere((p) => p.id == 'builder');
      final reviewer = snap.peers.firstWhere((p) => p.id == 'reviewer');

      expect(me.isHuman, isTrue);
      expect(scout.isOnline, isTrue);
      expect(scout.voiceLabel, isNotEmpty);
      expect(builder.isOnline, isTrue);
      expect(reviewer.isOnline, isFalse);

      expect(snap.rooms.map((r) => r.id), contains('grp:launch'));
      final launch = snap.rooms.firstWhere((r) => r.id == 'grp:launch');
      expect(launch.name, 'Launch Crew');
      expect(launch.members, containsAll(['scout', 'builder', 'reviewer']));

      // Welcome message in direct:scout has parseable quick-reply choices
      final scoutPage = await client.fetchRoomMessages('direct:scout');
      expect(scoutPage.messages, isNotEmpty);
      final parsed = extractMessageChoices(scoutPage.messages.last.text);
      expect(
        parsed.choices,
        equals(['프로젝트 상태 요약', '오늘 할 일 보기', '기능 안내']),
      );

      // Builder room contains sample text attachment card
      final builderPage = await client.fetchRoomMessages('direct:builder');
      expect(
        builderPage.messages.any(
          (m) => m.attachments.any((a) => a.name == 'release-checklist.md'),
        ),
        isTrue,
      );

      // Group room and All room are populated
      final groupPage = await client.fetchRoomMessages('grp:launch');
      expect(groupPage.messages.length, greaterThanOrEqualTo(3));
      final allPage = await client.fetchRoomMessages('all');
      expect(allPage.messages, isNotEmpty);

      // Tasks cover queued, in_progress, review, done
      expect(snap.taskCounts['queued'], 1);
      expect(snap.taskCounts['in_progress'], 1);
      expect(snap.taskCounts['review'], 1);
      expect(snap.taskCounts['done'], 1);
      expect(snap.tasks.length, 4);
    });

    test('English seeding populates English quick-reply choices', () async {
      final enClient = DemoHubApiClient(
        korean: false,
        replyDelay: const Duration(milliseconds: 10),
      );
      addTearDown(enClient.close);

      final page = await enClient.fetchRoomMessages('direct:scout');
      final parsed = extractMessageChoices(page.messages.last.text);
      expect(
        parsed.choices,
        equals(['Project status summary', "Show today's tasks", 'Feature guide']),
      );
    });

    test('fetchRoomMessages supports pagination via limit and beforeId', () async {
      final full = await client.fetchRoomMessages('grp:launch');
      expect(full.hasMore, isFalse);
      expect(full.messages.length, greaterThanOrEqualTo(4));

      final page1 = await client.fetchRoomMessages('grp:launch', limit: 2);
      expect(page1.messages.length, 2);
      expect(page1.hasMore, isTrue);
      expect(page1.nextBeforeId, page1.messages.first.id);

      final page2 = await client.fetchRoomMessages(
        'grp:launch',
        limit: 2,
        beforeId: page1.nextBeforeId,
      );
      expect(page2.messages.length, 2);
      expect(page2.messages.last.id, lessThan(page1.messages.first.id));
    });
  });

  group('DemoHubApiClient live stream & interactivity', () {
    late DemoHubApiClient client;

    setUp(() {
      client = DemoHubApiClient(replyDelay: const Duration(milliseconds: 25));
    });

    tearDown(() {
      client.close();
    });

    test('connectSse emits initial snapshot and live message + simulated bot reply', () async {
      final events = <SseEvent>[];
      final replyReceived = Completer<ChatMessage>();

      final sub = client.connectSse().listen((ev) {
        events.add(ev);
        if (ev.event == 'message') {
          final msg = ChatMessage.fromJson(ev.jsonData!);
          if (msg.fromId == 'scout' && !replyReceived.isCompleted) {
            replyReceived.complete(msg);
          }
        }
      });
      addTearDown(sub.cancel);

      // Wait briefly for initial snapshot frame
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(events, isNotEmpty);
      expect(events.first.event, 'snapshot');
      final initialSnap = HubSnapshot.fromJson(events.first.jsonData!);
      expect(initialSnap.peers.length, 4);

      await client.sendMessage(
        fromId: 'me',
        toId: 'scout',
        roomId: 'direct:scout',
        text: '프로젝트 상태 요약',
      );

      final reply = await replyReceived.future.timeout(
        const Duration(seconds: 2),
      );
      expect(reply.fromId, 'scout');
      expect(reply.toId, 'me');
      expect(reply.roomId, 'direct:scout');
      expect(reply.text, contains('데모 프로젝트 현황 요약'));
      expect(extractMessageChoices(reply.text).choices, isNotEmpty);
    });

    test('group room send elicits replies from online group bots', () async {
      final senders = <String>{};
      final bothReplied = Completer<void>();

      final sub = client.connectSse().listen((ev) {
        if (ev.event == 'message') {
          final msg = ChatMessage.fromJson(ev.jsonData!);
          if (msg.roomId == 'grp:launch' && msg.fromId != 'me') {
            senders.add(msg.fromId);
            if (senders.containsAll(['scout', 'builder']) &&
                !bothReplied.isCompleted) {
              bothReplied.complete();
            }
          }
        }
      });
      addTearDown(sub.cancel);

      await client.sendMessage(
        fromId: 'me',
        toIds: const ['scout', 'builder'],
        roomId: 'grp:launch',
        text: '출시 체크 부탁해',
      );

      await bothReplied.future.timeout(const Duration(seconds: 2));
      expect(senders, containsAll(['scout', 'builder']));
    });

    test('sending to offline reviewer queues undelivered message and wakePeer brings online', () async {
      await client.sendMessage(
        fromId: 'me',
        toId: 'reviewer',
        roomId: 'direct:reviewer',
        text: 'PR 확인 부탁해요',
      );

      // Wait longer than replyDelay to confirm offline bot does not reply
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final page = await client.fetchRoomMessages('direct:reviewer');
      expect(page.messages.last.fromId, 'me');
      expect(page.messages.last.delivered, isFalse);

      var snap = await client.fetchSnapshot();
      var reviewer = snap.peers.firstWhere((p) => p.id == 'reviewer');
      expect(reviewer.isOnline, isFalse);
      expect(reviewer.undeliveredCount, 1);

      final wakeRes = await client.wakePeer('reviewer');
      expect(wakeRes['ok'], isTrue);

      snap = await client.fetchSnapshot();
      reviewer = snap.peers.firstWhere((p) => p.id == 'reviewer');
      expect(reviewer.isOnline, isTrue);
      expect(reviewer.undeliveredCount, 0);
    });

    test('uploadAttachment and markMessagesRead mutate state and emit snapshot', () async {
      final uploaded = await client.uploadAttachment(
        bytes: [1, 2, 3, 4, 5],
        filename: 'notes.txt',
        fromId: 'me',
      );
      expect(uploaded.name, 'notes.txt');
      expect(uploaded.mime, 'text/plain');
      expect(uploaded.size, 5);

      await client.sendMessage(
        fromId: 'me',
        toId: 'builder',
        roomId: 'direct:builder',
        text: '메모 파일 전달합니다',
        attachments: [uploaded.id],
      );

      final builderPage = await client.fetchRoomMessages('direct:builder');
      final sent = builderPage.messages.firstWhere(
        (m) => m.attachments.any((a) => a.id == uploaded.id),
      );
      expect(sent.attachments.first.name, 'notes.txt');

      // Mark initial unread message in direct:scout as read
      final scoutPage = await client.fetchRoomMessages('direct:scout');
      final unread = scoutPage.messages.where((m) => !m.delivered).toList();
      expect(unread, isNotEmpty);

      final snapUpdated = Completer<HubSnapshot>();
      final sub = client.connectSse().skip(1).listen((ev) {
        if (ev.event == 'snapshot' && !snapUpdated.isCompleted) {
          snapUpdated.complete(HubSnapshot.fromJson(ev.jsonData!));
        }
      });
      addTearDown(sub.cancel);

      await client.markMessagesRead(unread.map((m) => m.id).toList());
      final updatedSnap = await snapUpdated.future.timeout(
        const Duration(seconds: 2),
      );
      final updatedMsg = updatedSnap.recentMessages.firstWhere(
        (m) => m.id == unread.first.id,
      );
      expect(updatedMsg.delivered, isTrue);
    });

    test('rooms CRUD mutates state and emits snapshot updates', () async {
      final created = await client.createRoom(
        name: 'QA Squad',
        members: const ['scout', 'builder'],
        botRelay: true,
      );
      expect(created.id, startsWith('grp:'));
      expect(created.name, 'QA Squad');
      expect(created.botRelay, isTrue);

      final updated = await client.updateRoom(
        roomId: created.id,
        name: 'QA Squad v2',
        members: const ['scout'],
        botRelay: false,
      );
      expect(updated.name, 'QA Squad v2');
      expect(updated.members, equals(['scout']));
      expect(updated.botRelay, isFalse);

      var snap = await client.fetchSnapshot();
      expect(snap.rooms.any((r) => r.id == created.id), isTrue);

      await client.deleteRoom(created.id);
      snap = await client.fetchSnapshot();
      expect(snap.rooms.any((r) => r.id == created.id), isFalse);
    });

    test('tasks CRUD and followup update taskCounts cleanly', () async {
      final created = await client.createTask(
        title: 'Write demo docs',
        description: 'Document sandbox flow',
        status: 'queued',
        priority: 'high',
        assignees: const ['scout'],
        dispatch: true,
      );
      expect(created.title, 'Write demo docs');
      expect(created.status, 'queued');

      final updated = await client.updateTask(
        created.id,
        status: 'in_progress',
        latestUpdate: 'Drafting section 1',
      );
      expect(updated.status, 'in_progress');
      expect(updated.latestUpdate, 'Drafting section 1');

      await client.followupTask(created.id, text: 'Add screenshots too');
      var snap = await client.fetchSnapshot();
      final fetched = snap.tasks.firstWhere((t) => t.id == created.id);
      expect(fetched.latestUpdate, 'Add screenshots too');
      expect(fetched.updates.length, greaterThanOrEqualTo(3));
      expect(snap.taskCounts['in_progress'], 2);

      await client.deleteTask(created.id);
      snap = await client.fetchSnapshot();
      expect(snap.tasks.any((t) => t.id == created.id), isFalse);
      expect(snap.taskCounts['in_progress'], 1);
    });

    test('peers CRUD, mute, delete, and restore work in memory', () async {
      final created = await client.registerPeer(
        alias: 'Designer',
        role: 'mcp',
        summary: 'UI review assistant',
      );
      expect(created.isOnline, isTrue);
      expect(created.label, 'Designer');

      final renamed = await client.updatePeer(
        created.id,
        alias: 'UX Designer',
        summary: 'Updated summary',
        voiceId: 'alloy',
        voiceLabel: 'Alloy',
        voiceProvider: 'device',
        updateVoice: true,
      );
      expect(renamed.label, 'UX Designer');
      expect(renamed.effectiveVoiceId, 'alloy');

      final clearedVoice = await client.updatePeer(
        created.id,
        updateVoice: true,
      );
      expect(clearedVoice.effectiveVoiceId, isNull);

      await client.setPeerMuted(created.id, true);
      var snap = await client.fetchSnapshot();
      expect(snap.peers.firstWhere((p) => p.id == created.id).muted, isTrue);

      await client.deletePeer(created.id);
      snap = await client.fetchSnapshot();
      expect(snap.peers.any((p) => p.id == created.id), isFalse);

      final deleted = await client.fetchDeletedPeers();
      expect(deleted.any((d) => d.id == created.id), isTrue);

      await client.restoreDeletedPeer(created.id);
      snap = await client.fetchSnapshot();
      expect(snap.peers.any((p) => p.id == created.id), isTrue);
    });

    test('close cancels pending simulated bot reply timers and closes stream', () async {
      final slowClient = DemoHubApiClient(
        replyDelay: const Duration(milliseconds: 500),
      );
      final received = <SseEvent>[];
      final done = Completer<void>();

      final sub = slowClient.connectSse().listen(
        received.add,
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
      );
      addTearDown(sub.cancel);

      await slowClient.sendMessage(
        fromId: 'me',
        toId: 'scout',
        roomId: 'direct:scout',
        text: '취소 테스트',
      );

      // Immediately close before the 500ms timer fires
      slowClient.close();
      expect(slowClient.isClosed, isTrue);

      await done.future.timeout(const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final botReplies = received.where((ev) {
        if (ev.event != 'message') return false;
        return ChatMessage.fromJson(ev.jsonData!).fromId == 'scout';
      });
      expect(botReplies, isEmpty);
    });
  });

  group('DemoHubApiClient integration with HubController', () {
    test('HubController connects live, sends message, receives bot reply, and disposes cleanly', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      late DemoHubApiClient demoClient;

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (_) {
          demoClient = DemoHubApiClient(
            replyDelay: const Duration(milliseconds: 25),
          );
          return demoClient;
        },
      );
      addTearDown(controller.dispose);

      await controller.init();
      await controller.addAndActivateHub(
        url: kDemoHubUrl,
        token: kDemoHubToken,
        name: 'Demo Hub',
      );

      expect(controller.connectionState, HubConnectionState.live);
      expect(controller.peers.length, 4);
      expect(controller.rooms.map((r) => r.id), contains('grp:launch'));
      expect(controller.tasks.length, 4);

      await controller.sendRoomMessage(
        roomId: 'direct:scout',
        text: '기능 안내',
      );

      // Wait for simulated bot reply delivered over SSE into HubController
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(deadline)) {
        final msgs = controller.messagesForRoom('direct:scout');
        if (msgs.isNotEmpty &&
            msgs.last.fromId == 'scout' &&
            msgs.last.text.contains('핵심 기능 안내')) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }

      final msgs = controller.messagesForRoom('direct:scout');
      expect(msgs.last.fromId, 'scout');
      expect(msgs.last.text, contains('핵심 기능 안내'));

      controller.disconnect();
      expect(demoClient.isClosed, isTrue);
    });
  });
}
