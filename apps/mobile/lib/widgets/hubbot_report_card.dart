import 'dart:convert';

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// Semantic tone of a structured report badge / callout.
enum HubBotTone { neutral, info, review, success, danger, warning }

/// One row of the structured report task list.
class HubBotReportItem {
  const HubBotReportItem({
    this.id,
    required this.title,
    this.meta,
    this.badge,
    this.tone = HubBotTone.neutral,
  });

  final String? id;
  final String title;
  final String? meta;
  final String? badge;
  final HubBotTone tone;
}

/// Amber warning block rendered inside the report card.
class HubBotReportCallout {
  const HubBotReportCallout({
    this.tone = HubBotTone.warning,
    required this.title,
    required this.body,
  });

  final HubBotTone tone;
  final String title;
  final String body;
}

/// Primary / secondary CTA of the report card.
class HubBotReportAction {
  const HubBotReportAction({
    required this.label,
    this.prompt,
    this.action,
    this.primary = false,
  });

  final String label;
  final String? prompt;
  final String? action;
  final bool primary;

  /// Text that is actually sent when the button is tapped.
  String get sendText {
    final p = prompt?.trim() ?? '';
    if (p.isNotEmpty) return p;
    return label.trim();
  }
}

/// Parsed report card payload (title + task rows + callout + CTAs).
class HubBotReportCardData {
  const HubBotReportCardData({
    required this.title,
    this.subtitle,
    this.metrics = const <String>[],
    this.items = const <HubBotReportItem>[],
    this.callout,
    this.actions = const <HubBotReportAction>[],
    this.rawFallback,
  });

  final String title;
  final String? subtitle;

  /// Compact summary chips (e.g. `업무 3 · 대기 1`) rendered beside the
  /// subtitle with `tabularFigures`. Parsed from the optional JSON `metrics`
  /// array; empty for markdown auto-parsed cards.
  final List<String> metrics;

  final List<HubBotReportItem> items;
  final HubBotReportCallout? callout;
  final List<HubBotReportAction> actions;

  /// Raw `hubbot-card` payload kept when the fence could not be decoded. The
  /// widget swaps the row list for a quiet collapsed raw block so a truncated
  /// LLM payload never dumps JSON into the chat bubble.
  final String? rawFallback;

  bool get isEmpty => items.isEmpty;

  /// Quiet fallback for a `hubbot-card` fence that failed to decode.
  ///
  /// The chat room gates native cards on `items.isNotEmpty`, so the fragment
  /// carries a single sentinel row; `HubBotReportCard` renders the collapsed
  /// raw block instead of that row whenever [rawFallback] is set.
  factory HubBotReportCardData.malformedFragment(String rawPayload) {
    return HubBotReportCardData(
      title: '구조화 카드 형식 오류',
      items: const <HubBotReportItem>[HubBotReportItem(title: '원문 보기')],
      rawFallback: rawPayload.trim(),
    );
  }

  /// Secondary CTA label (`전체 보기 >` fallback is handled by the widget).
  HubBotReportAction? get primaryAction {
    if (actions.isEmpty) return null;
    for (final a in actions) {
      if (a.primary) return a;
    }
    return actions.first;
  }

  HubBotReportAction? get secondaryAction {
    final primary = primaryAction;
    if (actions.length < 2) return null;
    for (final a in actions) {
      if (!identical(a, primary)) return a;
    }
    return null;
  }
}

/// Alias kept for the backend/web schema name (`HubBotCardSpec`). The mobile
/// renderer shares the same `title` / `subtitle` / `metrics` / `items` /
/// `callout` / `actions` contract.
typedef HubBotCardSpec = HubBotReportCardData;

/// Result of the dual parser: the card plus whatever chat text is left over.
class HubBotReportParse {
  const HubBotReportParse({required this.card, this.rest = ''});

  final HubBotReportCardData card;
  final String rest;

  bool get hasRest => rest.trim().isNotEmpty;
}

// ---------------------------------------------------------------------------
// Status tokens
// ---------------------------------------------------------------------------

class _StatusToken {
  const _StatusToken(this.label, this.tone);

  final String label;
  final HubBotTone tone;
}

const Map<String, _StatusToken> _kStatusTokens = <String, _StatusToken>{
  'in_progress': _StatusToken('진행 중', HubBotTone.info),
  'inprogress': _StatusToken('진행 중', HubBotTone.info),
  '진행중': _StatusToken('진행 중', HubBotTone.info),
  '진행 중': _StatusToken('진행 중', HubBotTone.info),
  'running': _StatusToken('진행 중', HubBotTone.info),
  'review': _StatusToken('리뷰 중', HubBotTone.review),
  'reviewing': _StatusToken('리뷰 중', HubBotTone.review),
  '리뷰중': _StatusToken('리뷰 중', HubBotTone.review),
  '리뷰 중': _StatusToken('리뷰 중', HubBotTone.review),
  '확인대기': _StatusToken('리뷰 중', HubBotTone.review),
  'queued': _StatusToken('대기 중', HubBotTone.neutral),
  'queue': _StatusToken('대기 중', HubBotTone.neutral),
  'pending': _StatusToken('대기 중', HubBotTone.neutral),
  'todo': _StatusToken('대기 중', HubBotTone.neutral),
  '대기중': _StatusToken('대기 중', HubBotTone.neutral),
  '대기 중': _StatusToken('대기 중', HubBotTone.neutral),
  'done': _StatusToken('완료', HubBotTone.success),
  'completed': _StatusToken('완료', HubBotTone.success),
  'complete': _StatusToken('완료', HubBotTone.success),
  '완료': _StatusToken('완료', HubBotTone.success),
  'blocked': _StatusToken('막힘', HubBotTone.danger),
  'block': _StatusToken('막힘', HubBotTone.danger),
  '막힘': _StatusToken('막힘', HubBotTone.danger),
  '보류': _StatusToken('막힘', HubBotTone.danger),
  'stuck': _StatusToken('막힘', HubBotTone.danger),
};

