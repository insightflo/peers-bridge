import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';

/// Metadata for one of the 14 canonical bot avatar characters.
class BotAvatarCharacterSpec {
  const BotAvatarCharacterSpec({
    required this.id,
    required this.nameKo,
    required this.nameEn,
  });

  final String id;
  final String nameKo;
  final String nameEn;

  String get assetPath => 'assets/bot-avatars/$id.png';

  String label(AppStrings s) => s.isEnglish ? nameEn : nameKo;
}

/// Metadata for one of the 4 canonical bot avatar shapes.
class BotAvatarShapeSpec {
  const BotAvatarShapeSpec({
    required this.id,
    required this.nameKo,
    required this.nameEn,
  });

  final String id;
  final String nameKo;
  final String nameEn;

  String label(AppStrings s) => s.isEnglish ? nameEn : nameKo;
}

/// Metadata for one of the 8 canonical bot avatar color palettes (WCAG AA tuned
/// for both dark and light surfaces, matching Broker & Web dashboard).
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

  String label(AppStrings s) => s.isEnglish ? nameEn : nameKo;

  Color bgFor(Brightness brightness) =>
      brightness == Brightness.dark ? darkBg : lightBg;

  Color fgFor(Brightness brightness) =>
      brightness == Brightness.dark ? darkFg : lightFg;

  Color ringFor(Brightness brightness) =>
      brightness == Brightness.dark ? darkRing : lightRing;
}

/// Canonical 14 bot characters (synced with Broker & Web).
const List<BotAvatarCharacterSpec> kBotAvatarCharacters = [
  BotAvatarCharacterSpec(id: 'openbot', nameKo: 'OpenBot', nameEn: 'OpenBot'),
  BotAvatarCharacterSpec(id: 'grokbot', nameKo: 'GrokBot', nameEn: 'GrokBot'),
  BotAvatarCharacterSpec(id: 'muse', nameKo: 'Muse', nameEn: 'Muse'),
  BotAvatarCharacterSpec(id: 'claude', nameKo: 'Claude', nameEn: 'Claude'),
  BotAvatarCharacterSpec(id: 'codex', nameKo: 'Codex', nameEn: 'Codex'),
  BotAvatarCharacterSpec(id: 'herdr', nameKo: 'Herdr', nameEn: 'Herdr'),
  BotAvatarCharacterSpec(id: 'hermes', nameKo: 'Hermes', nameEn: 'Hermes'),
  BotAvatarCharacterSpec(id: 'nous', nameKo: 'Nous', nameEn: 'Nous'),
  BotAvatarCharacterSpec(id: 'pickle', nameKo: 'Pickle', nameEn: 'Pickle'),
  BotAvatarCharacterSpec(id: 'bui', nameKo: 'Bui', nameEn: 'Bui'),
  BotAvatarCharacterSpec(id: 'radar', nameKo: 'Radar', nameEn: 'Radar'),
  BotAvatarCharacterSpec(id: 'spark', nameKo: 'Spark', nameEn: 'Spark'),
  BotAvatarCharacterSpec(id: 'shield', nameKo: 'Shield', nameEn: 'Shield'),
  BotAvatarCharacterSpec(id: 'sunbeam', nameKo: 'Sunbeam', nameEn: 'Sunbeam'),
];

/// Canonical 4 bot avatar shapes (synced with Broker & Web).
const List<BotAvatarShapeSpec> kBotAvatarShapes = [
  BotAvatarShapeSpec(id: 'circle', nameKo: '원형', nameEn: 'Circle'),
  BotAvatarShapeSpec(id: 'squircle', nameKo: '스쿼클', nameEn: 'Squircle'),
  BotAvatarShapeSpec(id: 'hex', nameKo: '육각형', nameEn: 'Hex'),
  BotAvatarShapeSpec(id: 'badge', nameKo: '배지', nameEn: 'Badge'),
];

/// Canonical 8 bot avatar color palettes (synced with Broker & Web).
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

