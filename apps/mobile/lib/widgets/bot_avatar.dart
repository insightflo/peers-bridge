import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';

/// Live behavioral animation & eye expression state for a slime avatar.
enum BotSlimeState { online, busy, offline }

/// Resolves the live [BotSlimeState] from peer [status], optional [activity],
/// and explicit [isBusy] flag (`'offline'` -> `offline`, `'busy'` or `isBusy`
/// -> `busy`, else `online`).
BotSlimeState resolveBotSlimeState({
  String? status,
  bool isBusy = false,
  String? activity,
}) {
  final cleanStatus = (status ?? '').trim().toLowerCase();
  if (cleanStatus == 'offline') return BotSlimeState.offline;
  final cleanActivity = (activity ?? '').trim().toLowerCase();
  if (isBusy ||
      cleanStatus == 'busy' ||
      cleanActivity == 'busy' ||
      cleanActivity == 'working') {
    return BotSlimeState.busy;
  }
  return BotSlimeState.online;
}

/// Canonical minimalist charcoal eye expression styles for the 14 slimes.
enum SlimeEyeStyle {
  scribble,
  grokSlant,
  brushCalm,
  softOval,
  pillFocus,
  twinScribble,
  swift,
  zenRound,
  cheeky,
  tallOval,
  scan,
  sparkBrush,
  steadyBar,
  happyArc,
}

/// Normalized `0..100` cushion highlight ellipse metadata for a slime shape.
class SlimeHighlightSpec {
  const SlimeHighlightSpec({
    required this.cx,
    required this.cy,
    required this.rx,
    required this.ry,
    required this.rotationDeg,
  });

  final double cx;
  final double cy;
  final double rx;
  final double ry;
  final double rotationDeg;
}

/// Metadata for one of the 14 canonical bot avatar characters.
class BotAvatarCharacterSpec {
  const BotAvatarCharacterSpec({
    required this.id,
    required this.nameKo,
    required this.nameEn,
    required this.eyeStyle,
    required this.highlight,
  });

  final String id;
  final String nameKo;
  final String nameEn;
  final SlimeEyeStyle eyeStyle;
  final SlimeHighlightSpec highlight;

  String get assetPath => 'assets/bot-avatars/$id.png';

  String label(AppStrings s) => s.isEnglish ? nameEn : nameKo;
}

/// Metadata for one of the 4 canonical bot avatar shapes.
class BotAvatarShapeSpec {
  const BotAvatarShapeSpec({
    required this.id,
    required this.nameKo,
    required this.nameEn,
    required this.highlight,
  });

  final String id;
  final String nameKo;
  final String nameEn;
  final SlimeHighlightSpec highlight;

  String label(AppStrings s) => s.isEnglish ? nameEn : nameKo;
}

/// Metadata for one of the 8 canonical bot avatar color palettes (WCAG AA tuned
/// for both dark and light surfaces, plus 5 velvety 3D jelly slime gradient
/// tokens synced with Broker, Web & v2 PNGs).
class BotAvatarColorSpec {
  const BotAvatarColorSpec({
    required this.id,
    required this.nameKo,
    required this.nameEn,
    required this.darkBg,
    required this.darkFg,
    required this.darkRing,
    required this.lightBg,
    required this.lightFg,
    required this.lightRing,
    required this.slimeTop,
    required this.slimeMid,
    required this.slimeDeep,
    required this.slimeRim,
    required this.slimeGlow,
  });

  final String id;
  final String nameKo;
  final String nameEn;
  final Color darkBg;
  final Color darkFg;
  final Color darkRing;
  final Color lightBg;
  final Color lightFg;
  final Color lightRing;

  /// Velvety 3D pillowy jelly gradient tokens (`0%`, `52%`, `88%`, `100%`) +
  /// inner top-left rim glow.
  final Color slimeTop;
  final Color slimeMid;
  final Color slimeDeep;
  final Color slimeRim;
  final Color slimeGlow;

  String label(AppStrings s) => s.isEnglish ? nameEn : nameKo;

  Color bgFor(Brightness brightness) =>
      brightness == Brightness.dark ? darkBg : lightBg;

  Color fgFor(Brightness brightness) =>
      brightness == Brightness.dark ? darkFg : lightFg;

  Color ringFor(Brightness brightness) =>
      brightness == Brightness.dark ? darkRing : lightRing;
}

/// Alias matching the master palette naming convention.
typedef BotAvatarPalette = BotAvatarColorSpec;

/// Canonical 14 bot characters (synced with Broker & Web).
const List<BotAvatarCharacterSpec> kBotAvatarCharacters = [
  BotAvatarCharacterSpec(
    id: 'openbot',
    nameKo: 'OpenBot',
    nameEn: 'OpenBot',
    eyeStyle: SlimeEyeStyle.scribble,
    highlight: SlimeHighlightSpec(cx: 36, cy: 26, rx: 22, ry: 11, rotationDeg: -24),
  ),
  BotAvatarCharacterSpec(
    id: 'grokbot',
    nameKo: 'GrokBot',
    nameEn: 'GrokBot',
    eyeStyle: SlimeEyeStyle.grokSlant,
    highlight: SlimeHighlightSpec(cx: 37, cy: 28, rx: 19, ry: 10, rotationDeg: -28),
  ),
  BotAvatarCharacterSpec(
    id: 'muse',
    nameKo: 'Muse',
    nameEn: 'Muse',
    eyeStyle: SlimeEyeStyle.brushCalm,
    highlight: SlimeHighlightSpec(cx: 36, cy: 28, rx: 20, ry: 10, rotationDeg: -20),
  ),
  BotAvatarCharacterSpec(
    id: 'claude',
    nameKo: 'Claude',
    nameEn: 'Claude',
    eyeStyle: SlimeEyeStyle.softOval,
    highlight: SlimeHighlightSpec(cx: 36, cy: 27, rx: 20, ry: 10, rotationDeg: -22),
  ),
  BotAvatarCharacterSpec(
    id: 'codex',
    nameKo: 'Codex',
    nameEn: 'Codex',
    eyeStyle: SlimeEyeStyle.pillFocus,
    highlight: SlimeHighlightSpec(cx: 38, cy: 25, rx: 19, ry: 10, rotationDeg: -22),
  ),
  BotAvatarCharacterSpec(
    id: 'herdr',
    nameKo: 'Herdr',
    nameEn: 'Herdr',
    eyeStyle: SlimeEyeStyle.twinScribble,
    highlight: SlimeHighlightSpec(cx: 34, cy: 27, rx: 22, ry: 10, rotationDeg: -18),
  ),
  BotAvatarCharacterSpec(
    id: 'hermes',
    nameKo: 'Hermes',
    nameEn: 'Hermes',
    eyeStyle: SlimeEyeStyle.swift,
    highlight: SlimeHighlightSpec(cx: 40, cy: 29, rx: 16, ry: 10, rotationDeg: -32),
  ),
  BotAvatarCharacterSpec(
    id: 'nous',
    nameKo: 'Nous',
    nameEn: 'Nous',
    eyeStyle: SlimeEyeStyle.zenRound,
    highlight: SlimeHighlightSpec(cx: 40, cy: 24, rx: 17, ry: 10, rotationDeg: -22),
  ),
  BotAvatarCharacterSpec(
    id: 'pickle',
    nameKo: 'Pickle',
    nameEn: 'Pickle',
    eyeStyle: SlimeEyeStyle.cheeky,
    highlight: SlimeHighlightSpec(cx: 38, cy: 25, rx: 18, ry: 10, rotationDeg: -25),
  ),
  BotAvatarCharacterSpec(
    id: 'bui',
    nameKo: 'Bui',
    nameEn: 'Bui',
    eyeStyle: SlimeEyeStyle.tallOval,
    highlight: SlimeHighlightSpec(cx: 37, cy: 27, rx: 19, ry: 10, rotationDeg: -24),
  ),
  BotAvatarCharacterSpec(
    id: 'radar',
    nameKo: 'Radar',
    nameEn: 'Radar',
    eyeStyle: SlimeEyeStyle.scan,
    highlight: SlimeHighlightSpec(cx: 37, cy: 26, rx: 18, ry: 10, rotationDeg: -25),
  ),
  BotAvatarCharacterSpec(
    id: 'spark',
    nameKo: 'Spark',
    nameEn: 'Spark',
    eyeStyle: SlimeEyeStyle.sparkBrush,
    highlight: SlimeHighlightSpec(cx: 39, cy: 27, rx: 17, ry: 10, rotationDeg: -26),
  ),
  BotAvatarCharacterSpec(
    id: 'shield',
    nameKo: 'Shield',
    nameEn: 'Shield',
    eyeStyle: SlimeEyeStyle.steadyBar,
    highlight: SlimeHighlightSpec(cx: 35, cy: 25, rx: 21, ry: 10, rotationDeg: -20),
  ),
  BotAvatarCharacterSpec(
    id: 'sunbeam',
    nameKo: 'Sunbeam',
    nameEn: 'Sunbeam',
    eyeStyle: SlimeEyeStyle.happyArc,
    highlight: SlimeHighlightSpec(cx: 38, cy: 27, rx: 18, ry: 10, rotationDeg: -22),
  ),
];