final RegExp _kStatusRegex = RegExp(
  r'(in[\s_-]?progress|reviewing|review|queued|queue|pending|todo|completed|complete|done|blocked|block|running|stuck|진행\s?중|리뷰\s?중|확인\s?대기|대기\s?중|완료|막힘|보류)',
  caseSensitive: false,
);

_StatusToken? _normalizeStatusToken(String? raw) {
  final token = (raw ?? '').trim().toLowerCase();
  if (token.isEmpty) return null;
  final direct = _kStatusTokens[token];
  if (direct != null) return direct;
  final normalized = token.replaceAll(RegExp(r'[\s_-]+'), '');
  for (final entry in _kStatusTokens.entries) {
    if (entry.key.replaceAll(RegExp(r'[\s_-]+'), '') == normalized) {
      return entry.value;
    }
  }
  return null;
}

HubBotTone hubBotToneFromName(String? raw) {
  final token = (raw ?? '').trim().toLowerCase();
  switch (token) {
    case 'info':
    case 'progress':
    case 'in_progress':
      return HubBotTone.info;
    case 'review':
      return HubBotTone.review;
    case 'success':
    case 'done':
      return HubBotTone.success;
    case 'danger':
    case 'error':
    case 'blocked':
      return HubBotTone.danger;
    case 'warning':
    case 'warn':
    case 'amber':
      return HubBotTone.warning;
    case 'neutral':
    case 'default':
      return HubBotTone.neutral;
  }
  final byStatus = _normalizeStatusToken(raw);
  return byStatus?.tone ?? HubBotTone.neutral;
}

// ---------------------------------------------------------------------------
// Parsing helpers
// ---------------------------------------------------------------------------

/// Drops leading decorative emoji / bullet glyphs (`📊`, `📌`, `⚠️`, `✅`, `🐝`,
/// `🔍`, `•`, `-`, `>`, `*`, `#`) and surrounding markdown sugar.
String stripDecorativePrefix(String raw) {
  var out = raw.trim();
  if (out.isEmpty) return out;
  // Iterate whole code points: astral emoji (\u{1F4CA} 📊, \u{1F41D} 🐝) are
  // surrogate pairs, so `codeUnitAt` alone can never match them.
  final runes = out.runes.toList(growable: false);
  var start = 0;
  while (start < runes.length) {
    final unit = runes[start];
    final isMarkdownSugar =
        unit == 0x2A || // *
        unit == 0x23 || // #
        unit == 0x2D || // -
        unit == 0x3E || // >
        unit == 0x2B || // +
        unit == 0x7C; // |
    final isEmoji =
        (unit >= 0x2190 && unit <= 0x2BFF) || // arrows, symbols, dingbats
        (unit >= 0xFE00 && unit <= 0xFE0F) || // variation selectors
        unit == 0x200D || // ZWJ
        (unit >= 0x1F000 && unit <= 0x1FAFF) || // emoji planes
        (unit >= 0xE0020 && unit <= 0xE007F) || // tag chars
        unit == 0x20E3;
    if (isMarkdownSugar ||
        isEmoji ||
        unit == 0x20 ||
        unit == 0x09 ||
        unit == 0x3000 ||
        unit == 0x00A0) {
      start++;
      continue;
    }
    break;
  }
  out = String.fromCharCodes(runes.skip(start)).trim();
  // Trailing markdown emphasis leftovers.
  out = out.replaceAll(RegExp(r'^[*_`~]+|[*_`~]+$'), '').trim();
  out = out.replaceAll(RegExp(r'[:：]\s*$'), '').trim();
  return out;
}

String _collapseSpaces(String raw) =>
    raw.replaceAll(RegExp(r'\s+'), ' ').trim();

/// Leading decorative mark -> (badge, tone) for plain-string `items[]`
/// entries. Mirrors the web `HUBBOT_CARD_STRING_MARKS` table so both platforms
/// promote `["✅ ...", "⏳ ..."]` identically.
const List<({List<String> marks, String badge, HubBotTone tone})>
_kStringItemMarks = <({List<String> marks, String badge, HubBotTone tone})>[
  (
    marks: <String>['\u2705', '\u2714', '\u2713', '\u{1F7E2}'],
    badge: '완료',
    tone: HubBotTone.success,
  ),
  (
    marks: <String>['\u{1F6A8}', '\u26D4', '\u{1F534}', '\u{1F6D1}'],
    badge: '막힘',
    tone: HubBotTone.danger,
  ),
  (
    marks: <String>['\u26A0', '\u{1F7E1}', '\u{1F536}', '\u2757'],
    badge: '주의',
    tone: HubBotTone.warning,
  ),
  (
    marks: <String>['\u23F3', '\u23F1', '\u{1F550}', '\u{1F551}', '\u{1F552}'],
    badge: '리뷰 중',
    tone: HubBotTone.review,
  ),
];

