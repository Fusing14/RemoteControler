import 'dart:math' as math;
import 'package:flutter/material.dart';

import '../utils/brand_catalog.dart';

export '../utils/brand_catalog.dart' show BrandCatalog, BrandId, BrandMetadata;

/// Widget de icono de marca vectorial/estilizado con los colores oficiales de cada plataforma.
/// Identifica automáticamente apps y webs principales sin depender de descargas externas.
class BrandIcon extends StatelessWidget {
  final String name;
  final String targetPath;
  final String url;
  final bool isWeb;
  final double size;
  final double borderRadius;

  const BrandIcon({
    super.key,
    required this.name,
    this.targetPath = '',
    this.url = '',
    this.isWeb = false,
    this.size = 38,
    this.borderRadius = 10,
  });

  @override
  Widget build(BuildContext context) {
    final meta = BrandCatalog.resolve(
      name: name,
      targetPath: targetPath,
      url: url,
      isWeb: isWeb,
    );

    final bgColor = Color(meta.primaryColorHex);
    final fgColor = Color(meta.foregroundColorHex);

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(borderRadius),
        boxShadow: [
          BoxShadow(
            color: bgColor.withOpacity(0.28),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Center(
        child: _buildGlyph(meta, fgColor),
      ),
    );
  }

  Widget _buildGlyph(BrandMetadata meta, Color fgColor) {
    final glyphSize = size * 0.58;

    switch (meta.id) {
      case BrandId.youtube:
      case BrandId.spotify:
      case BrandId.twitch:
      case BrandId.discord:
      case BrandId.steam:
      case BrandId.chrome:
      case BrandId.vlc:
      case BrandId.vsCode:
      case BrandId.chatgpt:
        return SizedBox(
          width: glyphSize,
          height: glyphSize,
          child: CustomPaint(
            painter: _BrandVectorPainter(brandId: meta.id, color: fgColor),
          ),
        );
      case BrandId.whatsapp:
        return Icon(Icons.chat_bubble_rounded, color: fgColor, size: glyphSize);
      case BrandId.telegram:
        return Icon(Icons.send_rounded, color: fgColor, size: glyphSize * 0.92);
      case BrandId.instagram:
        return Icon(Icons.camera_alt_rounded, color: fgColor, size: glyphSize);
      case BrandId.reddit:
        return Icon(Icons.forum_rounded, color: fgColor, size: glyphSize);
      case BrandId.soundcloud:
        return Icon(Icons.cloud_rounded, color: fgColor, size: glyphSize);
      case BrandId.obsStudio:
        return Icon(Icons.fiber_manual_record_rounded,
            color: fgColor, size: glyphSize);
      case BrandId.terminal:
        return Icon(Icons.terminal_rounded, color: fgColor, size: glyphSize);
      case BrandId.github:
        return Icon(Icons.code_rounded, color: fgColor, size: glyphSize);
      case BrandId.xbox:
      case BrandId.epicGames:
      case BrandId.battleNet:
        return Icon(Icons.sports_esports_rounded,
            color: fgColor, size: glyphSize);
      case BrandId.firefox:
      case BrandId.edge:
      case BrandId.opera:
      case BrandId.brave:
        return Icon(Icons.public_rounded, color: fgColor, size: glyphSize);
      case BrandId.netflix:
      case BrandId.primeVideo:
      case BrandId.disneyPlus:
      case BrandId.xTwitter:
      case BrandId.riotValorant:
      case BrandId.minecraft:
      case BrandId.eaApp:
      case BrandId.notion:
      case BrandId.visualStudio:
        return Text(
          meta.monogram,
          style: TextStyle(
            color: fgColor,
            fontSize: size * (meta.monogram.length > 2 ? 0.30 : 0.42),
            fontWeight: FontWeight.w900,
            letterSpacing: -0.5,
          ),
        );
      case BrandId.genericWeb:
        return Icon(Icons.public_rounded, color: fgColor, size: glyphSize);
      case BrandId.genericApp:
        return Text(
          meta.monogram,
          style: TextStyle(
            color: fgColor,
            fontSize: size * 0.36,
            fontWeight: FontWeight.w800,
          ),
        );
    }
  }
}

/// Pintor vectorial limpio para los logotipos más icónicos (YouTube, Spotify,
/// Twitch, Discord, Steam, Chrome, VLC, VS Code y ChatGPT).
class _BrandVectorPainter extends CustomPainter {
  final BrandId brandId;
  final Color color;