/// Canonical 4 bot avatar body shapes (synced with Broker & Web).
const List<BotAvatarShapeSpec> kBotAvatarShapes = [
  BotAvatarShapeSpec(
    id: 'circle',
    nameKo: '원형',
    nameEn: 'Circle',
    highlight: SlimeHighlightSpec(
      cx: 36,
      cy: 26,
      rx: 19,
      ry: 10,
      rotationDeg: -28,
    ),
  ),
  BotAvatarShapeSpec(
    id: 'squircle',
    nameKo: '네모',
    nameEn: 'Square',
    highlight: SlimeHighlightSpec(
      cx: 35,
      cy: 25,
      rx: 22,
      ry: 10,
      rotationDeg: -22,
    ),
  ),
  BotAvatarShapeSpec(
    id: 'hex',
    nameKo: '육각',
    nameEn: 'Hexagon',
    highlight: SlimeHighlightSpec(
      cx: 37,
      cy: 25,
      rx: 19,
      ry: 10,
      rotationDeg: -24,
    ),
  ),
  BotAvatarShapeSpec(
    id: 'badge',
    nameKo: '물결',
    nameEn: 'Scallop',
    highlight: SlimeHighlightSpec(
      cx: 37,
      cy: 27,
      rx: 18,
      ry: 9,
      rotationDeg: -24,
    ),
  ),
];

/// Canonical 8 bot avatar color palettes (synced with Broker, Web & v2 PNGs).
const List<BotAvatarColorSpec> kBotAvatarColors = [
  BotAvatarColorSpec(
    id: 'coral',
    nameKo: '코랄',
    nameEn: 'Coral',
    darkBg: Color(0xFF3A1A12),
    darkFg: Color(0xFFFED7AA),
    darkRing: Color(0xFFF97316),
    lightBg: Color(0xFFFFEDD5),
    lightFg: Color(0xFF9A3412),
    lightRing: Color(0xFFEA580C),
    slimeTop: Color(0xFFFFDEC9),
    slimeMid: Color(0xFFF69D7A),
    slimeDeep: Color(0xFFD66847),
    slimeRim: Color(0xFFE78260),
    slimeGlow: Color(0xFFFFF5EE),
  ),
  BotAvatarColorSpec(
    id: 'indigo',
    nameKo: '인디고',
    nameEn: 'Indigo',
    darkBg: Color(0xFF1E1B4B),
    darkFg: Color(0xFFC7D2FE),
    darkRing: Color(0xFF818CF8),
    lightBg: Color(0xFFE0E7FF),
    lightFg: Color(0xFF312E81),
    lightRing: Color(0xFF4F46E5),
    slimeTop: Color(0xFFF0D9FF),
    slimeMid: Color(0xFFC89DF8),
    slimeDeep: Color(0xFF916BE2),
    slimeRim: Color(0xFFB38AF0),
    slimeGlow: Color(0xFFFFF5FF),
  ),
  BotAvatarColorSpec(
    id: 'mint',
    nameKo: '민트',
    nameEn: 'Mint',
    darkBg: Color(0xFF0C2E28),
    darkFg: Color(0xFF99F6E4),
    darkRing: Color(0xFF2DD4BF),
    lightBg: Color(0xFFCCFBF1),
    lightFg: Color(0xFF115E59),
    lightRing: Color(0xFF0D9488),
    slimeTop: Color(0xFFCEFEE6),
    slimeMid: Color(0xFF6EE4B0),
    slimeDeep: Color(0xFF36B17D),
    slimeRim: Color(0xFF51CB96),
    slimeGlow: Color(0xFFF0FFF7),
  ),
  BotAvatarColorSpec(
    id: 'amber',
    nameKo: '앰버',
    nameEn: 'Amber',
    darkBg: Color(0xFF3B2406),
    darkFg: Color(0xFFFDE68A),
    darkRing: Color(0xFFF59E0B),
    lightBg: Color(0xFFFEF3C7),
    lightFg: Color(0xFF78350F),
    lightRing: Color(0xFFD97706),
    slimeTop: Color(0xFFFFF2BF),
    slimeMid: Color(0xFFFACD5F),
    slimeDeep: Color(0xFFDA9825),
    slimeRim: Color(0xFFECB340),
    slimeGlow: Color(0xFFFFFBE8),
  ),
  BotAvatarColorSpec(
    id: 'emerald',
    nameKo: '에메랄드',
    nameEn: 'Emerald',
    darkBg: Color(0xFF0B3324),
    darkFg: Color(0xFFA7F3D0),
    darkRing: Color(0xFF34D399),
    lightBg: Color(0xFFD1FAE5),
    lightFg: Color(0xFF065F46),
    lightRing: Color(0xFF059669),
    slimeTop: Color(0xFFD9FBC0),
    slimeMid: Color(0xFF88DA6A),
    slimeDeep: Color(0xFF4CA83D),
    slimeRim: Color(0xFF69C253),
    slimeGlow: Color(0xFFF3FFE8),
  ),
  BotAvatarColorSpec(
    id: 'ocean',
    nameKo: '오션',
    nameEn: 'Ocean',
    darkBg: Color(0xFF0C2A44),
    darkFg: Color(0xFFBAE6FD),
    darkRing: Color(0xFF38BDF8),
    lightBg: Color(0xFFE0F2FE),
    lightFg: Color(0xFF075985),
    lightRing: Color(0xFF0284C7),
    slimeTop: Color(0xFFCEF1FF),
    slimeMid: Color(0xFF6DC9F6),
    slimeDeep: Color(0xFF3695D4),
    slimeRim: Color(0xFF50B0E6),
    slimeGlow: Color(0xFFF0FAFF),
  ),
  BotAvatarColorSpec(
    id: 'rose',
    nameKo: '로즈',
    nameEn: 'Rose',
    darkBg: Color(0xFF3B1224),
    darkFg: Color(0xFFFECDD3),
    darkRing: Color(0xFFFB7185),
    lightBg: Color(0xFFFFE4E6),
    lightFg: Color(0xFF881337),
    lightRing: Color(0xFFE11D48),
    slimeTop: Color(0xFFFFD4EE),
    slimeMid: Color(0xFFF190C8),
    slimeDeep: Color(0xFFC85C9E),
    slimeRim: Color(0xFFDF75B4),
    slimeGlow: Color(0xFFFFF2FA),
  ),
  BotAvatarColorSpec(
    id: 'slate',
    nameKo: '슬레이트',
    nameEn: 'Slate',
    darkBg: Color(0xFF1E293B),
    darkFg: Color(0xFFE2E8F0),
    darkRing: Color(0xFF94A3B8),
    lightBg: Color(0xFFE2E8F0),
    lightFg: Color(0xFF1E293B),
    lightRing: Color(0xFF475569),
    slimeTop: Color(0xFFE3EAF7),
    slimeMid: Color(0xFFA4B5D0),
    slimeDeep: Color(0xFF6C7E9E),
    slimeRim: Color(0xFF8EA1BE),
    slimeGlow: Color(0xFFF5F8FF),
  ),
];

final Set<String> kBotAvatarCharacterIds = {
  for (final c in kBotAvatarCharacters) c.id,
};
final Set<String> kBotAvatarShapeIds = {for (final s in kBotAvatarShapes) s.id};
final Set<String> kBotAvatarColorIds = {for (final c in kBotAvatarColors) c.id};

BotAvatarCharacterSpec findBotAvatarCharacter(String id) {
  final clean = id.trim().toLowerCase();
  for (final c in kBotAvatarCharacters) {
    if (c.id == clean) return c;
  }
  return kBotAvatarCharacters.first;
}

BotAvatarShapeSpec findBotAvatarShape(String id) {
  final clean = id.trim().toLowerCase();
  for (final s in kBotAvatarShapes) {
    if (s.id == clean) return s;
  }
  return kBotAvatarShapes.first;
}

BotAvatarColorSpec findBotAvatarColor(String id) {
  final clean = id.trim().toLowerCase();
  for (final c in kBotAvatarColors) {
    if (c.id == clean) return c;
  }
  return kBotAvatarColors.last;
}

/// Resolved bot avatar tuple (`character`, `shape`, `color`) with metadata.
class ResolvedBotAvatar {
  const ResolvedBotAvatar({
    required this.character,
    required this.shape,
    required this.color,
    required this.autoCharacter,
    required this.autoColor,
    this.isCustom = false,
  });

  final String character;
  final String shape;
  final String color;
  final String autoCharacter;
  final String autoColor;
  final bool isCustom;

  String get assetPath => 'assets/bot-avatars/$character.png';

  @override
  bool operator ==(Object other) =>
      other is ResolvedBotAvatar &&
      other.character == character &&
      other.shape == shape &&
      other.color == color &&
      other.autoCharacter == autoCharacter &&
      other.autoColor == autoColor &&
      other.isCustom == isCustom;

  @override
  int get hashCode =>
      Object.hash(character, shape, color, autoCharacter, autoColor, isCustom);

  @override
  String toString() => 'ResolvedBotAvatar($character, $shape, $color)';
}

class _AutoMatchRule {
  const _AutoMatchRule(this.pattern, this.character, this.color);

  final RegExp pattern;
  final String character;
  final String color;
}

final List<_AutoMatchRule> _autoMatchRules = [
  _AutoMatchRule(RegExp(r'\bmorning\b|맥모닝|\bsunbeam\b'), 'sunbeam', 'amber'),
  _AutoMatchRule(RegExp(r'\bhunter\b|헌터|\bradar\b'), 'radar', 'ocean'),
  _AutoMatchRule(RegExp(r'\bbrand\b|브랜미|그림|\bspark\b'), 'spark', 'rose'),
  _AutoMatchRule(RegExp(r'\bops\b|시스|\bshield\b'), 'shield', 'slate'),
  _AutoMatchRule(RegExp(r'\bbui\b|부이'), 'bui', 'amber'),
  _AutoMatchRule(RegExp(r'\bpickle\b|피클'), 'pickle', 'mint'),
  _AutoMatchRule(RegExp(r'\bhermes\b|헤르메스'), 'hermes', 'ocean'),
  _AutoMatchRule(RegExp(r'\bnous\b|누스'), 'nous', 'amber'),
  _AutoMatchRule(RegExp(r'\bmuse\b|뮤즈'), 'muse', 'mint'),
  _AutoMatchRule(RegExp(r'\bgrok\b|grokbot|그록'), 'grokbot', 'indigo'),
  _AutoMatchRule(RegExp(r'\bclaude\b|클로드'), 'claude', 'amber'),
  _AutoMatchRule(RegExp(r'\bcodex\b|코덱스'), 'codex', 'emerald'),
  _AutoMatchRule(RegExp(r'\bherdr\b|리드'), 'herdr', 'ocean'),
  _AutoMatchRule(RegExp(r'\bopenbot\b|openclaw|오픈봇'), 'openbot', 'coral'),
];

