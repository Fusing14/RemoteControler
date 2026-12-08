import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/standby_service.dart';

/// Capa superpuesta (overlay) de Modo Reposo a pantalla completa:
/// - Fondo negro puro OLED (#000000) con transición suave de opacidad.
/// - Activa SystemUiMode.immersiveSticky al entrar y restaura SystemUiMode.edgeToEdge al despertar.
/// - Reloj analógico minimalista dibujado con CustomPainter (marcas de 12 horas, agujas de hora/minuto/segundo
///   actualizadas cada segundo, fecha discreta y protección anti-burn-in OLED Pixel Shift cada minuto).
/// - Absorbe por completo el primer toque (HitTestBehavior.opaque) para despertar sin pulsar nada debajo.
class StandbyClockOverlay extends StatefulWidget {
  final bool visible;
  final bool suppressedByNotification;
  final VoidCallback onWake;

  const StandbyClockOverlay({
    super.key,
    required this.visible,
    this.suppressedByNotification = false,
    required this.onWake,
  });

  @override
  State<StandbyClockOverlay> createState() => _StandbyClockOverlayState();
}

class _StandbyClockOverlayState extends State<StandbyClockOverlay> {
  Timer? _clockTimer;
  DateTime _now = DateTime.now();
  bool _immersiveApplied = false;
  bool _keepMounted = false;

  @override
  void initState() {
    super.initState();
    _keepMounted = widget.visible;
    if (widget.visible) {
      _activateStandbyUi();
    }
  }

  @override
  void didUpdateWidget(covariant StandbyClockOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible && !oldWidget.visible) {
      _keepMounted = true;
      _activateStandbyUi();
    } else if (!widget.visible && oldWidget.visible) {
      _deactivateStandbyUi();
    }
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    _clockTimer = null;
    if (_immersiveApplied) {
      _immersiveApplied = false;
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    super.dispose();
  }

