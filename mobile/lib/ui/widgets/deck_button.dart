import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../utils/app_motion.dart';

/// Botón táctil reactivo estilo Stream Deck con microanimación de escala y vibración háptica.
class DeckButton extends StatefulWidget {
  final String label;
  final IconData icon;
  final Widget? iconWidget;
  final Color accentColor;
  final Future<void> Function() onPressed;
  final String? subtitle;

  const DeckButton({
    super.key,
    required this.label,
    required this.icon,
    required this.onPressed,
    this.iconWidget,
    this.accentColor = const Color(0xFF6366F1), // Indigo por defecto
    this.subtitle,
  });

  @override
  State<DeckButton> createState() => _DeckButtonState();
}

class _DeckButtonState extends State<DeckButton> {
  bool _isPressed = false;
  bool _isLoading = false;
  bool _isError = false;

  Future<void> _handleTap() async {
    if (_isLoading) return;

    // Feedback háptico instantáneo al toque
    HapticFeedback.lightImpact();

    setState(() {
      _isLoading = true;
      _isError = false;
    });

    try {
      await widget.onPressed();
    } catch (_) {
      if (mounted) {
        setState(() {
          _isError = true;
        });
        HapticFeedback.heavyImpact();
      }
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final effectiveColor =
        _isError ? const Color(0xFFEF4444) : widget.accentColor;
    final microDur = AppMotion.duration(context, AppMotion.micro);
    final stateDur = AppMotion.duration(context, AppMotion.state);

    return Semantics(
        button: true,
        enabled: !_isLoading,
        label: [widget.label, if (widget.subtitle != null) widget.subtitle!]
            .join(', '),
        excludeSemantics: true,
        onTap: _isLoading ? null : _handleTap,
        child: GestureDetector(
          onTapDown: (_) => setState(() => _isPressed = true),
          onTapUp: (_) => setState(() => _isPressed = false),
          onTapCancel: () => setState(() => _isPressed = false),
          onTap: _handleTap,
          child: AnimatedScale(
            scale: AppMotion.pressScale(
              context,
              pressed: _isPressed,
              activeScale: AppMotionSpec.pressedScaleDeck,
            ),
            duration: microDur,
            curve: AppMotion.standardCurve,
            child: AnimatedContainer(
              duration: microDur,
              curve: AppMotion.standardCurve,
              decoration: BoxDecoration(
                color: const Color(0xFF161821),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: effectiveColor.withOpacity(_isLoading ? 0.8 : 0.25),
                  width: 1.5,
                ),
                boxShadow: [
                  BoxShadow(
                    color: effectiveColor.withOpacity(_isPressed ? 0.3 : 0.08),
                    blurRadius: _isPressed ? 16 : 8,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: Stack(
                  children: [
                    // Resplandor de fondo suave
                    Positioned(
                      top: -20,
                      right: -20,
                      child: Container(
                        width: 70,
                        height: 70,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: effectiveColor.withOpacity(0.06),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 10),
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final isCompact = constraints.maxHeight < 92;
                          final iconSize = isCompact ? 24.0 : 32.0;
                          final gap = isCompact ? 6.0 : 10.0;

                          return Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: constraints.hasBoundedHeight
                                ? MainAxisSize.max
                                : MainAxisSize.min,
                            children: [
                              // Icono o Spinner de ejecución
                              Center(
                                child: AnimatedSwitcher(
                                  duration: stateDur,
                                  switchInCurve: AppMotion.standardCurve,
                                  switchOutCurve: AppMotion.smoothCurve,
                                  transitionBuilder:
                                      AppMotion.fadeTransitionBuilder,
                                  child: _isLoading
                                      ? SizedBox(
                                          key: const ValueKey(
                                              'deck_btn_loading'),
                                          width: iconSize,
                                          height: iconSize,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 3,
                                            valueColor:
                                                AlwaysStoppedAnimation<Color>(
                                                    effectiveColor),
                                          ),
                                        )
                                      : (widget.iconWidget != null
                                          ? SizedBox(
                                              key: ValueKey(
                                                  'custom_icon_${widget.label}'),
                                              width: iconSize,
                                              height: iconSize,
                                              child: Center(
                                                child: widget.iconWidget,
                                              ),
                                            )
                                          : Icon(
                                              widget.icon,
                                              key: ValueKey(
                                                  widget.icon.codePoint),
                                              size: iconSize,
                                              color: effectiveColor,
                                            )),
                                ),
                              ),
                              SizedBox(height: gap),
                              // Título del botón
                              Flexible(
                                child: Text(
                                  widget.label,
                                  textAlign: TextAlign.center,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: const Color(0xFFF1F5F9),
                                    fontSize: isCompact ? 12.5 : 14,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.2,
                                  ),
                                ),
                              ),
                              if (widget.subtitle != null) ...[
                                const SizedBox(height: 2),
                                Flexible(
                                  child: Text(
                                    widget.subtitle!,
                                    textAlign: TextAlign.center,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: const Color(0xFF94A3B8)
                                          .withOpacity(0.8),
                                      fontSize: isCompact ? 9.5 : 10,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ));
  }
}
