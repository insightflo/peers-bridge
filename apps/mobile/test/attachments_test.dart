import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/media_viewer_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

http.StreamedResponse _jsonStreamResp(Object data, [int status = 200]) {
  final bytes = utf8.encode(jsonEncode(data));
  return http.StreamedResponse(
    Stream.value(bytes),
    status,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

class CapturedUpload {
  CapturedUpload({
    required this.headers,
    required this.fields,
    required this.filename,
    required this.bodyBytes,
  });

  final Map<String, String> headers;
  final Map<String, String> fields;
  final String? filename;
  final List<int> bodyBytes;
}

class FakeHubServer {
  final uploads = <CapturedUpload>[];
  final messageBodies = <Map<String, dynamic>>[];
  bool failUploads = false;
  List<Map<String, dynamic>> roomMessages = const [];

  http.Client createClient() {
    return MockClient.streaming((request, bodyStream) async {
      final bodyBytes = await bodyStream.toBytes();
      final path = request.url.path;

      if (path == '/attachments' && request.method == 'POST') {
        if (request is! http.MultipartRequest) {
          return _jsonStreamResp({'error': 'expected multipart'}, 400);
        }
        uploads.add(
          CapturedUpload(
            headers: Map<String, String>.from(request.headers),
            fields: Map<String, String>.from(request.fields),
            filename: request.files.isEmpty
                ? null
                : request.files.first.filename,
            bodyBytes: List<int>.unmodifiable(bodyBytes),
          ),
        );
        if (failUploads) {
          return _jsonStreamResp({'error': 'upload failed'}, 500);
        }
        final index = uploads.length;
        return _jsonStreamResp({
          'id': 'att$index',
          'name': request.files.first.filename ?? 'file',
          'size': request.files.first.length,
          'mime': 'text/plain',
          'sha256': 'sha$index',
        }, 201);
      }

      if (path == '/api/messages' && request.method == 'POST') {
        final decoded = jsonDecode(
          utf8.decode(bodyBytes, allowMalformed: true),
        );
        if (decoded is Map<String, dynamic>) {
          messageBodies.add(decoded);
        }
        return _jsonStreamResp({
          'ok': true,
          'id': 100 + messageBodies.length,
          'from_id': 'op01',
          'to_id': 'bot01',
        }, 201);
      }

      if (path == '/health') {
        return _jsonStreamResp({'status': 'ok', 'peers': 2});
      }

      if (path == '/api/snapshot') {
        return _jsonStreamResp({
          'peers': [
            {
              'id': 'op01',
              'alias': 'Operator',
              'role': 'human',
              'status': 'online',
            },
            {
              'id': 'bot01',
              'alias': 'Researcher',
              'display_name': '리서처',
              'role': 'openbot',
              'status': 'online',
            },
          ],
          'recent_messages': const [],
          'rooms': const [],
          'tasks': const [],
          'task_counts': const {
            'queued': 0,
            'in_progress': 0,
            'review': 0,
            'done': 0,
          },
          'auto_task_enabled': false,
        });
      }

      if (path == '/api/messages' && request.method == 'GET') {
        return _jsonStreamResp({
          'messages': roomMessages,
          'has_more': false,
          'next_before_id': null,
        });
      }

      if (path == '/api/stream') {
        final streamController = StreamController<List<int>>();
        return http.StreamedResponse(streamController.stream, 200);
      }

      return _jsonStreamResp({'ok': true});
    });
  }
}

Future<HubController> _connectedController(FakeHubServer server) async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    enableNotifications: false,
    clientFactory: (profile) => HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: server.createClient(),
    ),
  );
  addTearDown(controller.dispose);
  await controller.init();
  await controller.addAndActivateHub(
    url: 'https://hub.example.com',
    token: 'secret',
    name: '테스트 허브',
  );
  return controller;
}

