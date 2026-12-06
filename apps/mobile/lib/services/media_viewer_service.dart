import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class FileDownloadResult {
  const FileDownloadResult({
    required this.ok,
    this.filename = '',
    this.uri = '',
    this.mimeType = '',
    this.bytes = 0,
    this.error = '',
  });

  final bool ok;
  final String filename;
  final String uri;
  final String mimeType;
  final int bytes;
  final String error;

  factory FileDownloadResult.fromMap(Map<Object?, Object?> map) {
    return FileDownloadResult(
      ok: map['ok'] == true,
      filename: (map['filename'] ?? '').toString(),
      uri: (map['uri'] ?? '').toString(),
      mimeType: (map['mimeType'] ?? '').toString(),
      bytes: (map['bytes'] as num?)?.toInt() ?? 0,
      error: (map['error'] ?? '').toString(),
    );
  }
}

class DownloadedTextPreview {
  const DownloadedTextPreview({
    required this.ok,
    this.text = '',
    this.truncated = false,
    this.bytes = 0,
    this.error = '',
  });

  final bool ok;
  final String text;
  final bool truncated;
  final int bytes;
  final String error;

  factory DownloadedTextPreview.fromMap(Map<Object?, Object?> map) {
    return DownloadedTextPreview(
      ok: map['ok'] == true,
      text: (map['text'] ?? '').toString(),
      truncated: map['truncated'] == true,
      bytes: (map['bytes'] as num?)?.toInt() ?? 0,
      error: (map['error'] ?? '').toString(),
    );
  }
}

/// Bridges Flutter to Android's native [MediaViewerActivity] and
/// [AttachmentDownloader] so media previews and file downloads work reliably
/// behind Cloudflare Access and Bearer token auth.
class MediaViewerService {
  MediaViewerService({MethodChannel? channel, bool? isAndroidOverride})
    : _channel = channel ?? _defaultChannel,
      _isAndroidOverride = isAndroidOverride;

  static const MethodChannel _defaultChannel = MethodChannel(
    'si.insightflo.peers_bridge/media_viewer',
  );

  static final MediaViewerService instance = MediaViewerService();

  final MethodChannel _channel;
  final bool? _isAndroidOverride;

  bool get isSupported =>
      _isAndroidOverride ??
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  Future<bool> openMedia({
    required String url,
    required String downloadUrl,
    required String title,
    required String kind, // 'video' | 'audio' | 'image' | 'file'
    String cookie = '',
    String authToken = '',
    String userAgent = '',
    String cfClientId = '',
    String cfClientSecret = '',
  }) async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('openMedia', {
        'url': url,
        'downloadUrl': downloadUrl,
        'title': title,
        'kind': kind,
        'cookie': cookie,
        'authToken': authToken,
        'userAgent': userAgent,
        'cfClientId': cfClientId,
        'cfClientSecret': cfClientSecret,
      });
      return ok ?? true;
    } on MissingPluginException {
      return false;
    }
  }

  Future<FileDownloadResult> downloadFile({
    required String url,
    required String filename,
    String mimeType = '',
    String cookie = '',
    String authToken = '',
    String userAgent = '',
    String cfClientId = '',
    String cfClientSecret = '',
  }) async {
    if (!isSupported) {
      return const FileDownloadResult(ok: false, error: 'unsupported_platform');
    }
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'downloadFile',
        {
          'url': url,
          'filename': filename,
          'mimeType': mimeType,
          'cookie': cookie,
          'authToken': authToken,
          'userAgent': userAgent,
          'cfClientId': cfClientId,
          'cfClientSecret': cfClientSecret,
        },
      );
      if (raw == null) {
        return const FileDownloadResult(ok: false, error: 'empty_response');
      }
      return FileDownloadResult.fromMap(raw);
    } on MissingPluginException {
      return const FileDownloadResult(ok: false, error: 'missing_plugin');
    } on PlatformException catch (e) {
      return FileDownloadResult(
        ok: false,
        error: e.message ?? e.code,
      );
    }
  }

  Future<bool> openDownloadedFile({
    required String uri,
    String mimeType = '',
    String filename = '',
  }) async {
    if (!isSupported || uri.trim().isEmpty) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('openDownloadedFile', {
        'uri': uri,
        'mimeType': mimeType,
        'filename': filename,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<DownloadedTextPreview> readDownloadedText({
    required String uri,
    int maxBytes = 512 * 1024,
  }) async {
    if (!isSupported || uri.trim().isEmpty) {
      return const DownloadedTextPreview(
        ok: false,
        error: 'unsupported_platform',
      );
    }
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'readDownloadedText',
        {
          'uri': uri,
          'maxBytes': maxBytes,
        },
      );
      if (raw == null) {
        return const DownloadedTextPreview(ok: false, error: 'empty_response');
      }
      return DownloadedTextPreview.fromMap(raw);
    } on MissingPluginException {
      return const DownloadedTextPreview(ok: false, error: 'missing_plugin');
    } on PlatformException catch (e) {
      return DownloadedTextPreview(
        ok: false,
        error: e.message ?? e.code,
      );
    }
  }
}
