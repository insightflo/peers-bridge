import 'dart:math' as math;
import 'package:flutter/material.dart';

/// Core Kubai `line-duo` icon set shared across the Flutter mobile app.
///
/// Mirrors the web dashboard's clean-room two-layer duotone SVG icon language
/// using pure Dart [CustomPainter] with zero external package dependencies.
enum KubaiIconName {
  chat,
  board,
  bot,
  hub,
  today,
  bolt,
  bell,
  bellOff,
  search,
  refresh,
  plus,
  star,
  tune,
  trash,
  pause,
  zap,
  history,
  plug,
  mic,
  phone,
  key,
  globe,
  download,
  upload,
  filter,
  export,
  calendar,
  list,
  check,
  eye,
  flame,
  pin,
  edit,
  palette,
  people,
  sound,
  more,
  qr,
  shield,
  laptop,
  cloud,
  smartphone,
  // Auxiliary icons used across menus, sheets, and playback states.
  soundOff,
  play,
  folder,
  chevron,
  warning,
}

/// Pure-Dart two-layer Kubai duotone icon (`0.14` / active `0.22` translucent
/// fill + crisp `1.85` rounded-cap outline stroke).
///
/// Respects [MediaQuery.disableAnimationsOf] for its subtle active-state scale
/// feedback (`<= 140ms`) and optionally hosts a transparent [ExcludeSemantics]
/// [compatIcon] layer underneath when legacy widget tests locate controls via
/// `find.byIcon(...)`.
class KubaiDuoIcon extends StatelessWidget {
  const KubaiDuoIcon(
    this.name, {
    super.key,
    this.size = 20,
    this.color,
    this.active = false,
    this.strokeWidth = 1.85,
    this.semanticLabel,
    this.compatIcon,
  });

  final KubaiIconName name;
  final double size;
  final Color? color;
  final bool active;
  final double strokeWidth;
  final String? semanticLabel;

  /// Optional transparent legacy [IconData] placed behind the vector painter
  /// with [ExcludeSemantics] so existing widget tests using `find.byIcon(...)`
  /// continue to match without affecting rendering or screen readers.
  final IconData? compatIcon;

  @override
  Widget build(BuildContext context) {
    final effectiveColor =
        color ??
        IconTheme.of(context).color ??
        Theme.of(context).colorScheme.onSurface;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final fillAlpha = active ? 0.22 : 0.14;

    Widget painted = CustomPaint(
      size: Size.square(size),
      painter: KubaiDuoIconPainter(
        name: name,
        color: effectiveColor,
        fillAlpha: fillAlpha,
        strokeWidth: strokeWidth,
      ),
    );

    if (!disableAnimations) {
      painted = AnimatedScale(
        scale: active ? 1.04 : 1.0,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        child: painted,
      );
    }

    Widget content = SizedBox.square(
      dimension: size,
      child: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          IgnorePointer(
            ignoring: compatIcon != null,
            child: RepaintBoundary(child: painted),
          ),
          if (compatIcon != null)
            ExcludeSemantics(
              child: Icon(
                compatIcon,
                size: size,
                color: Colors.transparent,
              ),
            ),
        ],
      ),
    );

    if (semanticLabel != null && semanticLabel!.isNotEmpty) {
      return Semantics(
        label: semanticLabel,
        image: true,
        child: content,
      );
    }
    return content;
  }
}

/// Renders a normalized `24x24` Kubai `line-duo` icon onto [Canvas].
class KubaiDuoIconPainter extends CustomPainter {
  const KubaiDuoIconPainter({
    required this.name,
    required this.color,
    this.fillAlpha = 0.14,
    this.strokeWidth = 1.85,
  });

  final KubaiIconName name;
  final Color color;
  final double fillAlpha;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scaleX = size.width / 24.0;
    final scaleY = size.height / 24.0;
    final scale = math.min(scaleX, scaleY);

    canvas.save();
    canvas.translate(
      (size.width - 24.0 * scale) / 2.0,
      (size.height - 24.0 * scale) / 2.0,
    );
    canvas.scale(scale, scale);

    final fillPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = color.withValues(alpha: fillAlpha.clamp(0.0, 1.0))
      ..isAntiAlias = true;

    final strokePaint = Paint()
      ..style = PaintingStyle.stroke
      ..color = color
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    final dotPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = color
      ..isAntiAlias = true;

