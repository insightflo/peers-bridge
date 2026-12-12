import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import '../models/hub_models.dart';

class HubApiException implements Exception {
  HubApiException(
    this.message, {
    this.statusCode,
    this.isAuthGate = false,
    this.authGate = AuthGateType.none,
  });
  final String message;
  final int? statusCode;
  final bool isAuthGate;
  final AuthGateType authGate;

  @override
  String toString() =>
      statusCode != null ? 'HTTP $statusCode: $message' : message;
}

class ConnectionTestResult {
  const ConnectionTestResult({
    required this.ok,
    required this.message,
    this.peerCount = 0,
    this.unauthorized = false,
    this.authGate = AuthGateType.none,
  });

  final bool ok;
  final String message;
  final int peerCount;
  final bool unauthorized;
  final AuthGateType authGate;
}

/// Server/local snapshot of completed task rooms hidden from the chat list.
class HiddenTaskRoomPrefs {
  const HiddenTaskRoomPrefs({
    this.hiddenRoomIds = const <String>{},
    this.autoHideCompleted = false,
  });

  final Set<String> hiddenRoomIds;
  final bool autoHideCompleted;

  factory HiddenTaskRoomPrefs.fromJson(Map<String, dynamic> json) {
    final rawIds = json['hidden_room_ids'];
    final ids = <String>{};
    if (rawIds is List) {
      for (final raw in rawIds) {
        final id = raw?.toString().trim() ?? '';
        if (id.isNotEmpty) ids.add(id);
      }
    }
    return HiddenTaskRoomPrefs(
      hiddenRoomIds: Set<String>.unmodifiable(ids),
      autoHideCompleted: json['auto_hide_completed'] == true,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'hidden_room_ids': (hiddenRoomIds.toList()..sort()),
    'auto_hide_completed': autoHideCompleted,
  };
}

String normalizeHubUrl(String raw) {
  var value = raw.trim();
  if (value.isEmpty) return '';
  if (!value.startsWith('http://') && !value.startsWith('https://')) {
    final isLocal =
        value.startsWith('127.') ||
        value.startsWith('localhost') ||
        value.startsWith('10.') ||
        value.startsWith('192.168.');
    value = '${isLocal ? 'http' : 'https'}://$value';
  }
  value = value.replaceAll(RegExp(r'/+$'), '');
  for (final suffix in ['/dashboard', '/board', '/mcp', '/health']) {
    if (value.endsWith(suffix)) {
      value = value.substring(0, value.length - suffix.length);
    }
  }
  return value.replaceAll(RegExp(r'/+$'), '');
}

String deriveHubName(String url) {
  try {
    final uri = Uri.parse(normalizeHubUrl(url));
    if (uri.host.isNotEmpty) return uri.host;
  } catch (_) {}
  return 'peers-bridge';
}

const _attachmentMimeTypes = {
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'heic': 'image/heic',
  'heif': 'image/heif',
  'svg': 'image/svg+xml',
  'pdf': 'application/pdf',
  'txt': 'text/plain',
  'md': 'text/plain',
  'csv': 'text/csv',
  'html': 'text/html',
  'htm': 'text/html',
  'json': 'application/json',
  'zip': 'application/zip',
  'docx':
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'pptx':
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'mp3': 'audio/mpeg',
  'wav': 'audio/wav',
  'm4a': 'audio/mp4',
  'mp4': 'video/mp4',
  'mov': 'video/quicktime',
  'webm': 'video/webm',
};

MediaType? _mediaTypeForFilename(String filename) {
  final dotIndex = filename.lastIndexOf('.');
  if (dotIndex < 0 || dotIndex == filename.length - 1) return null;
  final mime =
      _attachmentMimeTypes[filename.substring(dotIndex + 1).toLowerCase()];
  return mime == null ? null : MediaType.parse(mime);
}

class HubApiClient {
  HubApiClient({
    required String baseUrl,
    required this.token,
    this.extraHeaders = const {},
    http.Client? httpClient,
    this.sseIdleTimeout = const Duration(seconds: 45),
  }) : baseUrl = normalizeHubUrl(baseUrl),
       _client = httpClient ?? http.Client();

  static const _updateTimeout = Duration(seconds: 60);

  final String baseUrl;
  final String token;
  final Map<String, String> extraHeaders;
  final Duration sseIdleTimeout;
  final http.Client _client;

  Map<String, String> _headers({bool jsonBody = false}) {
    final headers = <String, String>{'Accept': 'application/json'};
    for (final entry in extraHeaders.entries) {
      final k = entry.key.trim();
      final v = entry.value.trim();
      if (k.isNotEmpty && v.isNotEmpty) {
        headers[k] = v;
      }
    }
    if (token.trim().isNotEmpty) {
      headers['Authorization'] = token.startsWith('Bearer ')
          ? token.trim()
          : 'Bearer ${token.trim()}';
    }
    if (jsonBody) {
      headers['Content-Type'] = 'application/json';
    }
    return headers;
  }

  /// Headers attached to inline image / media requests (`Image.network`).
  Map<String, String> get imageHeaders => _headers();

  Uri _uri(String path, [Map<String, String>? query]) {
    final parsed = Uri.parse('$baseUrl$path');
    return query == null ? parsed : parsed.replace(queryParameters: query);
  }

  String attachmentUrl(String attachmentId, {bool inline = true}) {
    final cleanToken = token.trim().replaceFirst(RegExp(r'^Bearer\s+'), '');
    final query = <String, String>{
      if (inline) 'inline': '1',
      if (cleanToken.isNotEmpty) 'token': cleanToken,
    };
    return _uri(
      '/attachments/${Uri.encodeComponent(attachmentId)}',
      query,
    ).toString();
  }

  String _authDiagnosticTag(int statusCode, {String? location}) {
    String cookieVal = '';
    var hasServiceToken = false;
    for (final e in extraHeaders.entries) {
      final k = e.key.trim().toLowerCase();
      final v = e.value.trim();
      if (k == 'cookie' && v.isNotEmpty) {
        cookieVal = v;
      } else if ((k == 'cf-access-client-id' ||
              k == 'cf-access-client-secret') &&
          v.isNotEmpty) {
        hasServiceToken = true;
      }
    }
    var hasCfJwt = false;
    for (final part in cookieVal.split(';')) {
      final idx = part.indexOf('=');
      if (idx <= 0) continue;
      final name = part.substring(0, idx).trim();
      final val = part.substring(idx + 1).trim();
      if (name == 'CF_Authorization' && val.isNotEmpty) {
        hasCfJwt = true;
        break;
      }
    }
    final parts = <String>[
      'HTTP $statusCode',
      'CF쿠키:${hasCfJwt ? '있음' : '없음'}',
      if (hasServiceToken) 'ST헤더:있음',
    ];
    if (location != null && location.contains('meta=')) {
      try {
        final meta = Uri.parse(location).queryParameters['meta'] ?? '';
        final segs = meta.split('.');
        if (segs.length == 3) {
          final norm = base64Url.normalize(segs[1]);
          final decoded = jsonDecode(utf8.decode(base64Url.decode(norm)));
          if (decoded is Map) {
            final authStatus = decoded['auth_status']?.toString().trim() ?? '';
            if (authStatus.isNotEmpty) parts.add('auth=$authStatus');
          }
        }
      } catch (_) {}
    }
    return '[${parts.join(' · ')}]';
  }

  Future<http.StreamedResponse> _sendPreservingAuthRedirects(
    http.Request Function(Uri target) buildRequest,
    Uri initialUri, {
    required Duration timeout,
  }) async {
    var currentUri = initialUri;
    for (var hop = 0; hop < 2; hop++) {
      final req = buildRequest(currentUri)..followRedirects = false;
      final streamed = await _client.send(req).timeout(timeout);
      final code = streamed.statusCode;
      if (code == 301 ||
          code == 302 ||
          code == 303 ||
          code == 307 ||
          code == 308) {
        final loc = (streamed.headers['location'] ?? '').trim();
        final resolved = loc.isNotEmpty ? currentUri.resolve(loc) : null;
        final lowerLoc = loc.toLowerCase();
        final isAuthRedirect =
            lowerLoc.contains('cloudflareaccess') ||
            lowerLoc.contains('/cdn-cgi/access') ||
            lowerLoc.contains('/login');
        if (hop == 0 &&
            resolved != null &&
            !isAuthRedirect &&
            resolved.host.toLowerCase() == currentUri.host.toLowerCase() &&
            resolved.toString() != currentUri.toString()) {
          await streamed.stream.drain<void>();
          currentUri = resolved;
          continue;
        }
      }
      return streamed;
    }
    final req = buildRequest(currentUri)..followRedirects = false;
    return _client.send(req).timeout(timeout);
  }