/// Promotes a plain-string `items[]` entry into a real report row.
HubBotReportItem? hubBotItemFromString(String raw) {
  final src = raw.trim();
  if (src.isEmpty) return null;
  final title = stripDecorativePrefix(src);
  if (title.isEmpty) return null;
  for (final entry in _kStringItemMarks) {
    for (final mark in entry.marks) {
      if (src.startsWith(mark)) {
        return HubBotReportItem(
          title: title,
          badge: entry.badge,
          tone: entry.tone,
        );
      }
    }
  }
  return HubBotReportItem(title: title, badge: '메모');
}

/// Promotes a plain-string `callout` into the amber summary block.
HubBotReportCallout? hubBotCalloutFromString(String raw) {
  var body = stripDecorativePrefix(raw.trim());
  final split = RegExp(r'^([^:：]{1,24})[:：]\s*([\s\S]+)$').firstMatch(body);
  if (split != null &&
      RegExp(
        r'^(결론|요약|정리|summary|conclusion|note|참고)$',
        caseSensitive: false,
      ).hasMatch((split.group(1) ?? '').trim())) {
    body = (split.group(2) ?? '').trim();
  }
  body = _collapseSpaces(body);
  if (body.isEmpty) return null;
  return HubBotReportCallout(
    tone: HubBotTone.warning,
    title: '요약',
    body: body,
  );
}

bool _looksLikeChoiceHeader(String line) {
  final t = line.trim().toLowerCase();
  if (t.isEmpty) return false;
  final core = t
      .replaceAll(RegExp(r'[\[\](){}*_`~]'), '')
      .replaceAll(RegExp(r'\s+'), '')
      .replaceAll(RegExp(r':$'), '');
  return core == '선택지' ||
      core == '선택사항' ||
      core == '선택' ||
      core == 'choices' ||
      core == 'options' ||
      core == 'options?';
}

bool _looksLikeCallout(String line) {
  final t = line.trim();
  if (t.isEmpty) return false;
  if (t.contains('⚠')) return true;
  return t.contains('문제점') ||
      t.contains('주의') ||
      t.contains('경고') ||
      t.contains('리스크') ||
      t.contains('조정 필요') ||
      t.contains('조정이 필요') ||
      t.contains('조정');
}

final RegExp _kTaskLineRegex = RegExp(
  r'^(?:[-*•·>]|\d+[.)])?\s*#(\d+)\b\s*[)\].:：\-–—]?\s*(.*)$',
);

final RegExp _kListMarkerRegex = RegExp(r'^(?:[-*•·>]|\d+[.)]|[A-Za-z][.)])\s+(.*)$');

bool _startsWithBullet(String line) {
  final t = line.trimLeft();
  return t.startsWith('- ') ||
      t.startsWith('* ') ||
      t.startsWith('•') ||
      t.startsWith('·') ||
      RegExp(r'^\d+[.)]\s').hasMatch(t);
}

class _ParsedTaskLine {
  const _ParsedTaskLine({required this.id, required this.item, required this.bulleted});

  final String id;
  final HubBotReportItem item;
  final bool bulleted;
}

_ParsedTaskLine? _parseTaskLine(String line) {
  final match = _kTaskLineRegex.firstMatch(line.trim());
  if (match == null) return null;
  final id = match.group(1)!;
  var remainder = (match.group(2) ?? '').trim();
  final statusMatch = _kStatusRegex.firstMatch(remainder);
  if (statusMatch == null) return null;
  final status = _normalizeStatusToken(statusMatch.group(0));
  if (status == null) return null;
  remainder = remainder.replaceRange(statusMatch.start, statusMatch.end, ' ');
  // Drop parentheses/brackets that only wrapped the status token.
  remainder = remainder
      .replaceAll(RegExp(r'\(\s*\)|\[\s*\]|\{\s*\}'), ' ')
      .replaceAll(RegExp(r'\(\s*[,;/|]?\s*\)'), ' ');
  var cleaned = _collapseSpaces(remainder)
      .replaceAll(RegExp(r'[-–—:·,;/|\s]+$'), '')
      .trim();
  cleaned = cleaned.replaceAll(RegExp(r'^[-–—:·,;/|\s]+'), '').trim();

  String title = cleaned;
  String? meta;
  if (title.isEmpty) {
    title = '작업 #$id';
  } else {
    final parenMeta = RegExp(r'^(.*?)\s*\(([^()]+)\)\s*$').firstMatch(title);
    final dashMeta = RegExp(r'^(.*?)\s+[—–]\s+(.+)$').firstMatch(title);
    final atMeta = RegExp(r'^(.*?)\s+@\s*(.+)$').firstMatch(title);
    if (parenMeta != null &&
        (parenMeta.group(1) ?? '').trim().isNotEmpty &&
        (parenMeta.group(2) ?? '').trim().isNotEmpty) {
      title = parenMeta.group(1)!.trim();
      meta = parenMeta.group(2)!.trim();
    } else if (dashMeta != null &&
        (dashMeta.group(1) ?? '').trim().isNotEmpty &&
        (dashMeta.group(2) ?? '').trim().isNotEmpty) {
      title = dashMeta.group(1)!.trim();
      meta = dashMeta.group(2)!.trim();
    } else if (atMeta != null &&
        (atMeta.group(1) ?? '').trim().isNotEmpty &&
        (atMeta.group(2) ?? '').trim().isNotEmpty) {
      title = atMeta.group(1)!.trim();
      meta = atMeta.group(2)!.trim();
    }
    title = stripDecorativePrefix(title);
    meta = meta == null
        ? null
        : _collapseSpaces(
            meta.replaceAll(RegExp(r'[-–—:·,;/|\s]+$'), ''),
          ).trim();
  }

  return _ParsedTaskLine(
    id: id,
    bulleted: _startsWithBullet(line),
    item: HubBotReportItem(
      id: id,
      title: title.isEmpty ? '작업 #$id' : title,
      meta: (meta == null || meta.isEmpty) ? null : meta,
      badge: status.label,
      tone: status.tone,
    ),
  );
}