Future<void> _pumpChat(
  WidgetTester tester,
  HubController controller, {
  Future<List<PendingAttachment>> Function()? attachmentPicker,
  Future<bool> Function(Uri uri)? attachmentLauncher,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: ChatRoomScreen(
        controller: controller,
        roomId: 'direct:bot01',
        attachmentPicker: attachmentPicker,
        attachmentLauncher: attachmentLauncher,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  test(
    'uploadAttachment posts multipart file and parses UTF-8 201 response',
    () async {
      late CapturedUpload captured;
      final client = HubApiClient(
        baseUrl: 'https://hub.example.com',
        token: 'secret',
        httpClient: MockClient.streaming((request, bodyStream) async {
          final bodyBytes = await bodyStream.toBytes();
          expect(request.method, 'POST');
          expect(request.url.path, '/attachments');
          final multipart = request as http.MultipartRequest;
          captured = CapturedUpload(
            headers: Map<String, String>.from(multipart.headers),
            fields: Map<String, String>.from(multipart.fields),
            filename: multipart.files.single.filename,
            bodyBytes: bodyBytes,
          );
          return _jsonStreamResp({
            'id': 'uploaded01',
            'name': '한글 파일.txt',
            'size': 12,
            'mime': 'text/plain',
            'sha256': 'abc123',
          }, 201);
        }),
      );

      final bytes = utf8.encode('hello attachment');
      final attachment = await client.uploadAttachment(
        bytes: bytes,
        filename: '한글 파일.txt',
        fromId: 'op01',
      );

      expect(attachment.id, 'uploaded01');
      expect(attachment.name, '한글 파일.txt');
      expect(attachment.size, 12);
      expect(attachment.mime, 'text/plain');
      expect(attachment.sha256, 'abc123');
      expect(captured.fields['from_id'], 'op01');
      expect(captured.filename, '한글 파일.txt');
      expect(
        captured.headers.entries.any(
          (entry) =>
              entry.key.toLowerCase() == 'authorization' &&
              entry.value == 'Bearer secret',
        ),
        isTrue,
      );
      expect(
        captured.headers.entries.any(
          (entry) =>
              entry.key.toLowerCase() == 'content-type' &&
              entry.value.toLowerCase().startsWith('multipart/form-data'),
        ),
        isTrue,
      );
      expect(latin1.decode(captured.bodyBytes), contains('hello attachment'));
      expect(
        latin1.decode(captured.bodyBytes).toLowerCase(),
        contains('content-type: text/plain'),
      );
    },
  );

  test('uploadAttachment throws HubApiException on 400 413 and 5xx', () async {
    for (final status in [400, 413, 500]) {
      final client = HubApiClient(
        baseUrl: 'https://hub.example.com',
        token: 'secret',
        httpClient: MockClient.streaming((request, bodyStream) async {
          await bodyStream.toBytes();
          return _jsonStreamResp({'error': 'upload rejected'}, status);
        }),
      );
      await expectLater(
        client.uploadAttachment(bytes: const [1, 2, 3], filename: 'a.txt'),
        throwsA(
          isA<HubApiException>().having(
            (error) => error.statusCode,
            'statusCode',
            status,
          ),
        ),
      );
    }
  });

  test(
    'sendMessage includes non-empty attachment id list in JSON body',
    () async {
      final server = FakeHubServer();
      final client = HubApiClient(
        baseUrl: 'https://hub.example.com',
        token: 'secret',
        httpClient: server.createClient(),
      );

      await client.sendMessage(
        fromId: 'op01',
        toId: 'bot01',
        text: '',
        roomId: 'direct:bot01',
        attachments: ['att1', 'att2'],
      );

      expect(server.messageBodies, hasLength(1));
      expect(server.messageBodies.single['text'], '');
      expect(server.messageBodies.single['attachments'], ['att1', 'att2']);
    },
  );

  test(
    'HubController uploads pending attachments and sends attachment-only message',
    () async {
      final server = FakeHubServer();
      final controller = await _connectedController(server);

      await controller.sendRoomMessage(
        roomId: 'direct:bot01',
        text: '',
        attachments: const [
          PendingAttachment(name: '첫번째.txt', bytes: [97, 98]),
          PendingAttachment(name: 'second.txt', bytes: [99, 100]),
        ],
      );

      expect(server.uploads, hasLength(2));
      expect(server.uploads[0].fields['from_id'], 'op01');
      expect(server.messageBodies, hasLength(1));
      expect(server.messageBodies.single['text'], '');
      expect(server.messageBodies.single['attachments'], ['att1', 'att2']);
    },
  );

  testWidgets('composer blocks empty text with no attachments', (tester) async {
    final server = FakeHubServer();
    final controller = await _connectedController(server);
    await _pumpChat(tester, controller, attachmentPicker: () async => const []);

    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    expect(server.uploads, isEmpty);
    expect(server.messageBodies, isEmpty);
  });

  testWidgets('composer caps selections at five and removes preview chips', (
    tester,
  ) async {
    final server = FakeHubServer();
    final controller = await _connectedController(server);
    await _pumpChat(
      tester,
      controller,
      attachmentPicker: () async => [
        for (var i = 1; i <= 6; i++)
          PendingAttachment(name: 'file$i.txt', bytes: [i]),
      ],
    );

    await tester.tap(find.byIcon(Icons.add_rounded));
    await tester.pumpAndSettle();

    expect(find.byType(InputChip), findsNWidgets(5));
    expect(find.text('file5.txt'), findsOneWidget);
    expect(find.text('file6.txt'), findsNothing);

    final firstChip = find.widgetWithText(InputChip, 'file1.txt');
    expect(firstChip, findsOneWidget);
    await tester.tap(
      find.descendant(of: firstChip, matching: find.byIcon(Icons.close)),
    );
    await tester.pumpAndSettle();

    expect(find.text('file1.txt'), findsNothing);
    expect(find.byType(InputChip), findsNWidgets(4));
  });

  testWidgets('composer sends an attachment-only message', (tester) async {
    final server = FakeHubServer();
    final controller = await _connectedController(server);
    await _pumpChat(
      tester,
      controller,
      attachmentPicker: () async => const [
        PendingAttachment(name: 'report.txt', bytes: [1, 2, 3]),
      ],
    );

    await tester.tap(find.byIcon(Icons.add_rounded));
    await tester.pumpAndSettle();
    expect(find.text('report.txt'), findsOneWidget);

    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    expect(server.uploads, hasLength(1));
    expect(server.messageBodies, hasLength(1));
    expect(server.messageBodies.single['text'], '');
    expect(server.messageBodies.single['attachments'], ['att1']);
    expect(find.text('report.txt'), findsNothing);
  });

  testWidgets('failed upload keeps pending attachment chips for retry', (
    tester,
  ) async {
    final server = FakeHubServer()..failUploads = true;
    final controller = await _connectedController(server);
    await _pumpChat(
      tester,
      controller,
      attachmentPicker: () async => const [
        PendingAttachment(name: 'retry.txt', bytes: [1, 2, 3]),
      ],
    );

    await tester.tap(find.byIcon(Icons.add_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    expect(server.uploads, hasLength(1));
    expect(server.messageBodies, isEmpty);
    expect(find.text('retry.txt'), findsOneWidget);

    server.failUploads = false;
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    expect(server.uploads, hasLength(2));
    expect(server.messageBodies, hasLength(1));
    expect(server.messageBodies.single['attachments'], ['att2']);
    expect(find.text('retry.txt'), findsNothing);
  });

  testWidgets('received non-image attachment opens download URL', (
    tester,
  ) async {
    final server = FakeHubServer()
      ..roomMessages = [
        {
          'id': 42,
          'from_id': 'bot01',
          'to_id': 'op01',
          'from_display_name': '리서처',
          'text': '',
          'sent_at': '2026-12-05T08:00:00Z',
          'room_id': 'direct:bot01',
          'attachments': [
            {
              'id': 'att-file',
              'name': 'report.pdf',
              'size': 123,
              'mime': 'application/pdf',
            },
          ],
        },
      ];
    final controller = await _connectedController(server);
    final launched = <Uri>[];

    await _pumpChat(
      tester,
      controller,
      attachmentPicker: () async => const [],
      attachmentLauncher: (uri) async {
        launched.add(uri);
        return true;
      },
    );

    expect(find.textContaining('report.pdf'), findsOneWidget);
    await tester.tap(find.textContaining('report.pdf'));
    await tester.pumpAndSettle();

    expect(launched, hasLength(1));
    expect(launched.single.path, '/attachments/att-file');
    expect(launched.single.queryParameters['inline'], isNull);
    expect(launched.single.queryParameters['token'], 'secret');
  });

  testWidgets(
    'Android non-media file attachment downloads natively with auth headers and offers Open action',
    (tester) async {
      final server = FakeHubServer()
        ..roomMessages = [
          {
            'id': 55,
            'from_id': 'bot01',
            'to_id': 'op01',
            'from_display_name': '리서처',
            'text': '',
            'sent_at': '2026-12-06T08:00:00Z',
            'room_id': 'direct:bot01',
            'attachments': [
              {
                'id': 'att-zip',
                'name': 'summary.pdf',
                'size': 2048,
                'mime': 'application/pdf',
              },
            ],
          },
        ];
      final controller = await _connectedController(server);
      final calls = <MethodCall>[];
      const testChannel = MethodChannel('test.peers_bridge/media_viewer_dl');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(testChannel, (call) async {
            calls.add(call);
            if (call.method == 'downloadFile') {
              return <String, Object?>{
                'ok': true,
                'filename': 'summary.pdf',
                'uri': 'content://media/external/downloads/123',
                'mimeType': 'application/pdf',
                'bytes': 2048,
                'error': '',
              };
            }
            if (call.method == 'openDownloadedFile') return true;
            return true;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(testChannel, null),
      );

      final fakeViewer = MediaViewerService(
        channel: testChannel,
        isAndroidOverride: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ChatRoomScreen(
            controller: controller,
            roomId: 'direct:bot01',
            attachmentPicker: () async => const [],
            mediaViewerService: fakeViewer,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('summary.pdf'));
      await tester.pumpAndSettle();

      // Downloads and immediately opens the file without needing a second tap.
      expect(calls.map((c) => c.method), ['downloadFile', 'openDownloadedFile']);
      final dlArgs = Map<Object?, Object?>.from(calls.first.arguments as Map);
      expect(dlArgs['filename'], 'summary.pdf');
      expect(dlArgs['authToken'], 'secret');
      expect(dlArgs['url'].toString(), contains('/attachments/att-zip'));
      final openArgs = Map<Object?, Object?>.from(calls[1].arguments as Map);
      expect(openArgs['uri'], 'content://media/external/downloads/123');
      expect(openArgs['mimeType'], 'application/pdf');
      expect(openArgs['filename'], 'summary.pdf');
      expect(find.textContaining('다운로드 완료 (Downloads): summary.pdf'), findsOneWidget);

      // Tapping the SnackBar Open action reopens the file.
      await tester.tap(find.text('열기'));
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), [
        'downloadFile',
        'openDownloadedFile',
        'openDownloadedFile',
      ]);

      // Tapping the attachment again uses the cached download URI without re-downloading.
      await tester.tap(find.textContaining('summary.pdf'));
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), [
        'downloadFile',
        'openDownloadedFile',
        'openDownloadedFile',
        'openDownloadedFile',
      ]);
    },
  );

  testWidgets(
    'Android text file attachment opens in-app preview sheet with copy and external open',
    (tester) async {
      final server = FakeHubServer()
        ..roomMessages = [
          {
            'id': 56,
            'from_id': 'bot01',
            'to_id': 'op01',
            'from_display_name': '리서처',
            'text': '',
            'sent_at': '2026-12-06T08:05:00Z',
            'room_id': 'direct:bot01',
            'attachments': [
              {
                'id': 'att-key',
                'name': 'api_key.txt',
                'size': 42,
                'mime': 'text/plain',
              },
            ],
          },
        ];
      final controller = await _connectedController(server);
      final calls = <MethodCall>[];
      const testChannel = MethodChannel('test.peers_bridge/media_viewer_txt');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(testChannel, (call) async {
            calls.add(call);
            if (call.method == 'downloadFile') {
              return <String, Object?>{
                'ok': true,
                'filename': 'api_key.txt',
                'uri': 'content://media/external/downloads/456',
                'mimeType': 'text/plain',
                'bytes': 42,
                'error': '',
              };
            }
            if (call.method == 'readDownloadedText') {
              return <String, Object?>{
                'ok': true,
                'text': 'SAMPLE_API_KEY=demo-123456',
                'truncated': false,
                'bytes': 26,
              };
            }
            if (call.method == 'openDownloadedFile') return true;
            return true;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(testChannel, null),
      );

      final fakeViewer = MediaViewerService(
        channel: testChannel,
        isAndroidOverride: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ChatRoomScreen(
            controller: controller,
            roomId: 'direct:bot01',
            attachmentPicker: () async => const [],
            mediaViewerService: fakeViewer,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('api_key.txt'));
      await tester.pumpAndSettle();

      expect(calls.map((c) => c.method), ['downloadFile', 'readDownloadedText']);
      expect(find.text('SAMPLE_API_KEY=demo-123456'), findsOneWidget);
      expect(find.text('Downloads에 저장됨'), findsOneWidget);

      await tester.tap(find.byTooltip('외부 앱으로 열기'));
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), [
        'downloadFile',
        'readDownloadedText',
        'openDownloadedFile',
      ]);
    },
  );

  testWidgets(
    'Android binary attachment shows clear message when no app can open it',
    (tester) async {
      final server = FakeHubServer()
        ..roomMessages = [
          {
            'id': 57,
            'from_id': 'bot01',
            'to_id': 'op01',
            'from_display_name': '리서처',
            'text': '',
            'sent_at': '2026-12-06T08:06:00Z',
            'room_id': 'direct:bot01',
            'attachments': [
              {
                'id': 'att-bin',
                'name': 'archive.7z',
                'size': 4096,
                'mime': 'application/x-7z-compressed',
              },
            ],
          },
        ];
      final controller = await _connectedController(server);
      const testChannel = MethodChannel('test.peers_bridge/media_viewer_noapp');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(testChannel, (call) async {
            if (call.method == 'downloadFile') {
              return <String, Object?>{
                'ok': true,
                'filename': 'archive.7z',
                'uri': 'content://media/external/downloads/789',
                'mimeType': 'application/x-7z-compressed',
                'bytes': 4096,
                'error': '',
              };
            }
            if (call.method == 'openDownloadedFile') return false;
            if (call.method == 'readDownloadedText') {
              return <String, Object?>{'ok': false, 'error': 'binary_file'};
            }
            return false;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(testChannel, null),
      );

      final fakeViewer = MediaViewerService(
        channel: testChannel,
        isAndroidOverride: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ChatRoomScreen(
            controller: controller,
            roomId: 'direct:bot01',
            attachmentPicker: () async => const [],
            mediaViewerService: fakeViewer,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('archive.7z'));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('열 수 있는 앱이 없습니다'),
        findsOneWidget,
      );
    },
  );
}