  Future<Map<String, dynamic>> _requestJson(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final uri = _uri(path, query);
    final streamed = await _sendPreservingAuthRedirects(
      (target) {
        final req = http.Request(method, target);
        req.headers.addAll(_headers(jsonBody: body != null));
        if (body != null) {
          req.body = jsonEncode(body);
        }
        return req;
      },
      uri,
      timeout: timeout,
    );
    final resp = await http.Response.fromStream(streamed);
    final location = (resp.headers['location'] ?? '').trim();
    final lowerLoc = location.toLowerCase();
    if (resp.statusCode >= 300 &&
        resp.statusCode < 400 &&
        location.isNotEmpty) {
      final isCfLoc =
          lowerLoc.contains('cloudflareaccess') ||
          lowerLoc.contains('/cdn-cgi/access');
      final diag = _authDiagnosticTag(resp.statusCode, location: location);
      throw HubApiException(
        isCfLoc
            ? 'Cloudflare Access 인증이 만료되었거나 필요합니다. [Cloudflare 로그인] 버튼을 눌러 다시 로그인해 주세요. $diag'
            : '외부 로그인 페이지로 리다이렉트되었습니다. 인증 설정을 확인해 주세요. $diag',
        statusCode: resp.statusCode,
        isAuthGate: true,
        authGate: isCfLoc
            ? AuthGateType.cloudflareAccess
            : AuthGateType.customProxy,
      );
    }
    final contentType = (resp.headers['content-type'] ?? '').toLowerCase();
    final wwwAuth = (resp.headers['www-authenticate'] ?? '').toLowerCase();
    final rawText = utf8
        .decode(resp.bodyBytes, allowMalformed: true)
        .trimLeft();
    final isJsonResponse =
        contentType.contains('application/json') ||
        rawText.startsWith('{') ||
        rawText.startsWith('[');
    final looksLikeHtml =
        contentType.contains('text/html') ||
        rawText.startsWith('<!doctype') ||
        rawText.startsWith('<!DOCTYPE') ||
        rawText.startsWith('<html');
    final cfMitigated = (resp.headers['cf-mitigated'] ?? '').isNotEmpty;
    final cfWwwAuth = wwwAuth.contains('cloudflare-access');
    final isCfAccess =
        cfMitigated ||
        cfWwwAuth ||
        ((looksLikeHtml || !isJsonResponse) &&
            (rawText.contains('cloudflareaccess') ||
                rawText.contains('Cloudflare Access') ||
                rawText.contains('cdn-cgi/access')));
    if (looksLikeHtml || isCfAccess) {
      final gate = isCfAccess
          ? AuthGateType.cloudflareAccess
          : AuthGateType.customProxy;
      final diag = _authDiagnosticTag(resp.statusCode);
      throw HubApiException(
        isCfAccess
            ? 'Cloudflare Access 인증이 만료되었거나 필요합니다. [Cloudflare 로그인] 버튼을 눌러 다시 로그인해 주세요. $diag'
            : '이 서버 앞에 외부 로그인/프록시 인증이 감지되었습니다. 인증 헤더를 입력하거나 접근 설정을 확인해 주세요. $diag',
        statusCode: resp.statusCode,
        isAuthGate: true,
        authGate: gate,
      );
    }
    if (resp.statusCode == 401 && wwwAuth.startsWith('basic')) {
      throw HubApiException(
        'HTTP Basic 인증이 필요합니다. 아래에 프록시 인증 정보를 입력해 주세요.',
        statusCode: 401,
        isAuthGate: true,
        authGate: AuthGateType.basicAuth,
      );
    }
    Map<String, dynamic> decoded = const {};
    var validJson = false;
    try {
      if (rawText.isNotEmpty) {
        decoded = _decodeJsonBody(resp.bodyBytes);
        validJson = true;
      }
    } catch (_) {}
    if (resp.statusCode >= 400) {
      final err =
          (decoded['message'] ??
                  decoded['error'] ??
                  (resp.statusCode == 401
                      ? '인증 실패: 허브 토큰을 확인하세요.'
                      : resp.reasonPhrase ?? 'Request failed'))
              .toString();
      throw HubApiException(
        err,
        statusCode: resp.statusCode,
        isAuthGate: resp.statusCode == 401 || resp.statusCode == 403,
        authGate: AuthGateType.none,
      );
    }
    if (rawText.isNotEmpty && !validJson) {
      throw HubApiException(
        '허브 응답이 올바른 JSON 형식이 아닙니다.',
        statusCode: resp.statusCode,
      );
    }
    return decoded;
  }

