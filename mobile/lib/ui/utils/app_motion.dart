import 'package:flutter/material.dart';

import 'motion_spec.dart';

export 'motion_spec.dart' show AppMotionSpec;

/// Sistema global de animaciones cómodas y sutiles (Anti-Mareo) para SecureDeck.
///
/// Principios:
/// - Duraciones cortas y naturales: 160ms (micro), 240ms (estado/contenido), 280ms (navegación).
/// - Curvas suaves sin rebotes bruscos (`Curves.easeOutCubic`, `Curves.easeInOutCubic`).
/// - Respeto estricto a accesibilidad: `MediaQuery.maybeDisableAnimationsOf(context) ?? false`.
class AppMotion {
  const AppMotion._();

  static const Duration micro = AppMotionSpec.microDuration;
  static const Duration state = AppMotionSpec.stateDuration;
  static const Duration route = AppMotionSpec.routeDuration;
  static const Duration reverseRoute = AppMotionSpec.reverseRouteDuration;

  static const Curve standardCurve = Curves.easeOutCubic;
  static const Curve smoothCurve = Curves.easeInOutCubic;

  /// Comprueba si el usuario tiene activada la reducción de movimiento en el sistema.
  static bool isReducedMotion(BuildContext context) {
    return MediaQuery.maybeDisableAnimationsOf(context) ?? false;
  }

  /// Resuelve una duración respetando la preferencia de accesibilidad del sistema.
  static Duration duration(BuildContext context, Duration base) {
    return AppMotionSpec.resolveDuration(
      base,
      disableAnimations: isReducedMotion(context),
    );
  }

  /// Resuelve la escala sutil al pulsar un botón (0.96 - 0.98) o 1.0 si se reducen animaciones.
  static double pressScale(
    BuildContext context, {
    required bool pressed,
    double activeScale = AppMotionSpec.pressedScale,
  }) {
    return AppMotionSpec.resolvePressedScale(
      pressed: pressed,
      disableAnimations: isReducedMotion(context),
      activeScale: activeScale,
    );
  }

  /// Transición de fundido suave para `AnimatedSwitcher` (sin zoom brusco).
  static Widget fadeTransitionBuilder(
    Widget child,
    Animation<double> animation,
  ) {
    return FadeTransition(
      opacity: CurvedAnimation(
        parent: animation,
        curve: standardCurve,
      ),
      child: child,
    );
  }
}

/// Ruta de navegación suave que sustituye los saltos bruscos de `MaterialPageRoute`
/// por un fundido + micro-desplazamiento sutil de 0.03 en el eje configurado.
/// Si el usuario tiene activada la reducción de movimiento, renderiza directamente sin animación.
class AppPageRoute<T> extends PageRouteBuilder<T> {
  AppPageRoute({
    required WidgetBuilder builder,
    Axis slideAxis = Axis.vertical,
    super.settings,
    super.fullscreenDialog,
  }) : super(
          transitionDuration: AppMotion.route,
          reverseTransitionDuration: AppMotion.reverseRoute,
          pageBuilder: (context, animation, secondaryAnimation) =>
              builder(context),
          transitionsBuilder: (context, animation, secondaryAnimation, child) {
            final reduced = AppMotion.isReducedMotion(context);
            if (reduced) return child;

            final curved = CurvedAnimation(
              parent: animation,
              curve: AppMotion.standardCurve,
              reverseCurve: AppMotion.smoothCurve,
            );
            final fraction = AppMotionSpec.resolveSlideFraction(
              disableAnimations: false,
            );
            final beginOffset = slideAxis == Axis.horizontal
                ? Offset(fraction, 0.0)
                : Offset(0.0, fraction);

            return FadeTransition(
              opacity: curved,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: beginOffset,
                  end: Offset.zero,
                ).animate(curved),
                child: child,
              ),
            );
          },
        );
}

/// Envoltorio reutilizable de micro-interacción táctil (`AnimatedScale` 0.97 en 160ms).
/// Respeta automáticamente `MediaQuery.maybeDisableAnimationsOf(context)`.
class SubtleTapScale extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double pressedScale;
  final bool enabled;

  const SubtleTapScale({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.pressedScale = AppMotionSpec.pressedScale,
    this.enabled = true,
  });

  @override
  State<SubtleTapScale> createState() => _SubtleTapScaleState();
}

class _SubtleTapScaleState extends State<SubtleTapScale> {
  bool _isPressed = false;

  void _setPressed(bool value) {
    if (!widget.enabled || _isPressed == value) return;
    setState(() => _isPressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final scale = AppMotion.pressScale(
      context,
      pressed: _isPressed && widget.enabled,
      activeScale: widget.pressedScale,
    );
    final dur = AppMotion.duration(context, AppMotion.micro);

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTapDown: widget.enabled ? (_) => _setPressed(true) : null,
      onTapUp: widget.enabled ? (_) => _setPressed(false) : null,
      onTapCancel: widget.enabled ? () => _setPressed(false) : null,
      onTap: widget.enabled ? widget.onTap : null,
      onLongPress: widget.enabled ? widget.onLongPress : null,
      child: AnimatedScale(
        scale: scale,
        duration: dur,
        curve: AppMotion.standardCurve,
        child: widget.child,
      ),
    );
  }
}

/// `AnimatedSwitcher` estandarizado con fundido suave (240ms) y respeto a accesibilidad.
class SmoothStateSwitcher extends StatelessWidget {
  final Widget child;
  final Duration duration;

  const SmoothStateSwitcher({
    super.key,
    required this.child,
    this.duration = AppMotion.state,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: AppMotion.duration(context, duration),
      switchInCurve: AppMotion.standardCurve,
      switchOutCurve: AppMotion.smoothCurve,
      transitionBuilder: AppMotion.fadeTransitionBuilder,
      child: child,
    );
  }
}

/// Diálogo modal con transición suave (fundido + escala sutil 0.95 → 1.0)
/// que elimina los saltos bruscos de `showDialog` y respeta la reducción de movimiento.
Future<T?> showSmoothDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color barrierColor = const Color(0x99000000),
}) {
  final reduced = AppMotion.isReducedMotion(context);
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: barrierColor,
    transitionDuration: reduced
        ? Duration.zero
        : const Duration(milliseconds: 220),
    pageBuilder: (dialogCtx, animation, secondaryAnimation) =>
        builder(dialogCtx),
    transitionBuilder: (dialogCtx, animation, secondaryAnimation, child) {
      if (reduced) return child;
      final curved = CurvedAnimation(
        parent: animation,
        curve: AppMotion.standardCurve,
        reverseCurve: AppMotion.smoothCurve,
      );
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.95, end: 1.0).animate(curved),
          child: child,
        ),
      );
    },
  );
}