int _fnv1aHash(String seed) {
  var h = 2166136261;
  for (final unit in seed.codeUnits) {
    h ^= unit;
    h = (h * 16777619) & 0xFFFFFFFF;
  }
  return h;
}

({String character, String color}) _inferDefaultBotAvatar(PeerInfo peer) {
  final primaryHay = [
    peer.alias,
    peer.displayName,
    peer.agentName,
    peer.role,
    peer.serviceProvider,
    peer.agentId,
    peer.id,
  ].whereType<String>().where((v) => v.trim().isNotEmpty).join(' ').toLowerCase();

  for (final rule in _autoMatchRules) {
    if (rule.pattern.hasMatch(primaryHay)) {
      return (character: rule.character, color: rule.color);
    }
  }

  final kindHay = [
    peer.kind,
    peer.clientAdapter,
  ].whereType<String>().where((v) => v.trim().isNotEmpty).join(' ').toLowerCase();
  if (kindHay.contains('openbot')) {
    return (character: 'openbot', color: 'coral');
  }

  final seed = peer.id.trim().isNotEmpty
      ? peer.id.trim()
      : (peer.alias?.trim().isNotEmpty == true
            ? peer.alias!.trim()
            : (peer.role?.trim().isNotEmpty == true ? peer.role!.trim() : 'bot'));
  final h = _fnv1aHash(seed);
  return (
    character: kBotAvatarCharacters[h % kBotAvatarCharacters.length].id,
    color: kBotAvatarColors[(h >> 4) % kBotAvatarColors.length].id,
  );
}

/// Resolves the effective `(character, shape, color)` for [peer], respecting
/// explicit server-saved avatar overrides and falling back to smart role/alias
/// auto-inference and deterministic hash assignment.
ResolvedBotAvatar resolveBotAvatar(PeerInfo peer) {
  final rawChar = peer.avatarCharacter.trim().toLowerCase();
  final rawShape = peer.avatarShape.trim().toLowerCase();
  final rawColor = peer.avatarColor.trim().toLowerCase();

  final explicitChar = kBotAvatarCharacterIds.contains(rawChar) ? rawChar : '';
  final explicitShape = kBotAvatarShapeIds.contains(rawShape) ? rawShape : '';
  final explicitColor = kBotAvatarColorIds.contains(rawColor) ? rawColor : '';

  final auto = _inferDefaultBotAvatar(peer);
  return ResolvedBotAvatar(
    character: explicitChar.isNotEmpty ? explicitChar : auto.character,
    shape: explicitShape.isNotEmpty ? explicitShape : 'circle',
    color: explicitColor.isNotEmpty ? explicitColor : auto.color,
    autoCharacter: auto.character,
    autoColor: auto.color,
    isCustom:
        explicitChar.isNotEmpty ||
        explicitShape.isNotEmpty ||
        explicitColor.isNotEmpty,
  );
}

String _canonicalSlimeShapeId(String shape) {
  final clean = shape.trim().toLowerCase();
  return kBotAvatarShapeIds.contains(clean) ? clean : 'circle';
}

/// Builds the normalized `0..100` cubic-bezier organic slime body silhouette
/// [Path] for one of the 4 canonical `avatar.shape` values (`circle`,
/// `squircle`, `hex`, `badge`), matching Web verbatim.
Path buildSlimeBodyPathForShape(String shape) {
  final canonical = _canonicalSlimeShapeId(shape);
  return _cachedSlimeShapePaths.putIfAbsent(
    canonical,
    () => _createSlimeShapePath(canonical),
  );
}

final Map<String, Path> _cachedSlimeShapePaths = <String, Path>{};

Path _createSlimeShapePath(String shape) {
  switch (shape) {
    case 'squircle':
      return Path()
        ..moveTo(50, 10)
        ..cubicTo(80, 10, 90, 20, 90, 50)
        ..cubicTo(90, 80, 80, 90, 50, 90)
        ..cubicTo(20, 90, 10, 80, 10, 50)
        ..cubicTo(10, 20, 20, 10, 50, 10)
        ..close();
    case 'hex':
      return Path()
        ..moveTo(50, 8)
        ..cubicTo(59, 8, 78, 19, 85, 27)
        ..cubicTo(91, 34, 91, 42, 91, 50)
        ..cubicTo(91, 58, 91, 66, 85, 73)
        ..cubicTo(78, 81, 59, 92, 50, 92)
        ..cubicTo(41, 92, 22, 81, 15, 73)
        ..cubicTo(9, 66, 9, 58, 9, 50)
        ..cubicTo(9, 42, 9, 34, 15, 27)
        ..cubicTo(22, 19, 41, 8, 50, 8)
        ..close();
    case 'badge':
      return Path()
        ..moveTo(50, 9)
        ..cubicTo(59, 9, 64, 15, 71, 16)
        ..cubicTo(79, 17, 85, 23, 85, 31)
        ..cubicTo(85, 38, 91, 43, 91, 50)
        ..cubicTo(91, 57, 85, 62, 85, 69)
        ..cubicTo(85, 77, 79, 83, 71, 84)
        ..cubicTo(64, 85, 59, 91, 50, 91)
        ..cubicTo(41, 91, 36, 85, 29, 84)
        ..cubicTo(21, 83, 15, 77, 15, 69)
        ..cubicTo(15, 62, 9, 57, 9, 50)
        ..cubicTo(9, 43, 15, 38, 15, 31)
        ..cubicTo(15, 23, 21, 17, 29, 16)
        ..cubicTo(36, 15, 41, 9, 50, 9)
        ..close();
    case 'circle':
    default:
      return Path()
        ..moveTo(50, 9)
        ..cubicTo(74, 9, 91, 26, 91, 50)
        ..cubicTo(91, 74, 74, 91, 50, 91)
        ..cubicTo(26, 91, 9, 74, 9, 50)
        ..cubicTo(9, 26, 26, 9, 50, 9)
        ..close();
  }
}

/// Builds a normalized `0..100` cubic-bezier organic slime silhouette [Path].
///
/// If [id] matches one of the 4 canonical body shape IDs (`circle`, `squircle`,
/// `hex`, `badge`), routes directly to [buildSlimeBodyPathForShape]. Otherwise
/// retains backward-compatible per-character silhouette lookup across the 14
/// canonical bot character IDs.
Path buildSlimeBodyPath(String id) {
  final clean = id.trim().toLowerCase();
  if (kBotAvatarShapeIds.contains(clean)) {
    return buildSlimeBodyPathForShape(clean);
  }
  return _cachedSlimeBodyPaths.putIfAbsent(clean, () => _createSlimeBodyPath(clean));
}

final Map<String, Path> _cachedSlimeBodyPaths = <String, Path>{};

