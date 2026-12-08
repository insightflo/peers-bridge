import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/link_safety_sheet.dart';
import 'package:peers_bridge_mobile/widgets/telephony_settings_sheet.dart';

http.Response _json(Object data, [int status = 200]) => http.Response(
  jsonEncode(data),
  status,
  headers: const {'content-type': 'application/json; charset=utf-8'},
);

Map<String, dynamic> _approvalJson({String status = 'pending'}) => {
  'id': 42,
  'requester_id': 'scout',
  'requester_alias': 'Scout',
  'target_human_id': 'me',
  'source_room_id': 'grp:launch',
  'source_room_label': 'Launch Crew',
  'source_message_id': 100,
  'relay_message_id': 200,
  'title': 'Release tag approval',
  'summary': 'Create the release tag after review.',
  'status': status,
  'decision_note': status == 'pending' ? null : 'Looks good',
  'decided_by': status == 'pending' ? null : 'me',
  'created_at': '2026-01-02T03:04:05Z',
  'decided_at': status == 'pending' ? null : '2026-01-02T04:04:05Z',
};

Future<HubController> _demoController({
  bool korean = true,
  DemoHubApiClient? demo,
}) async {
  SharedPreferences.setMockInitialValues({});
  final client =
      demo ?? DemoHubApiClient(korean: korean, replyDelay: Duration.zero);
  final controller = HubController(
    enableNotifications: false,
    defaultLanguage: korean ? AppLanguage.ko : AppLanguage.en,
    clientFactory: (_) => client,
  );
  addTearDown(controller.dispose);
  await controller.init();
  await controller.enterDemoMode();
  return controller;
}