    _drawIcon(canvas, fillPaint, strokePaint, dotPaint);
    canvas.restore();
  }

  void _drawIcon(
    Canvas canvas,
    Paint fill,
    Paint stroke,
    Paint dot,
  ) {
    switch (name) {
      case KubaiIconName.chat:
        final p = Path()
          ..moveTo(5.5, 4.5)
          ..lineTo(18.5, 4.5)
          ..quadraticBezierTo(20.5, 4.5, 20.5, 6.5)
          ..lineTo(20.5, 14.5)
          ..quadraticBezierTo(20.5, 16.5, 18.5, 16.5)
          ..lineTo(10.0, 16.5)
          ..lineTo(5.5, 20.0)
          ..lineTo(5.5, 16.5)
          ..quadraticBezierTo(3.5, 16.5, 3.5, 14.5)
          ..lineTo(3.5, 6.5)
          ..quadraticBezierTo(3.5, 4.5, 5.5, 4.5)
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);
        canvas.drawLine(const Offset(8.0, 9.5), const Offset(16.0, 9.5), stroke);
        canvas.drawLine(const Offset(8.0, 12.5), const Offset(13.0, 12.5), stroke);

      case KubaiIconName.board:
        final outer = RRect.fromRectAndRadius(
          const Rect.fromLTWH(3.5, 4.0, 17.0, 16.0),
          const Radius.circular(3.0),
        );
        canvas.drawRRect(outer, fill);
        canvas.drawRRect(outer, stroke);
        final col1 = RRect.fromRectAndRadius(
          const Rect.fromLTWH(6.3, 7.0, 3.2, 9.5),
          const Radius.circular(1.0),
        );
        final col2 = RRect.fromRectAndRadius(
          const Rect.fromLTWH(10.9, 7.0, 3.2, 6.5),
          const Radius.circular(1.0),
        );
        final col3 = RRect.fromRectAndRadius(
          const Rect.fromLTWH(15.5, 7.0, 2.5, 8.0),
          const Radius.circular(1.0),
        );
        canvas.drawRRect(col1, stroke);
        canvas.drawRRect(col2, stroke);
        canvas.drawRRect(col3, stroke);

      case KubaiIconName.bot:
        final head = RRect.fromRectAndRadius(
          const Rect.fromLTWH(4.0, 7.5, 16.0, 12.0),
          const Radius.circular(4.0),
        );
        canvas.drawRRect(head, fill);
        canvas.drawRRect(head, stroke);
        canvas.drawLine(const Offset(12.0, 4.0), const Offset(12.0, 7.5), stroke);
        canvas.drawCircle(const Offset(12.0, 3.8), 1.3, dot);
        canvas.drawCircle(const Offset(9.2, 13.0), 1.3, dot);
        canvas.drawCircle(const Offset(14.8, 13.0), 1.3, dot);
        canvas.drawLine(const Offset(9.5, 16.3), const Offset(14.5, 16.3), stroke);
        canvas.drawLine(const Offset(2.2, 12.0), const Offset(4.0, 12.0), stroke);
        canvas.drawLine(const Offset(20.0, 12.0), const Offset(21.8, 12.0), stroke);

      case KubaiIconName.hub:
        const center = Offset(12.0, 12.0);
        const nodes = [
          Offset(12.0, 4.5),
          Offset(5.2, 16.8),
          Offset(18.8, 16.8),
        ];
        for (final n in nodes) {
          canvas.drawLine(center, n, stroke);
        }
        canvas.drawCircle(center, 3.0, fill);
        canvas.drawCircle(center, 3.0, stroke);
        for (final n in nodes) {
          canvas.drawCircle(n, 2.1, fill);
          canvas.drawCircle(n, 2.1, stroke);
        }

      case KubaiIconName.today:
        const c = Offset(12.0, 12.0);
        canvas.drawCircle(c, 4.5, fill);
        canvas.drawCircle(c, 4.5, stroke);
        for (var i = 0; i < 8; i++) {
          final a = i * math.pi / 4.0;
          final p1 = Offset(c.dx + math.cos(a) * 7.2, c.dy + math.sin(a) * 7.2);
          final p2 = Offset(c.dx + math.cos(a) * 9.2, c.dy + math.sin(a) * 9.2);
          canvas.drawLine(p1, p2, stroke);
        }

      case KubaiIconName.bolt:
        final p = Path()
          ..moveTo(13.2, 3.0)
          ..lineTo(5.8, 13.2)
          ..lineTo(11.6, 13.2)
          ..lineTo(10.6, 21.0)
          ..lineTo(18.2, 10.6)
          ..lineTo(12.4, 10.6)
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);

      case KubaiIconName.bell:
        final dome = Path()
          ..moveTo(6.0, 15.5)
          ..lineTo(6.0, 10.5)
          ..arcToPoint(
            const Offset(18.0, 10.5),
            radius: const Radius.circular(6.0),
          )
          ..lineTo(18.0, 15.5)
          ..lineTo(19.8, 17.3)
          ..lineTo(4.2, 17.3)
          ..close();
        canvas.drawPath(dome, fill);
        canvas.drawPath(dome, stroke);
        canvas.drawArc(
          const Rect.fromLTWH(9.8, 18.0, 4.4, 2.8),
          0,
          math.pi,
          false,
          stroke,
        );
        canvas.drawLine(const Offset(12.0, 3.2), const Offset(12.0, 4.5), stroke);

      case KubaiIconName.bellOff:
        final dome = Path()
          ..moveTo(6.0, 15.5)
          ..lineTo(6.0, 10.5)
          ..arcToPoint(
            const Offset(18.0, 10.5),
            radius: const Radius.circular(6.0),
          )
          ..lineTo(18.0, 15.5)
          ..lineTo(19.6, 17.3)
          ..lineTo(4.4, 17.3)
          ..close();
        canvas.drawPath(dome, fill);
        canvas.drawPath(dome, stroke);
        canvas.drawArc(
          const Rect.fromLTWH(9.8, 18.0, 4.4, 2.8),
          0,
          math.pi,
          false,
          stroke,
        );
        canvas.drawLine(const Offset(4.0, 4.0), const Offset(20.0, 20.0), stroke);

      case KubaiIconName.search:
        const c = Offset(10.8, 10.8);
        canvas.drawCircle(c, 6.2, fill);
        canvas.drawCircle(c, 6.2, stroke);
        canvas.drawLine(const Offset(15.4, 15.4), const Offset(20.2, 20.2), stroke);

      case KubaiIconName.refresh:
        canvas.drawCircle(const Offset(12.0, 12.0), 6.2, fill);
        canvas.drawArc(
          Rect.fromCircle(center: const Offset(12.0, 12.0), radius: 7.2),
          -math.pi * 0.78,
          math.pi * 1.52,
          false,
          stroke,
        );
        final arrow = Path()
          ..moveTo(15.8, 4.6)
          ..lineTo(18.8, 7.0)
          ..lineTo(15.2, 8.2);
        canvas.drawPath(arrow, stroke);

      case KubaiIconName.plus:
        canvas.drawCircle(const Offset(12.0, 12.0), 7.5, fill);
        canvas.drawLine(const Offset(12.0, 6.0), const Offset(12.0, 18.0), stroke);
        canvas.drawLine(const Offset(6.0, 12.0), const Offset(18.0, 12.0), stroke);

      case KubaiIconName.star:
        final p = Path();
        const cx = 12.0;
        const cy = 12.2;
        const rOuter = 8.4;
        const rInner = 3.8;
        for (var i = 0; i < 10; i++) {
          final r = i.isEven ? rOuter : rInner;
          final a = -math.pi / 2 + i * math.pi / 5;
          final x = cx + math.cos(a) * r;
          final y = cy + math.sin(a) * r;
          if (i == 0) {
            p.moveTo(x, y);
          } else {
            p.lineTo(x, y);
          }
        }
        p.close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);

      case KubaiIconName.tune:
        canvas.drawLine(const Offset(4.0, 7.0), const Offset(20.0, 7.0), stroke);
        canvas.drawLine(const Offset(4.0, 12.0), const Offset(20.0, 12.0), stroke);
        canvas.drawLine(const Offset(4.0, 17.0), const Offset(20.0, 17.0), stroke);
        for (final pos in const [
          Offset(9.0, 7.0),
          Offset(15.5, 12.0),
          Offset(10.0, 17.0),
        ]) {
          canvas.drawCircle(pos, 2.2, fill);
          canvas.drawCircle(pos, 2.2, stroke);
        }

      case KubaiIconName.trash:
        final body = RRect.fromRectAndCorners(
          const Rect.fromLTWH(6.5, 7.2, 11.0, 12.8),
          bottomLeft: const Radius.circular(2.4),
          bottomRight: const Radius.circular(2.4),
        );
        canvas.drawRRect(body, fill);
        canvas.drawRRect(body, stroke);
        canvas.drawLine(const Offset(4.5, 7.2), const Offset(19.5, 7.2), stroke);
        final lid = Path()
          ..moveTo(9.2, 7.2)
          ..lineTo(9.8, 4.5)
          ..lineTo(14.2, 4.5)
          ..lineTo(14.8, 7.2);
        canvas.drawPath(lid, stroke);
        canvas.drawLine(const Offset(10.0, 10.5), const Offset(10.0, 16.5), stroke);
        canvas.drawLine(const Offset(14.0, 10.5), const Offset(14.0, 16.5), stroke);

      case KubaiIconName.pause:
        final left = RRect.fromRectAndRadius(
          const Rect.fromLTWH(6.2, 5.0, 4.2, 14.0),
          const Radius.circular(1.4),
        );
        final right = RRect.fromRectAndRadius(
          const Rect.fromLTWH(13.6, 5.0, 4.2, 14.0),
          const Radius.circular(1.4),
        );
        canvas.drawRRect(left, fill);
        canvas.drawRRect(right, fill);
        canvas.drawRRect(left, stroke);
        canvas.drawRRect(right, stroke);

      case KubaiIconName.play:
        final p = Path()
          ..moveTo(7.2, 5.2)
          ..lineTo(18.8, 12.0)
          ..lineTo(7.2, 18.8)
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);

      case KubaiIconName.zap:
        final p = Path()
          ..moveTo(13.5, 2.8)
          ..lineTo(6.2, 12.8)
          ..lineTo(11.8, 12.8)
          ..lineTo(10.5, 21.2)
          ..lineTo(18.0, 11.0)
          ..lineTo(12.4, 11.0)
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);
        canvas.drawCircle(const Offset(18.8, 5.2), 1.1, dot);

      case KubaiIconName.history:
        const c = Offset(12.0, 12.0);
        canvas.drawCircle(c, 7.8, fill);
        canvas.drawCircle(c, 7.8, stroke);
        canvas.drawLine(c, const Offset(12.0, 7.6), stroke);
        canvas.drawLine(c, const Offset(15.6, 13.6), stroke);

      case KubaiIconName.plug:
        final body = RRect.fromRectAndCorners(
          const Rect.fromLTWH(7.2, 8.2, 9.6, 6.2),
          bottomLeft: const Radius.circular(4.2),
          bottomRight: const Radius.circular(4.2),
        );
        canvas.drawRRect(body, fill);
        canvas.drawRRect(body, stroke);
        canvas.drawLine(const Offset(9.5, 4.2), const Offset(9.5, 8.2), stroke);
        canvas.drawLine(const Offset(14.5, 4.2), const Offset(14.5, 8.2), stroke);
        canvas.drawLine(const Offset(12.0, 14.4), const Offset(12.0, 20.2), stroke);

      case KubaiIconName.mic:
        final cap = RRect.fromRectAndRadius(
          const Rect.fromLTWH(8.6, 3.6, 6.8, 10.6),
          const Radius.circular(3.4),
        );
        canvas.drawRRect(cap, fill);
        canvas.drawRRect(cap, stroke);
        canvas.drawArc(
          const Rect.fromLTWH(5.6, 8.8, 12.8, 8.6),
          0,
          math.pi,
          false,
          stroke,
        );
        canvas.drawLine(const Offset(12.0, 17.4), const Offset(12.0, 20.4), stroke);
        canvas.drawLine(const Offset(8.8, 20.4), const Offset(15.2, 20.4), stroke);

      case KubaiIconName.phone:
        final p = Path()
          ..moveTo(6.2, 4.6)
          ..lineTo(9.4, 4.6)
          ..lineTo(10.8, 8.4)
          ..lineTo(8.6, 10.2)
          ..quadraticBezierTo(10.4, 13.6, 13.8, 15.4)
          ..lineTo(15.6, 13.2)
          ..lineTo(19.4, 14.6)
          ..lineTo(19.4, 17.8)
          ..quadraticBezierTo(19.4, 19.6, 17.4, 19.6)
          ..quadraticBezierTo(7.4, 19.2, 4.4, 6.6)
          ..quadraticBezierTo(4.4, 4.6, 6.2, 4.6)
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);

      case KubaiIconName.key:
        const c = Offset(8.2, 12.0);
        canvas.drawCircle(c, 4.0, fill);
        canvas.drawCircle(c, 4.0, stroke);
        canvas.drawLine(const Offset(12.2, 12.0), const Offset(20.5, 12.0), stroke);
        canvas.drawLine(const Offset(17.2, 12.0), const Offset(17.2, 15.2), stroke);
        canvas.drawLine(const Offset(20.0, 12.0), const Offset(20.0, 14.6), stroke);

      case KubaiIconName.globe:
        const c = Offset(12.0, 12.0);
        canvas.drawCircle(c, 8.2, fill);
        canvas.drawCircle(c, 8.2, stroke);
        canvas.drawOval(const Rect.fromLTWH(8.2, 3.8, 7.6, 16.4), stroke);
        canvas.drawLine(const Offset(4.2, 9.2), const Offset(19.8, 9.2), stroke);
        canvas.drawLine(const Offset(4.2, 14.8), const Offset(19.8, 14.8), stroke);

      case KubaiIconName.download:
        final tray = RRect.fromRectAndRadius(
          const Rect.fromLTWH(4.2, 14.5, 15.6, 5.2),
          const Radius.circular(2.0),
        );
        canvas.drawRRect(tray, fill);
        canvas.drawLine(const Offset(12.0, 4.2), const Offset(12.0, 14.6), stroke);
        final arrow = Path()
          ..moveTo(8.2, 11.2)
          ..lineTo(12.0, 15.0)
          ..lineTo(15.8, 11.2);
        canvas.drawPath(arrow, stroke);
        final base = Path()
          ..moveTo(4.8, 15.8)
          ..lineTo(4.8, 18.8)
          ..lineTo(19.2, 18.8)
          ..lineTo(19.2, 15.8);
        canvas.drawPath(base, stroke);

      case KubaiIconName.upload:
        final tray = RRect.fromRectAndRadius(
          const Rect.fromLTWH(4.2, 14.5, 15.6, 5.2),
          const Radius.circular(2.0),
        );
        canvas.drawRRect(tray, fill);
        canvas.drawLine(const Offset(12.0, 5.0), const Offset(12.0, 15.2), stroke);
        final arrow = Path()
          ..moveTo(8.2, 8.8)
          ..lineTo(12.0, 5.0)
          ..lineTo(15.8, 8.8);
        canvas.drawPath(arrow, stroke);
        final base = Path()
          ..moveTo(4.8, 15.8)
          ..lineTo(4.8, 18.8)
          ..lineTo(19.2, 18.8)
          ..lineTo(19.2, 15.8);
        canvas.drawPath(base, stroke);

      case KubaiIconName.filter:
        final p = Path()
          ..moveTo(4.2, 5.2)
          ..lineTo(19.8, 5.2)
          ..lineTo(14.0, 12.2)
          ..lineTo(14.0, 18.6)
          ..lineTo(10.0, 16.6)
          ..lineTo(10.0, 12.2)
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);

      case KubaiIconName.export:
        final box = RRect.fromRectAndRadius(
          const Rect.fromLTWH(4.5, 6.5, 13.0, 13.0),
          const Radius.circular(2.4),
        );
        canvas.drawRRect(box, fill);
        final frame = Path()
          ..moveTo(12.5, 6.5)
          ..lineTo(6.9, 6.5)
          ..quadraticBezierTo(4.5, 6.5, 4.5, 8.9)
          ..lineTo(4.5, 17.1)
          ..quadraticBezierTo(4.5, 19.5, 6.9, 19.5)
          ..lineTo(15.1, 19.5)
          ..quadraticBezierTo(17.5, 19.5, 17.5, 17.1)
          ..lineTo(17.5, 11.5);
        canvas.drawPath(frame, stroke);
        canvas.drawLine(const Offset(12.0, 12.0), const Offset(19.5, 4.5), stroke);
        final tip = Path()
          ..moveTo(14.8, 4.5)
          ..lineTo(19.5, 4.5)
          ..lineTo(19.5, 9.2);
        canvas.drawPath(tip, stroke);

      case KubaiIconName.calendar:
        final card = RRect.fromRectAndRadius(
          const Rect.fromLTWH(4.0, 5.5, 16.0, 14.5),
          const Radius.circular(2.6),
        );
        canvas.drawRRect(card, fill);
        canvas.drawRRect(card, stroke);
        canvas.drawLine(const Offset(4.0, 10.2), const Offset(20.0, 10.2), stroke);
        canvas.drawLine(const Offset(8.5, 3.6), const Offset(8.5, 6.8), stroke);
        canvas.drawLine(const Offset(15.5, 3.6), const Offset(15.5, 6.8), stroke);
        canvas.drawCircle(const Offset(9.0, 14.5), 1.1, dot);
        canvas.drawCircle(const Offset(12.0, 14.5), 1.1, dot);
        canvas.drawCircle(const Offset(15.0, 14.5), 1.1, dot);

      case KubaiIconName.list:
        final bg = RRect.fromRectAndRadius(
          const Rect.fromLTWH(3.8, 5.2, 16.4, 13.6),
          const Radius.circular(2.5),
        );
        canvas.drawRRect(bg, fill);
        for (final y in const [7.5, 12.0, 16.5]) {
          canvas.drawCircle(Offset(6.0, y), 1.1, dot);
          canvas.drawLine(Offset(9.5, y), Offset(18.5, y), stroke);
        }

      case KubaiIconName.check:
        canvas.drawCircle(const Offset(12.0, 12.0), 8.2, fill);
        canvas.drawCircle(const Offset(12.0, 12.0), 8.2, stroke);
        final tick = Path()
          ..moveTo(8.2, 12.2)
          ..lineTo(10.8, 14.8)
          ..lineTo(16.0, 9.4);
        canvas.drawPath(tick, stroke);

      case KubaiIconName.eye:
        final lens = Path()
          ..moveTo(2.8, 12.0)
          ..quadraticBezierTo(12.0, 4.4, 21.2, 12.0)
          ..quadraticBezierTo(12.0, 19.6, 2.8, 12.0)
          ..close();
        canvas.drawPath(lens, fill);
        canvas.drawPath(lens, stroke);
        canvas.drawCircle(const Offset(12.0, 12.0), 2.7, stroke);
        canvas.drawCircle(const Offset(12.0, 12.0), 1.0, dot);

      case KubaiIconName.flame:
        final p = Path()
          ..moveTo(12.4, 3.2)
          ..cubicTo(16.5, 6.8, 18.6, 10.2, 18.0, 14.2)
          ..cubicTo(17.5, 17.8, 15.0, 20.2, 12.0, 20.2)
          ..cubicTo(8.6, 20.2, 6.0, 17.6, 6.0, 14.0)
          ..cubicTo(6.0, 11.2, 7.6, 9.2, 9.0, 7.8)
          ..cubicTo(9.0, 9.8, 10.2, 10.8, 11.0, 10.2)
          ..cubicTo(11.6, 8.2, 11.6, 5.4, 12.4, 3.2)
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);

      case KubaiIconName.pin:
        final head = Path()
          ..moveTo(8.5, 4.5)
          ..lineTo(15.5, 4.5)
          ..lineTo(14.5, 10.2)
          ..lineTo(17.5, 13.0)
          ..lineTo(6.5, 13.0)
          ..lineTo(9.5, 10.2)
          ..close();
        canvas.drawPath(head, fill);
        canvas.drawPath(head, stroke);
        canvas.drawLine(const Offset(12.0, 13.0), const Offset(12.0, 20.0), stroke);

      case KubaiIconName.edit:
        final pen = Path()
          ..moveTo(15.8, 4.6)
          ..lineTo(19.4, 8.2)
          ..lineTo(9.2, 18.4)
          ..lineTo(4.8, 19.2)
          ..lineTo(5.6, 14.8)
          ..close();
        canvas.drawPath(pen, fill);
        canvas.drawPath(pen, stroke);
        canvas.drawLine(const Offset(13.6, 6.8), const Offset(17.2, 10.4), stroke);

      case KubaiIconName.palette:
        final body = Path()
          ..moveTo(12.0, 3.8)
          ..arcToPoint(
            const Offset(20.2, 12.0),
            radius: const Radius.circular(8.2),
          )
          ..quadraticBezierTo(20.2, 15.2, 16.8, 15.2)
          ..lineTo(15.2, 15.2)
          ..quadraticBezierTo(13.8, 15.2, 13.8, 16.8)
          ..quadraticBezierTo(13.8, 20.2, 11.4, 20.2)
          ..arcToPoint(
            const Offset(12.0, 3.8),
            radius: const Radius.circular(8.2),
          )
          ..close();
        canvas.drawPath(body, fill);
        canvas.drawPath(body, stroke);
        canvas.drawCircle(const Offset(8.5, 10.2), 1.1, dot);
        canvas.drawCircle(const Offset(12.0, 8.0), 1.1, dot);
        canvas.drawCircle(const Offset(15.5, 10.2), 1.1, dot);
        canvas.drawCircle(const Offset(8.8, 14.4), 1.1, dot);

      case KubaiIconName.people:
        canvas.drawCircle(const Offset(9.2, 8.4), 3.0, fill);
        canvas.drawCircle(const Offset(9.2, 8.4), 3.0, stroke);
        final arc1 = Path()
          ..moveTo(3.8, 18.8)
          ..quadraticBezierTo(3.8, 14.2, 9.2, 14.2)
          ..quadraticBezierTo(14.6, 14.2, 14.6, 18.8);
        canvas.drawPath(arc1, fill);
        canvas.drawPath(arc1, stroke);
        canvas.drawCircle(const Offset(16.0, 9.2), 2.3, stroke);
        final arc2 = Path()
          ..moveTo(15.8, 14.6)
          ..quadraticBezierTo(20.0, 14.8, 20.2, 18.6);
        canvas.drawPath(arc2, stroke);

      case KubaiIconName.sound:
        final cone = Path()
          ..moveTo(4.2, 9.5)
          ..lineTo(8.0, 9.5)
          ..lineTo(12.8, 5.6)
          ..lineTo(12.8, 18.4)
          ..lineTo(8.0, 14.5)
          ..lineTo(4.2, 14.5)
          ..close();
        canvas.drawPath(cone, fill);
        canvas.drawPath(cone, stroke);
        canvas.drawArc(
          Rect.fromCircle(center: const Offset(13.6, 12.0), radius: 3.4),
          -math.pi / 3,
          2 * math.pi / 3,
          false,
          stroke,
        );
        canvas.drawArc(
          Rect.fromCircle(center: const Offset(13.6, 12.0), radius: 6.2),
          -math.pi / 3,
          2 * math.pi / 3,
          false,
          stroke,
        );

      case KubaiIconName.soundOff:
        final cone = Path()
          ..moveTo(4.2, 9.5)
          ..lineTo(8.0, 9.5)
          ..lineTo(12.8, 5.6)
          ..lineTo(12.8, 18.4)
          ..lineTo(8.0, 14.5)
          ..lineTo(4.2, 14.5)
          ..close();
        canvas.drawPath(cone, fill);
        canvas.drawPath(cone, stroke);
        canvas.drawLine(const Offset(15.8, 9.5), const Offset(20.2, 14.5), stroke);
        canvas.drawLine(const Offset(20.2, 9.5), const Offset(15.8, 14.5), stroke);

      case KubaiIconName.more:
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(3.2, 8.6, 17.6, 6.8),
            const Radius.circular(3.4),
          ),
          fill,
        );
        for (final x in const [7.0, 12.0, 17.0]) {
          canvas.drawCircle(Offset(x, 12.0), 1.6, dot);
        }

      case KubaiIconName.qr:
        final tl = RRect.fromRectAndRadius(
          const Rect.fromLTWH(4.0, 4.0, 6.4, 6.4),
          const Radius.circular(1.2),
        );
        final tr = RRect.fromRectAndRadius(
          const Rect.fromLTWH(13.6, 4.0, 6.4, 6.4),
          const Radius.circular(1.2),
        );
        final bl = RRect.fromRectAndRadius(
          const Rect.fromLTWH(4.0, 13.6, 6.4, 6.4),
          const Radius.circular(1.2),
        );
        canvas.drawRRect(tl, fill);
        canvas.drawRRect(tr, fill);
        canvas.drawRRect(bl, fill);
        canvas.drawRRect(tl, stroke);
        canvas.drawRRect(tr, stroke);
        canvas.drawRRect(bl, stroke);
        canvas.drawRect(const Rect.fromLTWH(14.0, 14.0, 2.2, 2.2), dot);
        canvas.drawRect(const Rect.fromLTWH(17.8, 14.0, 2.2, 2.2), dot);
        canvas.drawRect(const Rect.fromLTWH(14.0, 17.8, 2.2, 2.2), dot);
        canvas.drawRect(const Rect.fromLTWH(17.8, 17.8, 2.2, 2.2), dot);

      case KubaiIconName.shield:
        final p = Path()
          ..moveTo(12.0, 3.4)
          ..lineTo(19.0, 6.4)
          ..lineTo(19.0, 12.2)
          ..cubicTo(19.0, 16.4, 15.8, 19.4, 12.0, 20.8)
          ..cubicTo(8.2, 19.4, 5.0, 16.4, 5.0, 12.2)
          ..lineTo(5.0, 6.4)
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);
        final tick = Path()
          ..moveTo(9.2, 12.2)
          ..lineTo(11.2, 14.2)
          ..lineTo(15.2, 10.0);
        canvas.drawPath(tick, stroke);

      case KubaiIconName.laptop:
        final screen = RRect.fromRectAndRadius(
          const Rect.fromLTWH(5.0, 5.5, 14.0, 10.0),
          const Radius.circular(1.8),
        );
        canvas.drawRRect(screen, fill);
        canvas.drawRRect(screen, stroke);
        canvas.drawLine(const Offset(3.0, 18.2), const Offset(21.0, 18.2), stroke);

      case KubaiIconName.cloud:
        final p = Path()
          ..moveTo(7.4, 18.0)
          ..lineTo(17.2, 18.0)
          ..arcToPoint(
            const Offset(17.6, 11.4),
            radius: const Radius.circular(3.3),
            clockwise: false,
          )
          ..arcToPoint(
            const Offset(8.4, 9.6),
            radius: const Radius.circular(4.8),
            clockwise: false,
          )
          ..arcToPoint(
            const Offset(7.4, 18.0),
            radius: const Radius.circular(4.2),
            clockwise: false,
          )
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);

      case KubaiIconName.smartphone:
        final body = RRect.fromRectAndRadius(
          const Rect.fromLTWH(6.8, 3.6, 10.4, 16.8),
          const Radius.circular(2.4),
        );
        canvas.drawRRect(body, fill);
        canvas.drawRRect(body, stroke);
        canvas.drawLine(const Offset(10.5, 17.4), const Offset(13.5, 17.4), stroke);

      case KubaiIconName.folder:
        final p = Path()
          ..moveTo(3.8, 7.2)
          ..quadraticBezierTo(3.8, 5.5, 5.5, 5.5)
          ..lineTo(9.6, 5.5)
          ..lineTo(11.4, 7.6)
          ..lineTo(18.5, 7.6)
          ..quadraticBezierTo(20.2, 7.6, 20.2, 9.3)
          ..lineTo(20.2, 17.0)
          ..quadraticBezierTo(20.2, 18.7, 18.5, 18.7)
          ..lineTo(5.5, 18.7)
          ..quadraticBezierTo(3.8, 18.7, 3.8, 17.0)
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);

      case KubaiIconName.chevron:
        canvas.drawCircle(const Offset(12.0, 12.0), 6.5, fill);
        final p = Path()
          ..moveTo(9.5, 7.2)
          ..lineTo(14.5, 12.0)
          ..lineTo(9.5, 16.8);
        canvas.drawPath(p, stroke);

      case KubaiIconName.warning:
        final p = Path()
          ..moveTo(12.0, 3.8)
          ..lineTo(20.4, 18.8)
          ..lineTo(3.6, 18.8)
          ..close();
        canvas.drawPath(p, fill);
        canvas.drawPath(p, stroke);
        canvas.drawLine(const Offset(12.0, 9.4), const Offset(12.0, 13.6), stroke);
        canvas.drawCircle(const Offset(12.0, 16.2), 1.0, dot);
    }
  }

  @override
  bool shouldRepaint(covariant KubaiDuoIconPainter oldDelegate) {
    return oldDelegate.name != name ||
        oldDelegate.color != color ||
        oldDelegate.fillAlpha != fillAlpha ||
        oldDelegate.strokeWidth != strokeWidth;
  }
}