Path _createSlimeBodyPath(String id) {
  switch (id) {
    case 'grokbot':
      return Path()
        ..moveTo(50, 10)
        ..cubicTo(72, 10, 89, 28, 90, 55)
        ..cubicTo(91, 78, 76, 90, 50, 90)
        ..cubicTo(24, 90, 9, 78, 10, 55)
        ..cubicTo(11, 28, 28, 10, 50, 10)
        ..close();
    case 'muse':
      return Path()
        ..moveTo(34, 17)
        ..cubicTo(43, 9, 58, 9, 67, 17)
        ..cubicTo(81, 16, 91, 28, 88, 43)
        ..cubicTo(93, 56, 87, 74, 74, 82)
        ..cubicTo(64, 90, 46, 91, 34, 85)
        ..cubicTo(19, 88, 9, 76, 12, 60)
        ..cubicTo(7, 46, 13, 27, 26, 21)
        ..cubicTo(29, 19, 31, 18, 34, 17)
        ..close();
    case 'claude':
      return Path()
        ..moveTo(47, 12)
        ..cubicTo(74, 10, 91, 26, 89, 52)
        ..cubicTo(87, 78, 72, 90, 48, 89)
        ..cubicTo(23, 88, 9, 75, 11, 49)
        ..cubicTo(13, 25, 26, 14, 47, 12)
        ..close();
    case 'codex':
      return Path()
        ..moveTo(50, 9)
        ..cubicTo(59, 9, 76, 18, 84, 26)
        ..cubicTo(90, 33, 91, 42, 91, 50)
        ..cubicTo(91, 58, 90, 67, 84, 74)
        ..cubicTo(76, 82, 59, 91, 50, 91)
        ..cubicTo(41, 91, 24, 82, 16, 74)
        ..cubicTo(10, 67, 9, 58, 9, 50)
        ..cubicTo(9, 42, 10, 33, 16, 26)
        ..cubicTo(24, 18, 41, 9, 50, 9)
        ..close();
    case 'herdr':
      return Path()
        ..moveTo(30, 15)
        ..cubicTo(42, 12, 58, 12, 70, 15)
        ..cubicTo(86, 19, 92, 33, 91, 52)
        ..cubicTo(90, 74, 82, 87, 65, 88)
        ..cubicTo(55, 89, 45, 89, 35, 88)
        ..cubicTo(18, 87, 10, 74, 9, 52)
        ..cubicTo(8, 33, 14, 19, 30, 15)
        ..close();
    case 'hermes':
      return Path()
        ..moveTo(50, 9)
        ..cubicTo(63, 11, 76, 22, 84, 36)
        ..cubicTo(91, 49, 91, 67, 81, 79)
        ..cubicTo(72, 88, 61, 90, 50, 90)
        ..cubicTo(39, 90, 28, 88, 19, 79)
        ..cubicTo(9, 67, 9, 49, 16, 36)
        ..cubicTo(24, 22, 37, 11, 50, 9)
        ..close();
    case 'nous':
      return Path()
        ..moveTo(50, 10)
        ..cubicTo(67, 10, 77, 20, 77, 34)
        ..cubicTo(88, 39, 92, 52, 88, 67)
        ..cubicTo(83, 82, 69, 90, 50, 87)
        ..cubicTo(31, 90, 17, 82, 12, 67)
        ..cubicTo(8, 52, 12, 39, 23, 34)
        ..cubicTo(23, 20, 33, 10, 50, 10)
        ..close();
    case 'pickle':
      return Path()
        ..moveTo(45, 11)
        ..cubicTo(67, 10, 83, 24, 88, 45)
        ..cubicTo(92, 65, 82, 86, 60, 89)
        ..cubicTo(38, 92, 16, 83, 11, 64)
        ..cubicTo(7, 47, 16, 35, 23, 25)
        ..cubicTo(29, 16, 35, 12, 45, 11)
        ..close();
    case 'bui':
      return Path()
        ..moveTo(50, 12)
        ..cubicTo(73, 12, 88, 28, 89, 52)
        ..cubicTo(90, 71, 84, 84, 71, 87)
        ..cubicTo(61, 90, 56, 85, 50, 86)
        ..cubicTo(44, 85, 39, 90, 29, 87)
        ..cubicTo(16, 84, 10, 71, 11, 52)
        ..cubicTo(12, 28, 27, 12, 50, 12)
        ..close();
    case 'radar':
      return Path()
        ..moveTo(50, 10)
        ..cubicTo(65, 10, 84, 23, 89, 37)
        ..cubicTo(93, 51, 85, 73, 74, 83)
        ..cubicTo(64, 91, 36, 91, 26, 83)
        ..cubicTo(15, 73, 7, 51, 11, 37)
        ..cubicTo(16, 23, 35, 10, 50, 10)
        ..close();
    case 'spark':
      return Path()
        ..moveTo(50, 9)
        ..cubicTo(60, 9, 65, 18, 73, 23)
        ..cubicTo(81, 28, 91, 36, 91, 50)
        ..cubicTo(91, 64, 81, 72, 73, 77)
        ..cubicTo(65, 82, 60, 91, 50, 91)
        ..cubicTo(40, 91, 35, 82, 27, 77)
        ..cubicTo(19, 72, 9, 64, 9, 50)
        ..cubicTo(9, 36, 19, 28, 27, 23)
        ..cubicTo(35, 18, 40, 9, 50, 9)
        ..close();
    case 'shield':
      return Path()
        ..moveTo(50, 11)
        ..cubicTo(72, 11, 88, 18, 89, 37)
        ..cubicTo(90, 58, 78, 79, 58, 89)
        ..cubicTo(53, 91, 47, 91, 42, 89)
        ..cubicTo(22, 79, 10, 58, 11, 37)
        ..cubicTo(12, 18, 28, 11, 50, 11)
        ..close();
    case 'sunbeam':
      return Path()
        ..moveTo(50, 10)
        ..cubicTo(61, 10, 66, 18, 74, 19)
        ..cubicTo(84, 20, 90, 30, 87, 41)
        ..cubicTo(93, 49, 91, 62, 82, 68)
        ..cubicTo(81, 79, 71, 87, 60, 85)
        ..cubicTo(54, 92, 46, 92, 40, 85)
        ..cubicTo(29, 87, 19, 79, 18, 68)
        ..cubicTo(9, 62, 7, 49, 13, 41)
        ..cubicTo(10, 30, 16, 20, 26, 19)
        ..cubicTo(34, 18, 39, 10, 50, 10)
        ..close();
    case 'openbot':
    default:
      return Path()
        ..moveTo(50, 10)
        ..cubicTo(78, 10, 90, 22, 90, 50)
        ..cubicTo(90, 78, 78, 90, 50, 90)
        ..cubicTo(22, 90, 10, 78, 10, 50)
        ..cubicTo(10, 22, 22, 10, 50, 10)
        ..close();
  }
}

/// Pure Flutter vector `CustomPainter` rendering a frameless velvety 3D jelly
/// slime in a normalized `0..100` coordinate space scaled by `size / 100`.
///
/// The slime body silhouette morphs directly by [shape] (`circle`, `squircle`,
/// `hex`, `badge`), while [character] (`openbot`..`sunbeam`) selects one of the
/// 14 expressive charcoal ink eye styles (or peaceful sleepy arcs when offline),
/// complete with pillowy radial shading, inner rim highlight, shape-matched
/// cushion specular, subtle ambient shadow, and living state motion.
class SlimeAvatarPainter extends CustomPainter {
  SlimeAvatarPainter({
    required this.character,
    this.shape = 'circle',
    required this.palette,
    this.slimeState = BotSlimeState.online,
    this.progress = 0.0,
    this.phaseOffset = 0.0,
    this.animate = true,
    this.animation,
  }) : super(repaint: animation);

  static const Color kEyeInk = Color(0xFF1C1726);
  static const Color kEyeInkSoft = Color(0xFF342B44);
  static const Color kRimShadow = Color(0xFF1A1228);

  final String character;
  final String shape;
  final BotAvatarColorSpec palette;
  final BotSlimeState slimeState;
  final double progress;
  final double phaseOffset;
  final bool animate;
  final Animation<double>? animation;

  /// Whether this painter is actively applying continuous animated transforms.
  bool get isAnimating => animate && (animation != null || progress != 0.0);

  /// Effective normalized cycle phase in `[0.0, 1.0)`.
  double get effectiveProgress {
    if (!animate) return 0.0;
    final base = animation?.value ?? progress;
    if (animation == null && progress == 0.0) return 0.0;
    final sum = base + phaseOffset;
    return sum - sum.floorToDouble();
  }