List<HubBotReportAction> _parseChoiceLines(List<String> lines) {
  final out = <HubBotReportAction>[];
  for (final raw in lines) {
    var line = raw.trim();
    if (line.isEmpty) continue;
    final listMatch = _kListMarkerRegex.firstMatch(line);
    if (listMatch != null) {
      line = listMatch.group(1)!.trim();
    }
    line = stripDecorativePrefix(line);
    if (line.isEmpty) continue;
    out.add(
      HubBotReportAction(
        label: line,
        prompt: line,
        primary: out.isEmpty,
      ),
    );
    if (out.length >= 2) break;
  }
  return out;
}

/// Deterministic markdown auto-parser (Path B).
HubBotReportCardData? _parseMarkdownReport(String raw) {
  final lines = const LineSplitter().convert(raw);
  if (lines.isEmpty) return null;

  final taskLines = <int, _ParsedTaskLine>{};
  for (var i = 0; i < lines.length; i++) {
    final parsed = _parseTaskLine(lines[i]);
    if (parsed != null) taskLines[i] = parsed;
  }
  if (taskLines.isEmpty) return null;
  final bulletedCount = taskLines.values.where((t) => t.bulleted).length;
  if (taskLines.length < 2 && bulletedCount == 0) return null;

  // Title: first meaningful non-task, non-callout, non-choice line.
  String? title;
  for (var i = 0; i < lines.length; i++) {
    if (taskLines.containsKey(i)) continue;
    final t = lines[i].trim();
    if (t.isEmpty) continue;
    if (t.startsWith('```')) continue;
    if (RegExp(r'^[-=_*]{3,}$').hasMatch(t)) continue;
    if (_looksLikeChoiceHeader(t)) continue;
    if (_looksLikeCallout(t)) continue;
    final cleaned = stripDecorativePrefix(t);
    if (cleaned.length < 2) continue;
    title = cleaned;
    break;
  }
  title ??= '업무 리포트';

  // Callout: warning block lines + following body lines.
  HubBotReportCallout? callout;
  final consumed = <int>{};
  for (var i = 0; i < lines.length; i++) {
    final t = lines[i].trim();
    if (t.isEmpty) continue;
    if (!_looksLikeCallout(t)) continue;
    consumed.add(i);
    final calloutTitle = stripDecorativePrefix(t);
    final bodyLines = <String>[];
    for (var j = i + 1; j < lines.length; j++) {
      final next = lines[j].trim();
      if (next.isEmpty) break;
      if (taskLines.containsKey(j)) break;
      if (_looksLikeChoiceHeader(next)) break;
      // Only treat a further warning line as a NEW callout once we already
      // captured a body line — the line directly under the warning header is
      // its body even when it mentions 문제점/조정/주의 itself.
      if (bodyLines.isNotEmpty && _looksLikeCallout(next)) break;
      final cleaned = stripDecorativePrefix(
        _kListMarkerRegex.firstMatch(next)?.group(1)?.trim() ?? next,
      );
      consumed.add(j);
      if (cleaned.isEmpty) continue;
      bodyLines.add(cleaned);
      if (bodyLines.length >= 2) break;
    }
    callout = HubBotReportCallout(
      title: calloutTitle,
      body: _collapseSpaces(bodyLines.join(' ')),
    );
    break;
  }

  // Choices (최대 2 CTA).
  final choiceLines = <String>[];
  for (var i = 0; i < lines.length; i++) {
    if (!_looksLikeChoiceHeader(lines[i])) continue;
    consumed.add(i);
    for (var j = i + 1; j < lines.length; j++) {
      final next = lines[j].trim();
      if (next.isEmpty) {
        if (choiceLines.isNotEmpty) break;
        continue;
      }
      if (_kTaskLineRegex.hasMatch(next) && _kStatusRegex.hasMatch(next)) break;
      if (_looksLikeChoiceHeader(next)) break;
      choiceLines.add(next);
      consumed.add(j);
      if (choiceLines.length >= 4) break;
    }
    break;
  }
  final actions = _parseChoiceLines(choiceLines);

  String? subtitle;
  for (var i = 0; i < lines.length; i++) {
    if (taskLines.containsKey(i) || consumed.contains(i)) continue;
    final t = lines[i].trim();
    if (t.isEmpty) continue;
    if (stripDecorativePrefix(t) == title) continue;
    if (_looksLikeChoiceHeader(t) || _looksLikeCallout(t)) continue;
    final cleaned = stripDecorativePrefix(_kListMarkerRegex.firstMatch(t)?.group(1)?.trim() ?? t);
    if (cleaned.isEmpty || cleaned.length > 64) continue;
    subtitle = cleaned;
    break;
  }

  final items = <HubBotReportItem>[
    for (final entry in taskLines.entries) entry.value.item,
  ];

  return HubBotReportCardData(
    title: title,
    subtitle: subtitle,
    items: items,
    callout: callout,
    actions: actions,
  );
}

