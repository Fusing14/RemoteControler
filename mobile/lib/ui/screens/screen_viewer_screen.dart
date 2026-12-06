import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../transport/control_client.dart';
import '../utils/touch_coordinate_mapper.dart';
import '../widgets/standby_wrapper.dart';

/// Pantalla para visualización del escritorio del PC en tiempo real con zoom interactivo,
/// soporte multimonitor y mapeo táctil 1:1.
/// En horizontal (Landscape) activa modo inmersivo (immersiveSticky) y reemplaza la barra
/// superior fija por una píldora flotante colapsable para aprovechar casi el 100% de pantalla.
class ScreenViewerScreen extends StatefulWidget {
  final RemoteControlClient controlClient;

  const ScreenViewerScreen({
    super.key,
    required this.controlClient,
  });

  @override
  State<ScreenViewerScreen> createState() => _ScreenViewerScreenState();
}

class _ScreenViewerScreenState extends State<ScreenViewerScreen>
    with WidgetsBindingObserver {
  bool _isStreaming = true;
  bool _isLoopRunning = false;
  bool _pausedByLifecycle = false;
  bool _highQualityMode = false; // false = Fluido (Máx. FPS), true = Alta Calidad (Nitidez)

  // Notificadores aislados para evitar reconstruir todo el árbol de widgets en cada frame (30-60 FPS)
  final ValueNotifier<Uint8List?> _frameNotifier =
      ValueNotifier<Uint8List?>(null);
  final ValueNotifier<({int fps, int latencyMs})> _metricsNotifier =
      ValueNotifier<({int fps, int latencyMs})>((fps: 0, latencyMs: 0));

  int _inFlightRequests = 0;
  int _frameCount = 0;
  DateTime _lastFpsCheck = DateTime.now();
  bool _isLoading = true;
  String? _errorMessage;
  int _monitorIndex = 1;
  int _monitorCount = 1;
  int _imageWidth = 1280;
  int _imageHeight = 720;
  final TransformationController _transformationController =
      TransformationController();

  // Control de gestos concurrentes para evitar clics accidentales durante zoom/pan
  int _activePointers = 0;
  bool _isMultiTouchGesture = false;
  bool _didPanOrZoomInGesture = false;
  Matrix4? _matrixAtInteractionStart;
  DateTime _lastZoomOrPanEndTime = DateTime.fromMillisecondsSinceEpoch(0);

  // Lista de efectos visuales táctiles (ripple pulsante)
  final List<ClickRippleEffect> _ripples = [];
  Timer? _rippleTimer;
  Size? _lastContainerSize;

  // Estado de modo inmersivo y píldora flotante en Landscape
  bool _isImmersiveActive = false;
  bool _landscapePillExpanded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    StandbyController.acquireSuppression('screen_viewer');
    _startStreamingLoop();
  }

  @override
  void dispose() {
    _isStreaming = false;
    StandbyController.releaseSuppression('screen_viewer');
    _rippleTimer?.cancel();
    _rippleTimer = null;
    _ripples.clear();
    if (_isImmersiveActive) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    WidgetsBinding.instance.removeObserver(this);
    _transformationController.dispose();
    _frameNotifier.dispose();
    _metricsNotifier.dispose();
    super.dispose();
  }

  void _toggleQualityMode() {
    HapticFeedback.selectionClick();
    setState(() {
      _highQualityMode = !_highQualityMode;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _highQualityMode
              ? 'Modo Alta Calidad (1080p • Nitidez)'
              : 'Modo Fluido (Máx. FPS • Baja Latencia)',
        ),
        duration: const Duration(milliseconds: 1200),
        backgroundColor:
            _highQualityMode ? const Color(0xFF8B5CF6) : const Color(0xFF10B981),
      ),
    );
  }

  void _syncImmersiveMode(bool wantImmersive) {
    if (_isImmersiveActive == wantImmersive) return;
    _isImmersiveActive = wantImmersive;
    if (wantImmersive) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      if (_isStreaming) {
        _pausedByLifecycle = true;
        _isStreaming = false;
      }
    } else if (state == AppLifecycleState.resumed) {
      if (_pausedByLifecycle && mounted) {
        _pausedByLifecycle = false;
        setState(() {
          _isStreaming = true;
        });
        _startStreamingLoop();
      }
    }
  }

  Future<void> _fetchSingleFrame() async {
    _inFlightRequests++;
    final stopwatch = Stopwatch()..start();
    try {
      final res = await widget.controlClient.sendCommand(
        commandId: 'SCREEN_FRAME',
        payload: _highQualityMode
            ? {
                'max_width': 1920,
                'max_height': 1080,
                'quality': 82,
                'monitor_index': _monitorIndex,
              }
            : {
                'max_width': 1024,
                'max_height': 576,
                'quality': 54,
                'monitor_index': _monitorIndex,
              },
        timeout: const Duration(seconds: 3),
      );
      stopwatch.stop();
      if (!mounted) return;

      final status = res['status'] as String?;
      if (status == 'SUCCESS') {
        final data = res['data'] as Map<String, dynamic>?;
        final frameB64 = data?['frame'] as String?;
        final detectedCount = data?['monitor_count'] as int? ?? 1;
        final w = data?['width'] as int?;
        final h = data?['height'] as int?;

        if (frameB64 != null) {
          final bytes = base64Decode(frameB64);
          if (w != null && h != null && w > 0 && h > 0) {
            _imageWidth = w;
            _imageHeight = h;
          } else {
            final jpegDims = TouchCoordinateMapper.extractJpegDimensions(bytes);
            if (jpegDims != null) {
              _imageWidth = jpegDims.width;
              _imageHeight = jpegDims.height;
            }
          }

          final needStructuralRebuild = _isLoading ||
              _errorMessage != null ||
              _monitorCount != detectedCount;
          _frameNotifier.value = bytes;

          if (needStructuralRebuild) {
            setState(() {
              _monitorCount = detectedCount;
              _isLoading = false;
              _errorMessage = null;
            });
          }

          _frameCount++;
          final now = DateTime.now();
          final elapsedMs = now.difference(_lastFpsCheck).inMilliseconds;
          if (elapsedMs >= 500) {
            final computedFps = ((_frameCount * 1000) / elapsedMs).round();
            _metricsNotifier.value = (
              fps: computedFps,
              latencyMs: stopwatch.elapsedMilliseconds,
            );
            _frameCount = 0;
            _lastFpsCheck = now;
          }
        }
      } else {
        setState(() {
          _errorMessage =
              res['message'] as String? ?? 'Error al capturar pantalla.';
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = e
              .toString()
              .replaceAll('NetworkConnectionException: ', '')
              .replaceAll('Exception: ', '');
          _isLoading = false;
        });
      }
      await Future.delayed(const Duration(milliseconds: 500));
    } finally {
      _inFlightRequests = (_inFlightRequests - 1).clamp(0, 10);
    }
  }

  /// Pipeline adaptativo de 30–60 FPS con backpressure estricto (máx. 1–2 frames en vuelo)
  /// para aprovechar el ancho de banda sin acumular jamás latencia ni retraso.
  Future<void> _startStreamingLoop() async {
    if (_isLoopRunning) return;
    _isLoopRunning = true;
    try {
      while (mounted && _isStreaming) {
        final tickStart = DateTime.now();
        final currentLatency = _metricsNotifier.value.latencyMs;
        // Permitir 2 frames en vuelo solo en modo Fluido con red rápida (<45ms) para máxima cadencia
        final maxInFlight = (!_highQualityMode && currentLatency < 45) ? 2 : 1;

        if (_inFlightRequests < maxInFlight) {
          if (maxInFlight == 1) {
            await _fetchSingleFrame();
          } else {
            unawaited(_fetchSingleFrame());
          }
        }

        // Ritmo objetivo ~60 FPS (16ms) sin esperas artificiales largas
        final spentMs = DateTime.now().difference(tickStart).inMilliseconds;
        final paceWait = 16 - spentMs;
        if (paceWait > 0) {
          await Future.delayed(Duration(milliseconds: paceWait));
        } else {
          await Future.delayed(Duration.zero);
        }
      }
    } finally {
      _isLoopRunning = false;
    }
  }

  void _resetZoom() {
    _transformationController.value = Matrix4.identity();
  }

  void _triggerRipple(Offset screenPosition, Color color) {
    final ripple = ClickRippleEffect(position: screenPosition, color: color);
    setState(() {
      _ripples.add(ripple);
    });

    _rippleTimer?.cancel();
    _rippleTimer = Timer.periodic(const Duration(milliseconds: 16), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      final now = DateTime.now();
      _ripples
          .removeWhere((r) => now.difference(r.startTime).inMilliseconds > 450);
      if (_ripples.isEmpty) {
        timer.cancel();
        _rippleTimer = null;
      }
      setState(() {});
    });
  }

  bool _hasMatrixChangedSignificantly(Matrix4? a, Matrix4 b) {
    if (a == null) return false;
    for (int i = 0; i < 16; i++) {
      if ((a.storage[i] - b.storage[i]).abs() > 1.5) {
        return true;
      }
    }
    return false;
  }

  void _handleTouch({
    required Offset localPosition,
    required Size containerSize,
    required String button,
    required Color feedbackColor,
  }) {
    final elapsedSinceZoom =
        DateTime.now().difference(_lastZoomOrPanEndTime).inMilliseconds;
    if (_activePointers > 1 ||
        _isMultiTouchGesture ||
        _didPanOrZoomInGesture ||
        elapsedSinceZoom < 180) {
      return;
    }

    final scenePoint = _transformationController.toScene(localPosition);

    final normPoint = TouchCoordinateMapper.calculateNormalizedCoordinates(
      touchX: scenePoint.dx,
      touchY: scenePoint.dy,
      containerWidth: containerSize.width,
      containerHeight: containerSize.height,
      imageWidth: _imageWidth.toDouble(),
      imageHeight: _imageHeight.toDouble(),
    );

    if (normPoint == null) {
      return;
    }

    _triggerRipple(localPosition, feedbackColor);
    _sendMouseClick(normPoint.x, normPoint.y, button);
  }

  Future<void> _sendMouseClick(
      double xNorm, double yNorm, String button) async {
    try {
      await widget.controlClient.sendMouseClick(
        x: xNorm,
        y: yNorm,
        button: button,
        monitorIndex: _monitorIndex,
      );
    } catch (e) {
      debugPrint('Error enviando interacción de ratón: $e');
    }
  }

  void _selectMonitor(int index) {
    if (_monitorIndex == index) return;
    setState(() {
      _monitorIndex = index;
      _isLoading = true;
      _errorMessage = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          index == 0
              ? 'Mostrando todas las pantallas combinadas'
              : 'Cambiando a Pantalla $index',
        ),
        duration: const Duration(seconds: 1),
        backgroundColor: const Color(0xFF8B5CF6),
      ),
    );
  }

  void _cycleMonitor() {
    if (_monitorCount <= 1) return;
    final next = (_monitorIndex + 1) % (_monitorCount + 1);
    _selectMonitor(next);
  }

  @override
  Widget build(BuildContext context) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    _syncImmersiveMode(isLandscape);

    final titleText = _monitorIndex == 0
        ? 'Todas las Pantallas'
        : 'Pantalla $_monitorIndex${_monitorCount > 1 ? "/$_monitorCount" : ""}';

    final viewerContent = _buildViewerBody();

    // EN HORIZONTAL: Modo inmersivo 100% pantalla completa + píldora flotante colapsable
    if (isLandscape) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            viewerContent,
            Positioned(
              top: 10,
              right: 12,
              child: SafeArea(
                child: _buildLandscapeFloatingPill(),
              ),
            ),
          ],
        ),
      );
    }

    // EN VERTICAL: Barra estándar limpia y chips de monitor abajo
    return Scaffold(
      backgroundColor: const Color(0xFF090A0F),
      appBar: AppBar(
        backgroundColor: const Color(0xFF11141C),
        elevation: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              titleText,
              style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                  color: Colors.white),
            ),
            if (!_isLoading && _errorMessage == null)
              ValueListenableBuilder<({int fps, int latencyMs})>(
                valueListenable: _metricsNotifier,
                builder: (_, metrics, __) {
                  return Text(
                    '${metrics.fps} FPS • ${metrics.latencyMs}ms • ${_highQualityMode ? "HD" : "Fluido"}',
                    style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFF10B981),
                        fontWeight: FontWeight.w600),
                  );
                },
              ),
          ],
        ),
        actions: [
          if (_monitorCount > 1)
            PopupMenuButton<int>(
              icon: const Icon(Icons.screenshot_monitor_rounded,
                  color: Color(0xFF8B5CF6)),
              tooltip: 'Cambiar Pantalla',
              initialValue: _monitorIndex,
              onSelected: _selectMonitor,
              itemBuilder: (ctx) {
                final items = <PopupMenuEntry<int>>[];
                for (int i = 1; i <= _monitorCount; i++) {
                  items.add(
                    PopupMenuItem<int>(
                      value: i,
                      child: Row(
                        children: [
                          Icon(
                            _monitorIndex == i
                                ? Icons.check_circle_rounded
                                : Icons.desktop_windows_rounded,
                            color: _monitorIndex == i
                                ? const Color(0xFF10B981)
                                : Colors.white70,
                            size: 20,
                          ),
                          const SizedBox(width: 10),
                          Text('Pantalla $i${i == 1 ? " (Principal)" : ""}'),
                        ],
                      ),
                    ),
                  );
                }
                items.add(
                  PopupMenuItem<int>(
                    value: 0,
                    child: Row(
                      children: [
                        Icon(
                          _monitorIndex == 0
                              ? Icons.check_circle_rounded
                              : Icons.grid_view_rounded,
                          color: _monitorIndex == 0
                              ? const Color(0xFF10B981)
                              : Colors.white70,
                          size: 20,
                        ),
                        const SizedBox(width: 10),
                        const Text('Todas las pantallas'),
                      ],
                    ),
                  ),
                );
                return items;
              },
            ),
          IconButton(
            icon: Icon(
              _highQualityMode ? Icons.hd_rounded : Icons.speed_rounded,
              color: _highQualityMode
                  ? const Color(0xFF8B5CF6)
                  : const Color(0xFF10B981),
            ),
            tooltip: _highQualityMode
                ? 'Alta Calidad (pulsa para Máx. FPS)'
                : 'Fluido Máx. FPS (pulsa para Alta Calidad)',
            onPressed: _toggleQualityMode,
          ),
          IconButton(
            icon: const Icon(Icons.zoom_out_map, color: Colors.white70),
            tooltip: 'Restablecer Zoom',
            onPressed: _resetZoom,
          ),
          IconButton(
            icon: Icon(
              _isStreaming
                  ? Icons.pause_circle_outline
                  : Icons.play_circle_outline,
              color: _isStreaming ? const Color(0xFF10B981) : Colors.white70,
            ),
            tooltip:
                _isStreaming ? 'Pausar transmisión' : 'Reanudar transmisión',
            onPressed: () {
              setState(() {
                _isStreaming = !_isStreaming;
              });
              if (_isStreaming) {
                _startStreamingLoop();
              }
            },
          ),
        ],
      ),
      bottomNavigationBar: _monitorCount > 1
          ? Container(
              color: const Color(0xFF11141C),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: SafeArea(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      for (int i = 1; i <= _monitorCount; i++) ...[
                        ChoiceChip(
                          label: Text(
                              'Pantalla $i${i == 1 ? " (Principal)" : ""}'),
                          selected: _monitorIndex == i,
                          selectedColor: const Color(0xFF8B5CF6),
                          backgroundColor: const Color(0xFF1E2230),
                          labelStyle: TextStyle(
                            color: _monitorIndex == i
                                ? Colors.white
                                : const Color(0xFF94A3B8),
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                          ),
                          onSelected: (val) {
                            if (val) _selectMonitor(i);
                          },
                        ),
                        const SizedBox(width: 8),
                      ],
                      ChoiceChip(
                        label: const Text('Todas (0)'),
                        selected: _monitorIndex == 0,
                        selectedColor: const Color(0xFF8B5CF6),
                        backgroundColor: const Color(0xFF1E2230),
                        labelStyle: TextStyle(
                          color: _monitorIndex == 0
                              ? Colors.white
                              : const Color(0xFF94A3B8),
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                        ),
                        onSelected: (val) {
                          if (val) _selectMonitor(0);
                        },
                      ),
                    ],
                  ),
                ),
              ),
            )
          : null,
      body: SafeArea(child: viewerContent),
    );
  }

  /// Píldora flotante semitransparente y colapsable para control rápido en Landscape inmersivo.
  Widget _buildLandscapeFloatingPill() {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: const Color(0xFF0F131D).withOpacity(0.76),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: Colors.white.withOpacity(0.14)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_landscapePillExpanded) ...[
            IconButton(
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.arrow_back_rounded,
                  color: Colors.white, size: 19),
              tooltip: 'Salir',
              onPressed: () => Navigator.of(context).pop(),
            ),
            if (!_isLoading && _errorMessage == null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: ValueListenableBuilder<({int fps, int latencyMs})>(
                  valueListenable: _metricsNotifier,
                  builder: (_, metrics, __) {
                    return Text(
                      '${metrics.fps}fps',
                      style: const TextStyle(
                        color: Color(0xFF10B981),
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    );
                  },
                ),
              ),
            IconButton(
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              padding: EdgeInsets.zero,
              icon: Icon(
                _highQualityMode ? Icons.hd_rounded : Icons.speed_rounded,
                color: _highQualityMode
                    ? const Color(0xFF8B5CF6)
                    : const Color(0xFF10B981),
                size: 19,
              ),
              tooltip: _highQualityMode ? 'Alta Calidad' : 'Fluido Máx. FPS',
              onPressed: _toggleQualityMode,
            ),
            if (_monitorCount > 1)
              IconButton(
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                padding: EdgeInsets.zero,
                icon: const Icon(Icons.screenshot_monitor_rounded,
                    color: Color(0xFF8B5CF6), size: 19),
                tooltip: 'Cambiar Pantalla',
                onPressed: _cycleMonitor,
              ),
            IconButton(
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.zoom_out_map,
                  color: Colors.white70, size: 19),
              tooltip: 'Restablecer Zoom',
              onPressed: _resetZoom,
            ),
            IconButton(
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              padding: EdgeInsets.zero,
              icon: Icon(
                _isStreaming
                    ? Icons.pause_circle_outline
                    : Icons.play_circle_outline,
                color: _isStreaming ? const Color(0xFF10B981) : Colors.white70,
                size: 19,
              ),
              tooltip: _isStreaming ? 'Pausar' : 'Reanudar',
              onPressed: () {
                setState(() => _isStreaming = !_isStreaming);
                if (_isStreaming) _startStreamingLoop();
              },
            ),
          ],
          IconButton(
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
            padding: EdgeInsets.zero,
            icon: Icon(
              _landscapePillExpanded
                  ? Icons.chevron_right_rounded
                  : Icons.tune_rounded,
              color: Colors.white70,
              size: 19,
            ),
            tooltip: _landscapePillExpanded ? 'Ocultar barra' : 'Controles',
            onPressed: () => setState(
                () => _landscapePillExpanded = !_landscapePillExpanded),
          ),
        ],
      ),
    );
  }

  Widget _buildViewerBody() {
    final hasFrame = _frameNotifier.value != null;
    return Center(
      child: _isLoading && !hasFrame
          ? const Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(color: Color(0xFF8B5CF6)),
                SizedBox(height: 16),
                Text(
                  'Conectando al monitor del PC...',
                  style: TextStyle(color: Colors.white70, fontSize: 13),
                ),
              ],
            )
          : _errorMessage != null && !hasFrame
              ? Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.error_outline,
                          size: 48, color: Color(0xFFEF4444)),
                      const SizedBox(height: 12),
                      Text(
                        _errorMessage!,
                        textAlign: TextAlign.center,
                        style:
                            const TextStyle(color: Colors.white, fontSize: 14),
                      ),
                      const SizedBox(height: 16),
                      ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF8B5CF6)),
                        icon: const Icon(Icons.refresh, color: Colors.white),
                        label: const Text('Reintentar',
                            style: TextStyle(color: Colors.white)),
                        onPressed: () {
                          setState(() {
                            _isLoading = true;
                            _errorMessage = null;
                            _isStreaming = true;
                          });
                          _startStreamingLoop();
                        },
                      ),
                    ],
                  ),
                )
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final containerSize =
                        Size(constraints.maxWidth, constraints.maxHeight);

                    if (_lastContainerSize != null &&
                        (_lastContainerSize!.width != containerSize.width ||
                            _lastContainerSize!.height !=
                                containerSize.height)) {
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) {
                          _transformationController.value = Matrix4.identity();
                        }
                      });
                    }
                    _lastContainerSize = containerSize;

                    return Listener(
                      onPointerDown: (_) {
                        _activePointers++;
                        if (_activePointers > 1) {
                          _isMultiTouchGesture = true;
                          _lastZoomOrPanEndTime = DateTime.now();
                        }
                      },
                      onPointerUp: (_) {
                        _activePointers = (_activePointers - 1).clamp(0, 10);
                        if (_activePointers == 0) {
                          if (_isMultiTouchGesture || _didPanOrZoomInGesture) {
                            _lastZoomOrPanEndTime = DateTime.now();
                          }
                          _isMultiTouchGesture = false;
                          _didPanOrZoomInGesture = false;
                        }
                      },
                      onPointerCancel: (_) {
                        _activePointers = (_activePointers - 1).clamp(0, 10);
                        if (_activePointers == 0) {
                          _isMultiTouchGesture = false;
                          _didPanOrZoomInGesture = false;
                        }
                      },
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapUp: (details) {
                          _handleTouch(
                            localPosition: details.localPosition,
                            containerSize: containerSize,
                            button: 'left',
                            feedbackColor: const Color(0xFF06B6D4),
                          );
                        },
                        onDoubleTapDown: (details) {
                          _handleTouch(
                            localPosition: details.localPosition,
                            containerSize: containerSize,
                            button: 'double_left',
                            feedbackColor: const Color(0xFF10B981),
                          );
                        },
                        onLongPressStart: (details) {
                          if (_activePointers > 1 ||
                              _isMultiTouchGesture ||
                              _didPanOrZoomInGesture) {
                            return;
                          }
                          HapticFeedback.mediumImpact();
                          _handleTouch(
                            localPosition: details.localPosition,
                            containerSize: containerSize,
                            button: 'right',
                            feedbackColor: const Color(0xFF8B5CF6),
                          );
                        },
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            InteractiveViewer(
                              transformationController:
                                  _transformationController,
                              minScale: 0.5,
                              maxScale: 5.0,
                              boundaryMargin: const EdgeInsets.all(32),
                              onInteractionStart: (details) {
                                _matrixAtInteractionStart =
                                    _transformationController.value.clone();
                                if (details.pointerCount > 1) {
                                  _isMultiTouchGesture = true;
                                  _lastZoomOrPanEndTime = DateTime.now();
                                }
                              },
                              onInteractionUpdate: (details) {
                                if (details.pointerCount > 1 ||
                                    (details.scale - 1.0).abs() > 0.02) {
                                  _isMultiTouchGesture = true;
                                  _lastZoomOrPanEndTime = DateTime.now();
                                }
                                if (_hasMatrixChangedSignificantly(
                                  _matrixAtInteractionStart,
                                  _transformationController.value,
                                )) {
                                  _didPanOrZoomInGesture = true;
                                  _lastZoomOrPanEndTime = DateTime.now();
                                }
                              },
                              onInteractionEnd: (_) {
                                if (_isMultiTouchGesture ||
                                    _didPanOrZoomInGesture) {
                                  _lastZoomOrPanEndTime = DateTime.now();
                                }
                                _matrixAtInteractionStart = null;
                              },
                              child: ValueListenableBuilder<Uint8List?>(
                                valueListenable: _frameNotifier,
                                builder: (_, frameBytes, __) {
                                  if (frameBytes == null) {
                                    return const SizedBox.shrink();
                                  }
                                  return Image.memory(
                                    frameBytes,
                                    gaplessPlayback: true,
                                    filterQuality: _highQualityMode
                                        ? FilterQuality.medium
                                        : FilterQuality.low,
                                    fit: BoxFit.contain,
                                    width: containerSize.width,
                                    height: containerSize.height,
                                  );
                                },
                              ),
                            ),
                            if (_ripples.isNotEmpty)
                              Positioned.fill(
                                child: IgnorePointer(
                                  child: CustomPaint(
                                    painter: RipplePainter(ripples: _ripples),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}

/// Modelo de datos para feedback visual táctil reactivo.
class ClickRippleEffect {
  final Offset position;
  final Color color;
  final double maxRadius;
  final DateTime startTime;

  ClickRippleEffect({
    required this.position,
    required this.color,
    this.maxRadius = 32.0,
    DateTime? startTime,
  }) : startTime = startTime ?? DateTime.now();
}

/// CustomPainter para dibujar el pulso/ripple exactamente bajo el dedo del usuario.
class RipplePainter extends CustomPainter {
  final List<ClickRippleEffect> ripples;

  RipplePainter({required this.ripples});

  @override
  void paint(Canvas canvas, Size size) {
    final now = DateTime.now();
    for (final ripple in ripples) {
      final elapsed = now.difference(ripple.startTime).inMilliseconds;
      if (elapsed > 450) continue;
      final progress = (elapsed / 450.0).clamp(0.0, 1.0);
      final radius = ripple.maxRadius * (0.2 + 0.8 * progress);
      final opacity = (1.0 - progress).clamp(0.0, 1.0);

      final strokePaint = Paint()
        ..color = ripple.color.withOpacity(opacity * 0.85)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.0 * (1.0 - progress * 0.5);
      canvas.drawCircle(ripple.position, radius, strokePaint);

      final fillPaint = Paint()
        ..color = ripple.color.withOpacity(opacity * 0.3)
        ..style = PaintingStyle.fill;
      canvas.drawCircle(ripple.position, radius * 0.65, fillPaint);

      final corePaint = Paint()
        ..color = Colors.white.withOpacity(opacity * 0.95)
        ..style = PaintingStyle.fill;
      canvas.drawCircle(
          ripple.position, 3.5 * (1.0 - progress * 0.3), corePaint);
    }
  }

  @override
  bool shouldRepaint(covariant RipplePainter oldDelegate) => true;
}