Future<void> _pumpRoom(
  WidgetTester tester,
  HubController controller, {
  Future<bool> Function(Uri)? attachmentLauncher,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildDarkTheme(),
      home: ChatRoomScreen(
        controller: controller,
        roomId: 'direct:scout',
        attachmentLauncher: attachmentLauncher,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

class _BlockingDecisionDemoClient extends DemoHubApiClient {
  _BlockingDecisionDemoClient() : super(replyDelay: Duration.zero);

  final completer = Completer<HumanApproval>();

  @override
  Future<HumanApproval> decideApproval(
    int approvalId, {
    required String decision,
    String? note,
    String? decidedBy,
  }) => completer.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('approval and link safety models', () {
    test('HumanApproval.fromJson parses snake-case fields', () {
      final approval = HumanApproval.fromJson(_approvalJson());
      expect(approval.id, 42);
      expect(approval.requesterId, 'scout');
      expect(approval.requesterAlias, 'Scout');
      expect(approval.targetHumanId, 'me');
      expect(approval.sourceRoomId, 'grp:launch');
      expect(approval.sourceRoomLabel, 'Launch Crew');
      expect(approval.sourceMessageId, 100);
      expect(approval.relayMessageId, 200);
      expect(approval.title, 'Release tag approval');
      expect(approval.summary, contains('release tag'));
      expect(approval.status, 'pending');
      expect(approval.isPending, isTrue);
      expect(approval.createdAt, '2026-01-02T03:04:05Z');
    });

    test('HubSnapshot parses approvals and pending count fallback', () {
      final json = _approvalJson()..remove('status');
      final fallback = HubSnapshot.fromJson({
        'peers': const [],
        'recent_messages': const [],
        'rooms': const [],
        'tasks': const [],
        'task_counts': const <String, int>{},
        'approvals': [json],
      });
      expect(fallback.approvals, hasLength(1));
      expect(fallback.pendingApprovalsCount, 1);

      final explicit = HubSnapshot.fromJson({
        'peers': const [],
        'recent_messages': const [],
        'rooms': const [],
        'tasks': const [],
        'task_counts': const <String, int>{},
        'approvals': [_approvalJson(status: 'approved')],
        'pending_approvals_count': 3,
      });
      expect(explicit.approvals.single.status, 'approved');
      expect(explicit.pendingApprovalsCount, 3);
    });
  });

  group('HubApiClient approval/link contracts', () {
    test('decideApproval POSTs decision, note, and decided_by', () async {
      final requests = <http.Request>[];
      final mock = MockClient((req) async {
        requests.add(req);
        return _json({'approval': _approvalJson(status: 'approved')});
      });
      final api = HubApiClient(
        baseUrl: 'https://hub.example.com',
        token: 'token',
        httpClient: mock,
      );

      final approval = await api.decideApproval(
        42,
        decision: 'approved',
        note: 'ship it',
        decidedBy: 'me',
      );

      expect(approval.status, 'approved');
      expect(requests, hasLength(1));
      final req = requests.single;
      expect(req.method, 'POST');
      expect(req.url.path, '/api/approvals/42/decide');
      expect(jsonDecode(req.body), {
        'decision': 'approved',
        'note': 'ship it',
        'decided_by': 'me',
      });
    });

    test('checkLinkSafety GETs encoded url and optional label', () async {
      final requests = <http.Request>[];
      final mock = MockClient((req) async {
        requests.add(req);
        return _json({
          'url': 'https://example.com/a b',
          'final_url': 'https://example.com/final',
          'host': 'example.com',
          'final_host': 'example.com',
          'scheme': 'https',
          'risk': 'caution',
          'reasons': [
            {
              'code': 'redirect',
              'severity': 'caution',
              'ko': '리다이렉션됩니다.',
              'en': 'Redirects.',
            },
          ],
          'redirect_count': 1,
          'http_status': 200,
          'content_type': 'text/html',
          'probe_status': 'ok',
        });
      });
      final api = HubApiClient(
        baseUrl: 'https://hub.example.com',
        token: 'token',
        httpClient: mock,
      );

      final result = await api.checkLinkSafety(
        'https://example.com/a b',
        label: 'example.com',
      );

      expect(result.finalUrl, 'https://example.com/final');
      expect(result.risk, 'caution');
      expect(result.reasons.single.code, 'redirect');
      final req = requests.single;
      expect(req.method, 'GET');
      expect(req.url.path, '/api/link-safety');
      expect(req.url.queryParameters['url'], 'https://example.com/a b');
      expect(req.url.queryParameters['label'], 'example.com');
    });
  });

  group('assessLinkSafetyLocally', () {
    test('classifies safe, caution, and danger cases', () {
      expect(assessLinkSafetyLocally('https://example.com/docs').risk, 'safe');
      expect(assessLinkSafetyLocally('http://example.com').risk, 'caution');
      expect(assessLinkSafetyLocally('https://1.2.3.4/a').risk, 'caution');
      expect(assessLinkSafetyLocally('https://bit.ly/abc').risk, 'caution');
      expect(
        assessLinkSafetyLocally('https://xn--80ak6aa92e.com').risk,
        'caution',
      );
      expect(assessLinkSafetyLocally('javascript:alert(1)').risk, 'danger');
      expect(assessLinkSafetyLocally('data:text/html,hi').risk, 'danger');
      expect(
        assessLinkSafetyLocally('https://user@example.com').risk,
        'danger',
      );
      expect(assessLinkSafetyLocally('https://127.0.0.1/admin').risk, 'danger');
      expect(assessLinkSafetyLocally('https://localhost:8080').risk, 'danger');
      expect(
        assessLinkSafetyLocally('https://example.com/app.apk').risk,
        'danger',
      );
      // Verify exact A1 reason-code parity and private/public host boundary cases
      expect(
        assessLinkSafetyLocally('javascript:alert(1)').reasons.map((r) => r.code),
        contains('unsafe_scheme'),
      );
      expect(
        assessLinkSafetyLocally('https://user@example.com').reasons.map((r) => r.code),
        contains('embedded_credentials'),
      );
      expect(
        assessLinkSafetyLocally('https://xn--80ak6aa92e.com').reasons.map((r) => r.code),
        contains('punycode_domain'),
      );
      expect(
        assessLinkSafetyLocally('https://1.2.3.4/a').reasons.map((r) => r.code),
        contains('raw_ip_host'),
      );
      expect(
        assessLinkSafetyLocally('https://example.com/run.jar').reasons.map((r) => r.code),
        contains('executable_download'),
      );
      expect(
        assessLinkSafetyLocally('https://metadata.google.internal/').risk,
        'danger',
      );
      expect(assessLinkSafetyLocally('https://printer.local/').risk, 'danger');
      expect(assessLinkSafetyLocally('https://100.64.1.2/').risk, 'danger');
      expect(assessLinkSafetyLocally('https://[fc00::1]/').risk, 'danger');
      expect(assessLinkSafetyLocally('https://[::ffff:127.0.0.1]/').risk, 'danger');
      // Public domains starting with fc/fd must NEVER be flagged as IPv6 private
      expect(assessLinkSafetyLocally('https://fcm.googleapis.com/fcm').risk, 'safe');
      expect(assessLinkSafetyLocally('https://fdic.gov/').risk, 'safe');
      expect(assessLinkSafetyLocally('https://fc2.com/').risk, 'safe');
    });

    test('detects masked label mismatch, ignores file/version labels, and deduplicates live merge by code', () {
      final mismatch = assessLinkSafetyLocally(
        'https://evil.example.net/login',
        linkLabel: 'https://example.com/login',
      );
      expect(mismatch.risk, 'danger');
      expect(mismatch.reasons.map((r) => r.code), contains('label_mismatch'));

      final match = assessLinkSafetyLocally(
        'https://accounts.example.com/login',
        linkLabel: 'example.com',
      );
      expect(
        match.reasons.map((r) => r.code),
        isNot(contains('label_mismatch')),
      );

      final benignReadme = assessLinkSafetyLocally(
        'https://github.com/insightflo/peers-bridge',
        linkLabel: 'README.md',
      );
      expect(benignReadme.risk, 'safe');

      final benignVersion = assessLinkSafetyLocally(
        'https://github.com/insightflo/peers-bridge/releases',
        linkLabel: 'v0.9.5 release notes',
      );
      expect(benignVersion.risk, 'safe');

      final local = assessLinkSafetyLocally('http://bit.ly/demo');
      final live = LinkSafetyResult(
        url: 'http://bit.ly/demo',
        finalUrl: 'https://dest.example.com/page',
        host: 'bit.ly',
        finalHost: 'dest.example.com',
        scheme: 'http',
        risk: 'caution',
        reasons: const [
          LinkSafetyReason(
            code: 'url_shortener',
            severity: 'caution',
            ko: '서버 단축 URL 감지',
            en: 'Server shortener detected',
          ),
          LinkSafetyReason(
            code: 'insecure_http',
            severity: 'caution',
            ko: '서버 HTTP 감지',
            en: 'Server HTTP detected',
          ),
        ],
        redirectCount: 1,
        probeStatus: 'ok',
      );
      final merged = mergeLinkSafetyResults(local, live);
      expect(merged.reasons.where((r) => r.code == 'url_shortener'), hasLength(1));
      expect(merged.reasons.where((r) => r.code == 'insecure_http'), hasLength(1));
      expect(merged.reasons.first.ko, '서버 단축 URL 감지');
    });
  });

  group('Demo approvals', () {
    test(
      'decision updates snapshot without adding messages after scout welcome',
      () async {
        final demo = DemoHubApiClient(replyDelay: Duration.zero);
        addTearDown(demo.close);
        final before = await demo.fetchRoomMessages('direct:scout');
        final beforeLast = before.messages.last.id;

        final pending = await demo.fetchApprovals(status: 'pending');
        expect(pending, isNotEmpty);
        final updated = await demo.decideApproval(
          pending.first.id,
          decision: 'approve',
        );
        expect(updated.status, 'approved');

        final snap = await demo.fetchSnapshot();
        expect(snap.approvals.any((a) => a.id == updated.id), isTrue);
        expect(snap.pendingApprovalsCount, 0);
        final after = await demo.fetchRoomMessages('direct:scout');
        expect(after.messages.last.id, beforeLast);
      },
    );
  });

  group('approval widgets', () {
    testWidgets(
      'ChatsTab shows pending approval banner and opens requester room',
      (tester) async {
        final controller = await _demoController();
        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: ChatsTab(controller: controller)),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('chats-pending-approvals-banner')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey('chats-pending-approvals-banner')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(ChatRoomScreen), findsOneWidget);
        expect(find.byKey(const ValueKey('approval-card-1')), findsOneWidget);
      },
    );

    testWidgets('approve resolves card and removes action buttons', (
      tester,
    ) async {
      final controller = await _demoController();
      await _pumpRoom(tester, controller);

      expect(find.byKey(const ValueKey('approval-card-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('approval-approve-1')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('approval-approve-1')));
      await tester.pumpAndSettle();

      expect(controller.approvals.single.status, 'approved');
      expect(find.text('승인됨'), findsWidgets);
      expect(find.byKey(const ValueKey('approval-approve-1')), findsNothing);
      expect(find.byKey(const ValueKey('approval-reject-1')), findsNothing);
      expect(find.byKey(const ValueKey('approval-revise-1')), findsNothing);
    });

    testWidgets('reject resolves approval', (tester) async {
      final controller = await _demoController();
      await _pumpRoom(tester, controller);
      await tester.tap(find.byKey(const ValueKey('approval-reject-1')));
      await tester.pumpAndSettle();
      expect(controller.approvals.single.status, 'rejected');
      expect(find.text('거절됨'), findsWidgets);
    });

    testWidgets('revise opens note dialog and sends revision request', (
      tester,
    ) async {
      final controller = await _demoController();
      await _pumpRoom(tester, controller);
      await tester.tap(find.byKey(const ValueKey('approval-revise-1')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('approval-revise-note-1')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('approval-revise-note-1')),
        'add rollback notes',
      );
      await tester.tap(find.byKey(const ValueKey('approval-revise-submit-1')));
      await tester.pumpAndSettle();

      expect(controller.approvals.single.status, 'revised');
      expect(controller.approvals.single.decisionNote, 'add rollback notes');
      expect(find.textContaining('add rollback notes'), findsWidgets);
    });

    testWidgets('buttons disable while a decision submission is in progress', (
      tester,
    ) async {
      final demo = _BlockingDecisionDemoClient();
      final controller = await _demoController(demo: demo);
      await _pumpRoom(tester, controller);

      await tester.tap(find.byKey(const ValueKey('approval-approve-1')));
      await tester.pump();
      final approve = tester.widget<FilledButton>(
        find.byKey(const ValueKey('approval-approve-1')),
      );
      final reject = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey('approval-reject-1')),
      );
      final revise = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey('approval-revise-1')),
      );
      expect(approve.onPressed, isNull);
      expect(reject.onPressed, isNull);
      expect(revise.onPressed, isNull);

      demo.completer.complete(
        controller.approvals.single.copyWith(status: 'approved'),
      );
      await tester.pumpAndSettle();
    });
  });

  group('chat link safety widgets', () {
    testWidgets(
      'markdown and bare links open safety sheet instead of launching',
      (tester) async {
        final controller = await _demoController();
        await controller.sendRoomMessage(
          roomId: 'direct:scout',
          text: 'markdown [example.com](https://evil-example.net/login)',
        );
        await controller.sendRoomMessage(
          roomId: 'direct:scout',
          text: 'bare https://safe-example.com/path',
        );
        final launches = <Uri>[];
        await _pumpRoom(
          tester,
          controller,
          attachmentLauncher: (uri) async {
            launches.add(uri);
            return true;
          },
        );

        final markdownText = find.textContaining(
          'example.com',
          findRichText: true,
        );
        expect(markdownText, findsWidgets);
        await tester.tap(markdownText.first);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('link-safety-sheet')), findsOneWidget);
        expect(find.byKey(const ValueKey('link-safety-badge')), findsOneWidget);
        expect(find.text('위험'), findsWidgets);
        expect(launches, isEmpty);

        await tester.tap(find.text('취소').last);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('link-safety-sheet')), findsNothing);

        final bareText = find.textContaining(
          'https://safe-example.com/path',
          findRichText: true,
        );
        expect(bareText, findsWidgets);
        await tester.tap(bareText.first);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('link-safety-sheet')), findsOneWidget);
        expect(find.text('안전'), findsWidgets);
        expect(launches, isEmpty);

        await tester.tap(find.byKey(const ValueKey('link-safety-open-btn')));
        await tester.pumpAndSettle();
        expect(launches.single.toString(), 'https://safe-example.com/path');
      },
    );

    testWidgets('sheet never offers opening for javascript or data URLs', (
      tester,
    ) async {
      final controller = await _demoController();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () => showLinkSafetySheet(
                    context,
                    controller,
                    url: 'javascript:alert(1)',
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('link-safety-sheet')), findsOneWidget);
      final open = tester.widget<FilledButton>(
        find.byKey(const ValueKey('link-safety-open-btn')),
      );
      expect(open.onPressed, isNull);
    });
  });

  group('telephony companion guide', () {
    Future<void> pumpTelephony(
      WidgetTester tester, {
      required bool korean,
    }) async {
      final controller = await _demoController(korean: korean);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () =>
                      showTelephonySettingsSheet(context, controller),
                  child: const Text('telephony'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('telephony'));
      await tester.pumpAndSettle();
    }

    testWidgets('renders Korean companion-app guidance', (tester) async {
      await pumpTelephony(tester, korean: true);
      expect(
        find.byKey(const ValueKey('telephony-companion-guide')),
        findsOneWidget,
      );
      expect(find.textContaining('android-call-agent'), findsWidgets);
      expect(find.textContaining('별도 보조 앱'), findsWidgets);
      expect(find.textContaining('Webhook URL과 연결 키'), findsWidgets);
    });

    testWidgets('renders English companion-app guidance', (tester) async {
      await pumpTelephony(tester, korean: false);
      expect(
        find.byKey(const ValueKey('telephony-companion-guide')),
        findsOneWidget,
      );
      expect(find.textContaining('android-call-agent'), findsWidgets);
      expect(find.textContaining('separate companion app'), findsWidgets);
      expect(
        find.textContaining('Webhook URL and connection key'),
        findsWidgets,
      );
    });
  });
}