HubBotReportCardData? _parseJsonCard(Map<String, dynamic> json) {
  final title = stripDecorativePrefix(
    (json['title'] as String?) ?? (json['heading'] as String?) ?? '',
  );
  if (title.isEmpty) return null;

  final items = <HubBotReportItem>[];
  final rawItems = json['items'];
  if (rawItems is List) {
    for (final entry in rawItems) {
      // Live LLM output emits `items: ["✅ ...", "⏳ ..."]`.
      if (entry is String) {
        final promoted = hubBotItemFromString(entry);
        if (promoted != null) items.add(promoted);
        continue;
      }
      if (entry is! Map) continue;
      final map = entry.cast<String, dynamic>();
      final idRaw = map['id'];
      final id = idRaw?.toString();
      final rawTitle = stripDecorativePrefix(
        (map['title'] as String?) ?? (map['label'] as String?) ?? '',
      );
      if (rawTitle.isEmpty) continue;
      final badgeRaw = (map['badge'] as String?)?.trim();
      final status = _normalizeStatusToken(badgeRaw);
      final tone = map['tone'] != null
          ? hubBotToneFromName(map['tone'] as String?)
          : (status?.tone ?? HubBotTone.neutral);
      items.add(
        HubBotReportItem(
          id: id,
          title: rawTitle,
          meta: ((map['meta'] as String?)?.trim().isEmpty ?? true)
              ? null
              : (map['meta'] as String).trim(),
          badge: (badgeRaw == null || badgeRaw.isEmpty)
              ? status?.label
              : badgeRaw,
          tone: tone,
        ),
      );
    }
  }

  HubBotReportCallout? callout;
  final rawCallout = json['callout'];
  if (rawCallout is String) {
    callout = hubBotCalloutFromString(rawCallout);
  } else if (rawCallout is Map) {
    final map = rawCallout.cast<String, dynamic>();
    final cTitle = stripDecorativePrefix((map['title'] as String?) ?? '');
    final cBody = _collapseSpaces((map['body'] as String?) ?? '');
    if (cTitle.isNotEmpty || cBody.isNotEmpty) {
      callout = HubBotReportCallout(
        tone: map['tone'] != null
            ? hubBotToneFromName(map['tone'] as String?)
            : HubBotTone.warning,
        title: cTitle.isEmpty ? '확인 필요' : cTitle,
        body: cBody,
      );
    }
  }

  final actions = <HubBotReportAction>[];
  final rawActions = json['actions'];
  if (rawActions is List) {
    for (final entry in rawActions) {
      if (entry is String) {
        final label = stripDecorativePrefix(entry);
        if (label.isEmpty) continue;
        actions.add(
          HubBotReportAction(
            label: label,
            prompt: label,
            primary: actions.isEmpty,
          ),
        );
        continue;
      }
      if (entry is! Map) continue;
      final map = entry.cast<String, dynamic>();
      final label = stripDecorativePrefix((map['label'] as String?) ?? '');
      if (label.isEmpty) continue;
      actions.add(
        HubBotReportAction(
          label: label,
          prompt: (map['prompt'] as String?)?.trim(),
          action: (map['action'] as String?)?.trim(),
          primary: map['primary'] == true || actions.isEmpty,
        ),
      );
      if (actions.length >= 2) break;
    }
  }

  final subtitleRaw = stripDecorativePrefix((json['subtitle'] as String?) ?? '');

  final metrics = <String>[];
  final rawMetrics = json['metrics'];
  if (rawMetrics is List) {
    for (final entry in rawMetrics) {
      if (entry == null) continue;
      final value = stripDecorativePrefix(entry.toString());
      if (value.isEmpty) continue;
      metrics.add(value);
      if (metrics.length >= 4) break;
    }
  }

  return HubBotReportCardData(
    title: title,
    subtitle: subtitleRaw.isEmpty ? null : subtitleRaw,
    metrics: metrics,
    items: items,
    callout: callout,
    actions: actions,
  );
}

final RegExp _kHubBotFenceMarker = RegExp(
  r'```[ \t]*hubbot-card[ \t]*\r?\n',
  caseSensitive: false,
);
final RegExp _kHubBotOuterFenceOpen = RegExp(r'```[ \t]*[\r\n]+[ \t\r\n]*$');
final RegExp _kHubBotOuterFenceClose = RegExp(r'^[ \t\r\n]*```');

/// A `hubbot-card` fence found in the message, with the span that has to be
/// removed from the surrounding chat prose.
class HubBotCardFence {
  const HubBotCardFence({
    required this.payload,
    required this.raw,
    required this.start,
    required this.end,
  });