  /// Lightweight liveness probe against `GET /health` with a short timeout.
  Future<Map<String, dynamic>> probeHealth({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final health = await _requestJson('GET', '/health', timeout: timeout);
    final status = (health['status'] ?? '').toString().toLowerCase();
    final ok = health['ok'] == true || status == 'ok';
    if (!ok) {
      throw HubApiException('허브 /health 응답이 올바르지 않습니다.');
    }
    return health;
  }

  Future<ConnectionTestResult> testConnection() async {
    try {
      final health = await _requestJson(
        'GET',
        '/health',
        timeout: const Duration(seconds: 8),
      );
      if (health['status'] != 'ok') {
        return const ConnectionTestResult(
          ok: false,
          message: '허브 /health 응답이 올바르지 않습니다.',
        );
      }
      final peersResp = await _requestJson(
        'GET',
        '/api/peers',
        timeout: const Duration(seconds: 8),
      );
      final count = (peersResp['peers'] as List?)?.length ?? 0;
      return ConnectionTestResult(
        ok: true,
        message: '연결 성공! 등록된 피어 $count개',
        peerCount: count,
      );
    } on HubApiException catch (e) {
      return ConnectionTestResult(
        ok: false,
        message: e.authGate != AuthGateType.none
            ? e.message
            : (e.statusCode == 401
                  ? '허브는 응답했지만 토큰이 일치하지 않습니다 (401).'
                  : e.message),
        unauthorized: e.statusCode == 401 || e.isAuthGate,
        authGate: e.authGate,
      );
    } catch (e) {
      return ConnectionTestResult(ok: false, message: '서버에 연결할 수 없습니다: $e');
    }
  }

  Future<HubSnapshot> fetchSnapshot() async {
    final data = await _requestJson('GET', '/api/snapshot');
    return HubSnapshot.fromJson(data);
  }

  Future<List<HumanApproval>> fetchApprovals({String status = 'all'}) async {
    final data = await _requestJson(
      'GET',
      '/api/approvals',
      query: {'status': status},
    );
    return (data['approvals'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(HumanApproval.fromJson)
        .toList();
  }

  Future<HumanApproval> decideApproval(
    int approvalId, {
    required String decision,
    String? note,
    String? decidedBy,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/approvals/$approvalId/decide',
      body: {
        'decision': decision,
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
        if (decidedBy != null && decidedBy.trim().isNotEmpty)
          'decided_by': decidedBy.trim(),
      },
    );
    final rawApproval = data['approval'];
    if (rawApproval is Map<String, dynamic>) {
      return HumanApproval.fromJson(rawApproval);
    }
    return HumanApproval.fromJson(data);
  }

  Future<LinkSafetyResult> checkLinkSafety(String url, {String? label}) async {
    final data = await _requestJson(
      'GET',
      '/api/link-safety',
      query: {
        'url': url,
        if (label != null && label.trim().isNotEmpty) 'label': label.trim(),
      },
      timeout: const Duration(seconds: 10),
    );
    final rawResult = data['result'];
    if (rawResult is Map<String, dynamic>) {
      return LinkSafetyResult.fromJson(rawResult);
    }
    return LinkSafetyResult.fromJson(data);
  }

  /// Fetches the hub's version/update status (`GET /api/version`).
  ///
  /// [appVersion] is sent as `app_version` so the hub can decide
  /// `app_update_available` server-side; it defaults to the shipped
  /// [kAppVersion]. Pass [refresh] to ask the hub to re-query GitHub instead
  /// of serving its cached release lookup (`&refresh=1`).
  /// Compares two semantic version strings (`v0.3.2`, `0.3.2+5`, etc.).
  /// Returns `> 0` if [a] > [b], `< 0` if [a] < [b], `0` if equal or unparseable.
  static int compareSemver(String a, String b) {
    List<int>? parse(String raw) {
      final cleaned = raw
          .trim()
          .replaceFirst(RegExp(r'^[vV]'), '')
          .split('+')
          .first
          .split('-')
          .first;
      final parts = cleaned.split('.');
      if (parts.isEmpty || parts.length > 3) return null;
      final nums = <int>[];
      for (final p in parts) {
        final v = int.tryParse(p);
        if (v == null) return null;
        nums.add(v);
      }
      while (nums.length < 3) {
        nums.add(0);
      }
      return nums;
    }

    final pa = parse(a);
    final pb = parse(b);
    if (pa == null || pb == null) return 0;
    for (var i = 0; i < 3; i++) {
      if (pa[i] != pb[i]) return pa[i] > pb[i] ? 1 : -1;
    }
    return 0;
  }

  /// Queries GitHub Releases directly when no hub is connected (or when the
  /// hub's `/api/version` is unreachable / blocked by an external auth gate).
  /// Fail-open: returns `null` on any transport, rate-limit, or parse failure.
  static Future<VersionInfo?> fetchLatestReleaseFromGitHub({
    String appVersion = kAppVersion,
    String repo = 'insightflo/peers-bridge',
    http.Client? httpClient,
    Uri? endpoint,
  }) async {
    final ownsClient = httpClient == null;
    final client = httpClient ?? http.Client();
    try {
      final uri =
          endpoint ??
          Uri.parse('https://api.github.com/repos/$repo/releases/latest');
      final req = http.Request('GET', uri);
      req.headers['Accept'] = 'application/vnd.github+json';
      req.headers['User-Agent'] = 'peers-bridge-mobile/$appVersion';
      final streamed = await client
          .send(req)
          .timeout(const Duration(seconds: 8));
      final resp = await http.Response.fromStream(streamed);
      if (resp.statusCode != 200) {
        if (endpoint != null) return null;
        // Fallback to github.com/releases/latest redirect (no 60/hr API rate limit).
        final webReq = http.Request(
          'HEAD',
          Uri.parse('https://github.com/$repo/releases/latest'),
        )..followRedirects = false;
        webReq.headers['User-Agent'] = 'peers-bridge-mobile/$appVersion';
        final webStreamed = await client
            .send(webReq)
            .timeout(const Duration(seconds: 8));
        final loc = (webStreamed.headers['location'] ?? '').trim();
        await webStreamed.stream.drain<void>();
        final match = RegExp(
          r'/releases/tag/([^/?#]+)',
          caseSensitive: false,
        ).firstMatch(loc);
        if (match == null) return null;
        final tag = Uri.decodeComponent(match.group(1)!).trim();
        final ver = tag.replaceFirst(RegExp(r'^[vV]'), '');
        if (ver.isEmpty) return null;
        final release = ReleaseInfo(
          version: ver,
          tag: tag,
          htmlUrl:
              'https://github.com/$repo/releases/tag/${Uri.encodeComponent(tag)}',
          apkUrl:
              'https://github.com/$repo/releases/download/${Uri.encodeComponent(tag)}/peers-bridge-android.apk',
        );
        final appUpdate = compareSemver(ver, appVersion) > 0;
        return VersionInfo(
          serverVersion: '',
          appVersion: appVersion,
          repo: repo,
          latestRelease: release,
          checkedAt: DateTime.now().toUtc().toIso8601String(),
          serverUpdateAvailable: false,
          appUpdateAvailable: appUpdate,
          versionMismatch: false,
          updateAvailable: appUpdate,
        );
      }
      final raw = jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
      if (raw is! Map<String, dynamic>) return null;
      final tag = (raw['tag_name'] ?? '').toString().trim();
      final ver = tag.replaceFirst(RegExp(r'^[vV]'), '');
      if (ver.isEmpty) return null;
      String? apkUrl;
      final assets = raw['assets'];
      if (assets is List) {
        for (final item in assets.whereType<Map<String, dynamic>>()) {
          final name = (item['name'] ?? '').toString().toLowerCase();
          if (name.endsWith('.apk')) {
            final dl = (item['browser_download_url'] ?? '').toString().trim();
            if (dl.isNotEmpty) {
              apkUrl = dl;
              break;
            }
          }
        }
      }
      apkUrl ??=
          'https://github.com/$repo/releases/download/${Uri.encodeComponent(tag)}/peers-bridge-android.apk';
      final htmlUrl =
          (raw['html_url'] ?? 'https://github.com/$repo/releases/latest')
              .toString();
      final release = ReleaseInfo(
        version: ver,
        tag: tag,
        htmlUrl: htmlUrl,
        apkUrl: apkUrl,
        publishedAt: raw['published_at']?.toString(),
        notes: (raw['body'] ?? '').toString().trim(),
      );
      final appUpdate = compareSemver(ver, appVersion) > 0;
      return VersionInfo(
        serverVersion: '',
        appVersion: appVersion,
        repo: repo,
        latestRelease: release,
        checkedAt: DateTime.now().toUtc().toIso8601String(),
        serverUpdateAvailable: false,
        appUpdateAvailable: appUpdate,
        versionMismatch: false,
        updateAvailable: appUpdate,
      );
    } catch (_) {
      return null;
    } finally {
      if (ownsClient) client.close();
    }
  }

  Future<VersionInfo> fetchVersionInfo({
    String appVersion = kAppVersion,
    bool refresh = false,
  }) async {
    final data = await _requestJson(
      'GET',
      '/api/version',
      query: {'app_version': appVersion, if (refresh) 'refresh': '1'},
    );
    return VersionInfo.fromJson(data);
  }

  /// Triggers the hub's self-update (`POST /api/system/update`).
  ///
  /// A 2xx response is returned as-is. A 4xx JSON error (e.g. 403
  /// `self_update_disabled`, 409 already-updating) is converted into a
  /// `ServerUpdateResult(ok: false, ...)` carrying `error`, `message` and
  /// `update_command` so callers can render the manual fallback instead of
  /// catching an opaque exception. Network/transport failures still throw.
  Future<ServerUpdateResult> triggerServerUpdate() async {
    final uri = _uri('/api/system/update');
    final req = http.Request('POST', uri);
    req.headers.addAll(_headers(jsonBody: true));
    req.body = '{}';

    final streamed = await _client.send(req).timeout(_updateTimeout);
    final resp = await http.Response.fromStream(streamed);
    Map<String, dynamic> decoded = const {};
    try {
      decoded = _decodeJsonBody(resp.bodyBytes);
    } catch (_) {}

    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      return ServerUpdateResult.fromJson(decoded, ok: true);
    }
    // 4xx with a JSON body is an *expected* business outcome (self-update
    // disabled, busy, forbidden): surface it, don't throw.
    if (resp.statusCode >= 400 && resp.statusCode < 500 && decoded.isNotEmpty) {
      return ServerUpdateResult.fromJson(decoded, ok: false);
    }
    final err =
        (decoded['message'] ??
                decoded['error'] ??
                resp.reasonPhrase ??
                'Server update failed')
            .toString();
    throw HubApiException(err, statusCode: resp.statusCode);
  }

  /// Triggers a peer adapter update (`POST /api/peers/<id>/update`).
  ///
  /// Remote-bridge peers are queued for an in-place bridge update; chat-only
  /// bots receive an update request message instead. Expected 4xx business
  /// failures (unknown peer, already updating, unsupported mode) are returned
  /// as `ok: false` results so the mobile sheet can show friendly feedback.
  Future<PeerUpdateResult> triggerPeerUpdate(String peerId) async {
    final uri = _uri('/api/peers/${Uri.encodeComponent(peerId)}/update');
    final req = http.Request('POST', uri);
    req.headers.addAll(_headers(jsonBody: true));
    req.body = '{}';

    final streamed = await _client.send(req).timeout(_updateTimeout);
    final resp = await http.Response.fromStream(streamed);
    Map<String, dynamic> decoded = const {};
    try {
      decoded = _decodeJsonBody(resp.bodyBytes);
    } catch (_) {}

    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      return PeerUpdateResult.fromJson(decoded, ok: true);
    }
    if (resp.statusCode >= 400 && resp.statusCode < 500 && decoded.isNotEmpty) {
      return PeerUpdateResult.fromJson(decoded, ok: false);
    }
    final err =
        (decoded['message'] ??
                decoded['detail'] ??
                decoded['error'] ??
                resp.reasonPhrase ??
                'Peer update failed')
            .toString();
    throw HubApiException(err, statusCode: resp.statusCode);
  }

  /// Requests a backend connection probe (`mode: 'probe'`) or bridge process
  /// restart (`mode: 'restart'`) for [peerId].
  ///
  /// Posts to the non-`/api` route (`POST /peers/<id>/reconnect`) first so
  /// hubs behind Cloudflare Access / reverse proxies route cleanly, and falls
  /// back to `POST /api/peers/<id>/reconnect` ONLY on HTTP 404 or 405 when
  /// not intercepted by an auth gate.
  Future<PeerReconnectResult> reconnectPeer(
    String peerId, {
    String mode = 'probe',
  }) async {
    final cleanId = peerId.trim();
    final reqMode = mode == 'restart' ? 'restart' : 'probe';
    final encodedId = Uri.encodeComponent(cleanId);
    final body = <String, dynamic>{'mode': reqMode};

    Map<String, dynamic> data;
    try {
      data = await _requestJson(
        'POST',
        '/peers/$encodedId/reconnect',
        body: body,
      );
    } on HubApiException catch (e) {
      if ((e.statusCode == 404 || e.statusCode == 405) && !e.isAuthGate) {
        data = await _requestJson(
          'POST',
          '/api/peers/$encodedId/reconnect',
          body: body,
        );
      } else {
        rethrow;
      }
    }

    final ok = data['ok'] is bool ? data['ok'] as bool : true;
    return PeerReconnectResult.fromJson(
      data,
      ok: ok,
      fallbackTargetId: cleanId,
      fallbackMode: reqMode,
    );
  }

  /// Calls a HubBot endpoint on the non-`/api` route first (Cloudflare
  /// Access/reverse-proxy safe) and falls back to `/api/...` ONLY on HTTP
  /// 404/405 that is not an auth gate. A 401/403 or HTML login page NEVER
  /// triggers a fallback retry, so expired sessions surface immediately.
  Future<Map<String, dynamic>> _requestHubBot(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Map<String, String>? query,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    try {
      return await _requestJson(
        method,
        path,
        body: body,
        query: query,
        timeout: timeout,
      );
    } on HubApiException catch (e) {
      final isPathMiss = e.statusCode == 404 || e.statusCode == 405;
      if (isPathMiss && !e.isAuthGate) {
        return _requestJson(
          method,
          '/api$path',
          body: body,
          query: query,
          timeout: timeout,
        );
      }
      rethrow;
    }
  }

  /// Fetches the HubBot AI-brain config (`GET /hubbot/config`).
  Future<HubBotConfig> fetchHubBotConfig() async {
    final data = await _requestHubBot('GET', '/hubbot/config');
    return HubBotConfig.fromJson(data);
  }

  /// Persists a partial HubBot config (`PUT /hubbot/config`).
  Future<HubBotConfig> saveHubBotConfig(Map<String, dynamic> body) async {
    final data = await _requestHubBot(
      'PUT',
      '/hubbot/config',
      body: body,
    );
    return HubBotConfig.fromJson(data);
  }

  /// Resets HubBot back to the keyless built-in mode (`DELETE /hubbot/config`).
  Future<HubBotConfig> resetHubBotConfig() async {
    final data = await _requestHubBot('DELETE', '/hubbot/config');
    return HubBotConfig.fromJson(data);
  }

  /// Runs a one-shot HubBot brain connectivity check (`POST /hubbot/test`).
  ///
  /// [override] lets the settings sheet probe the *unsaved* form values
  /// (`provider`, `base_url`, `model`, `api_key` / `oauth_token`) instead of the
  /// persisted config, matching the broker's `overrideConfig` support.
  ///
  /// Always sends a JSON object body (`{}` when [override] is null) so older
  /// hubs behind `cloudflared` never receive a bodyless/chunked POST that
  /// crashes `req.json()`. The 25s timeout exceeds the broker's 20s LLM probe
  /// so the structured error result always arrives before the client aborts.
  Future<HubBotTestResult> testHubBotConnection({
    Map<String, dynamic>? override,
  }) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/test',
      body: override ?? const <String, dynamic>{},
      timeout: const Duration(seconds: 25),
    );
    return HubBotTestResult.fromJson(data);
  }

