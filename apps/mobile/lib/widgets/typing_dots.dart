import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Smooth bouncing 3-dot indicator used for typing/working/delivering status
/// in both the room list preview and the live chat room timeline.
class TypingDots extends StatefulWidget {
  const TypingDots({super.key, required this.color, this.size = 4.5});

  final Color color;
  final double size;

  @override
  State<TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<TypingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(3, (i) {
            final phase = (_ctrl.value * 2 * math.pi) - (i * 0.85);
            final wave = (math.sin(phase) + 1) / 2; // 0..1
            return Padding(
              padding: EdgeInsets.only(right: i < 2 ? 2.5 : 0),
              child: Transform.translate(
                offset: Offset(0, -2.2 * wave),
                child: Opacity(
                  opacity: 0.35 + (0.65 * wave),
                  child: Container(
                    width: widget.size,
                    height: widget.size,
                    decoration: BoxDecoration(
                      color: widget.color,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
            );
          }),
        );
      },
    );
  }
}
