import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../protocol/remote_models.dart';
import '../../transport/control_client.dart';
import '../utils/app_motion.dart';
import '../widgets/app_background.dart';

/// Pantalla completa de Trackpad + Teclado Remoto ergonómica para una sola mano.
/// - Superficie táctil de portátil (1 dedo mover, 1 toque clic izq, 2 toques doble clic,
///   2 dedos/pulsación larga clic der, 2 dedos arrastrar o barra lateral derecha = scroll 1 pulgar).
/// - Botones grandes de Clic Izquierdo / Derecho y fila de teclas rápidas en la zona del pulgar.
/// - Teclado nativo con soporte Unicode completo (ñ, acentos, símbolos).
/// - En Landscape: Trackpad amplio a la izquierda, botones y teclas rápidas a la derecha.
class InputPadScreen extends StatefulWidget {
  final RemoteControlClient controlClient;

  const InputPadScreen({
    super.key,
    required this.controlClient,
  });

  @override
  State<InputPadScreen> createState() => _InputPadScreenState();
}

class _InputPadScreenState extends State<InputPadScreen>
    with WidgetsBindingObserver {
  double _sensitivity = 1.6;
  bool _showKeyboardBar = false;
  final TextEditingController _textController = TextEditingController();
  final FocusNode _textFocusNode = FocusNode();

  // Acumulador de deltas con curva de aceleración y ticker fluido (~83 Hz) sin saturar wss://
  final TouchpadDeltaCoalescer _coalescer = TouchpadDeltaCoalescer();
  Timer? _dispatchTicker;
  StreamSubscription<DeckConnectionState>? _connStateSub;
  DeckConnectionState _connectionState = DeckConnectionState.disconnected;

  // Seguimiento multi-touch en el trackpad
  int _activePointers = 0;
  int _maxPointersInGesture = 0;
  Offset? _lastFocalPoint;
  bool _movedDuringGesture = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _connectionState = widget.controlClient.state;
    _connStateSub = widget.controlClient.stateStream.listen((state) {
      if (mounted) {
        setState(() => _connectionState = state);
      }
    });
    if (!widget.controlClient.isConnected) {
      widget.controlClient.ensureConnected();
    }
  }

  @override
  void dispose() {
    _stopDispatchTicker(flushRemaining: false);
    _connStateSub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _textController.dispose();
    _textFocusNode.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      _stopDispatchTicker(flushRemaining: false);
    } else if (state == AppLifecycleState.resumed) {
      widget.controlClient.ensureConnected();
    }
  }

  void _ensureDispatchTicker() {
    if (_dispatchTicker != null) return;
    _dispatchTicker = Timer.periodic(
      const Duration(milliseconds: 12),
      (_) => _flushCoalescedInput(),
    );
  }

  void _stopDispatchTicker({bool flushRemaining = true}) {
    if (flushRemaining) {
      _flushCoalescedInput();
    } else {
      _coalescer.clear();
    }
    _dispatchTicker?.cancel();
    _dispatchTicker = null;
  }

  void _flushCoalescedInput() {
    if (!widget.controlClient.isConnected) {
      _coalescer.clear();
      return;
    }
    final move = _coalescer.takePendingMove();
    if (move != null && (move.dx != 0 || move.dy != 0)) {
      widget.controlClient.sendMouseMoveRelative(dx: move.dx, dy: move.dy);
    }
    final scroll = _coalescer.takePendingScroll();
    if (scroll != null && (scroll.deltaY != 0 || scroll.deltaX != 0)) {
      widget.controlClient.sendMouseScroll(
        deltaY: scroll.deltaY,
        deltaX: scroll.deltaX,
      );
    }
  }

  void _cycleSensitivity() {
    HapticFeedback.selectionClick();
    setState(() {
      if (_sensitivity < 1.2) {
        _sensitivity = 1.6;
      } else if (_sensitivity < 2.0) {
        _sensitivity = 2.4;
      } else {
        _sensitivity = 1.0;
      }
    });
  }

  void _toggleKeyboard() {
    HapticFeedback.lightImpact();
    setState(() => _showKeyboardBar = !_showKeyboardBar);
    if (_showKeyboardBar) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _textFocusNode.requestFocus();
      });
    } else {
      _textFocusNode.unfocus();
    }
  }

  void _sendClick(String button) {
    HapticFeedback.lightImpact();
    if (!widget.controlClient.isConnected) {
      widget.controlClient.ensureConnected();
      return;
    }
    _flushCoalescedInput();
    widget.controlClient.sendMouseMoveRelative(dx: 0, dy: 0, button: button);
  }

  Future<void> _sendSpecialKey(String key) async {
    HapticFeedback.selectionClick();
    try {
      await widget.controlClient.sendKeyboardKey(key);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'Error enviando tecla: ${e.toString().replaceAll('Exception: ', '')}',
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    }
  }

  Future<void> _submitTypedText({bool sendEnter = false}) async {
    final text = _textController.text;
    if (text.isEmpty) {
      if (sendEnter) {
        await _sendSpecialKey('enter');
      }
      return;
    }
    _textController.clear();
    HapticFeedback.lightImpact();
    try {
      // Dividir en bloques seguros <= 256 caracteres
      for (var i = 0; i < text.length; i += 240) {
        final end = (i + 240 < text.length) ? i + 240 : text.length;
        await widget.controlClient.sendKeyboardType(text.substring(i, end));
      }
      if (sendEnter) {
        await widget.controlClient.sendKeyboardKey('enter');
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'Error escribiendo texto: ${e.toString().replaceAll('Exception: ', '')}',
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isLandscape = constraints.maxWidth > constraints.maxHeight;

        return AppBackground(
          child: Scaffold(
            backgroundColor: Colors.transparent,
          appBar: AppBar(
            backgroundColor: const Color(0xFF11141C),
            elevation: 0,
            toolbarHeight: isLandscape ? 40 : 50,
            title: Row(
              children: [
                const Icon(Icons.touch_app_rounded,
                    color: Color(0xFF06B6D4), size: 20),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    'Trackpad y Teclado',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: isLandscape ? 14 : 16,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _connectionState == DeckConnectionState.connected
                        ? const Color(0xFF10B981)
                        : (_connectionState == DeckConnectionState.disconnected
                            ? const Color(0xFFEF4444)
                            : const Color(0xFFF59E0B)),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFF06B6D4),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                icon: const Icon(Icons.speed_rounded, size: 17),
                label: Text(
                  '${_sensitivity.toStringAsFixed(1)}x',
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 12),
                ),
                onPressed: _cycleSensitivity,
              ),
              IconButton(
                icon: Icon(
                  _showKeyboardBar
                      ? Icons.keyboard_hide_rounded
                      : Icons.keyboard_rounded,
                  color: _showKeyboardBar
                      ? const Color(0xFF06B6D4)
                      : Colors.white70,
                ),
                tooltip: 'Mostrar/Ocultar teclado',
                onPressed: _toggleKeyboard,
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                AnimatedSize(
                  duration: AppMotion.duration(context, AppMotion.state),
                  curve: AppMotion.standardCurve,
                  child: SmoothStateSwitcher(
                    child: _connectionState != DeckConnectionState.connected
                        ? Container(
                            key: ValueKey<DeckConnectionState>(
                              _connectionState,
                            ),
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 6),
                            color: const Color(0xFFF59E0B).withOpacity(0.16),
                            child: Row(
                              children: [
                                const Icon(Icons.wifi_tethering_error_rounded,
                                    color: Color(0xFFF59E0B), size: 16),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    _connectionState ==
                                            DeckConnectionState.disconnected
                                        ? 'Conexión wss:// pausada. Pulsa Reconectar.'
                                        : 'Reconectando con el PC...',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Color(0xFFFDE68A),
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                TextButton(
                                  style: TextButton.styleFrom(
                                    foregroundColor: Colors.white,
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 10, vertical: 4),
                                    minimumSize: const Size(0, 28),
                                  ),
                                  onPressed: () =>
                                      widget.controlClient.ensureConnected(),
                                  child: const Text(
                                    'Reconectar',
                                    style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.bold),
                                  ),
                                ),
                              ],
                            ),
                          )
                        : const SizedBox.shrink(
                            key: ValueKey<String>('connected_banner_hidden'),
                          ),
                  ),
                ),
                AnimatedSize(
                  duration: AppMotion.duration(context, AppMotion.state),
                  curve: AppMotion.standardCurve,
                  child: SmoothStateSwitcher(
                    child: _showKeyboardBar
                        ? KeyedSubtree(
                            key: const ValueKey<String>('kb_bar_open'),
                            child: _buildKeyboardInputBar(),
                          )
                        : const SizedBox.shrink(
                            key: ValueKey<String>('kb_bar_closed'),
                          ),
                  ),
                ),
                Expanded(
                  child: isLandscape
                      ? Row(
                          children: [
                            // Izquierda: Trackpad amplio + barra de scroll 1 pulgar
                            Expanded(
                              flex: 7,
                              child: Padding(
                                padding: const EdgeInsets.all(10),
                                child: _buildTrackpadWithScrollStrip(),
                              ),
                            ),
                            // Derecha: Columna ergonómica con botones de clic y teclas rápidas
                            Expanded(
                              flex: 4,
                              child: SingleChildScrollView(
                                padding:
                                    const EdgeInsets.fromLTRB(0, 10, 10, 10),
                                child: Column(
                                  children: [
                                    _buildClickButtonsRow(height: 52),
                                    const SizedBox(height: 10),
                                    _buildQuickKeysWrap(isLandscape: true),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        )
                      : Column(
                          children: [
                            // Superficie amplia de Trackpad + Scroll 1 pulgar
                            Expanded(
                              child: Padding(
                                padding:
                                    const EdgeInsets.fromLTRB(12, 10, 12, 10),
                                child: _buildTrackpadWithScrollStrip(),
                              ),
                            ),
                            // Zona cómoda del pulgar: Clic Izquierdo / Derecho + Teclas Rápidas
                            Padding(
                              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                              child: _buildClickButtonsRow(height: 54),
                            ),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                              child: _buildQuickKeysStrip(),
                            ),
                          ],
                        ),
                ),
              ],
            ),
          ),
        ),
        );
      },
    );
  }

  Widget _buildKeyboardInputBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: const BoxDecoration(
        color: Color(0xFF11141C),
        border: Border(bottom: BorderSide(color: Color(0xFF1E2436))),
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _textController,
              focusNode: _textFocusNode,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _submitTypedText(sendEnter: true),
              style: const TextStyle(color: Colors.white, fontSize: 14),
              decoration: InputDecoration(
                hintText: 'Escribe texto (soporta ñ, acentos y símbolos)...',
                hintStyle: const TextStyle(color: Colors.white38, fontSize: 13),
                filled: true,
                fillColor: const Color(0xFF090A0F),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            height: 48,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF06B6D4),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10)),
              ),
              icon: const Icon(Icons.send_rounded,
                  color: Colors.black87, size: 18),
              label: const Text(
                'Enviar',
                style: TextStyle(
                    color: Colors.black87, fontWeight: FontWeight.bold),
              ),
              onPressed: () => _submitTypedText(sendEnter: false),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTrackpadWithScrollStrip() {
    return Row(
      children: [
        // Área táctil principal del Trackpad
        Expanded(
          child: Listener(
            onPointerDown: (_) {
              _activePointers++;
              if (_activePointers > _maxPointersInGesture) {
                _maxPointersInGesture = _activePointers;
              }
            },
            onPointerUp: (_) {
              _activePointers = (_activePointers - 1).clamp(0, 10);
              if (_activePointers == 0) {
                if (!_movedDuringGesture && _maxPointersInGesture == 2) {
                  _sendClick('right');
                }
                _maxPointersInGesture = 0;
                _movedDuringGesture = false;
                _lastFocalPoint = null;
              }
            },
            onPointerCancel: (_) {
              _activePointers = (_activePointers - 1).clamp(0, 10);
              if (_activePointers == 0) {
                _maxPointersInGesture = 0;
                _movedDuringGesture = false;
                _lastFocalPoint = null;
              }
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                if (_maxPointersInGesture <= 1) {
                  _sendClick('left');
                }
              },
              onDoubleTap: () => _sendClick('double_left'),
              onLongPress: () {
                if (!_movedDuringGesture) {
                  HapticFeedback.mediumImpact();
                  _sendClick('right');
                }
              },
              onScaleStart: (details) {
                _lastFocalPoint = details.localFocalPoint;
                _movedDuringGesture = false;
                _ensureDispatchTicker();
              },
              onScaleUpdate: (details) {
                final prev = _lastFocalPoint;
                final curr = details.localFocalPoint;
                _lastFocalPoint = curr;
                if (prev == null) return;

                final delta = curr - prev;
                if (delta.distance > 1.2) {
                  _movedDuringGesture = true;
                }

                _ensureDispatchTicker();
                if (details.pointerCount >= 2 || _activePointers >= 2) {
                  // Scroll continuo con 2 dedos (vertical y horizontal)
                  _coalescer.addScroll(
                    deltaY: delta.dy * 4.2,
                    deltaX: delta.dx * 3.0,
                  );
                } else {
                  // Movimiento relativo con 1 dedo y curva de aceleración suave
                  _coalescer.addMove(
                    delta.dx,
                    delta.dy,
                    sensitivity: _sensitivity,
                  );
                }
              },
              onScaleEnd: (_) {
                _stopDispatchTicker(flushRemaining: true);
              },
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xFF131722),
                  borderRadius: BorderRadius.circular(20),
                  border:
                      Border.all(color: const Color(0xFF232A3E), width: 1.5),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(19),
                  child: Stack(
                    children: [
                      const Positioned.fill(
                        child: CustomPaint(painter: _TrackpadDotGridPainter()),
                      ),
                      Center(
                        child: IgnorePointer(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.mouse_rounded,
                                size: 32,
                                color: Colors.white.withOpacity(0.14),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '1 dedo mover • Toque = Clic • 2 dedos = Scroll',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: Colors.white.withOpacity(0.24),
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),

        // Barra lateral táctil derecha dedicada para SCROLL CON UN SOLO PULGAR
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onVerticalDragStart: (_) => _ensureDispatchTicker(),
          onVerticalDragUpdate: (details) {
            _ensureDispatchTicker();
            _coalescer.addScroll(deltaY: -details.delta.dy * 5.8);
          },
          onVerticalDragEnd: (_) => _stopDispatchTicker(flushRemaining: true),
          onVerticalDragCancel: () => _stopDispatchTicker(flushRemaining: true),
          child: Container(
            width: 46,
            decoration: BoxDecoration(
              color: const Color(0xFF141926),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: const Color(0xFF06B6D4).withOpacity(0.35),
              ),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: Icon(Icons.keyboard_arrow_up_rounded,
                      color: Color(0xFF06B6D4), size: 22),
                ),
                RotatedBox(
                  quarterTurns: 3,
                  child: Text(
                    'SCROLL',
                    style: TextStyle(
                      color: const Color(0xFF06B6D4).withOpacity(0.65),
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.5,
                    ),
                  ),
                ),
                const Padding(
                  padding: EdgeInsets.only(bottom: 12),
                  child: Icon(Icons.keyboard_arrow_down_rounded,
                      color: Color(0xFF06B6D4), size: 22),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildClickButtonsRow({required double height}) {
    return Row(
      children: [
        Expanded(
          child: SizedBox(
            height: height,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF1A2030),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: const BorderSide(color: Color(0xFF2D3650)),
                ),
              ),
              onPressed: () => _sendClick('left'),
              child: const Text(
                'Clic Izquierdo',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5),
              ),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: SizedBox(
            height: height,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF1A2030),
                foregroundColor: const Color(0xFFC4B5FD),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(
                    color: const Color(0xFF8B5CF6).withOpacity(0.45),
                  ),
                ),
              ),
              onPressed: () => _sendClick('right'),
              child: const Text(
                'Clic Derecho',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildQuickKeysStrip() {
    return SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          _buildKeyChip(
            label: 'Teclado',
            icon: Icons.keyboard_rounded,
            color: const Color(0xFF06B6D4),
            onTap: _toggleKeyboard,
          ),
          _buildKeyChip(
            label: 'Enter',
            icon: Icons.keyboard_return_rounded,
            color: const Color(0xFF10B981),
            onTap: () => _sendSpecialKey('enter'),
          ),
          _buildKeyChip(
            label: 'Borrar',
            icon: Icons.backspace_outlined,
            color: const Color(0xFFF59E0B),
            onTap: () => _sendSpecialKey('backspace'),
          ),
          _buildKeyChip(
            label: 'Esc',
            color: const Color(0xFFEF4444),
            onTap: () => _sendSpecialKey('escape'),
          ),
          _buildKeyChip(
            label: 'Copiar',
            icon: Icons.copy_rounded,
            onTap: () => _sendSpecialKey('copy'),
          ),
          _buildKeyChip(
            label: 'Pegar',
            icon: Icons.paste_rounded,
            onTap: () => _sendSpecialKey('paste'),
          ),
          _buildKeyChip(
            label: 'Deshacer',
            icon: Icons.undo_rounded,
            onTap: () => _sendSpecialKey('undo'),
          ),
          _buildKeyChip(
            label: 'Tab',
            onTap: () => _sendSpecialKey('tab'),
          ),
          _buildKeyChip(
            label: 'Alt+Tab',
            onTap: () => _sendSpecialKey('alt_tab'),
          ),
          _buildKeyChip(
            label: 'Win+D',
            onTap: () => _sendSpecialKey('win_d'),
          ),
        ],
      ),
    );
  }

  Widget _buildQuickKeysWrap({required bool isLandscape}) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        _buildKeyChip(
          label: 'Teclado',
          icon: Icons.keyboard_rounded,
          color: const Color(0xFF06B6D4),
          onTap: _toggleKeyboard,
          marginRight: 0,
        ),
        _buildKeyChip(
          label: 'Enter',
          icon: Icons.keyboard_return_rounded,
          color: const Color(0xFF10B981),
          onTap: () => _sendSpecialKey('enter'),
          marginRight: 0,
        ),
        _buildKeyChip(
          label: 'Borrar',
          icon: Icons.backspace_outlined,
          color: const Color(0xFFF59E0B),
          onTap: () => _sendSpecialKey('backspace'),
          marginRight: 0,
        ),
        _buildKeyChip(
          label: 'Esc',
          color: const Color(0xFFEF4444),
          onTap: () => _sendSpecialKey('escape'),
          marginRight: 0,
        ),
        _buildKeyChip(
          label: 'Copiar',
          icon: Icons.copy_rounded,
          onTap: () => _sendSpecialKey('copy'),
          marginRight: 0,
        ),
        _buildKeyChip(
          label: 'Pegar',
          icon: Icons.paste_rounded,
          onTap: () => _sendSpecialKey('paste'),
          marginRight: 0,
        ),
        _buildKeyChip(
          label: 'Alt+Tab',
          onTap: () => _sendSpecialKey('alt_tab'),
          marginRight: 0,
        ),
        _buildKeyChip(
          label: 'Win+D',
          onTap: () => _sendSpecialKey('win_d'),
          marginRight: 0,
        ),
      ],
    );
  }

  Widget _buildKeyChip({
    required String label,
    IconData? icon,
    Color color = const Color(0xFFCBD5E1),
    required VoidCallback onTap,
    double marginRight = 8,
  }) {
    return Container(
      margin: EdgeInsets.only(right: marginRight),
      child: Material(
        color: const Color(0xFF161B29),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 46, minWidth: 56),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: color.withOpacity(0.32)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 16, color: color),
                  const SizedBox(width: 6),
                ],
                Text(
                  label,
                  style: TextStyle(
                    color: color,
                    fontWeight: FontWeight.bold,
                    fontSize: 12.5,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TrackpadDotGridPainter extends CustomPainter {
  const _TrackpadDotGridPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withOpacity(0.05)
      ..style = PaintingStyle.fill;

    const spacing = 22.0;
    for (double x = spacing; x < size.width; x += spacing) {
      for (double y = spacing; y < size.height; y += spacing) {
        canvas.drawCircle(Offset(x, y), 1.2, paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