  /// Exposed for unit testing motion curves at any normalized phase `t`.
  static ({
    double bodyScaleX,
    double bodyScaleY,
    double bodySkewX,
    double bodyDy,
    double bodyRotate,
    double eyeScaleY,
    double eyeDx,
    double eyeDy,
  })
  computeMotionFrame({
    required BotSlimeState state,
    required double t,
    required bool animated,
  }) {
    if (!animated) {
      if (state == BotSlimeState.offline) {
        return (
          bodyScaleX: 1.032,
          bodyScaleY: 0.950,
          bodySkewX: 0.0,
          bodyDy: 1.4,
          bodyRotate: 0.0,
          eyeScaleY: 1.0,
          eyeDx: 0.0,
          eyeDy: 0.0,
        );
      }
      return (
        bodyScaleX: 1.0,
        bodyScaleY: 1.0,
        bodySkewX: 0.0,
        bodyDy: 0.0,
        bodyRotate: 0.0,
        eyeScaleY: 1.0,
        eyeDx: 0.0,
        eyeDy: 0.0,
      );
    }

    final phase = t - t.floorToDouble();
    final wave = math.sin(phase * 2.0 * math.pi);

    switch (state) {
      case BotSlimeState.busy:
        final wave2 = math.sin(phase * 4.0 * math.pi);
        return (
          bodyScaleX: 1.005 + 0.070 * wave,
          bodyScaleY: 0.995 - 0.080 * wave,
          bodySkewX: 0.0,
          bodyDy: -1.25 + 1.25 * wave,
          bodyRotate:
              (1.8 * math.pi / 180.0) *
              math.sin(phase * 2.0 * math.pi + math.pi / 2.0),
          eyeScaleY: 1.0,
          eyeDx: 2.6 * math.cos(phase * 2.0 * math.pi),
          eyeDy: -0.5 - 0.5 * wave2.abs(),
        );
      case BotSlimeState.offline:
        final s = 0.5 + 0.5 * wave;
        return (
          bodyScaleX: 1.020 + 0.025 * s,
          bodyScaleY: 0.960 - 0.020 * s,
          bodySkewX: 0.0,
          bodyDy: 1.0 + 0.8 * s,
          bodyRotate: 0.0,
          eyeScaleY: 1.0,
          eyeDx: 0.0,
          eyeDy: 0.35 * s,
        );
      case BotSlimeState.online:
        // Natural brief blink around t in [0.84, 0.92] (down to scaleY 0.08).
        var eyeScaleY = 1.0;
        if (phase >= 0.84 && phase <= 0.92) {
          final u = (phase - 0.84) / 0.08;
          final blinkFactor = math.sin(u * math.pi);
          eyeScaleY = 1.0 - 0.92 * blinkFactor;
        }
        // Subtle horizontal micro-glance in the middle of the online cycle.
        var eyeDx = 0.0;
        if (phase >= 0.25 && phase <= 0.65) {
          final u = (phase - 0.25) / 0.40;
          eyeDx = 1.5 * math.sin(u * 2.0 * math.pi);
        }
        return (
          bodyScaleX: 1.002 + 0.030 * wave,
          bodyScaleY: 1.000 - 0.030 * wave,
          bodySkewX: math.tan(1.1 * math.pi / 180.0) * wave,
          bodyDy: -0.5 + 0.5 * wave,
          bodyRotate: 0.0,
          eyeScaleY: eyeScaleY,
          eyeDx: eyeDx,
          eyeDy: 0.0,
        );
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final spec = findBotAvatarCharacter(character);
    final shapeSpec = findBotAvatarShape(shape);
    final bodyPath = buildSlimeBodyPathForShape(shapeSpec.id);
    final rawBounds = bodyPath.getBounds();
    final bodyBounds = rawBounds.isEmpty
        ? const Rect.fromLTWH(9, 9, 82, 82)
        : rawBounds;

    final scale = size.shortestSide / 100.0;
    final offsetX = (size.width - 100.0 * scale) / 2.0;
    final offsetY = (size.height - 100.0 * scale) / 2.0;

    final frame = computeMotionFrame(
      state: slimeState,
      t: effectiveProgress,
      animated: isAnimating,
    );

    canvas.save();
    canvas.translate(offsetX, offsetY);
    canvas.scale(scale, scale);

    // Apply living squash-and-stretch / bounce / sleep transform around cushion center.
    canvas.save();
    canvas.translate(50.0, 54.0 + frame.bodyDy);
    if (frame.bodyRotate != 0.0) {
      canvas.rotate(frame.bodyRotate);
    }
    if (frame.bodySkewX != 0.0) {
      canvas.skew(frame.bodySkewX, 0.0);
    }
    canvas.scale(frame.bodyScaleX, frame.bodyScaleY);
    canvas.translate(-50.0, -54.0);

    // 0. Subtle soft ambient drop shadow beneath the frameless slime silhouette
    //    (layered translucent offsets; zero heavy blur animation overhead).
    canvas.save();
    canvas.translate(0.0, 3.2);
    final outerShadowPaint = Paint()
      ..isAntiAlias = true
      ..style = PaintingStyle.fill
      ..color = kRimShadow.withValues(alpha: 0.11);
    canvas.drawPath(bodyPath, outerShadowPaint);
    canvas.restore();

    canvas.save();
    canvas.translate(0.0, 1.5);
    final innerShadowPaint = Paint()
      ..isAntiAlias = true
      ..style = PaintingStyle.fill
      ..color = kRimShadow.withValues(alpha: 0.09);
    canvas.drawPath(bodyPath, innerShadowPaint);
    canvas.restore();

    // 1. Pillowy 3D velvety radial gradient fill.
    final bodyPaint = Paint()
      ..isAntiAlias = true
      ..style = PaintingStyle.fill
      ..shader = RadialGradient(
        center: const Alignment(-0.30, -0.52),
        focal: const Alignment(-0.40, -0.64),
        radius: 1.05,
        stops: const [0.0, 0.52, 0.88, 1.0],
        colors: [
          palette.slimeTop,
          palette.slimeMid,
          palette.slimeDeep,
          palette.slimeRim,
        ],
      ).createShader(bodyBounds);
    canvas.drawPath(bodyPath, bodyPaint);

    // 2. Clipped inner rim stroke + soft top-left cushion highlight ellipse.
    canvas.save();
    canvas.clipPath(bodyPath);

    final rimPaint = Paint()
      ..isAntiAlias = true
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5.2
      ..shader = LinearGradient(
        begin: const Alignment(-0.70, -0.84),
        end: const Alignment(0.70, 0.84),
        stops: const [0.0, 0.45, 1.0],
        colors: [
          palette.slimeGlow.withValues(alpha: 0.68),
          palette.slimeTop.withValues(alpha: 0.06),
          kRimShadow.withValues(alpha: 0.20),
        ],
      ).createShader(bodyBounds);
    canvas.drawPath(bodyPath, rimPaint);

    // 3. Soft top-left cushion highlight ellipse matched to body shape.
    final hi = shapeSpec.highlight;
    canvas.save();
    canvas.translate(hi.cx, hi.cy);
    canvas.rotate(hi.rotationDeg * math.pi / 180.0);
    canvas.scale(hi.rx, hi.ry);
    const unitRect = Rect.fromLTRB(-1.0, -1.0, 1.0, 1.0);
    final hiPaint = Paint()
      ..isAntiAlias = true
      ..style = PaintingStyle.fill
      ..shader = RadialGradient(
        center: Alignment.center,
        radius: 0.5,
        stops: const [0.0, 0.55, 1.0],
        colors: [
          Colors.white.withValues(alpha: 0.34),
          Colors.white.withValues(alpha: 0.10),
          Colors.white.withValues(alpha: 0.0),
        ],
      ).createShader(unitRect);
    canvas.drawOval(unitRect, hiPaint);
    canvas.restore(); // highlight transform
    canvas.restore(); // body clip

    // Subtle hairline silhouette definition for crisp edges on light surfaces.
    final edgePaint = Paint()
      ..isAntiAlias = true
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = palette.slimeDeep.withValues(alpha: 0.22);
    canvas.drawPath(bodyPath, edgePaint);

    // 4. Minimal charcoal ink eyes (or peaceful closed arcs when offline).
    canvas.save();
    canvas.translate(50.0 + frame.eyeDx, 51.0 + frame.eyeDy);
    if (frame.eyeScaleY != 1.0) {
      canvas.scale(1.0, frame.eyeScaleY);
    }
    canvas.translate(-50.0, -51.0);
    if (slimeState == BotSlimeState.offline) {
      _paintOfflineEyes(canvas);
    } else {
      _paintStyleEyes(canvas, spec.eyeStyle);
    }
    canvas.restore(); // eyes transform

    canvas.restore(); // body transform
    canvas.restore(); // canvas 0..100 scale
  }

  void _paintOfflineEyes(Canvas canvas) {
    final paint = Paint()
      ..isAntiAlias = true
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5.2
      ..strokeCap = StrokeCap.round
      ..color = kEyeInk.withValues(alpha: 0.82);

    canvas.drawPath(_offlineLeftEyePath, paint);
    canvas.drawPath(_offlineRightEyePath, paint);
  }

  void _paintStyleEyes(Canvas canvas, SlimeEyeStyle style) {
    final fillPaint = Paint()
      ..isAntiAlias = true
      ..style = PaintingStyle.fill
      ..color = kEyeInk;

    switch (style) {
      case SlimeEyeStyle.scribble:
        final soft = Paint()
          ..isAntiAlias = true
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..strokeWidth = 6.2
          ..color = kEyeInkSoft.withValues(alpha: 0.55);
        final core = Paint()
          ..isAntiAlias = true
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..strokeWidth = 4.6
          ..color = kEyeInk;
        canvas.drawPath(_scribbleLeftPath, soft);
        canvas.drawPath(_scribbleLeftPath, core);
        canvas.drawPath(_scribbleRightPath, soft);
        canvas.drawPath(_scribbleRightPath, core);
      case SlimeEyeStyle.grokSlant:
        final edge = _softEdgePaint(1.5);
        canvas.drawPath(_grokSlantLeftPath, fillPaint);
        canvas.drawPath(_grokSlantLeftPath, edge);
        canvas.drawPath(_grokSlantRightPath, fillPaint);
        canvas.drawPath(_grokSlantRightPath, edge);
      case SlimeEyeStyle.brushCalm:
        final stroke = Paint()
          ..isAntiAlias = true
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 5.4
          ..color = kEyeInk;
        canvas.drawPath(_brushCalmLeftPath, stroke);
        canvas.drawPath(_brushCalmRightPath, stroke);
      case SlimeEyeStyle.softOval:
        final edge = _softEdgePaint(1.4);
        _drawRotatedOval(canvas, 34.5, 50, 7.2, 9.5, -7, fillPaint, edge);
        _drawRotatedOval(canvas, 65.5, 50, 7.2, 9.5, 7, fillPaint, edge);
      case SlimeEyeStyle.pillFocus:
        final edge = _softEdgePaint(1.2);
        final left = RRect.fromRectAndRadius(
          const Rect.fromLTWH(26.5, 43, 15, 12),
          const Radius.circular(6),
        );
        final right = RRect.fromRectAndRadius(
          const Rect.fromLTWH(58.5, 43, 15, 12),
          const Radius.circular(6),
        );
        canvas.drawRRect(left, fillPaint);
        canvas.drawRRect(left, edge);
        canvas.drawRRect(right, fillPaint);
        canvas.drawRRect(right, edge);
      case SlimeEyeStyle.twinScribble:
        final stroke = Paint()
          ..isAntiAlias = true
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..strokeWidth = 5.0
          ..color = kEyeInk;
        canvas.drawPath(_twinScribbleLeftPath, stroke);
        canvas.drawPath(_twinScribbleRightPath, stroke);
      case SlimeEyeStyle.swift:
        final edge = _softEdgePaint(1.2);
        _drawRotatedOval(canvas, 35.5, 53, 8.2, 5.6, 14, fillPaint, edge);
        _drawRotatedOval(canvas, 64.5, 53, 8.2, 5.6, -14, fillPaint, edge);
      case SlimeEyeStyle.zenRound:
        final edge = _softEdgePaint(1.4);
        canvas.drawCircle(const Offset(35, 52), 7.8, fillPaint);
        canvas.drawCircle(const Offset(35, 52), 7.8, edge);
        canvas.drawCircle(const Offset(65, 52), 7.8, fillPaint);
        canvas.drawCircle(const Offset(65, 52), 7.8, edge);
      case SlimeEyeStyle.cheeky:
        final scribbleStroke = Paint()
          ..isAntiAlias = true
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..strokeWidth = 5.0
          ..color = kEyeInk;
        final winkStroke = Paint()
          ..isAntiAlias = true
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 5.8
          ..color = kEyeInk;
        canvas.drawPath(_cheekyLeftPath, scribbleStroke);
        canvas.drawPath(_cheekyRightPath, winkStroke);
      case SlimeEyeStyle.tallOval:
        final edge = _softEdgePaint(1.3);
        final left = RRect.fromRectAndRadius(
          const Rect.fromLTWH(29, 40, 11.5, 19.5),
          const Radius.circular(5.75),
        );
        final right = RRect.fromRectAndRadius(
          const Rect.fromLTWH(59.5, 40, 11.5, 19.5),
          const Radius.circular(5.75),
        );
        canvas.drawRRect(left, fillPaint);
        canvas.drawRRect(left, edge);
        canvas.drawRRect(right, fillPaint);
        canvas.drawRRect(right, edge);
      case SlimeEyeStyle.scan:
        final edge = _softEdgePaint(1.3);
        canvas.drawCircle(const Offset(37, 49), 8.4, fillPaint);
        canvas.drawCircle(const Offset(37, 49), 8.4, edge);
        const rightOval = Rect.fromLTWH(67 - 6.2, 49 - 8.4, 12.4, 16.8);
        canvas.drawOval(rightOval, fillPaint);
        canvas.drawOval(rightOval, edge);
      case SlimeEyeStyle.sparkBrush:
        final edge = _softEdgePaint(1.2);
        canvas.drawPath(_sparkLeftPath, fillPaint);
        canvas.drawPath(_sparkLeftPath, edge);
        canvas.drawPath(_sparkRightPath, fillPaint);
        canvas.drawPath(_sparkRightPath, edge);
      case SlimeEyeStyle.steadyBar:
        final edge = _softEdgePaint(1.2);
        final left = RRect.fromRectAndRadius(
          const Rect.fromLTWH(25.5, 44, 17, 9.5),
          const Radius.circular(4.75),
        );
        final right = RRect.fromRectAndRadius(
          const Rect.fromLTWH(57.5, 44, 17, 9.5),
          const Radius.circular(4.75),
        );
        canvas.drawRRect(left, fillPaint);
        canvas.drawRRect(left, edge);
        canvas.drawRRect(right, fillPaint);
        canvas.drawRRect(right, edge);
      case SlimeEyeStyle.happyArc:
        final stroke = Paint()
          ..isAntiAlias = true
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 5.8
          ..color = kEyeInk;
        canvas.drawPath(_happyArcLeftPath, stroke);
        canvas.drawPath(_happyArcRightPath, stroke);
    }
  }

  Paint _softEdgePaint(double width) => Paint()
    ..isAntiAlias = true
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..color = kEyeInkSoft;

  void _drawRotatedOval(
    Canvas canvas,
    double cx,
    double cy,
    double rx,
    double ry,
    double angleDeg,
    Paint fill,
    Paint edge,
  ) {
    canvas.save();
    canvas.translate(cx, cy);
    canvas.rotate(angleDeg * math.pi / 180.0);
    final rect = Rect.fromCenter(
      center: Offset.zero,
      width: rx * 2.0,
      height: ry * 2.0,
    );
    canvas.drawOval(rect, fill);
    canvas.drawOval(rect, edge);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant SlimeAvatarPainter oldDelegate) =>
      oldDelegate.character != character ||
      oldDelegate.shape != shape ||
      oldDelegate.palette.id != palette.id ||
      oldDelegate.slimeState != slimeState ||
      oldDelegate.progress != progress ||
      oldDelegate.phaseOffset != phaseOffset ||
      oldDelegate.animate != animate ||
      oldDelegate.animation != animation;

  // Cached static eye paths in normalized 0..100 coordinates.
  static final Path _offlineLeftEyePath = Path()
    ..moveTo(27, 54)
    ..quadraticBezierTo(34.5, 61, 42, 54);
  static final Path _offlineRightEyePath = Path()
    ..moveTo(58, 54)
    ..quadraticBezierTo(65.5, 61, 73, 54);

  static final Path _scribbleLeftPath = Path()
    ..moveTo(25.5, 43.5)
    ..lineTo(35.5, 38.5)
    ..lineTo(24, 49.5)
    ..lineTo(40, 40.5)
    ..lineTo(25, 56)
    ..lineTo(42.5, 45.5)
    ..lineTo(28.5, 60.5)
    ..lineTo(43, 52)
    ..lineTo(35, 61.5);
  static final Path _scribbleRightPath = Path()
    ..moveTo(57.5, 43.5)
    ..lineTo(67.5, 38.5)
    ..lineTo(56, 49.5)
    ..lineTo(72, 40.5)
    ..lineTo(57, 56)
    ..lineTo(74.5, 45.5)
    ..lineTo(60.5, 60.5)
    ..lineTo(75, 52)
    ..lineTo(67, 61.5);

  static final Path _grokSlantLeftPath = Path()
    ..moveTo(25, 45)
    ..cubicTo(29, 42, 39, 45, 43, 51)
    ..cubicTo(44, 55, 39, 59, 33, 58)
    ..cubicTo(27, 57, 23, 50, 25, 45)
    ..close();
  static final Path _grokSlantRightPath = Path()
    ..moveTo(75, 45)
    ..cubicTo(71, 42, 61, 45, 57, 51)
    ..cubicTo(56, 55, 61, 59, 67, 58)
    ..cubicTo(73, 57, 77, 50, 75, 45)
    ..close();

  static final Path _brushCalmLeftPath = Path()
    ..moveTo(26, 52)
    ..cubicTo(29, 43, 39, 42, 42, 51)
    ..cubicTo(38, 48, 31, 49, 28, 54);
  static final Path _brushCalmRightPath = Path()
    ..moveTo(58, 51)
    ..cubicTo(61, 42, 71, 43, 74, 52)
    ..cubicTo(70, 49, 63, 48, 60, 54);

  static final Path _twinScribbleLeftPath = Path()
    ..moveTo(26, 47)
    ..lineTo(37, 43)
    ..lineTo(27, 53)
    ..lineTo(40, 49)
    ..lineTo(30, 58)
    ..lineTo(41, 55);
  static final Path _twinScribbleRightPath = Path()
    ..moveTo(59, 47)
    ..lineTo(70, 43)
    ..lineTo(60, 53)
    ..lineTo(73, 49)
    ..lineTo(63, 58)
    ..lineTo(74, 55);

  static final Path _cheekyLeftPath = Path()
    ..moveTo(26, 45)
    ..lineTo(38, 41)
    ..lineTo(27, 52)
    ..lineTo(40, 48)
    ..lineTo(30, 58)
    ..lineTo(39, 55);
  static final Path _cheekyRightPath = Path()
    ..moveTo(58, 52)
    ..quadraticBezierTo(66, 44, 74, 52);

  static final Path _sparkLeftPath = Path()
    ..moveTo(35, 41)
    ..cubicTo(38, 47, 41, 50, 43, 51)
    ..cubicTo(38, 53, 36, 56, 35, 60)
    ..cubicTo(34, 56, 31, 53, 27, 51)
    ..cubicTo(31, 50, 34, 47, 35, 41)
    ..close();
  static final Path _sparkRightPath = Path()
    ..moveTo(65, 41)
    ..cubicTo(68, 47, 71, 50, 73, 51)
    ..cubicTo(68, 53, 66, 56, 65, 60)
    ..cubicTo(64, 56, 61, 53, 57, 51)
    ..cubicTo(61, 50, 64, 47, 65, 41)
    ..close();

  static final Path _happyArcLeftPath = Path()
    ..moveTo(27, 53)
    ..quadraticBezierTo(34.5, 42, 42, 53);
  static final Path _happyArcRightPath = Path()
    ..moveTo(58, 53)
    ..quadraticBezierTo(65.5, 42, 73, 53);
}

/// Renders a bot peer's frameless floating 3D vector slime
/// (`SlimeAvatarPainter`) whose body outline morphs directly by `avatar.shape`
/// (`circle`, `squircle`, `hex`, `badge`), with GPU-smooth state-aware
/// breathing, blinking, busy bounce, and offline sleepy eyes.
class BotAvatarWidget extends StatefulWidget {
  const BotAvatarWidget({
    super.key,
    this.peer,
    this.characterOverride,
    this.shapeOverride,
    this.colorOverride,
    this.size = 42,
    this.isOffline = false,
    this.slimeState,
    this.animate = true,
    this.forceAnimateInTest = false,
    this.fallbackMonogram,
    this.semanticLabel,
    this.onTap,
  });