  const _BrandVectorPainter({
    required this.brandId,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = w * 0.13
      ..isAntiAlias = true;

    switch (brandId) {
      case BrandId.youtube:
        final tri = Path()
          ..moveTo(w * 0.28, h * 0.18)
          ..lineTo(w * 0.84, h * 0.50)
          ..lineTo(w * 0.28, h * 0.82)
          ..close();
        canvas.drawPath(tri, fill);
        break;

      case BrandId.spotify:
        // 3 arcos de ondas sonoras estilo Spotify
        for (final arc in [
          (y: 0.30, rx: 0.72, sw: 0.13),
          (y: 0.52, rx: 0.58, sw: 0.115),
          (y: 0.73, rx: 0.44, sw: 0.10),
        ]) {
          final p = Path()
            ..moveTo(w * (0.5 - arc.rx / 2), h * (arc.y + 0.05))
            ..quadraticBezierTo(
                w * 0.5, h * (arc.y - 0.12), w * (0.5 + arc.rx / 2), h * (arc.y + 0.08));
          stroke.strokeWidth = w * arc.sw;
          canvas.drawPath(p, stroke);
        }
        break;

      case BrandId.twitch:
        // Silueta clásica de burbuja + 2 ojos verticales
        final box = Path()
          ..moveTo(w * 0.15, h * 0.10)
          ..lineTo(w * 0.90, h * 0.10)
          ..lineTo(w * 0.90, h * 0.62)
          ..lineTo(w * 0.70, h * 0.82)
          ..lineTo(w * 0.48, h * 0.82)
          ..lineTo(w * 0.30, h * 0.95)
          ..lineTo(w * 0.30, h * 0.82)
          ..lineTo(w * 0.15, h * 0.82)
          ..close();
        stroke.strokeWidth = w * 0.10;
        canvas.drawPath(box, stroke);
        canvas.drawLine(Offset(w * 0.46, h * 0.28), Offset(w * 0.46, h * 0.52), stroke);
        canvas.drawLine(Offset(w * 0.68, h * 0.28), Offset(w * 0.68, h * 0.52), stroke);
        break;

      case BrandId.discord:
        // Silueta estilizada de mando/visera Discord con dos ojos
        final body = RRect.fromRectAndRadius(
          Rect.fromLTWH(w * 0.08, h * 0.20, w * 0.84, h * 0.58),
          Radius.circular(w * 0.26),
        );
        canvas.drawRRect(body, fill);
        final eyePaint = Paint()
          ..color = const Color(0xFF5865F2)
          ..style = PaintingStyle.fill;
        canvas.drawCircle(Offset(w * 0.36, h * 0.50), w * 0.10, eyePaint);
        canvas.drawCircle(Offset(w * 0.64, h * 0.50), w * 0.10, eyePaint);
        break;

      case BrandId.steam:
        // Biela mecánica característica de Steam
        stroke.strokeWidth = w * 0.12;
        canvas.drawCircle(Offset(w * 0.66, h * 0.32), w * 0.22, stroke);
        canvas.drawCircle(Offset(w * 0.30, h * 0.72), w * 0.16, fill);
        canvas.drawLine(
            Offset(w * 0.36, h * 0.64), Offset(w * 0.55, h * 0.44), stroke);
        break;

      case BrandId.chrome:
        stroke.strokeWidth = w * 0.12;
        canvas.drawCircle(Offset(w * 0.5, h * 0.5), w * 0.40, stroke);
        canvas.drawCircle(Offset(w * 0.5, h * 0.5), w * 0.18, fill);
        break;

      case BrandId.vlc:
        final cone = Path()
          ..moveTo(w * 0.50, h * 0.10)
          ..lineTo(w * 0.82, h * 0.86)
          ..lineTo(w * 0.18, h * 0.86)
          ..close();
        canvas.drawPath(cone, fill);
        break;

      case BrandId.vsCode:
        stroke.strokeWidth = w * 0.13;
        final path = Path()
          ..moveTo(w * 0.14, h * 0.34)
          ..lineTo(w * 0.78, h * 0.84)
          ..lineTo(w * 0.78, h * 0.16)
          ..lineTo(w * 0.14, h * 0.66);
        canvas.drawPath(path, stroke);
        break;

      case BrandId.chatgpt:
        stroke.strokeWidth = w * 0.10;
        final center = Offset(w * 0.5, h * 0.5);
        final r = w * 0.24;
        for (int i = 0; i < 6; i++) {
          final angle = (math.pi / 3) * i;
          final c = Offset(
            center.dx + math.cos(angle) * (w * 0.16),
            center.dy + math.sin(angle) * (h * 0.16),
          );
          canvas.drawCircle(c, r, stroke);
        }
        break;

      default:
        canvas.drawCircle(Offset(w * 0.5, h * 0.5), w * 0.30, fill);
    }
  }

  @override
  bool shouldRepaint(covariant _BrandVectorPainter oldDelegate) =>
      oldDelegate.brandId != brandId || oldDelegate.color != color;
}