  final String payload;
  final String raw;
  final int start;
  final int end;
}

/// Strips duplicated fence openers / trailing backticks the model may leave
/// inside the payload before handing it to `jsonDecode`.
String sanitizeHubBotCardPayload(String payload) {
  var body = payload.trim();
  for (var guard = 0; guard < 4; guard++) {
    final next = body
        .replaceFirst(RegExp(r'^```[ \t]*'), '')
        .replaceFirst(
          RegExp(r'^hubbot-card[ \t]*\r?\n?', caseSensitive: false),
          '',
        )
        .trim();
    if (next == body) break;
    body = next;
  }
  return body.replaceFirst(RegExp(r'```[ \t]*$'), '').trim();
}

int _hubBotFenceCount(String value) => '```'.allMatches(value).length;

/// Locates a `hubbot-card` fence, unwrapping an extra ``` fence that wraps the
/// whole block (live `#3386` output) and returning the exact span to drop from
/// the remaining markdown.
HubBotCardFence? extractHubBotCardFence(String source) {
  final marker = _kHubBotFenceMarker.firstMatch(source);
  if (marker == null) return null;
  final payloadStart = marker.end;
  final close = source.indexOf('```', payloadStart);
  final payloadEnd = close < 0 ? source.length : close;
  var start = marker.start;
  var end = close < 0 ? source.length : close + 3;
  final before = source.substring(0, start);
  final outerOpen = _kHubBotOuterFenceOpen.firstMatch(before);
  if (outerOpen != null &&
      _hubBotFenceCount(before.substring(0, outerOpen.start)) % 2 == 0) {
    final outerClose = _kHubBotOuterFenceClose.firstMatch(
      source.substring(end),
    );
    if (outerClose != null) {
      start = outerOpen.start;
      end += outerClose.end;
    }
  }
  final payload = source.substring(payloadStart, payloadEnd);
  return HubBotCardFence(
    payload: sanitizeHubBotCardPayload(payload),
    raw: source.substring(start, end),
    start: start,
    end: end,
  );
}

/// Dual parser: explicit ```` ```hubbot-card {...} ``` ```` fence (Path A) or
/// deterministic markdown auto-parse (Path B). Returns `null` when the message
/// is just a normal chat reply.
HubBotReportParse? parseHubBotReportCard(String raw) {
  final text = raw;
  if (text.trim().isEmpty) return null;

  // Path A — explicit fenced JSON block (also inside an extra fence).
  final fence = extractHubBotCardFence(text);
  if (fence != null) {
    final rest = (text.substring(0, fence.start) + text.substring(fence.end))
        .trim();
    try {
      final decoded = jsonDecode(fence.payload);
      if (decoded is Map) {
        final card = _parseJsonCard(decoded.cast<String, dynamic>());
        if (card != null && !card.isEmpty) {
          return HubBotReportParse(card: card, rest: rest);
        }
      }
    } on FormatException {
      // Malformed JSON — fall through to the markdown parser below.
    }
    // Task rows outside a broken fence still win over a raw JSON dump.
    final markdown = _parseMarkdownReport(text);
    if (markdown != null && !markdown.isEmpty) {
      return HubBotReportParse(card: markdown);
    }
    if (fence.payload.isEmpty) return null;
    return HubBotReportParse(
      card: HubBotReportCardData.malformedFragment(fence.payload),
      rest: rest,
    );
  }

  // Path B — deterministic markdown auto-parser.
  final card = _parseMarkdownReport(text);
  if (card == null || card.isEmpty) return null;
  return HubBotReportParse(card: card);
}

// ---------------------------------------------------------------------------
// Widget
// ---------------------------------------------------------------------------

class _ToneColors {
  const _ToneColors(this.bg, this.fg);

  final Color bg;
  final Color fg;
}

_ToneColors _toneColors(HubBotTone tone, bool isDark) {
  if (isDark) {
    switch (tone) {
      case HubBotTone.info:
        return const _ToneColors(Color(0xFF16263C), Color(0xFF8FBBFF));
      case HubBotTone.review:
        return const _ToneColors(Color(0xFF221F3A), Color(0xFFB8A6FF));
      case HubBotTone.success:
        return const _ToneColors(Color(0xFF14291F), Color(0xFF6EE7A8));
      case HubBotTone.danger:
        return const _ToneColors(Color(0xFF2E1A1C), Color(0xFFFF9AA2));
      case HubBotTone.warning:
        return const _ToneColors(Color(0xFF2C2313), Color(0xFFFBD28A));
      case HubBotTone.neutral:
        return const _ToneColors(Color(0xFF1E2634), Color(0xFFA9B8CF));
    }
  }
  switch (tone) {
    case HubBotTone.info:
      return const _ToneColors(Color(0xFFE8F1FD), Color(0xFF1D63D5));
    case HubBotTone.review:
      return const _ToneColors(Color(0xFFEFEBFD), Color(0xFF6246C9));
    case HubBotTone.success:
      return const _ToneColors(Color(0xFFE7F7EE), Color(0xFF157347));
    case HubBotTone.danger:
      return const _ToneColors(Color(0xFFFDECEC), Color(0xFFC62828));
    case HubBotTone.warning:
      return const _ToneColors(Color(0xFFFFF3D6), Color(0xFF8A5A00));
    case HubBotTone.neutral:
      return const _ToneColors(Color(0xFFEEF2F6), Color(0xFF4B5563));
  }
}