  final PeerInfo? peer;
  final String? characterOverride;
  final String? shapeOverride;
  final String? colorOverride;
  final double size;
  final bool isOffline;
  final BotSlimeState? slimeState;
  final bool animate;
  final bool forceAnimateInTest;
  final String? fallbackMonogram;
  final String? semanticLabel;
  final VoidCallback? onTap;

  @override
  State<BotAvatarWidget> createState() => _BotAvatarWidgetState();
}

class _BotAvatarWidgetState extends State<BotAvatarWidget>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  bool _tickerRunning = false;

  static Duration _durationFor(BotSlimeState state) {
    switch (state) {
      case BotSlimeState.busy:
        return const Duration(milliseconds: 1100);
      case BotSlimeState.offline:
        return const Duration(milliseconds: 6800);
      case BotSlimeState.online:
        return const Duration(milliseconds: 4400);
    }
  }

  BotSlimeState get _effectiveSlimeState {
    if (widget.slimeState != null) return widget.slimeState!;
    if (widget.isOffline) return BotSlimeState.offline;
    final p = widget.peer;
    if (p != null) {
      return resolveBotSlimeState(
        status: p.status,
        activity: p.activity,
        isBusy: p.isWorking,
      );
    }
    return BotSlimeState.online;
  }

  String _resolvedCharacter() {
    final resolved = widget.peer != null
        ? resolveBotAvatar(widget.peer!)
        : const ResolvedBotAvatar(
            character: 'openbot',
            shape: 'circle',
            color: 'coral',
            autoCharacter: 'openbot',
            autoColor: 'coral',
          );
    final rawChar = (widget.characterOverride ?? '').trim().toLowerCase();
    return kBotAvatarCharacterIds.contains(rawChar)
        ? rawChar
        : resolved.character;
  }

