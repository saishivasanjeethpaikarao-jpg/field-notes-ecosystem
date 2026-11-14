import 'package:flutter/material.dart';

/// Field Notes design tokens, from the approved redesign direction
/// (mockups reviewed 13 Nov). One place for colors, type and shapes so
/// every screen stays coherent.
abstract class FnColors {
  static const background = Color(0xFFF6F3EC); // warm paper
  static const ink = Color(0xFF1C2420); // primary text
  static const deepGreen = Color(0xFF16301B); // headings
  static const primary = Color(0xFF1B5E20); // brand green
  static const primaryLight = Color(0xFF2E7D32);
  static const muted = Color(0xFF6B7560); // secondary text
  static const faint = Color(0xFF9A9480); // placeholders, inactive nav
  static const sand = Color(0xFFE5DEC9); // avatar / soft surfaces
  static const sandInk = Color(0xFF5A5340); // text on sand
  static const chipBg = Color(0xFFF1EDDF); // meta pills
  static const readyBg = Color(0xFFE5F2E1); // status: ready
  static const workingBg = Color(0xFFFBF0DA); // status: working
  static const workingInk = Color(0xFF9A6B1F);
  static const card = Colors.white;
  static const badgeBg = Color(0xFFEDF5E9); // day badge
}

abstract class FnText {
  static const heading = TextStyle(
    fontFamilyFallback: ['NotoSansTelugu', 'NotoSansDevanagari'],
    fontSize: 24,
    fontWeight: FontWeight.w700,
    color: FnColors.deepGreen,
    letterSpacing: -0.3,
  );
  static const title = TextStyle(
    fontFamilyFallback: ['NotoSansTelugu', 'NotoSansDevanagari'],
    fontSize: 17,
    fontWeight: FontWeight.w700,
    color: FnColors.ink,
  );
  static const body = TextStyle(
    fontFamilyFallback: ['NotoSansTelugu', 'NotoSansDevanagari'],
    fontSize: 14,
    height: 1.35,
    color: Color(0xFF4A544A),
  );
  static const caption = TextStyle(
    fontFamilyFallback: ['NotoSansTelugu', 'NotoSansDevanagari'],
    fontSize: 13,
    color: FnColors.muted,
  );
  static const chip = TextStyle(
    fontSize: 12,
    fontWeight: FontWeight.w600,
    color: FnColors.sandInk,
  );
}

abstract class FnShape {
  static final card = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(16),
  );
  static const cardRadius = 16.0;
}

List<BoxShadow> fnCardShadow() => [
  BoxShadow(
    color: FnColors.ink.withValues(alpha: 0.07),
    blurRadius: 10,
    offset: const Offset(0, 2),
  ),
];

/// The Field Notes brand mark: a field notebook with a leaf, drawn from
/// the approved mockup. Replaces the generic plant badge.
class FnBrandMark extends StatelessWidget {
  const FnBrandMark({super.key, this.size = 44});

  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size * 0.28),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [FnColors.primary, FnColors.primaryLight],
        ),
        boxShadow: [
          BoxShadow(
            color: FnColors.primary.withValues(alpha: 0.25),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: CustomPaint(painter: _BrandMarkPainter()),
    );
  }
}

class _BrandMarkPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 24; // original artwork is on a 24x24 grid
    canvas.save();
    canvas.scale(s);
    // Notebook body
    final notebook = RRect.fromRectAndRadius(
      const Rect.fromLTWH(4.5, 3.5, 15, 17),
      const Radius.circular(3),
    );
    canvas.drawRRect(notebook, Paint()..color = FnColors.background);
    // Spine
    final spine = Paint()
      ..color = FnColors.primary
      ..strokeWidth = 1.6;
    canvas.drawLine(const Offset(9, 3.5), const Offset(9, 20.5), spine);
    // Leaf
    final leaf = Path()
      ..moveTo(14.3, 8.2)
      ..cubicTo(12, 10.1, 11.5, 12.1, 11.5, 13.5)
      ..relativeArcToPoint(
        const Offset(6.8, 0),
        radius: const Radius.circular(3.4),
        largeArc: true,
      )
      ..cubicTo(18.3, 12.1, 17.8, 10.1, 15.5, 8.2)
      ..cubicTo(15.2, 7.9, 14.6, 7.9, 14.3, 8.2)
      ..close();
    canvas.drawPath(leaf, Paint()..color = FnColors.primaryLight);
    // Leaf vein
    final vein = Paint()
      ..color = FnColors.background
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(14.7, 12), const Offset(14.7, 16), vein);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_BrandMarkPainter oldDelegate) => false;
}