  void _activateStandbyUi() {
    _now = DateTime.now();
    if (!_immersiveApplied) {
      _immersiveApplied = true;
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
    _clockTimer?.cancel();
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) {
        setState(() {
          _now = DateTime.now();
        });
      }
    });
  }

  void _deactivateStandbyUi() {
    _clockTimer?.cancel();
    _clockTimer = null;
    if (_immersiveApplied) {
      _immersiveApplied = false;
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  void _handleWakeGesture() {
    if (!widget.visible) return;
    _deactivateStandbyUi();
    widget.onWake();
  }

  @override
  Widget build(BuildContext context) {
    final pixelShift =
        AnalogClockGeometry.computeOledPixelShift(_now, maxOffsetPx: 6.0);
    final dateLabel = AnalogClockGeometry.formatSubtleDate(_now);

    final shouldBuildContent = widget.visible || _keepMounted;

    return IgnorePointer(
      ignoring: !widget.visible,
      child: AnimatedOpacity(
        opacity: widget.visible ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeInOutCubic,
        onEnd: () {
          if (!widget.visible && _keepMounted && mounted) {
            setState(() => _keepMounted = false);
          }
        },
        child: shouldBuildContent
            ? GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _handleWakeGesture,
                onLongPress: _handleWakeGesture,
                onPanEnd: (_) => _handleWakeGesture(),
                child: Material(
                  color: const Color(0xFF000000),
                  child: SizedBox.expand(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final shortest = math.min(
                          constraints.maxWidth,
                          constraints.maxHeight,
                        );
                        final diameter = (shortest * 0.65).clamp(150.0, 420.0);
                        final showDateBelow =
                            constraints.maxHeight > (diameter + 46.0);

                        return Center(
                          child: AnimatedOpacity(
                            opacity:
                                widget.suppressedByNotification ? 0.0 : 1.0,
                            duration: const Duration(milliseconds: 450),
                            curve: Curves.easeInOutCubic,
                            child: AnimatedScale(
                              scale:
                                  widget.suppressedByNotification ? 0.94 : 1.0,
                              duration: const Duration(milliseconds: 450),
                              curve: Curves.easeInOutCubic,
                              child: RepaintBoundary(
                                child: Transform.translate(
                                  offset: Offset(pixelShift.dx, pixelShift.dy),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      SizedBox(
                                        width: diameter,
                                        height: diameter,
                                        child: CustomPaint(
                                          painter: _MinimalAnalogClockPainter(
                                            now: _now,
                                          ),
                                        ),
                                      ),
                                      if (showDateBelow) ...[
                                        const SizedBox(height: 18),
                                        Text(
                                          dateLabel,
                                          style: TextStyle(
                                            color:
                                                Colors.white.withOpacity(0.28),
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w500,
                                            letterSpacing: 3.0,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              )
            : const SizedBox.shrink(),
      ),
    );
  }
}

/// Pintor vectorial minimalista para el reloj analógico de alta precisión sobre OLED negro puro.
class _MinimalAnalogClockPainter extends CustomPainter {
  final DateTime now;

  const _MinimalAnalogClockPainter({required this.now});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2.0, size.height / 2.0);
    final radius = math.min(size.width, size.height) / 2.0;
    final geom = AnalogClockGeometry.fromDateTime(now);

    // 1. Aro exterior muy sutil
    final dialBorderPaint = Paint()
      ..color = Colors.white.withOpacity(0.09)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    canvas.drawCircle(center, radius - 1.0, dialBorderPaint);

    // 2. Marcas limpias de los 60 minutos y las 12 horas (12, 3, 6 y 9 destacadas)
    final majorTickPaint = Paint()
      ..color = Colors.white.withOpacity(0.86)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = (radius * 0.022).clamp(1.8, 3.2);

    final hourTickPaint = Paint()
      ..color = Colors.white.withOpacity(0.45)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = (radius * 0.014).clamp(1.2, 2.2);

    final minuteTickPaint = Paint()
      ..color = Colors.white.withOpacity(0.12)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.0;

    final outerR = radius - 8.0;
    for (int i = 0; i < 60; i++) {
      final angle =
          AnalogClockGeometry.toCanvasAngle((i / 60.0) * 2.0 * math.pi);
      final cosA = math.cos(angle);
      final sinA = math.sin(angle);

      final isMajor = i % 15 == 0;
      final isHour = i % 5 == 0;
      final tickLen =
          isMajor ? radius * 0.125 : (isHour ? radius * 0.08 : radius * 0.032);
      final innerR = outerR - tickLen;

      final p1 = Offset(center.dx + outerR * cosA, center.dy + outerR * sinA);
      final p2 = Offset(center.dx + innerR * cosA, center.dy + innerR * sinA);

      canvas.drawLine(
        p1,
        p2,
        isMajor ? majorTickPaint : (isHour ? hourTickPaint : minuteTickPaint),
      );
    }

    // 3. Aguja de la hora (blanca, firme y minimalista)
    final hourAngle = AnalogClockGeometry.toCanvasAngle(geom.hourAngleRad);
    final hourLen = radius * 0.50;
    final hourTail = radius * 0.10;
    final hourPaint = Paint()
      ..color = Colors.white.withOpacity(0.92)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = (radius * 0.038).clamp(3.0, 5.5);
    canvas.drawLine(
      Offset(
        center.dx - hourTail * math.cos(hourAngle),
        center.dy - hourTail * math.sin(hourAngle),
      ),
      Offset(
        center.dx + hourLen * math.cos(hourAngle),
        center.dy + hourLen * math.sin(hourAngle),
      ),
      hourPaint,
    );

    // 4. Aguja de los minutos (blanca, estilizada y larga)
    final minuteAngle = AnalogClockGeometry.toCanvasAngle(geom.minuteAngleRad);
    final minuteLen = radius * 0.74;
    final minuteTail = radius * 0.12;
    final minutePaint = Paint()
      ..color = Colors.white.withOpacity(0.84)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = (radius * 0.024).clamp(2.0, 3.6);
    canvas.drawLine(
      Offset(
        center.dx - minuteTail * math.cos(minuteAngle),
        center.dy - minuteTail * math.sin(minuteAngle),
      ),
      Offset(
        center.dx + minuteLen * math.cos(minuteAngle),
        center.dy + minuteLen * math.sin(minuteAngle),
      ),
      minutePaint,
    );

    // 5. Aguja de los segundos (roja fina con contrapeso sutil)
    final secondAngle = AnalogClockGeometry.toCanvasAngle(geom.secondAngleRad);
    final secondLen = radius * 0.80;
    final secondTail = radius * 0.18;
    final secondPaint = Paint()
      ..color = const Color(0xFFEF4444).withOpacity(0.92)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = (radius * 0.011).clamp(1.1, 1.8);
    canvas.drawLine(
      Offset(
        center.dx - secondTail * math.cos(secondAngle),
        center.dy - secondTail * math.sin(secondAngle),
      ),
      Offset(
        center.dx + secondLen * math.cos(secondAngle),
        center.dy + secondLen * math.sin(secondAngle),
      ),
      secondPaint,
    );

    // 6. Eje central limpio
    final pivotOuter = Paint()
      ..color = const Color(0xFFEF4444)
      ..style = PaintingStyle.fill;
    final pivotInner = Paint()
      ..color = const Color(0xFF000000)
      ..style = PaintingStyle.fill;
    canvas.drawCircle(center, (radius * 0.036).clamp(3.2, 5.2), pivotOuter);
    canvas.drawCircle(center, (radius * 0.015).clamp(1.4, 2.2), pivotInner);
  }

  @override
  bool shouldRepaint(covariant _MinimalAnalogClockPainter oldDelegate) {
    return oldDelegate.now.second != now.second ||
        oldDelegate.now.minute != now.minute ||
        oldDelegate.now.hour != now.hour;
  }
}