  double _phaseOffsetFor(String character) {
    final peerId = widget.peer?.id.trim() ?? '';
    final seed = peerId.isNotEmpty ? '$peerId:$character' : character;
    return (_fnv1aHash(seed) % 1000) / 1000.0;
  }

  bool _shouldRunContinuousTicker(BuildContext context) {
    if (!widget.animate) return false;
    if (MediaQuery.disableAnimationsOf(context)) return false;
    if (!widget.forceAnimateInTest &&
        WidgetsBinding.instance.runtimeType.toString().contains(
          'TestWidgetsFlutterBinding',
        )) {
      return false;
    }
    return true;
  }

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: _durationFor(_effectiveSlimeState),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant BotAvatarWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker();
  }

  void _syncTicker() {
    final desiredDuration = _durationFor(_effectiveSlimeState);
    final durationChanged = _controller.duration != desiredDuration;
    if (durationChanged) {
      _controller.duration = desiredDuration;
    }

    final shouldRun = _shouldRunContinuousTicker(context);
    if (shouldRun) {
      if (!_tickerRunning || durationChanged) {
        _tickerRunning = true;
        _controller.repeat();
      }
    } else if (_tickerRunning || _controller.isAnimating) {
      _tickerRunning = false;
      _controller.stop();
      _controller.value = 0.0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final resolved = widget.peer != null
        ? resolveBotAvatar(widget.peer!)
        : const ResolvedBotAvatar(
            character: 'openbot',
            shape: 'circle',
            color: 'coral',
            autoCharacter: 'openbot',
            autoColor: 'coral',
          );

    final rawShape = (widget.shapeOverride ?? '').trim().toLowerCase();
    final rawColor = (widget.colorOverride ?? '').trim().toLowerCase();

    final character = _resolvedCharacter();
    final shape = kBotAvatarShapeIds.contains(rawShape)
        ? rawShape
        : resolved.shape;
    final colorId = kBotAvatarColorIds.contains(rawColor)
        ? rawColor
        : resolved.color;

    final palette = findBotAvatarColor(colorId);
    final slimeState = _effectiveSlimeState;
    final effectiveOffline =
        widget.isOffline || slimeState == BotSlimeState.offline;
    final shouldAnimate = _shouldRunContinuousTicker(context);
    final phaseOffset = _phaseOffsetFor(character);

    Widget visual = SizedBox(
      width: widget.size,
      height: widget.size,
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.square(widget.size),
          painter: SlimeAvatarPainter(
            character: character,
            shape: shape,
            palette: palette,
            slimeState: slimeState,
            phaseOffset: phaseOffset,
            animate: shouldAnimate,
            animation: shouldAnimate ? _controller : null,
          ),
        ),
      ),
    );

    if (effectiveOffline) {
      visual = Opacity(opacity: widget.isOffline ? 0.76 : 0.84, child: visual);
    }

    if (widget.onTap != null) {
      return Semantics(
        button: true,
        label: widget.semanticLabel ?? widget.peer?.label ?? character,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: widget.onTap,
            customBorder: const CircleBorder(),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              child: Center(child: visual),
            ),
          ),
        ),
      );
    }

    if (widget.semanticLabel != null &&
        widget.semanticLabel!.trim().isNotEmpty) {
      return Semantics(
        image: true,
        label: widget.semanticLabel,
        child: visual,
      );
    }
    return visual;
  }
}

/// Opens a modal bottom sheet allowing the user to customize a bot's avatar
/// across all 14 living slime characters (plus Auto), 4 shapes, and 8 color
/// palettes, with a live 3-state expression preview (`Online` / `Busy` /
/// `Sleep`).
Future<bool> showBotAvatarPickerSheet(
  BuildContext context,
  HubController controller,
  PeerInfo peer,
) async {
  final res = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _BotAvatarPickerSheet(controller: controller, peer: peer),
  );
  return res == true;
}

class _BotAvatarPickerSheet extends StatefulWidget {
  const _BotAvatarPickerSheet({required this.controller, required this.peer});

  final HubController controller;
  final PeerInfo peer;

  @override
  State<_BotAvatarPickerSheet> createState() => _BotAvatarPickerSheetState();
}