Path _buildAvatarShapePath(String shape, Size size, {double inset = 0}) {
  final w = size.width;
  final h = size.height;
  final rect = Rect.fromLTWH(
    inset,
    inset,
    math.max(0, w - inset * 2),
    math.max(0, h - inset * 2),
  );
  switch (shape) {
    case 'squircle':
      final radius = Radius.circular(rect.shortestSide * 0.28);
      return Path()..addRRect(RRect.fromRectAndRadius(rect, radius));
    case 'hex':
      final rw = rect.width;
      final rh = rect.height;
      final ox = rect.left;
      final oy = rect.top;
      return Path()
        ..moveTo(ox + rw * 0.50, oy + rh * 0.02)
        ..lineTo(ox + rw * 0.95, oy + rh * 0.26)
        ..lineTo(ox + rw * 0.95, oy + rh * 0.74)
        ..lineTo(ox + rw * 0.50, oy + rh * 0.98)
        ..lineTo(ox + rw * 0.05, oy + rh * 0.74)
        ..lineTo(ox + rw * 0.05, oy + rh * 0.26)
        ..close();
    case 'badge':
      return Path()
        ..addRRect(
          RRect.fromRectAndCorners(
            rect,
            topLeft: Radius.elliptical(rect.width * 0.44, rect.height * 0.36),
            topRight: Radius.elliptical(rect.width * 0.44, rect.height * 0.36),
            bottomLeft: Radius.elliptical(
              rect.width * 0.50,
              rect.height * 0.64,
            ),
            bottomRight: Radius.elliptical(
              rect.width * 0.50,
              rect.height * 0.64,
            ),
          ),
        );
    case 'circle':
    default:
      return Path()..addOval(rect);
  }
}

class _BotAvatarShapeClipper extends CustomClipper<Path> {
  const _BotAvatarShapeClipper(this.shape);

  final String shape;

  @override
  Path getClip(Size size) => _buildAvatarShapePath(shape, size);

  @override
  bool shouldReclip(covariant _BotAvatarShapeClipper oldClipper) =>
      oldClipper.shape != shape;
}

class _BotAvatarRingPainter extends CustomPainter {
  const _BotAvatarRingPainter({
    required this.shape,
    required this.color,
    required this.strokeWidth,
  });

  final String shape;
  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final path = _buildAvatarShapePath(shape, size, inset: strokeWidth / 2);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _BotAvatarRingPainter oldDelegate) =>
      oldDelegate.shape != shape ||
      oldDelegate.color != color ||
      oldDelegate.strokeWidth != strokeWidth;
}

String _monogramFor(String raw) {
  final clean = raw.trim();
  if (clean.isEmpty) return '?';
  final chars = clean.characters.toList();
  if (chars.length == 1) return chars.first.toUpperCase();
  final parts = clean
      .split(RegExp(r'[\s_\-]+'))
      .where((p) => p.isNotEmpty)
      .toList();
  if (parts.length >= 2) {
    return '${parts[0].characters.first}${parts[1].characters.first}'
        .toUpperCase();
  }
  return clean.characters.take(2).toString().toUpperCase();
}