/// Crisp 6dp status dot color of a report badge (`1797064106670.png` polish).
Color hubBotStatusDotColor(HubBotTone tone) {
  switch (tone) {
    case HubBotTone.info:
      return const Color(0xFF0284C7); // sky blue — 진행 중
    case HubBotTone.review:
      return const Color(0xFFD97706); // warm amber — 리뷰 중
    case HubBotTone.neutral:
      return const Color(0xFF64748B); // slate — 대기 중
    case HubBotTone.success:
      return const Color(0xFF059669); // emerald — 완료
    case HubBotTone.danger:
      return const Color(0xFFDC2626); // rose — 막힘
    case HubBotTone.warning:
      return const Color(0xFFF59E0B);
  }
}

/// Native, theme-symmetric structured report card for HubBot/bot replies.
class HubBotReportCard extends StatelessWidget {
  const HubBotReportCard({
    super.key,
    required this.data,
    this.isDark,
    this.onAction,
    this.onExpand,
    this.expandLabel,
  });

  final HubBotReportCardData data;
  final bool? isDark;
  final void Function(HubBotReportAction action)? onAction;
  final VoidCallback? onExpand;
  final String? expandLabel;

  static const String primaryCtaKey = 'hubbot-report-card-primary-cta';
  static const String secondaryCtaKey = 'hubbot-report-card-secondary-cta';

