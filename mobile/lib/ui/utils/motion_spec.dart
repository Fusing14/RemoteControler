/// Especificación pura en Dart del sistema global de movimiento (Anti-Mareo).
/// Sin dependencias de Flutter para permitir validación unitaria en Dart puro.
library;

/// Constantes y resolvedores puros de movimiento suave, corto y respetuoso con accesibilidad.
class AppMotionSpec {
  const AppMotionSpec._();

  /// Micro-interacciones táctiles (pulsación, selección, bordes): 160 ms.
  static const Duration microDuration = Duration(milliseconds: 160);

  /// Transiciones de estado o cambio de contenido (carátula, badges, paneles): 240 ms.
  static const Duration stateDuration = Duration(milliseconds: 240);

  /// Navegación suave entre pantallas: 280 ms.
  static const Duration routeDuration = Duration(milliseconds: 280);

  /// Navegación de regreso ligeramente más ágil: 220 ms.
  static const Duration reverseRouteDuration = Duration(milliseconds: 220);

  /// Desplazamiento sutil de entrada (3% del eje, nunca mareante).
  static const double subtleSlideFraction = 0.03;

  /// Escala sutil al pulsar un botón (rango anti-mareo 0.96 - 0.98).
  static const double pressedScale = 0.97;
  static const double pressedScaleDeck = 0.96;

  /// Devuelve `Duration.zero` si el usuario activó reducción de movimiento en el SO.
  static Duration resolveDuration(
    Duration base, {
    required bool disableAnimations,
  }) {
    if (disableAnimations) return Duration.zero;
    return base;
  }

  /// Devuelve la escala táctil segura (1.0 si no está pulsado o con movimiento reducido).
  static double resolvePressedScale({
    required bool pressed,
    required bool disableAnimations,
    double activeScale = pressedScale,
  }) {
    if (!pressed || disableAnimations) return 1.0;
    return activeScale.clamp(0.96, 0.98);
  }

  /// Devuelve la fracción de micro-desplazamiento (0.0 si movimiento reducido).
  static double resolveSlideFraction({
    required bool disableAnimations,
    double fraction = subtleSlideFraction,
  }) {
    if (disableAnimations) return 0.0;
    return fraction.clamp(0.0, 0.04);
  }
}