class _BotAvatarPickerSheetState extends State<_BotAvatarPickerSheet> {
  final math.Random _random = math.Random();
  late String _character;
  late String _shape;
  late String _color;
  late BotSlimeState _previewState;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final rawChar = widget.peer.avatarCharacter.trim().toLowerCase();
    final rawShape = widget.peer.avatarShape.trim().toLowerCase();
    final rawColor = widget.peer.avatarColor.trim().toLowerCase();
    _character = kBotAvatarCharacterIds.contains(rawChar) ? rawChar : '';
    _shape = kBotAvatarShapeIds.contains(rawShape) ? rawShape : '';
    _color = kBotAvatarColorIds.contains(rawColor) ? rawColor : '';
    _previewState = resolveBotSlimeState(
      status: widget.peer.status,
      activity: widget.peer.activity,
      isBusy: widget.peer.isWorking,
    );
  }

  ResolvedBotAvatar get _previewResolved {
    return resolveBotAvatar(
      widget.peer.copyWith(
        avatarCharacter: _character,
        avatarShape: _shape,
        avatarColor: _color,
      ),
    );
  }

  void _randomize() {
    setState(() {
      _error = null;
      _character =
          kBotAvatarCharacters[_random.nextInt(kBotAvatarCharacters.length)].id;
      _shape = kBotAvatarShapes[_random.nextInt(kBotAvatarShapes.length)].id;
      _color = kBotAvatarColors[_random.nextInt(kBotAvatarColors.length)].id;
    });
  }

  void _resetToAuto() {
    setState(() {
      _error = null;
      _character = '';
      _shape = '';
      _color = '';
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    final s = AppStrings.of(context, widget.controller);
    setState(() {
      _saving = true;
      _error = null;
    });
    final ok = await widget.controller.updatePeerAvatar(
      widget.peer.id,
      character: _character,
      shape: _shape,
      color: _color,
    );
    if (!mounted) return;
    if (!ok) {
      setState(() {
        _saving = false;
        _error = s.t(
          '아바타를 저장하지 못했습니다. 허브 연결 상태를 확인해 주세요.',
          'Failed to save avatar. Please check hub connectivity.',
        );
      });
      return;
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(
            (_character.isEmpty && _shape.isEmpty && _color.isEmpty)
                ? s.t(
                    "'${widget.peer.label}' 아바타를 자동 기본값으로 변경했습니다.",
                    "Reset '${widget.peer.label}' avatar to automatic.",
                  )
                : s.t(
                    "'${widget.peer.label}' 아바타를 저장했습니다.",
                    "Saved avatar for '${widget.peer.label}'.",
                  ),
          ),
        ),
      );
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final mutedFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;
    final borderCol = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    final cardBg = isDark ? AppColors.darkCard : AppColors.lightCard;
    final preview = _previewResolved;
    final effectiveShape = _shape.isEmpty ? preview.shape : _shape;
    final effectiveColor = _color.isEmpty ? preview.color : _color;
    final maxH = MediaQuery.of(context).size.height * 0.86;
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);

    final summaryText =
        '${findBotAvatarCharacter(preview.character).label(s)} · '
        '${findBotAvatarShape(effectiveShape).label(s)} · '
        '${findBotAvatarColor(effectiveColor).label(s)}';

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxH),
      child: Column(
        key: const ValueKey('bot-avatar-picker-sheet'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 6),
            child: Row(
              children: [
                Icon(Icons.palette_outlined, color: accentFg, size: 22),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    s.t(
                      '${widget.peer.label} 아바타 꾸미기',
                      'Customize ${widget.peer.label} Avatar',
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  label: s.t('닫기', 'Close'),
                  child: IconButton(
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    tooltip: s.t('닫기', 'Close'),
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.of(context).pop(false),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
            child: Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(color: borderCol),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      BotAvatarWidget(
                        key: const ValueKey('bot-avatar-live-preview'),
                        peer: widget.peer,
                        characterOverride: preview.character,
                        shapeOverride: effectiveShape,
                        colorOverride: effectiveColor,
                        slimeState: _previewState,
                        size: 76,
                        semanticLabel: s.t(
                          '선택된 아바타 미리보기: $summaryText',
                          'Selected avatar preview: $summaryText',
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              widget.peer.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              summaryText,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: mutedFg),
                            ),
                            const SizedBox(height: 8),
                            Semantics(
                              button: true,
                              label: s.t('랜덤 아바타 조합', 'Randomize avatar'),
                              child: OutlinedButton(
                                key: const ValueKey('bot-avatar-random-btn'),
                                style: OutlinedButton.styleFrom(
                                  minimumSize: const Size(48, 48),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                  ),
                                  visualDensity: VisualDensity.standard,
                                ),
                                onPressed: _saving ? null : _randomize,
                                child: Text(
                                  s.t('🎲 랜덤', '🎲 Random'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    key: const ValueKey('bot-avatar-state-preview-row'),
                    children: [
                      Expanded(
                        child: _buildPreviewStateChip(
                          context: context,
                          s: s,
                          state: BotSlimeState.online,
                          label: s.t('온라인', 'Online'),
                          dotColor: isDark
                              ? AppColors.emerald
                              : AppColors.emeraldLightText,
                          accentFg: accentFg,
                          borderCol: borderCol,
                          isDark: isDark,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _buildPreviewStateChip(
                          context: context,
                          s: s,
                          state: BotSlimeState.busy,
                          label: s.t('작업중', 'Busy'),
                          dotColor: isDark
                              ? AppColors.cyan
                              : AppColors.cyanLightText,
                          accentFg: accentFg,
                          borderCol: borderCol,
                          isDark: isDark,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _buildPreviewStateChip(
                          context: context,
                          s: s,
                          state: BotSlimeState.offline,
                          label: s.t('수면', 'Sleep'),
                          dotColor: mutedFg,
                          accentFg: accentFg,
                          borderCol: borderCol,
                          isDark: isDark,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (_error != null)
            Container(
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppColors.rose.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(AppRadius.sm),
                border: Border.all(
                  color: AppColors.rose.withValues(alpha: 0.45),
                ),
              ),
              child: Text(
                _error!,
                style: TextStyle(
                  fontSize: 12,
                  color: isDark ? AppColors.rose : AppColors.roseLightText,
                ),
              ),
            ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    s.t('캐릭터 (14종)', 'Character (14)'),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final cols = (constraints.maxWidth / 86).floor().clamp(
                        3,
                        5,
                      );
                      final tileExtent = textScale > 1.15 ? 92.0 : 80.0;
                      return GridView.builder(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        itemCount: kBotAvatarCharacters.length + 1,
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: cols,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                          mainAxisExtent: tileExtent,
                        ),
                        itemBuilder: (context, index) {
                          final isAutoTile = index == 0;
                          final charSpec = isAutoTile
                              ? findBotAvatarCharacter(preview.autoCharacter)
                              : kBotAvatarCharacters[index - 1];
                          final selected = isAutoTile
                              ? _character.isEmpty
                              : _character == charSpec.id;
                          final label = isAutoTile
                              ? s.t('자동', 'Auto')
                              : charSpec.label(s);
                          final tileKey = isAutoTile
                              ? const ValueKey('bot-avatar-char-auto')
                              : ValueKey('bot-avatar-char-${charSpec.id}');

                          return Semantics(
                            button: true,
                            selected: selected,
                            label: isAutoTile
                                ? s.t(
                                    '자동 캐릭터 (${charSpec.label(s)})',
                                    'Auto character (${charSpec.label(s)})',
                                  )
                                : charSpec.label(s),
                            child: Material(
                              color: selected
                                  ? accentFg.withValues(
                                      alpha: isDark ? 0.18 : 0.12,
                                    )
                                  : cardBg,
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              child: InkWell(
                                key: tileKey,
                                borderRadius: BorderRadius.circular(
                                  AppRadius.sm,
                                ),
                                onTap: _saving
                                    ? null
                                    : () => setState(() {
                                        _error = null;
                                        _character = isAutoTile
                                            ? ''
                                            : charSpec.id;
                                      }),
                                child: Container(
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(
                                      AppRadius.sm,
                                    ),
                                    border: Border.all(
                                      color: selected ? accentFg : borderCol,
                                      width: selected ? 2.0 : 1.0,
                                    ),
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 6,
                                  ),
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      if (isAutoTile)
                                        Stack(
                                          clipBehavior: Clip.none,
                                          children: [
                                            BotAvatarWidget(
                                              peer: widget.peer,
                                              characterOverride:
                                                  preview.autoCharacter,
                                              shapeOverride: effectiveShape,
                                              colorOverride: effectiveColor,
                                              slimeState: _previewState,
                                              size: 38,
                                            ),
                                            Positioned(
                                              right: -3,
                                              bottom: -3,
                                              child: Container(
                                                padding: const EdgeInsets.all(
                                                  2,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: isDark
                                                      ? AppColors.darkBg
                                                      : Colors.white,
                                                  shape: BoxShape.circle,
                                                  border: Border.all(
                                                    color: accentFg,
                                                    width: 1.2,
                                                  ),
                                                ),
                                                child: Icon(
                                                  Icons.auto_awesome_rounded,
                                                  size: 11,
                                                  color: accentFg,
                                                ),
                                              ),
                                            ),
                                          ],
                                        )
                                      else
                                        BotAvatarWidget(
                                          peer: widget.peer,
                                          characterOverride: charSpec.id,
                                          shapeOverride: effectiveShape,
                                          colorOverride: effectiveColor,
                                          slimeState: _previewState,
                                          size: 38,
                                        ),
                                      const SizedBox(height: 4),
                                      Text(
                                        label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: selected
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                          color: selected
                                              ? accentFg
                                              : cs.onSurface,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      );
                    },
                  ),
                  const SizedBox(height: 16),
                  Text(
                    s.t('모양 (4종)', 'Shape (4)'),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final shapeSpec in kBotAvatarShapes)
                        _buildShapeChip(
                          context: context,
                          s: s,
                          shapeSpec: shapeSpec,
                          previewCharacter: preview.character,
                          previewColor: effectiveColor,
                          selected: effectiveShape == shapeSpec.id,
                          accentFg: accentFg,
                          borderCol: borderCol,
                          cardBg: cardBg,
                          isDark: isDark,
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Text(
                    s.t('색상 (8종)', 'Color (8)'),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final colorSpec in kBotAvatarColors)
                        _buildColorSwatch(
                          context: context,
                          s: s,
                          colorSpec: colorSpec,
                          selected: effectiveColor == colorSpec.id,
                          isDark: isDark,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const Divider(height: 1),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: Row(
                children: [
                  Semantics(
                    button: true,
                    label: s.t('자동 기본값으로 초기화', 'Reset to auto defaults'),
                    child: OutlinedButton(
                      key: const ValueKey('bot-avatar-reset-btn'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                      ),
                      onPressed: _saving ? null : _resetToAuto,
                      child: Text(
                        s.t('기본값', 'Auto'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Semantics(
                      button: true,
                      label: s.t('아바타 저장', 'Save avatar'),
                      child: FilledButton(
                        key: const ValueKey('bot-avatar-save-btn'),
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(48, 48),
                        ),
                        onPressed: _saving ? null : _save,
                        child: _saving
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : Text(
                                s.t('저장', 'Save'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewStateChip({
    required BuildContext context,
    required AppStrings s,
    required BotSlimeState state,
    required String label,
    required Color dotColor,
    required Color accentFg,
    required Color borderCol,
    required bool isDark,
  }) {
    final cs = Theme.of(context).colorScheme;
    final selected = _previewState == state;
    final bg = selected
        ? accentFg.withValues(alpha: isDark ? 0.22 : 0.14)
        : (isDark ? AppColors.darkBg : Colors.white).withValues(alpha: 0.65);

    return Semantics(
      button: true,
      selected: selected,
      label: s.t('표정 미리보기: $label', 'Preview state: $label'),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          key: ValueKey('bot-avatar-preview-state-${state.name}'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: _saving
              ? null
              : () => setState(() {
                  _previewState = state;
                }),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                border: Border.all(
                  color: selected ? accentFg : borderCol,
                  width: selected ? 1.8 : 1.0,
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: dotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: selected ? accentFg : cs.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildShapeChip({
    required BuildContext context,
    required AppStrings s,
    required BotAvatarShapeSpec shapeSpec,
    required String previewCharacter,
    required String previewColor,
    required bool selected,
    required Color accentFg,
    required Color borderCol,
    required Color cardBg,
    required bool isDark,
  }) {
    final cs = Theme.of(context).colorScheme;
    final label = shapeSpec.label(s);
    return Semantics(
      button: true,
      selected: selected,
      label: s.t('모양: $label', 'Shape: $label'),
      child: Material(
        color: selected
            ? accentFg.withValues(alpha: isDark ? 0.20 : 0.12)
            : cardBg,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          key: ValueKey('bot-avatar-shape-${shapeSpec.id}'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: _saving
              ? null
              : () => setState(() {
                  _error = null;
                  _shape = shapeSpec.id;
                }),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 68, minHeight: 48),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                border: Border.all(
                  color: selected ? accentFg : borderCol,
                  width: selected ? 2.0 : 1.0,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  BotAvatarWidget(
                    key: ValueKey('bot-avatar-shape-preview-${shapeSpec.id}'),
                    characterOverride: previewCharacter,
                    shapeOverride: shapeSpec.id,
                    colorOverride: previewColor,
                    slimeState: BotSlimeState.online,
                    size: 22,
                    animate: false,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? accentFg : cs.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildColorSwatch({
    required BuildContext context,
    required AppStrings s,
    required BotAvatarColorSpec colorSpec,
    required bool selected,
    required bool isDark,
  }) {
    final brightness = isDark ? Brightness.dark : Brightness.light;
    final bg = colorSpec.bgFor(brightness);
    final fg = colorSpec.fgFor(brightness);
    final ring = colorSpec.ringFor(brightness);
    final label = colorSpec.label(s);

    return Semantics(
      button: true,
      selected: selected,
      label: s.t('색상: $label', 'Color: $label'),
      child: Tooltip(
        message: label,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: ValueKey('bot-avatar-color-${colorSpec.id}'),
            borderRadius: BorderRadius.circular(24),
            onTap: _saving
                ? null
                : () => setState(() {
                    _error = null;
                    _color = colorSpec.id;
                  }),
            child: SizedBox(
              width: 48,
              height: 48,
              child: Center(
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: bg,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: ring,
                      width: selected ? 3.2 : 2.0,
                    ),
                    boxShadow: selected
                        ? [
                            BoxShadow(
                              color: ring.withValues(alpha: 0.45),
                              blurRadius: 6,
                            ),
                          ]
                        : const [],
                  ),
                  alignment: Alignment.center,
                  child: selected
                      ? Icon(Icons.check_rounded, size: 18, color: fg)
                      : Container(
                          width: 18,
                          height: 18,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: RadialGradient(
                              center: const Alignment(-0.3, -0.4),
                              colors: [
                                colorSpec.slimeTop,
                                colorSpec.slimeMid,
                                colorSpec.slimeDeep,
                              ],
                              stops: const [0.0, 0.55, 1.0],
                            ),
                          ),
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