  @override
  Widget build(BuildContext context) {
    final dark = isDark ?? Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? const Color(0xFFEBF1FA) : const Color(0xFF111827);
    final muted = dark ? const Color(0xFF9FB0C7) : const Color(0xFF64748B);
    final surface = dark ? const Color(0xFF18202C) : Colors.white;
    final hairline = dark
        ? const Color(0xFF283343)
        : const Color(0xFFE5EAF1);

    // A fence that failed to decode renders as a quiet collapsed raw block
    // instead of dumping JSON into the chat bubble.
    final rawFallback = (data.rawFallback ?? '').trim();
    if (rawFallback.isNotEmpty) {
      return _ReportRawFallbackCard(
        title: data.title,
        raw: rawFallback,
        isDark: dark,
        ink: ink,
        muted: muted,
        surface: surface,
        hairline: hairline,
      );
    }

    final primary = data.primaryAction;
    final secondary = data.secondaryAction;
    final secondaryLabel =
        secondary?.label ?? expandLabel ?? '전체 보기';
    final showSecondary = secondary != null || onExpand != null;

    return Container(
      key: const ValueKey('hubbot-report-card'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  data.title,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                    height: 1.25,
                    letterSpacing: -0.3,
                    color: ink,
                  ),
                ),
              ),
            ],
          ),
          if ((data.subtitle ?? '').trim().isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              data.subtitle!.trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                height: 1.35,
                fontWeight: FontWeight.w500,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                color: muted,
              ),
            ),
          ],
          if (data.metrics.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              key: const ValueKey('hubbot-report-card-metrics'),
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final metric in data.metrics)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: dark
                          ? const Color(0xFF1E2836)
                          : const Color(0xFFF1F5FA),
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(color: hairline, width: 1),
                    ),
                    child: Text(
                      metric,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.25,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.1,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                        color: muted,
                      ),
                    ),
                  ),
              ],
            ),
          ],
          if (data.items.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              key: const ValueKey('hubbot-report-card-tasks'),
              width: double.infinity,
              decoration: BoxDecoration(
                color: surface,
                borderRadius: BorderRadius.circular(AppRadius.card),
                border: Border.all(color: hairline, width: 1),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < data.items.length; i++)
                    _ReportTaskRow(
                      item: data.items[i],
                      isDark: dark,
                      ink: ink,
                      muted: muted,
                      divider: i == 0 ? null : hairline,
                    ),
                ],
              ),
            ),
          ],
          if (data.callout != null) ...[
            const SizedBox(height: 10),
            _ReportCalloutCard(callout: data.callout!, isDark: dark),
          ],
          if (primary != null || showSecondary) ...[
            const SizedBox(height: 12),
            // IntrinsicHeight keeps both CTAs the same height while still
            // laying out inside unbounded (scrollable) parents — a bare
            // `stretch` Row would force an infinite height constraint.
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (primary != null)
                    Expanded(
                      child: _ReportCtaButton(
                        buttonKey: const ValueKey(primaryCtaKey),
                        label: primary.label,
                        primary: true,
                        isDark: dark,
                        onTap: () => onAction?.call(primary),
                      ),
                    ),
                  if (primary != null && showSecondary)
                    const SizedBox(width: 8),
                  if (showSecondary)
                    Expanded(
                      child: _ReportCtaButton(
                        buttonKey: const ValueKey(secondaryCtaKey),
                        label: secondaryLabel,
                        primary: false,
                        isDark: dark,
                        showChevron: true,
                        onTap: () {
                          if (secondary != null) {
                            onAction?.call(secondary);
                          } else {
                            onExpand?.call();
                          }
                        },
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Quiet, collapsed fallback for a `hubbot-card` payload that could not be
/// decoded. The raw JSON stays hidden until the reader expands it.
class _ReportRawFallbackCard extends StatelessWidget {
  const _ReportRawFallbackCard({
    required this.title,
    required this.raw,
    required this.isDark,
    required this.ink,
    required this.muted,
    required this.surface,
    required this.hairline,
  });

  final String title;
  final String raw;
  final bool isDark;
  final Color ink;
  final Color muted;
  final Color surface;
  final Color hairline;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('hubbot-report-card-fallback'),
      width: double.infinity,
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: hairline, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          key: const ValueKey('hubbot-report-card-fallback-tile'),
          initiallyExpanded: false,
          dense: true,
          tilePadding: const EdgeInsets.symmetric(horizontal: 12),
          childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          iconColor: muted,
          collapsedIconColor: muted,
          title: Text(
            '$title — 원문 보기',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              height: 1.3,
              color: muted,
            ),
          ),
          children: <Widget>[
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 180),
              child: SingleChildScrollView(
                child: Text(
                  raw,
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.45,
                    color: ink,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReportTaskRow extends StatelessWidget {
  const _ReportTaskRow({
    required this.item,
    required this.isDark,
    required this.ink,
    required this.muted,
    this.divider,
  });

  final HubBotReportItem item;
  final bool isDark;
  final Color ink;
  final Color muted;
  final Color? divider;

  @override
  Widget build(BuildContext context) {
    final badge = (item.badge ?? '').trim();
    final tone = _toneColors(item.tone, isDark);
    final meta = (item.meta ?? '').trim();
    final id = (item.id ?? '').trim();
    return Container(
      decoration: divider == null
          ? null
          : BoxDecoration(
              border: Border(top: BorderSide(color: divider!, width: 1)),
            ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  id.isEmpty ? item.title : '#$id ${item.title}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                    letterSpacing: -0.15,
                    color: ink,
                  ),
                ),
                if (meta.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    meta,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.3,
                      fontWeight: FontWeight.w500,
                      color: muted,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (badge.isNotEmpty) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                color: tone.bg,
                borderRadius: BorderRadius.circular(AppRadius.pill),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Crisp 6dp status dot before the exact Korean label, so
                  // `find.text('진행 중')` stays byte-for-byte identical.
                  Container(
                    key: const ValueKey('hubbot-report-card-status-dot'),
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: hubBotStatusDotColor(item.tone),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      badge,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        height: 1.2,
                        color: tone.fg,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ReportCalloutCard extends StatelessWidget {
  const _ReportCalloutCard({required this.callout, required this.isDark});

  final HubBotReportCallout callout;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final bg = isDark
        ? const Color(0x2EF59E0B)
        : const Color(0xFFFFF7E8);
    final titleFg = isDark
        ? const Color(0xFFFBD28A)
        : const Color(0xFF8A5A00);
    final bodyFg = isDark
        ? const Color(0xFFD9C7A6)
        : const Color(0xFF7A5210);
    return Container(
      key: const ValueKey('hubbot-report-card-callout'),
      width: double.infinity,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(
          color: AppColors.docAmber.withValues(alpha: isDark ? 0.32 : 0.22),
          width: 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      // IntrinsicHeight lets the 3px amber accent bar stretch to the callout
      // height without ever asking for an infinite cross-axis constraint.
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              key: const ValueKey('hubbot-report-card-callout-accent'),
              width: 3,
              color: AppColors.docAmber,
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 9, 12, 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(
                      Icons.warning_amber_rounded,
                      size: 17,
                      color: AppColors.docAmber,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            callout.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              height: 1.3,
                              color: titleFg,
                            ),
                          ),
                          if (callout.body.trim().isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Text(
                              callout.body.trim(),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.4,
                                fontWeight: FontWeight.w500,
                                color: bodyFg,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReportCtaButton extends StatelessWidget {
  const _ReportCtaButton({
    required this.buttonKey,
    required this.label,
    required this.primary,
    required this.isDark,
    required this.onTap,
    this.showChevron = false,
  });

  final Key buttonKey;
  final String label;
  final bool primary;
  final bool isDark;
  final VoidCallback onTap;
  final bool showChevron;

  @override
  Widget build(BuildContext context) {
    const primaryBg = Color(0xFF1B73E8);
    final secondaryBg = isDark ? const Color(0xFF18202C) : Colors.white;
    final secondaryBorder = isDark
        ? const Color(0xFF2F3D50)
        : const Color(0xFFD8E1EC);
    final secondaryFg = isDark
        ? const Color(0xFFDAE5F3)
        : const Color(0xFF1F2A3B);
    final fg = primary ? Colors.white : secondaryFg;

    return Semantics(
      button: true,
      label: label,
      child: Material(
        color: primary ? primaryBg : secondaryBg,
        borderRadius: BorderRadius.circular(AppRadius.md),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: buttonKey,
          borderRadius: BorderRadius.circular(AppRadius.md),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 46),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.md),
              border: primary
                  ? null
                  : Border.all(color: secondaryBorder, width: 1),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Flexible(
                  child: Text(
                    label,
                    // Two lines keeps long Korean CTAs fully readable at
                    // 360dp × textScale 1.3 instead of clipping the label.
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      height: 1.2,
                      letterSpacing: -0.2,
                      color: fg,
                    ),
                  ),
                ),
                if (showChevron) ...[
                  const SizedBox(width: 2),
                  Icon(Icons.chevron_right_rounded, size: 17, color: fg),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