/// Renders a bot peer's bundled character PNG inside its chosen shape & color
/// backdrop/ring, with graceful fallback to a high-contrast monogram if asset
/// loading fails.
class BotAvatarWidget extends StatelessWidget {
  const BotAvatarWidget({
    super.key,
    this.peer,
    this.characterOverride,
    this.shapeOverride,
    this.colorOverride,
    this.size = 42,
    this.isOffline = false,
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
  final String? fallbackMonogram;
  final String? semanticLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    final resolved = peer != null
        ? resolveBotAvatar(peer!)
        : const ResolvedBotAvatar(
            character: 'openbot',
            shape: 'circle',
            color: 'coral',
            autoCharacter: 'openbot',
            autoColor: 'coral',
          );

    final rawChar = (characterOverride ?? '').trim().toLowerCase();
    final rawShape = (shapeOverride ?? '').trim().toLowerCase();
    final rawColor = (colorOverride ?? '').trim().toLowerCase();

    final character = kBotAvatarCharacterIds.contains(rawChar)
        ? rawChar
        : resolved.character;
    final shape = kBotAvatarShapeIds.contains(rawShape)
        ? rawShape
        : resolved.shape;
    final colorId = kBotAvatarColorIds.contains(rawColor)
        ? rawColor
        : resolved.color;

    final palette = findBotAvatarColor(colorId);
    final bgColor = palette.bgFor(brightness);
    final fgColor = palette.fgFor(brightness);
    final ringColor = isOffline
        ? palette.ringFor(brightness).withValues(alpha: 0.45)
        : palette.ringFor(brightness);
    final strokeWidth = size >= 64
        ? 2.6
        : size >= 40
        ? 2.0
        : 1.5;
    final innerPad = size * 0.11;
    final monogram =
        fallbackMonogram ?? _monogramFor(peer?.label ?? character);

    final innerContent = Container(
      width: size,
      height: size,
      color: bgColor,
      padding: EdgeInsets.all(innerPad),
      alignment: Alignment.center,
      child: Image.asset(
        'assets/bot-avatars/$character.png',
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
        errorBuilder: (_, _, _) => Text(
          monogram,
          maxLines: 1,
          style: TextStyle(
            color: fgColor,
            fontSize: (size * 0.34).clamp(10.0, 26.0),
            fontWeight: FontWeight.w700,
            letterSpacing: -0.3,
          ),
        ),
      ),
    );

    Widget clipped;
    switch (shape) {
      case 'circle':
        clipped = ClipOval(child: innerContent);
      case 'squircle':
        clipped = ClipRRect(
          borderRadius: BorderRadius.circular(size * 0.28),
          child: innerContent,
        );
      case 'hex':
      case 'badge':
      default:
        clipped = ClipPath(
          clipper: _BotAvatarShapeClipper(shape),
          child: innerContent,
        );
    }

    Widget visual = SizedBox(
      width: size,
      height: size,
      child: Stack(
        fit: StackFit.expand,
        children: [
          clipped,
          IgnorePointer(
            child: CustomPaint(
              painter: _BotAvatarRingPainter(
                shape: shape,
                color: ringColor,
                strokeWidth: strokeWidth,
              ),
            ),
          ),
        ],
      ),
    );

    if (isOffline) {
      visual = Opacity(opacity: 0.68, child: visual);
    }

    if (onTap != null) {
      return Semantics(
        button: true,
        label: semanticLabel ?? peer?.label ?? character,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            customBorder: const CircleBorder(),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              child: Center(child: visual),
            ),
          ),
        ),
      );
    }

    if (semanticLabel != null && semanticLabel!.trim().isNotEmpty) {
      return Semantics(image: true, label: semanticLabel, child: visual);
    }
    return visual;
  }
}

/// Opens a modal bottom sheet allowing the user to customize a bot's avatar
/// across all 14 characters (plus Auto), 4 shapes, and 8 color palettes.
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
  }

  ResolvedBotAvatar get _previewResolved {
    final base = resolveBotAvatar(
      widget.peer.copyWith(
        avatarCharacter: _character,
        avatarShape: _shape,
        avatarColor: _color,
      ),
    );
    return base;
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
            padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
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
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(color: borderCol),
              ),
              child: Row(
                children: [
                  BotAvatarWidget(
                    key: const ValueKey('bot-avatar-live-preview'),
                    peer: widget.peer,
                    characterOverride: preview.character,
                    shapeOverride: effectiveShape,
                    colorOverride: effectiveColor,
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

  Widget _buildShapeChip({
    required BuildContext context,
    required AppStrings s,
    required BotAvatarShapeSpec shapeSpec,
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
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CustomPaint(
                      painter: _BotAvatarRingPainter(
                        shape: shapeSpec.id,
                        color: selected
                            ? accentFg
                            : cs.onSurface.withValues(alpha: 0.7),
                        strokeWidth: 1.8,
                      ),
                    ),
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
                          width: 12,
                          height: 12,
                          decoration: BoxDecoration(
                            color: ring,
                            shape: BoxShape.circle,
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