  /// Runs a one-shot decision-model probe (`POST /hubbot/decision/test`).
  ///
  /// [override] forwards the unsaved settings-sheet values
  /// (`decision_provider`, `decision_model`, `decision_base_url`,
  /// `decision_api_key`, `decision_confidence_threshold`). Always sends a JSON
  /// object body (`{}` when [override] is null) so older hubs behind
  /// `cloudflared` never receive a bodyless/chunked POST.
  Future<HubBotDecisionTestResult> testHubBotDecision({
    Map<String, dynamic>? override,
  }) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/decision/test',
      body: override ?? const <String, dynamic>{},
      timeout: const Duration(seconds: 20),
    );
    return HubBotDecisionTestResult.fromJson(data);
  }

  /// Probes a local System-1 decision runtime
  /// (`GET /hubbot/decision/local-status?provider=...`).
  ///
  /// [provider] is `local-ollama` (Ollama `/v1/systemone`) or `local-ollaya`
  /// (Ollaya `/v1/systemone`); the default keeps zero-argument callers working.
  /// Older hubs without the route return an unavailable status so the local
  /// model card hides instead of surfacing a SnackBar.
  Future<HubBotLocalDecisionStatus> fetchHubBotLocalDecisionStatus({
    String provider = 'local-ollama',
  }) async {
    final target = provider.trim().isEmpty
        ? 'local-ollama'
        : provider.trim();
    try {
      final data = await _requestHubBot(
        'GET',
        '/hubbot/decision/local-status',
        query: {'provider': target},
        timeout: const Duration(seconds: 20),
      );
      return HubBotLocalDecisionStatus.fromJson(data);
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) {
        return HubBotLocalDecisionStatus.unavailable(provider: target);
      }
      rethrow;
    }
  }

  /// Pulls an allowlisted local decision model
  /// (`POST /hubbot/decision/local-install`).
  ///
  /// The broker fails closed unless `confirmed: true` is sent, so the caller must
  /// get explicit user approval first. The provider routes the request to the
  /// matching frozen allowlist (Ollaya vs Ollama).
  Future<HubBotLocalDecisionStatus> installHubBotLocalDecisionModel(
    String model, {
    required bool confirmed,
    String provider = 'local-ollama',
  }) async {
    final target = provider.trim().isEmpty
        ? 'local-ollama'
        : provider.trim();
    final data = await _requestHubBot(
      'POST',
      '/hubbot/decision/local-install',
      body: {
        'provider': target,
        'model': model.trim(),
        'confirmed': confirmed,
      },
      timeout: const Duration(seconds: 30),
    );
    return HubBotLocalDecisionStatus.fromJson(data);
  }

  /// Starts a dual-auth flow for [provider] (`POST /hubbot/auth/start`).
  Future<HubBotAuthFlow> startHubBotAuth(String provider) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/auth/start',
      body: {'provider': provider.trim()},
    );
    return HubBotAuthFlow.fromJson(data);
  }

  /// Polls an in-flight auth flow (`GET /hubbot/auth/status`).
  Future<HubBotAuthFlow> fetchHubBotAuthStatus({String? flowId}) async {
    final data = await _requestHubBot(
      'GET',
      '/hubbot/auth/status',
      query: flowId != null && flowId.trim().isNotEmpty
          ? {'flow_id': flowId.trim()}
          : null,
    );
    return HubBotAuthFlow.fromJson(data);
  }

  /// Submits a pasted authorization code (`POST /hubbot/auth/submit-code`).
  Future<HubBotAuthFlow> submitHubBotAuthCode(
    String flowId,
    String code,
  ) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/auth/submit-code',
      body: {'flow_id': flowId.trim(), 'code': code.trim()},
    );
    return HubBotAuthFlow.fromJson(data);
  }

  /// Cancels an in-flight auth flow (`POST /hubbot/auth/cancel`).
  Future<HubBotAuthFlow> cancelHubBotAuth(String flowId) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/auth/cancel',
      body: {'flow_id': flowId.trim()},
    );
    return HubBotAuthFlow.fromJson(data);
  }

  /// Signs the provider CLI/account out (`POST /hubbot/auth/signout`).
  Future<HubBotAuthFlow> signOutHubBotAuth(String provider) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/auth/signout',
      body: {'provider': provider.trim()},
    );
    return HubBotAuthFlow.fromJson(data);
  }

  /// Seeds the HubBot welcome onboarding choices (`POST /hubbot/welcome`).
  Future<Map<String, dynamic>> triggerHubBotWelcome() async {
    return _requestHubBot('POST', '/hubbot/welcome');
  }

  Map<String, dynamic> _firstMapPayload(
    Map<String, dynamic> data,
    List<String> keys,
  ) {
    for (final key in keys) {
      final raw = data[key];
      if (raw is Map) return Map<String, dynamic>.from(raw);
    }
    return data;
  }

  /// Proactive watchdog briefing (`GET /hubbot/briefing`).
  ///
  /// Older hubs that do not implement the route fail closed into an empty
  /// briefing so no mobile surface breaks.
  Future<HubBotBriefing> fetchHubBotBriefing() async {
    try {
      final data = await _requestHubBot('GET', '/hubbot/briefing');
      return HubBotBriefing.fromJson(
        _firstMapPayload(data, const ['briefing']),
      );
    } on HubApiException catch (e) {
      if (e.statusCode == 404 || e.statusCode == 405) {
        return const HubBotBriefing.empty();
      }
      rethrow;
    }
  }

  /// Runs the proactive watchdog scan (`POST /hubbot/watchdog/scan`).
  Future<HubBotBriefing> triggerHubBotWatchdogScan({
    bool postToChat = true,
    bool force = true,
  }) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/watchdog/scan',
      body: {'post_to_chat': postToChat, 'force': force},
    );
    return HubBotBriefing.fromJson(_firstMapPayload(data, const ['briefing']));
  }

  /// Lists shared decision-memory rules (`GET /hubbot/memories`).
  Future<List<HubBotMemory>> fetchHubBotMemories() async {
    try {
      final data = await _requestHubBot('GET', '/hubbot/memories');
      return HubBotMemory.parseAll(
        data['memories'] ?? data['items'] ?? data['rules'],
      );
    } on HubApiException catch (e) {
      if (e.statusCode == 404 || e.statusCode == 405) {
        return const <HubBotMemory>[];
      }
      rethrow;
    }
  }

  /// Creates a shared decision-memory rule (`POST /hubbot/memories`).
  Future<HubBotMemory> createHubBotMemory({
    required String title,
    required String content,
    String scope = '',
  }) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/memories',
      body: {
        'title': title.trim(),
        'content': content.trim(),
        if (scope.trim().isNotEmpty) 'scope': scope.trim(),
      },
    );
    return HubBotMemory.fromJson(
      _firstMapPayload(data, const ['memory', 'rule', 'item']),
    );
  }

  /// Updates one shared rule (`PATCH /hubbot/memories/:id`).
  Future<HubBotMemory> updateHubBotMemory(
    int id, {
    String? title,
    String? content,
    bool? active,
    String? scope,
  }) async {
    final data = await _requestHubBot(
      'PATCH',
      '/hubbot/memories/$id',
      body: {
        if (title != null) 'title': title.trim(),
        if (content != null) 'content': content.trim(),
        if (scope != null && scope.trim().isNotEmpty) 'scope': scope.trim(),
        'active': ?active,
      },
    );
    return HubBotMemory.fromJson(
      _firstMapPayload(data, const ['memory', 'rule', 'item']),
    );
  }

  /// Deletes one shared rule (`DELETE /hubbot/memories/:id`).
  Future<void> deleteHubBotMemory(int id) async {
    await _requestHubBot('DELETE', '/hubbot/memories/$id');
  }

  /// Seeds the hub's public portable default operating guidelines into shared
  /// decision memory (`POST /hubbot/memories/seed-defaults`).
  ///
  /// Returns `null` on hubs that predate the route (404/405/501) so callers
  /// can degrade quietly without a SnackBar.
  Future<HubBotSeedGuidelinesResult?> seedHubBotDefaultGuidelines() async {
    try {
      final data = await _requestHubBot(
        'POST',
        '/hubbot/memories/seed-defaults',
        body: const <String, dynamic>{},
      );
      return HubBotSeedGuidelinesResult.fromJson(data);
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) return null;
      rethrow;
    }
  }

  /// Fetches hidden completed task-room preferences (`GET /rooms/hidden`).
  ///
  /// Older hubs that predate the route (404/405/501) return `null` so callers
  /// keep their local [SharedPreferences] cache without a SnackBar.
  Future<HiddenTaskRoomPrefs?> fetchHiddenTaskRooms() async {
    try {
      final data = await _requestHubBot('GET', '/rooms/hidden');
      return HiddenTaskRoomPrefs.fromJson(data);
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) return null;
      rethrow;
    }
  }

  /// Saves hidden completed task-room preferences (`PUT /rooms/hidden`).
  ///
  /// Only the supplied fields are sent. Older hubs (404/405/501) return
  /// `null` so local state remains the source of truth.
  Future<HiddenTaskRoomPrefs?> saveHiddenTaskRooms({
    Set<String>? hiddenRoomIds,
    bool? autoHideCompleted,
  }) async {
    final sortedIds = switch (hiddenRoomIds) {
      null => null,
      final ids => ids.toList()..sort(),
    };
    final body = <String, dynamic>{
      'hidden_room_ids': ?sortedIds,
      'auto_hide_completed': ?autoHideCompleted,
    };
    try {
      final data = await _requestHubBot(
        'PUT',
        '/rooms/hidden',
        body: body,
      );
      return HiddenTaskRoomPrefs.fromJson(data);
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) return null;
      rethrow;
    }
  }

  /// Bulk-hides every completed task room (`POST /rooms/hide-completed`).
  ///
  /// Older hubs (404/405/501) return `null` so callers degrade silently.
  Future<HiddenTaskRoomPrefs?> hideAllCompletedTaskRooms() async {
    try {
      final data = await _requestHubBot(
        'POST',
        '/rooms/hide-completed',
        body: const <String, dynamic>{},
      );
      return HiddenTaskRoomPrefs.fromJson(data);
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) return null;
      rethrow;
    }
  }

  /// Lists HubBot missions (`GET /hubbot/missions`).
  Future<List<HubBotMission>> fetchHubBotMissions() async {
    try {
      final data = await _requestHubBot('GET', '/hubbot/missions');
      return HubBotMission.parseAll(
        data['missions'] ?? data['items'] ?? data['plans'],
      );
    } on HubApiException catch (e) {
      if (e.statusCode == 404 || e.statusCode == 405) {
        return const <HubBotMission>[];
      }
      rethrow;
    }
  }

  /// Plans one mission from a natural-language goal
  /// (`POST /hubbot/missions`).
  Future<HubBotMission> createHubBotMission(String goal) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/missions',
      body: {'goal': goal.trim()},
    );
    return HubBotMission.fromJson(
      _firstMapPayload(data, const ['mission', 'plan', 'item']),
    );
  }

  /// Launches a planned mission (`POST /hubbot/missions/:id/launch`).
  Future<HubBotMission> launchHubBotMission(int id) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/missions/$id/launch',
    );
    return HubBotMission.fromJson(
      _firstMapPayload(data, const ['mission', 'plan', 'item']),
    );
  }

  /// Cancels a mission (`POST /hubbot/missions/:id/cancel`).
  Future<HubBotMission> cancelHubBotMission(int id) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/missions/$id/cancel',
    );
    return HubBotMission.fromJson(
      _firstMapPayload(data, const ['mission', 'plan', 'item']),
    );
  }

  /// Lists HubBot routines (`GET /hubbot/routines`).
  ///
  /// Older hubs without the route return an empty list, so the 4th ops tab
  /// degrades to its empty state instead of surfacing a SnackBar.
  Future<List<HubBotRoutine>> fetchHubBotRoutines() async {
    try {
      final data = await _requestHubBot('GET', '/hubbot/routines');
      return HubBotRoutine.parseAll(
        data['routines'] ?? data['items'],
      );
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) return const <HubBotRoutine>[];
      rethrow;
    }
  }

  /// Creates a scheduled routine (`POST /hubbot/routines`).
  Future<HubBotRoutine> createHubBotRoutine(
    Map<String, dynamic> payload,
  ) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/routines',
      body: payload,
    );
    return HubBotRoutine.fromJson(
      _firstMapPayload(data, const ['routine', 'item']),
    );
  }

  /// Applies a partial routine patch (`PATCH /hubbot/routines/:id`).
  ///
  /// Used for pause/resume (`{'enabled': false}`) and for editing the schedule,
  /// prompt, notify policy or bot-outreach pre-approval.
  Future<HubBotRoutine> updateHubBotRoutine(
    int id,
    Map<String, dynamic> patch,
  ) async {
    final data = await _requestHubBot(
      'PATCH',
      '/hubbot/routines/$id',
      body: patch,
    );
    return HubBotRoutine.fromJson(
      _firstMapPayload(data, const ['routine', 'item']),
    );
  }

  /// Deletes a routine (`DELETE /hubbot/routines/:id`).
  Future<void> deleteHubBotRoutine(int id) async {
    await _requestHubBot('DELETE', '/hubbot/routines/$id');
  }

  /// Runs one routine immediately (`POST /hubbot/routines/:id/run`).
  ///
  /// Always sends an explicit `{}` JSON body: the broker accepts an optional
  /// body, but a bodyless/chunked POST crashes `req.json()` behind
  /// `cloudflared`, so the empty object keeps the manual trigger reliable. The
  /// 30s timeout covers a full autonomous routine turn.
  Future<HubBotRoutine> runHubBotRoutineNow(int id) async {
    final data = await _requestHubBot(
      'POST',
      '/hubbot/routines/$id/run',
      body: const <String, dynamic>{},
      timeout: const Duration(seconds: 30),
    );
    return HubBotRoutine.fromJson(
      _firstMapPayload(data, const ['routine', 'item']),
    );
  }

  /// `true` when an optional HubBot route is simply absent on an older hub.
  ///
  /// [HubApiClient._requestHubBot] rethrows after its `/api` fallback, so every
  /// optional read below swallows 404/405/501 instead of surfacing a SnackBar.
  static bool _isMissingRoute(HubApiException e) =>
      e.statusCode == 404 || e.statusCode == 405 || e.statusCode == 501;

  /// Lists the built-in 5-skill operating pack (`GET /hubbot/skills`).
  ///
  /// Older hubs without the route return an empty list so the settings sheet
  /// simply hides the section.
  Future<List<HubBotSkill>> fetchHubBotSkills() async {
    try {
      final data = await _requestHubBot('GET', '/hubbot/skills');
      return HubBotSkill.parseAll(
        data['skills'] ?? data['items'],
        enabledSkills: _stringListOrNull(data['enabled_skills']),
      );
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) return const <HubBotSkill>[];
      rethrow;
    }
  }

  /// Enables/disables built-in skills (`PUT /hubbot/skills`).
  ///
  /// Returns the refreshed skill list; an older hub that lacks the route
  /// degrades to an empty list instead of throwing.
  Future<List<HubBotSkill>> updateHubBotSkills(
    List<String> enabledSkills,
  ) async {
    final clean = <String>[
      for (final id in enabledSkills)
        if (id.trim().isNotEmpty) id.trim(),
    ];
    try {
      final data = await _requestHubBot(
        'PUT',
        '/hubbot/skills',
        body: {'enabled_skills': clean},
      );
      return HubBotSkill.parseAll(
        data['skills'] ?? data['items'],
        enabledSkills: _stringListOrNull(data['enabled_skills']) ?? clean,
      );
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) return const <HubBotSkill>[];
      rethrow;
    }
  }

  /// Runs a Dreaming consolidation (`POST /hubbot/dream`).
  ///
  /// `dry_run` is always sent explicitly: the broker treats a missing flag as
  /// a dry run, so a real consolidation needs `dry_run: false`.
  Future<HubBotDreamResult?> runHubBotDream({bool dryRun = false}) async {
    try {
      final data = await _requestHubBot(
        'POST',
        '/hubbot/dream',
        body: {'dry_run': dryRun},
        timeout: const Duration(seconds: 45),
      );
      return HubBotDreamResult.fromJson(
        _firstMapPayload(data, const ['dream', 'result']),
      );
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) return null;
      rethrow;
    }
  }

  /// Lists RRSI self-improvement proposals (`GET /hubbot/evolutions`).
  Future<List<HubBotEvolution>> fetchHubBotEvolutions({int limit = 30}) async {
    try {
      final data = await _requestHubBot(
        'GET',
        '/hubbot/evolutions',
        query: {'limit': '$limit'},
      );
      return HubBotEvolution.parseAll(
        data['evolutions'] ?? data['items'],
      );
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) return const <HubBotEvolution>[];
      rethrow;
    }
  }

  /// Accepts/rejects/prunes one proposal (`POST /hubbot/evolutions/:id/decide`).
  Future<HubBotEvolution?> decideHubBotEvolution(
    int id,
    String decision, {
    String? note,
  }) async {
    final cleanDecision = decision.trim().toLowerCase();
    try {
      final data = await _requestHubBot(
        'POST',
        '/hubbot/evolutions/$id/decide',
        body: {
          'decision': cleanDecision,
          if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
        },
      );
      final map = _firstMapPayload(data, const ['evolution', 'item']);
      if (map.isEmpty) return null;
      return HubBotEvolution.fromJson(map);
    } on HubApiException catch (e) {
      if (_isMissingRoute(e)) return null;
      rethrow;
    }
  }

  static List<String>? _stringListOrNull(dynamic raw) {
    if (raw is List) {
      final out = <String>[
        for (final item in raw)
          if (item != null && item.toString().trim().isNotEmpty)
            item.toString().trim(),
      ];
      return out;
    }
    return null;
  }

  Map<String, dynamic> _decodeJsonBody(Uint8List bytes) {
    final text = utf8.decode(bytes, allowMalformed: true);
    if (text.trim().isEmpty) return const {};
    final raw = jsonDecode(text);
    return raw is Map<String, dynamic> ? raw : const {};
  }

  Future<MessagePage> fetchRoomMessages(
    String roomId, {
    int limit = 50,
    int? beforeId,
  }) async {
    final query = <String, String>{
      'limit': '$limit',
      if (roomId != 'all' && roomId != 'history') 'room_id': roomId,
      if (beforeId != null) 'before_id': '$beforeId',
    };
    final data = await _requestJson('GET', '/api/messages', query: query);
    final msgs = (data['messages'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(ChatMessage.fromJson)
        .toList();
    return MessagePage(
      messages: msgs,
      hasMore: data['has_more'] == true,
      nextBeforeId: (data['next_before_id'] as num?)?.toInt(),
    );
  }

  Future<MessageAttachment> uploadAttachment({
    required List<int> bytes,
    required String filename,
    String? fromId,
  }) async {
    final req = http.MultipartRequest('POST', _uri('/attachments'));
    req.headers.addAll(_headers());
    if (fromId != null && fromId.isNotEmpty) {
      req.fields['from_id'] = fromId;
    }
    req.files.add(
      http.MultipartFile.fromBytes(
        'file',
        bytes,
        filename: filename,
        contentType: _mediaTypeForFilename(filename),
      ),
    );

    final streamed = await _client
        .send(req)
        .timeout(const Duration(minutes: 2));
    final resp = await http.Response.fromStream(streamed);
    Map<String, dynamic> decoded = const {};
    try {
      decoded = _decodeJsonBody(resp.bodyBytes);
    } catch (_) {}
    if (resp.statusCode == 201) {
      return MessageAttachment.fromJson(decoded);
    }
    final err =
        (decoded['message'] ??
                decoded['error'] ??
                resp.reasonPhrase ??
                'Attachment upload failed')
            .toString();
    throw HubApiException(err, statusCode: resp.statusCode);
  }

  Future<void> sendMessage({
    String? fromId,
    String? toId,
    List<String>? toIds,
    required String text,
    String? roomId,
    int? replyToId,
    bool createTask = false,
    List<String>? attachments,
  }) async {
    final body = <String, dynamic>{
      'text': text,
      if (fromId != null && fromId.isNotEmpty) 'from_id': fromId,
      if (toIds != null && toIds.isNotEmpty)
        'to_ids': toIds
      else if (toId != null && toId.isNotEmpty)
        'to_id': toId,
      if (roomId != null && roomId.isNotEmpty) 'room_id': roomId,
      'reply_to_id': ?replyToId,
      if (createTask) 'create_task': true,
      if (attachments != null && attachments.isNotEmpty)
        'attachments': attachments,
    };
    await _requestJson('POST', '/api/messages', body: body);
  }

  /// Marks incoming messages as read/delivered on the hub (`POST /api/messages/read`).
  ///
  /// Matches the web dashboard's `markIncomingRead` so read state stays synced
  /// across mobile, web dashboard, and bots. Silently ignores errors when
  /// talking to older hubs that do not expose this endpoint.
  Future<void> markMessagesRead(List<int> ids) async {
    final valid = ids.where((id) => id > 0).toSet().toList();
    if (valid.isEmpty) return;
    for (var i = 0; i < valid.length; i += 100) {
      final chunk = valid.sublist(
        i,
        i + 100 > valid.length ? valid.length : i + 100,
      );
      await _requestJson('POST', '/api/messages/read', body: {'ids': chunk});
    }
  }

  /// Permanently clears unanswered bot-reply tracking on the hub
  /// (`POST /messages/clear-unanswered`, falling back to
  /// `POST /api/messages/clear-unanswered` on 404/405 for compatibility).
  ///
  /// Returns the number of cleared message rows reported by the server.
  Future<int> clearUnanswered({
    List<int>? ids,
    String? peerId,
    String? roomId,
    bool all = false,
  }) async {
    final validIds = ids == null
        ? const <int>[]
        : ids.where((id) => id > 0).toSet().toList();
    final cleanPeerId = peerId?.trim() ?? '';
    final cleanRoomId = roomId?.trim() ?? '';
    final body = <String, dynamic>{
      if (validIds.isNotEmpty) 'ids': validIds,
      if (cleanPeerId.isNotEmpty) 'peer_id': cleanPeerId,
      if (cleanRoomId.isNotEmpty) 'room_id': cleanRoomId,
      if (all) 'all': true,
    };
    if (body.isEmpty) return 0;

    try {
      final data = await _requestJson(
        'POST',
        '/messages/clear-unanswered',
        body: body,
      );
      return (data['cleared'] as num?)?.toInt() ?? 0;
    } on HubApiException catch (e) {
      if ((e.statusCode == 404 || e.statusCode == 405) && !e.isAuthGate) {
        final data = await _requestJson(
          'POST',
          '/api/messages/clear-unanswered',
          body: body,
        );
        return (data['cleared'] as num?)?.toInt() ?? 0;
      }
      rethrow;
    }
  }

  /// Cancels an undelivered queued message (`DELETE /api/messages/<id>`).
  ///
  /// Returns `true` on 2xx, `false` on 409 (`already_delivered`) or 404.
  Future<bool> cancelPendingMessage(int messageId) async {
    try {
      await _requestJson('DELETE', '/api/messages/$messageId');
      return true;
    } on HubApiException catch (e) {
      if (e.statusCode == 409 || e.statusCode == 404) {
        return false;
      }
      rethrow;
    }
  }

  /// Queries whether LiveKit Inference Deepgram Nova-3 STT is configured on
  /// this hub (`GET /api/voice/config`). Tolerates older hubs cleanly.
  Future<VoiceSttConfig> fetchVoiceConfig() async {
    try {
      final data = await _requestJson(
        'GET',
        '/api/voice/config',
        timeout: const Duration(seconds: 6),
      );
      return VoiceSttConfig.fromJson(data);
    } catch (_) {
      return const VoiceSttConfig();
    }
  }

  Future<VoiceSttConfig> saveVoiceConfig({
    String provider = '',
    String directApiKey = '',
    String directModel = '',
    String ttsProvider = '',
    String ttsApiKey = '',
    String ttsModel = '',
    String ttsVoice = '',
    String url = '',
    String apiKey = '',
    String apiSecret = '',
    String model = 'deepgram/nova-3',
    String language = 'ko',
  }) async {
    final data = await _requestJson(
      'PUT',
      '/api/voice/config',
      body: {
        if (provider.trim().isNotEmpty) 'provider': provider.trim(),
        if (directApiKey.trim().isNotEmpty)
          'direct_api_key': directApiKey.trim(),
        if (directModel.trim().isNotEmpty) 'direct_model': directModel.trim(),
        if (ttsProvider.trim().isNotEmpty) 'tts_provider': ttsProvider.trim(),
        if (ttsApiKey.trim().isNotEmpty) 'tts_api_key': ttsApiKey.trim(),
        if (ttsModel.trim().isNotEmpty) 'tts_model': ttsModel.trim(),
        if (ttsVoice.trim().isNotEmpty) 'tts_voice': ttsVoice.trim(),
        if (url.trim().isNotEmpty) 'url': url.trim(),
        if (apiKey.trim().isNotEmpty) 'api_key': apiKey.trim(),
        if (apiSecret.trim().isNotEmpty) 'api_secret': apiSecret.trim(),
        if (model.trim().isNotEmpty) 'model': model.trim(),
        if (language.trim().isNotEmpty) 'language': language.trim(),
      },
      timeout: const Duration(seconds: 10),
    );
    return VoiceSttConfig.fromJson(data);
  }

  Future<VoiceSttConfig> clearVoiceConfig() async {
    final data = await _requestJson(
      'DELETE',
      '/api/voice/config',
      timeout: const Duration(seconds: 10),
    );
    return VoiceSttConfig.fromJson(data);
  }

  /// Fetches the 010 telephony bridge configuration.
  ///
  /// Fail-open: hubs older than the telephony settings API return 404, and
  /// those hubs must never break mobile connect/refresh. Transport or parse
  /// failures likewise produce the empty/disabled configuration.
  Future<TelephonyConfig> fetchTelephonyConfig() async {
    try {
      final data = await _requestJson(
        'GET',
        '/api/telephony/config',
        timeout: const Duration(seconds: 6),
      );
      return TelephonyConfig.fromJson(data);
    } catch (_) {
      return const TelephonyConfig.empty();
    }
  }

  Future<TelephonyConfig> saveTelephonyConfig({
    bool? enabled,
    String? defaultPeerId,
    int? maxPerHour,
    List<String>? allowedNumbers,
    bool rotateSecret = false,
  }) async {
    final data = await _requestJson(
      'PUT',
      '/api/telephony/config',
      body: {
        'enabled': ?enabled,
        'default_peer_id': ?defaultPeerId?.trim(),
        'max_per_hour': ?maxPerHour,
        'allowed_numbers': ?allowedNumbers,
        if (rotateSecret) 'rotate_secret': true,
      },
      timeout: const Duration(seconds: 10),
    );
    return TelephonyConfig.fromJson(data);
  }

  Future<TelephonyConfig> clearTelephonyConfig() async {
    final data = await _requestJson(
      'DELETE',
      '/api/telephony/config',
      timeout: const Duration(seconds: 10),
    );
    return TelephonyConfig.fromJson(data);
  }

  /// Reveals the telephony webhook secret. The empty JSON object is required
  /// so `_requestJson` always sends `Content-Type: application/json` (some
  /// hubs reject bodyless POSTs with 415).
  Future<String> revealTelephonySecret() async {
    final data = await _requestJson(
      'POST',
      '/api/telephony/config/reveal',
      body: const <String, dynamic>{},
      timeout: const Duration(seconds: 10),
    );
    return (data['webhook_secret'] ?? '').toString();
  }

  /// Sends a live telephony test alert. As with [revealTelephonySecret], the
  /// explicit empty object guarantees a JSON content type and a `{}` body.
  Future<Map<String, dynamic>> sendTelephonyTestAlert() async {
    return _requestJson(
      'POST',
      '/api/telephony/test',
      body: const <String, dynamic>{},
      timeout: const Duration(seconds: 12),
    );
  }

  /// Tests STT provider authentication (Direct Deepgram/OpenAI/Groq or LiveKit
  /// + worker) via `POST /api/voice/test`. Any non-empty fields override saved
  /// values so users can test credentials before saving.
  Future<VoiceTestResult> testVoiceConfig({
    String provider = '',
    String directApiKey = '',
    String directModel = '',
    String url = '',
    String apiKey = '',
    String apiSecret = '',
    String model = '',
    String language = '',
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/voice/test',
      body: {
        if (provider.trim().isNotEmpty) 'provider': provider.trim(),
        if (directApiKey.trim().isNotEmpty)
          'direct_api_key': directApiKey.trim(),
        if (directModel.trim().isNotEmpty) 'direct_model': directModel.trim(),
        if (url.trim().isNotEmpty) 'url': url.trim(),
        if (apiKey.trim().isNotEmpty) 'api_key': apiKey.trim(),
        if (apiSecret.trim().isNotEmpty) 'api_secret': apiSecret.trim(),
        if (model.trim().isNotEmpty) 'model': model.trim(),
        if (language.trim().isNotEmpty) 'language': language.trim(),
      },
      timeout: const Duration(seconds: 12),
    );
    return VoiceTestResult.fromJson(data);
  }

  /// Tests Cloud TTS provider authentication (OpenAI / ElevenLabs / Google /
  /// Deepgram Aura) via `POST /api/voice/tts/test`.
  Future<VoiceTestResult> testTtsConfig({
    String ttsProvider = '',
    String ttsApiKey = '',
    String ttsModel = '',
    String ttsVoice = '',
    String sttProvider = '',
    String directApiKey = '',
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/voice/tts/test',
      body: {
        if (ttsProvider.trim().isNotEmpty) 'tts_provider': ttsProvider.trim(),
        if (ttsApiKey.trim().isNotEmpty) 'tts_api_key': ttsApiKey.trim(),
        if (ttsModel.trim().isNotEmpty) 'tts_model': ttsModel.trim(),
        if (ttsVoice.trim().isNotEmpty) 'tts_voice': ttsVoice.trim(),
        if (sttProvider.trim().isNotEmpty) 'provider': sttProvider.trim(),
        if (directApiKey.trim().isNotEmpty)
          'direct_api_key': directApiKey.trim(),
      },
      timeout: const Duration(seconds: 12),
    );
    return VoiceTestResult.fromJson(data);
  }

  /// Synthesizes MP3 audio bytes via the hub's Cloud TTS proxy
  /// (`POST /api/voice/tts`).
  Future<Uint8List> synthesizeSpeechBytes(
    String text, {
    String language = 'ko-KR',
    String? peerId,
    String? voice,
  }) async {
    final payload = <String, dynamic>{
      'text': text,
      'language': language,
      'stream': true,
      if (peerId != null && peerId.trim().isNotEmpty) 'peer_id': peerId.trim(),
      if (voice != null && voice.trim().isNotEmpty) 'voice': voice.trim(),
    };
    final streamed = await _sendPreservingAuthRedirects(
      (target) {
        final req = http.Request('POST', target);
        req.headers.addAll(_headers(jsonBody: true));
        req.body = jsonEncode(payload);
        return req;
      },
      _uri('/api/voice/tts'),
      timeout: const Duration(seconds: 30),
    );
    final resp = await http.Response.fromStream(streamed);
    if (resp.statusCode >= 400) {
      final raw = utf8.decode(resp.bodyBytes, allowMalformed: true);
      String msg = 'TTS 음성 생성 실패 (HTTP ${resp.statusCode})';
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map && decoded['message'] != null) {
          msg = decoded['message'].toString();
        }
      } catch (_) {}
      throw HubApiException(msg, statusCode: resp.statusCode);
    }
    return resp.bodyBytes;
  }

  /// Lists available TTS / voice-call presets and custom ElevenLabs voices
  /// (`GET /api/voice/voices`). Tolerates older hubs cleanly.
  Future<VoiceCatalog> fetchVoiceCatalog() async {
    try {
      final data = await _requestJson(
        'GET',
        '/api/voice/voices',
        timeout: const Duration(seconds: 10),
      );
      return VoiceCatalog.fromJson(data);
    } catch (_) {
      return const VoiceCatalog();
    }
  }

  /// Requests a full-duplex LiveKit call token or turn-based fallback session
  /// for a 1:1 bot call (`POST /api/voice/call/token`).
  Future<VoiceCallToken> requestVoiceCallToken(
    String peerId, {
    String? roomId,
    String? language,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/voice/call/token',
      body: {
        'peer_id': peerId.trim(),
        if (roomId != null && roomId.trim().isNotEmpty)
          'room_id': roomId.trim(),
        if (language != null && language.trim().isNotEmpty)
          'language': language.trim(),
      },
      timeout: const Duration(seconds: 10),
    );
    return VoiceCallToken.fromJson(data);
  }

  /// Sends recorded audio bytes directly to the hub's worker-free STT proxy
  /// (`POST /api/voice/transcribe`) and returns the transcribed text.
  Future<String> transcribeAudioBytes(
    Uint8List bytes, {
    String mimeType = 'audio/mp4',
    String language = 'ko',
  }) async {
    final uri = _uri('/api/voice/transcribe', {
      if (language.trim().isNotEmpty) 'language': language.trim(),
    });
    final streamed = await _sendPreservingAuthRedirects(
      (target) {
        final req = http.Request('POST', target);
        req.headers.addAll(_headers(jsonBody: false));
        req.headers['Content-Type'] = mimeType;
        req.bodyBytes = bytes;
        return req;
      },
      uri,
      timeout: const Duration(seconds: 30),
    );
    final resp = await http.Response.fromStream(streamed);
    final raw = utf8.decode(resp.bodyBytes, allowMalformed: true);
    Map<String, dynamic> data = const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) data = decoded;
    } catch (_) {}
    if (resp.statusCode >= 400 || data['ok'] != true) {
      throw HubApiException(
        (data['message'] ?? '음성 변환 실패 (HTTP ${resp.statusCode})').toString(),
        statusCode: resp.statusCode,
      );
    }
    return (data['text'] ?? '').toString().trim();
  }

  /// Requests a short-lived LiveKit room JWT for streaming mic audio to the
  /// Deepgram Nova-3 STT worker (`POST /api/voice/token`).
  Future<LiveKitVoiceToken> fetchLiveKitVoiceToken({
    String language = 'ko',
    String? roomId,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/voice/token',
      body: {
        'language': language,
        if (roomId != null && roomId.isNotEmpty) 'room_id': roomId,
      },
      timeout: const Duration(seconds: 10),
    );
    final tok = LiveKitVoiceToken.fromJson(data);
    if (tok.url.isEmpty || tok.token.isEmpty) {
      throw HubApiException(
        (data['message'] ?? 'LiveKit 음성 토큰을 발급받지 못했습니다.').toString(),
      );
    }
    return tok;
  }

  Future<ChatRoomInfo> createRoom({
    required String name,
    required List<String> members,
    bool botRelay = false,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/rooms',
      body: {'name': name, 'members': members, 'bot_relay': botRelay},
    );
    return ChatRoomInfo.fromJson(data);
  }

  Future<ChatRoomInfo> updateRoom({
    required String roomId,
    String? name,
    List<String>? members,
    bool? botRelay,
  }) async {
    final body = <String, dynamic>{
      'name': ?name,
      'members': ?members,
      'bot_relay': ?botRelay,
    };
    final data = await _requestJson(
      'PATCH',
      '/api/rooms/${Uri.encodeComponent(roomId)}',
      body: body,
    );
    return ChatRoomInfo.fromJson(data);
  }

  Future<void> deleteRoom(String roomId) async {
    await _requestJson('DELETE', '/api/rooms/${Uri.encodeComponent(roomId)}');
  }

  Future<TaskItem> createTask({
    required String title,
    String description = '',
    String status = 'queued',
    String priority = 'normal',
    List<String> assignees = const [],
    bool dispatch = false,
    String? fromId,
    String? roomId,
    int? sourceMessageId,
  }) async {
    final trimmedRoomId = roomId?.trim();
    final data = await _requestJson(
      'POST',
      '/api/tasks',
      body: {
        'title': title,
        'description': description,
        'status': status,
        'priority': priority,
        'assignees': assignees,
        'dispatch': dispatch,
        if (fromId != null && fromId.isNotEmpty) 'from_id': fromId,
        if (trimmedRoomId != null && trimmedRoomId.isNotEmpty)
          'room_id': trimmedRoomId,
        'source_message_id': ?sourceMessageId,
      },
    );
    final taskJson = (data['task'] is Map<String, dynamic>)
        ? data['task'] as Map<String, dynamic>
        : data;
    return TaskItem.fromJson(taskJson);
  }

  Future<TaskItem> updateTask(
    int taskId, {
    String? status,
    String? title,
    String? description,
    String? priority,
    List<String>? assignees,
    String? latestUpdate,
  }) async {
    final body = <String, dynamic>{
      'status': ?status,
      'title': ?title,
      'description': ?description,
      'priority': ?priority,
      'assignees': ?assignees,
      'latest_update': ?latestUpdate,
    };
    final data = await _requestJson('PATCH', '/api/tasks/$taskId', body: body);
    final taskJson = (data['task'] is Map<String, dynamic>)
        ? data['task'] as Map<String, dynamic>
        : data;
    return TaskItem.fromJson(taskJson);
  }

  Future<void> followupTask(
    int taskId, {
    required String text,
    String? fromId,
  }) async {
    await _requestJson(
      'POST',
      '/api/tasks/$taskId/followup',
      body: {
        'text': text,
        if (fromId != null && fromId.isNotEmpty) 'from_id': fromId,
      },
    );
  }

  Future<void> deleteTask(int taskId) async {
    await _requestJson('DELETE', '/api/tasks/$taskId');
  }

  /// Ensures a dedicated task topic room (`task:<id>`) exists for [taskId]
  /// via `POST /api/tasks/<id>/room`. Returns `null` on 404/405 when talking
  /// to older hubs that do not yet expose this endpoint.
  Future<ChatRoomInfo?> ensureTaskTopicRoom(int taskId) async {
    try {
      final data = await _requestJson(
        'POST',
        '/api/tasks/$taskId/room',
        body: const {},
      );
      final rawRoom = data['room'];
      if (rawRoom is Map<String, dynamic>) {
        return ChatRoomInfo.fromJson(rawRoom);
      }
      if (data['id'] != null && data['id'].toString().trim().isNotEmpty) {
        return ChatRoomInfo.fromJson(data);
      }
      return null;
    } on HubApiException catch (e) {
      if (e.statusCode == 404 || e.statusCode == 405) {
        return null;
      }
      rethrow;
    }
  }

  /// Splits an existing chat room conversation into a new task card and
  /// dedicated topic room (`task:<id>`).
  ///
  /// Posts to the non-`/api` route (`POST /tasks/split-from-room`) first for
  /// Cloudflare Access / reverse-proxy compatibility, and falls back to
  /// `POST /api/tasks/split-from-room` ONLY on HTTP 404 or 405 when NOT
  /// intercepted by an auth gate (401/403/CF-Access HTML).
  Future<TaskSplitResult> splitRoomToTask({
    required String sourceRoomId,
    String? title,
    List<String>? assignees,
    String priority = 'normal',
    String contextMode = 'recent',
    int recentCount = 10,
    int? anchorMessageId,
    List<int>? messageIds,
    bool notifyBots = true,
    bool postSourceNotice = true,
    String? fromId,
  }) async {
    final cleanSource = sourceRoomId.trim();
    final cleanTitle = title?.trim();
    final cleanAssignees = assignees
        ?.map((a) => a.trim())
        .where((a) => a.isNotEmpty)
        .toSet()
        .toList();
    final cleanMessageIds = messageIds
        ?.where((id) => id > 0)
        .toSet()
        .toList();
    final body = <String, dynamic>{
      'source_room_id': cleanSource,
      if (cleanTitle != null && cleanTitle.isNotEmpty) 'title': cleanTitle,
      if (cleanAssignees != null && cleanAssignees.isNotEmpty)
        'assignees': cleanAssignees,
      'priority': priority.trim().isEmpty ? 'normal' : priority.trim(),
      'context_mode': contextMode.trim().isEmpty
          ? 'recent'
          : contextMode.trim(),
      'recent_count': recentCount.clamp(0, 30),
      if (anchorMessageId != null && anchorMessageId > 0)
        'anchor_message_id': anchorMessageId,
      if (cleanMessageIds != null && cleanMessageIds.isNotEmpty)
        'message_ids': cleanMessageIds,
      'notify_bots': notifyBots,
      'post_source_notice': postSourceNotice,
      if (fromId != null && fromId.trim().isNotEmpty) 'from_id': fromId.trim(),
    };

    Map<String, dynamic> data;
    try {
      data = await _requestJson('POST', '/tasks/split-from-room', body: body);
    } on HubApiException catch (e) {
      if ((e.statusCode == 404 || e.statusCode == 405) && !e.isAuthGate) {
        data = await _requestJson(
          'POST',
          '/api/tasks/split-from-room',
          body: body,
        );
      } else {
        rethrow;
      }
    }

    if (data['ok'] == false) {
      final err = (data['message'] ?? data['error'] ?? 'Task topic split failed')
          .toString();
      throw HubApiException(err);
    }
    return TaskSplitResult.fromJson(data);
  }

  Future<PeerInfo> createPeer({
    required String alias,
    String role = 'mcp',
    String kind = 'service',
    String summary = '',
    Map<String, dynamic>? serviceConfig,
    String? hostId,
    String? agentId,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/peers',
      body: {
        'alias': alias,
        'role': role,
        'kind': kind,
        'summary': summary,
        'service_config': ?serviceConfig,
        // Optional host sub-bot binding: registers a discovered host agent as
        // a peer (`dashboard.html` host popover parity). Omitted entirely when
        // null so every legacy caller keeps the exact previous payload.
        'host_id': ?hostId,
        'agent_id': ?agentId,
      },
    );
    return PeerInfo.fromJson(data);
  }

  Future<void> setPeerMuted(String peerId, bool muted) async {
    await _requestJson(
      'PATCH',
      '/api/peers/${Uri.encodeComponent(peerId)}',
      body: {'muted': muted},
    );
  }

  Future<PeerInfo?> setPeerNotifyMuted(String peerId, bool notifyMuted) async {
    final data = await _requestJson(
      'PATCH',
      '/api/peers/${Uri.encodeComponent(peerId)}',
      body: {'notify_muted': notifyMuted},
    );
    final rawPeer = data['peer'] is Map<String, dynamic>
        ? data['peer'] as Map<String, dynamic>
        : (data['id'] != null ? data : null);
    return rawPeer != null ? PeerInfo.fromJson(rawPeer) : null;
  }

  Future<Map<String, dynamic>> wakePeer(String peerId) async {
    return _requestJson(
      'POST',
      '/api/peers/${Uri.encodeComponent(peerId)}/wake',
      body: const {},
    );
  }

  /// Requests a working/waiting bot peer to stop its current work
  /// (`POST /api/peers/<peer_id>/interrupt`). Returns `true` on 2xx.
  Future<bool> interruptPeer(String peerId, {String? roomId}) async {
    try {
      await _requestJson(
        'POST',
        '/api/peers/${Uri.encodeComponent(peerId)}/interrupt',
        body: {
          if (roomId != null && roomId.trim().isNotEmpty)
            'room_id': roomId.trim(),
          'reason': 'user_stop',
        },
      );
      return true;
    } on HubApiException catch (e) {
      if (e.isAuthGate || e.statusCode == 401 || e.statusCode == 403) {
        rethrow;
      }
      return false;
    }
  }

  Future<PeerInfo> updatePeer(
    String peerId, {
    String? alias,
    String? summary,
    String? role,
    String? voiceId,
    String? voiceLabel,
    String? voiceProvider,
    bool updateVoice = false,
  }) async {
    final body = <String, dynamic>{
      if (alias != null) 'alias': alias.trim(),
      if (summary != null) 'summary': summary.trim(),
      if (role != null && role.trim().isNotEmpty) 'role': role.trim(),
      if (updateVoice || voiceId != null) 'voice_id': (voiceId ?? '').trim(),
      if (updateVoice || voiceLabel != null)
        'voice_label': (voiceLabel ?? '').trim(),
      if (updateVoice || voiceProvider != null)
        'voice_provider': (voiceProvider ?? '').trim(),
    };
    final data = await _requestJson(
      'PATCH',
      '/api/peers/${Uri.encodeComponent(peerId)}',
      body: body,
    );
    return PeerInfo.fromJson(data);
  }

  /// Updates a bot peer's character avatar (`POST /api/peers/<id>/avatar`).
  ///
  /// Passing empty strings resets the corresponding field back to auto-inferred
  /// defaults on the hub.
  Future<Map<String, dynamic>> updatePeerAvatar(
    String peerId, {
    required String character,
    required String shape,
    required String color,
  }) async {
    return _requestJson(
      'POST',
      '/api/peers/${Uri.encodeComponent(peerId)}/avatar',
      body: {
        'character': character.trim().toLowerCase(),
        'shape': shape.trim().toLowerCase(),
        'color': color.trim().toLowerCase(),
      },
    );
  }

  Future<void> deletePeer(String peerId, {bool force = true}) async {
    await _requestJson(
      'DELETE',
      '/api/peers/${Uri.encodeComponent(peerId)}',
      query: force ? {'force': '1'} : null,
    );
  }

  Future<List<DeletedPeerInfo>> fetchDeletedPeers() async {
    final data = await _requestJson('GET', '/api/peers/deleted');
    return (data['deleted_peers'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(DeletedPeerInfo.fromJson)
        .toList();
  }

  Future<void> restoreDeletedPeer(String peerId) async {
    await _requestJson(
      'POST',
      '/api/peers/deleted/${Uri.encodeComponent(peerId)}/restore',
      body: {},
    );
  }

  /// Updates the desired persistent CLI daemon bot list for [hostId]
  /// (`POST /api/hosts/<hostId>/cli-bots`).
  Future<Map<String, dynamic>> updateHostCliBots(
    String hostId,
    List<Map<String, dynamic>> bots,
  ) async {
    return _requestJson(
      'POST',
      '/api/hosts/${Uri.encodeComponent(hostId)}/cli-bots',
      body: {'bots': bots},
    );
  }

  /// Opens a persistent Server-Sent Events stream against `/api/stream` with
  /// an explicit [idleTimeout] watchdog.
  ///
  /// The idle timeout is attached to the decoded line stream BEFORE filtering
  /// `: keepalive` comment lines so healthy hubs emitting 20s keepalives stay
  /// connected while half-open silent sockets time out cleanly.
  Stream<SseEvent> connectSse({
    Duration idleTimeout = const Duration(seconds: 45),
  }) {
    final effectiveIdleTimeout =
        idleTimeout == const Duration(seconds: 45) ? sseIdleTimeout : idleTimeout;
    late final StreamController<SseEvent> controller;
    StreamSubscription<String>? linesSub;
    Timer? idleTimer;
    var cancelled = false;
    final callerZone = Zone.current;

    void cancelIdleTimer() {
      idleTimer?.cancel();
      idleTimer = null;
    }

    void resetIdleTimer() {
      cancelIdleTimer();
      if (cancelled || controller.isClosed) return;
      idleTimer = Zone.root.createTimer(effectiveIdleTimeout, () {
        callerZone.run(() {
          if (cancelled || controller.isClosed) return;
          controller.addError(
            TimeoutException(
              'SSE stream idle timeout after ${effectiveIdleTimeout.inMilliseconds}ms',
              effectiveIdleTimeout,
            ),
          );
          cancelled = true;
          unawaited(linesSub?.cancel());
          linesSub = null;
          unawaited(controller.close());
        });
      });
    }

    Future<void> start() async {
      try {
        final response = await _sendPreservingAuthRedirects(
          (target) {
            final req = http.Request('GET', target);
            req.headers.addAll(_headers());
            req.headers['Accept'] = 'text/event-stream';
            req.headers['Cache-Control'] = 'no-cache';
            return req;
          },
          _uri('/api/stream'),
          timeout: const Duration(seconds: 15),
        );
        if (cancelled || controller.isClosed) {
          unawaited(response.stream.drain<void>().catchError((_) {}));
          return;
        }
        final sseLocation = (response.headers['location'] ?? '').trim();
        if (response.statusCode >= 300 &&
            response.statusCode < 400 &&
            sseLocation.isNotEmpty) {
          await response.stream.drain<void>();
          final lowerLoc = sseLocation.toLowerCase();
          final isCf =
              lowerLoc.contains('cloudflareaccess') ||
              lowerLoc.contains('/cdn-cgi/access');
          final diag = _authDiagnosticTag(
            response.statusCode,
            location: sseLocation,
          );
          throw HubApiException(
            isCf
                ? 'Cloudflare Access 인증이 만료되었거나 필요합니다. [Cloudflare 로그인] 버튼을 눌러 다시 로그인해 주세요. $diag'
                : '외부 로그인 페이지가 실시간 스트림(/api/stream)을 차단했습니다. $diag',
            statusCode: response.statusCode,
            isAuthGate: true,
            authGate: isCf
                ? AuthGateType.cloudflareAccess
                : AuthGateType.customProxy,
          );
        }
        if (response.statusCode >= 400) {
          throw HubApiException(
            response.statusCode == 401
                ? 'SSE 인증 실패 (401)'
                : 'SSE 연결 오류 (${response.statusCode})',
            statusCode: response.statusCode,
            isAuthGate:
                response.statusCode == 401 || response.statusCode == 403,
          );
        }
        final sseContentType = (response.headers['content-type'] ?? '')
            .toLowerCase();
        if (sseContentType.contains('text/html')) {
          final preview = await response.stream
              .transform(const Utf8Decoder(allowMalformed: true))
              .take(3)
              .join();
          final isCf =
              preview.contains('cloudflareaccess') ||
              preview.contains('Cloudflare Access') ||
              preview.contains('cdn-cgi/access');
          final diag = _authDiagnosticTag(response.statusCode);
          throw HubApiException(
            isCf
                ? 'Cloudflare Access 인증이 만료되었거나 필요합니다. [Cloudflare 로그인] 버튼을 눌러 다시 로그인해 주세요. $diag'
                : '외부 로그인 페이지가 실시간 스트림(/api/stream)을 차단했습니다. $diag',
            statusCode: response.statusCode,
            isAuthGate: true,
            authGate: isCf
                ? AuthGateType.cloudflareAccess
                : AuthGateType.customProxy,
          );
        }
        if (cancelled || controller.isClosed) return;

        var currentEvent = 'message';
        final dataLines = <String>[];
        final lines = response.stream
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter());

        resetIdleTimer();
        linesSub = lines.listen(
          (line) {
            resetIdleTimer();
            if (line.isEmpty) {
              if (dataLines.isNotEmpty) {
                if (!controller.isClosed) {
                  controller.add(
                    SseEvent(event: currentEvent, data: dataLines.join('\n')),
                  );
                }
                dataLines.clear();
                currentEvent = 'message';
              }
              return;
            }
            if (line.startsWith(':')) return;
            if (line.startsWith('event:')) {
              currentEvent = line.substring(6).trim();
            } else if (line.startsWith('data:')) {
              final payload = line.substring(5);
              dataLines.add(
                payload.startsWith(' ') ? payload.substring(1) : payload,
              );
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            cancelIdleTimer();
            if (!controller.isClosed) {
              controller.addError(error, stackTrace);
              unawaited(controller.close());
            }
          },
          onDone: () {
            cancelIdleTimer();
            if (!controller.isClosed) {
              unawaited(controller.close());
            }
          },
          cancelOnError: true,
        );
      } catch (e, st) {
        cancelIdleTimer();
        if (!cancelled && !controller.isClosed) {
          controller.addError(e, st);
          unawaited(controller.close());
        }
      }
    }

    controller = StreamController<SseEvent>(
      onListen: () {
        unawaited(start());
      },
      onPause: () {
        cancelIdleTimer();
        linesSub?.pause();
      },
      onResume: () {
        resetIdleTimer();
        linesSub?.resume();
      },
      onCancel: () {
        cancelled = true;
        cancelIdleTimer();
        final sub = linesSub;
        linesSub = null;
        return sub?.cancel();
      },
    );
    return controller.stream;
  }

  void close() {
    _client.close();
  }
}
