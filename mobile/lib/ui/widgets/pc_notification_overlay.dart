import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../crypto/key_manager.dart';
import '../../protocol/remote_models.dart';
import '../../services/notification_settings_service.dart';
import '../../transport/control_client.dart';

/// Puente global singleton entre el túnel `wss://` (`RemoteControlClient`),
/// la cola FIFO (`PcNotificationController`) y el overlay visual (`PcNotificationOverlay`).
class PcNotificationHub {
  static PcNotificationController? _controller;
  static StreamSubscription<PcNotificationOverlayState>? _stateSub;
  static StreamSubscription<PcNotificationEvent>? _clientSub;
  static RemoteControlClient? _attachedClient;

  static final ValueNotifier<PcNotificationOverlayState> stateNotifier =
      ValueNotifier<PcNotificationOverlayState>(
    PcNotificationOverlayState.initial,
  );
  static final ValueNotifier<NotificationSettings> settingsNotifier =
      ValueNotifier<NotificationSettings>(NotificationSettings.defaultSettings);

  static PcNotificationController get controller {
    final existing = _controller;
    if (existing != null) return existing;
    final fallback = PcNotificationController(
      settingsService: NotificationSettingsService(
        storage: MemorySecureStorageAdapter(),
      ),
    );
    _attachController(fallback);
    return fallback;
  }

  static void _attachController(PcNotificationController ctrl) {
    _stateSub?.cancel();
    _controller = ctrl;
    stateNotifier.value = ctrl.state;
    settingsNotifier.value = ctrl.settings;
    _stateSub = ctrl.stateStream.listen((nextState) {
      stateNotifier.value = nextState;
      if (settingsNotifier.value != nextState.settings) {
        settingsNotifier.value = nextState.settings;
      }
    });
  }

  /// Inicializa el controlador cargando las preferencias persistidas del usuario.
  static Future<void> initialize(SecureStorageAdapter storage) async {
    final ctrl = PcNotificationController(
      settingsService: NotificationSettingsService(storage: storage),
    );
    _attachController(ctrl);
    final loaded = await ctrl.initialize();
    settingsNotifier.value = loaded;
    stateNotifier.value = ctrl.state;
  }

  /// Conecta el stream de notificaciones push del cliente WebSocket activo.
  static void attachClient(RemoteControlClient client) {
    if (identical(_attachedClient, client)) return;
    _clientSub?.cancel();
    _attachedClient = client;
    _clientSub = client.notificationStream.listen((event) {
      controller.enqueue(event);
    });
  }

  /// Desvincula el cliente WebSocket si coincide con el actualmente conectado.
  static void detachClient(RemoteControlClient? client) {
    if (client == null || !identical(_attachedClient, client)) return;
    _clientSub?.cancel();
    _clientSub = null;
    _attachedClient = null;
  }

  static NotificationSettings get settings => settingsNotifier.value;
  static bool get isEnabled => settings.enabled;

  static Future<NotificationSettings> updateSettings(
    NotificationSettings next,
  ) async {
    final saved = await controller.updateSettings(next);
    settingsNotifier.value = saved;
    return saved;
  }

  static void dismissCurrent() {
    controller.dismissCurrent();
  }

  /// Inserta una notificación local de ejemplo para comprobar visualmente el banner.
  static void enqueuePreview() {
    final nowSec = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final stamp = DateTime.now().microsecondsSinceEpoch;
    controller.enqueue(
      PcNotificationEvent(
        id: 'preview_$stamp',
        appName: 'SecureDeck',
        title: 'Notificación de prueba del PC',
        body:
            'Las notificaciones de Windows aparecerán aquí en tiempo real, incluso con el Modo Juego activo.',
        timestamp: nowSec,
      ),
    );
  }
}

enum _BannerDragAxis { none, horizontal, vertical }

/// Overlay global de notificaciones de Windows con dos modos visuales:
/// 1. **Modo Reposo (Reloj activo):** cross-fade suave (~450ms, `Curves.easeInOutCubic`)
///    con ligera escala y desenfoque transitorio, ventana centrada al 80% de la pantalla,
///    esquinas redondeadas (`18`), nombre de app arriba-izquierda y mensaje centrado
///    verticalmente alineado a la izquierda.
/// 2. **Modo Activo:** banner compacto del mismo 80% de ancho que se desliza suavemente
///    desde el borde superior bajo `SafeArea`, con auto-cierre suave y descarte manual
///    siguiendo el dedo hacia arriba o hacia izquierda/derecha.
class PcNotificationOverlay extends StatefulWidget {
  final bool isStandby;
  final PcNotificationOverlayState state;
  final VoidCallback onDismiss;

  const PcNotificationOverlay({
    super.key,
    required this.isStandby,
    required this.state,
    required this.onDismiss,
  });

  @override
  State<PcNotificationOverlay> createState() => _PcNotificationOverlayState();
}

class _PcNotificationOverlayState extends State<PcNotificationOverlay>
    with TickerProviderStateMixin {
  static const Duration _standbyTransitionDuration =
      Duration(milliseconds: 450);
  static const Duration _activeEnterDuration = Duration(milliseconds: 340);
  static const Duration _activeExitDuration = Duration(milliseconds: 260);
  static const Duration _dragSettleDuration = Duration(milliseconds: 190);

  late final AnimationController _visibilityController;
  late final AnimationController _dragSettleController;
  late final Animation<double> _activeFadeAnimation;
  late final Animation<Offset> _activeSlideAnimation;

  PcNotificationEvent? _displayedEvent;
  int _displayedPendingCount = 0;
  bool _renderedAsStandby = false;

  Offset _dragOffset = Offset.zero;
  Offset _dragStartOffset = Offset.zero;
  Offset _dragTargetOffset = Offset.zero;
  _BannerDragAxis _dragAxis = _BannerDragAxis.none;
  bool _isSwipeDismissing = false;

  @override
  void initState() {
    super.initState();
    _renderedAsStandby = widget.isStandby;
    _visibilityController = AnimationController(
      vsync: this,
      duration: _renderedAsStandby
          ? _standbyTransitionDuration
          : _activeEnterDuration,
      reverseDuration:
          _renderedAsStandby ? _standbyTransitionDuration : _activeExitDuration,
    );
    _visibilityController.addStatusListener(_onVisibilityStatusChanged);

    _activeFadeAnimation = CurvedAnimation(
      parent: _visibilityController,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _activeSlideAnimation = Tween<Offset>(
      begin: const Offset(0.0, -1.25),
      end: Offset.zero,
    ).animate(_activeFadeAnimation);

    _dragSettleController = AnimationController(
      vsync: this,
      duration: _dragSettleDuration,
    )..addListener(() {
        final t = Curves.easeOutCubic.transform(_dragSettleController.value);
        setState(() {
          _dragOffset = Offset.lerp(_dragStartOffset, _dragTargetOffset, t) ??
              Offset.zero;
        });
      });

    if (widget.state.current != null) {
      _displayedEvent = widget.state.current;
      _displayedPendingCount = widget.state.pendingCount;
      _visibilityController.forward();
    }
  }

  @override
  void didUpdateWidget(covariant PcNotificationOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextEvent = widget.state.current;
    final prevEvent = oldWidget.state.current;

    if (nextEvent != null) {
      final eventChanged = _displayedEvent?.id != nextEvent.id;
      _displayedEvent = nextEvent;
      _displayedPendingCount = widget.state.pendingCount;

      if (prevEvent == null || widget.isStandby != oldWidget.isStandby) {
        _renderedAsStandby = widget.isStandby;
        _syncDurations(_renderedAsStandby);
      }

      if (eventChanged) {
        _resetDragState();
      }

      if (_visibilityController.status != AnimationStatus.forward &&
          _visibilityController.status != AnimationStatus.completed) {
        _visibilityController.forward();
      }
    } else if (prevEvent != null && _displayedEvent != null) {
      // Animar salida suave conservando el modo en que estaba mostrándose
      _syncDurations(_renderedAsStandby);
      if (_isSwipeDismissing) {
        _isSwipeDismissing = false;
        _visibilityController.value = 0.0;
        _displayedEvent = null;
        _resetDragState();
      } else {
        _visibilityController.reverse();
      }
    }
  }

  void _syncDurations(bool standby) {
    _visibilityController.duration =
        standby ? _standbyTransitionDuration : _activeEnterDuration;
    _visibilityController.reverseDuration =
        standby ? _standbyTransitionDuration : _activeExitDuration;
  }

  void _onVisibilityStatusChanged(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && widget.state.current == null) {
      if (mounted) {
        setState(() {
          _displayedEvent = null;
          _displayedPendingCount = 0;
          _resetDragState();
        });
      }
    }
  }

  void _resetDragState() {
    _dragSettleController.stop();
    _dragOffset = Offset.zero;
    _dragStartOffset = Offset.zero;
    _dragTargetOffset = Offset.zero;
    _dragAxis = _BannerDragAxis.none;
    _isSwipeDismissing = false;
  }

  @override
  void dispose() {
    _visibilityController.removeStatusListener(_onVisibilityStatusChanged);
    _visibilityController.dispose();
    _dragSettleController.dispose();
    super.dispose();
  }

  void _animateDragTo(Offset target, {VoidCallback? onComplete}) {
    _dragSettleController.stop();
    _dragStartOffset = _dragOffset;
    _dragTargetOffset = target;
    _dragSettleController.forward(from: 0.0).whenCompleteOrCancel(() {
      if (!mounted) return;
      if (onComplete != null) {
        onComplete();
      }
    });
  }

  void _handlePanStart(DragStartDetails details) {
    if (_isSwipeDismissing) return;
    _dragSettleController.stop();
    _dragAxis = _BannerDragAxis.none;
  }

  void _handlePanUpdate(DragUpdateDetails details, {required bool allowDown}) {
    if (_isSwipeDismissing) return;
    final delta = details.delta;
    if (_dragAxis == _BannerDragAxis.none) {
      if (delta.dx.abs() > 3.0 || delta.dy.abs() > 3.0) {
        _dragAxis = delta.dx.abs() >= delta.dy.abs()
            ? _BannerDragAxis.horizontal
            : _BannerDragAxis.vertical;
      }
    }

    setState(() {
      if (_dragAxis == _BannerDragAxis.horizontal) {
        _dragOffset = Offset(_dragOffset.dx + delta.dx, 0.0);
      } else if (_dragAxis == _BannerDragAxis.vertical) {
        final nextY = _dragOffset.dy + delta.dy;
        if (allowDown) {
          _dragOffset = Offset(0.0, nextY);
        } else {
          // En modo activo: libre hacia arriba y ligera resistencia elástica hacia abajo
          _dragOffset = Offset(
            0.0,
            nextY <= 0.0 ? nextY : (nextY * 0.25).clamp(0.0, 16.0),
          );
        }
      }
    });
  }

  void _handlePanEnd(
    DragEndDetails details, {
    required double containerWidth,
    required double containerHeight,
    required bool allowDown,
  }) {
    if (_isSwipeDismissing) return;
    final vx = details.velocity.pixelsPerSecond.dx;
    final vy = details.velocity.pixelsPerSecond.dy;

    final dismissHorizontal = _dragAxis == _BannerDragAxis.horizontal &&
        (_dragOffset.dx.abs() > containerWidth * 0.26 || vx.abs() > 420.0);
    final dismissUp = _dragAxis == _BannerDragAxis.vertical &&
        (_dragOffset.dy < -36.0 || vy < -360.0);
    final dismissDown = allowDown &&
        _dragAxis == _BannerDragAxis.vertical &&
        (_dragOffset.dy > 44.0 || vy > 400.0);

    if (dismissHorizontal || dismissUp || dismissDown) {
      HapticFeedback.selectionClick();
      _isSwipeDismissing = true;
      late final Offset exitTarget;
      if (dismissHorizontal) {
        final sign = _dragOffset.dx == 0
            ? (vx >= 0 ? 1.0 : -1.0)
            : (_dragOffset.dx > 0 ? 1.0 : -1.0);
        exitTarget = Offset(sign * (containerWidth * 1.15), 0.0);
      } else if (dismissUp) {
        exitTarget = Offset(0.0, -(containerHeight + 80.0));
      } else {
        exitTarget = Offset(0.0, containerHeight + 80.0);
      }

      _animateDragTo(exitTarget, onComplete: () {
        if (!mounted) return;
        widget.onDismiss();
      });
      return;
    }

    _dragAxis = _BannerDragAxis.none;
    _animateDragTo(Offset.zero);
  }

  void _handlePanCancel() {
    if (_isSwipeDismissing) return;
    _dragAxis = _BannerDragAxis.none;
    _animateDragTo(Offset.zero);
  }

  double _computeDragOpacity(double containerWidth) {
    if (_dragAxis == _BannerDragAxis.horizontal) {
      final ratio = (_dragOffset.dx.abs() / (containerWidth * 0.85)).clamp(
        0.0,
        1.0,
      );
      return (1.0 - ratio * 0.85).clamp(0.0, 1.0);
    }
    if (_dragAxis == _BannerDragAxis.vertical && _dragOffset.dy != 0.0) {
      final ratio = (_dragOffset.dy.abs() / 130.0).clamp(0.0, 1.0);
      return (1.0 - ratio * 0.85).clamp(0.0, 1.0);
    }
    return 1.0;
  }

  @override
  Widget build(BuildContext context) {
    final event = _displayedEvent;
    if (event == null) {
      return const SizedBox.shrink();
    }

    final useStandbyLayout =
        widget.state.current != null ? widget.isStandby : _renderedAsStandby;

    return AnimatedBuilder(
      animation: _visibilityController,
      builder: (context, _) {
        final rawT = _visibilityController.value;
        if (rawT <= 0.001 && widget.state.current == null) {
          return const SizedBox.shrink();
        }
        return useStandbyLayout
            ? _buildStandbyMode(context, event, rawT)
            : _buildActiveBannerMode(context, event);
      },
    );
  }

  /// Modo Reposo (Reloj activo): cross-fade suave + ligera escala/desenfoque (~450ms),
  /// ventana centrada al 80% de la pantalla con esquinas redondeadas (18).
  Widget _buildStandbyMode(
    BuildContext context,
    PcNotificationEvent event,
    double rawT,
  ) {
    final curved = Curves.easeInOutCubic.transform(rawT.clamp(0.0, 1.0));
    final scale = 0.94 + (0.06 * curved);
    final blurSigma = (1.0 - curved) * 6.0;

    return SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final cardWidth = (constraints.maxWidth * 0.80).clamp(240.0, 760.0);
          final isLandscape = constraints.maxWidth > constraints.maxHeight;
          final heightFactor = isLandscape ? 0.76 : 0.56;
          final cardHeight = (constraints.maxHeight * heightFactor).clamp(
            200.0,
            constraints.maxHeight * 0.82,
          );
          final dragOpacity = _computeDragOpacity(cardWidth);
          final combinedOpacity = (curved * dragOpacity).clamp(0.0, 1.0);

          Widget cardContent = GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              HapticFeedback.selectionClick();
              widget.onDismiss();
            },
            onPanStart: _handlePanStart,
            onPanUpdate: (d) => _handlePanUpdate(d, allowDown: true),
            onPanEnd: (d) => _handlePanEnd(
              d,
              containerWidth: cardWidth,
              containerHeight: cardHeight,
              allowDown: true,
            ),
            onPanCancel: _handlePanCancel,
            child: Transform.translate(
              offset: _dragOffset,
              child: Transform.scale(
                scale: scale,
                child: Material(
                  color: Colors.transparent,
                  child: Container(
                    width: cardWidth,
                    height: cardHeight,
                    padding: const EdgeInsets.fromLTRB(24, 22, 24, 22),
                    decoration: BoxDecoration(
                      color: const Color(0xFF11141C).withOpacity(0.96),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: const Color(0xFF6366F1).withOpacity(0.32),
                        width: 1.2,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withOpacity(0.65),
                          blurRadius: 34,
                          spreadRadius: 4,
                          offset: const Offset(0, 12),
                        ),
                      ],
                    ),
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 280),
                      switchInCurve: Curves.easeInOutCubic,
                      switchOutCurve: Curves.easeInOutCubic,
                      child: _StandbyNotificationContent(
                        key: ValueKey<String>(event.id),
                        event: event,
                        pendingCount: _displayedPendingCount,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );

          if (blurSigma >= 0.35) {
            cardContent = ImageFiltered(
              imageFilter: ImageFilter.blur(
                sigmaX: blurSigma,
                sigmaY: blurSigma,
                tileMode: TileMode.decal,
              ),
              child: cardContent,
            );
          }

          return Center(
            child: RepaintBoundary(
              child: Opacity(
                opacity: combinedOpacity,
                child: cardContent,
              ),
            ),
          );
        },
      ),
    );
  }

  /// Modo Activo: banner compacto del mismo 80% de ancho deslizado desde el borde superior,
  /// descartable deslizando hacia arriba o hacia izquierda/derecha siguiendo el dedo.
  Widget _buildActiveBannerMode(
    BuildContext context,
    PcNotificationEvent event,
  ) {
    return SafeArea(
      bottom: false,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final bannerWidth = (constraints.maxWidth * 0.80).clamp(240.0, 720.0);
          const approxBannerHeight = 108.0;
          final dragOpacity = _computeDragOpacity(bannerWidth);

          return Align(
            alignment: Alignment.topCenter,
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: RepaintBoundary(
                child: SlideTransition(
                  position: _activeSlideAnimation,
                  child: FadeTransition(
                    opacity: _activeFadeAnimation,
                    child: Transform.translate(
                      offset: _dragOffset,
                      child: Opacity(
                        opacity: dragOpacity,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onPanStart: _handlePanStart,
                          onPanUpdate: (d) =>
                              _handlePanUpdate(d, allowDown: false),
                          onPanEnd: (d) => _handlePanEnd(
                            d,
                            containerWidth: bannerWidth,
                            containerHeight: approxBannerHeight,
                            allowDown: false,
                          ),
                          onPanCancel: _handlePanCancel,
                          child: Material(
                            color: Colors.transparent,
                            child: Container(
                              width: bannerWidth,
                              constraints: const BoxConstraints(
                                minHeight: 74,
                                maxHeight: 122,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 12,
                              ),
                              decoration: BoxDecoration(
                                color:
                                    const Color(0xFF11141C).withOpacity(0.96),
                                borderRadius: BorderRadius.circular(18),
                                border: Border.all(
                                  color: const Color(0xFF6366F1)
                                      .withOpacity(0.36),
                                  width: 1.1,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withOpacity(0.55),
                                    blurRadius: 22,
                                    spreadRadius: 1,
                                    offset: const Offset(0, 8),
                                  ),
                                ],
                              ),
                              child: AnimatedSwitcher(
                                duration: const Duration(milliseconds: 220),
                                switchInCurve: Curves.easeOutCubic,
                                switchOutCurve: Curves.easeInCubic,
                                child: _ActiveBannerContent(
                                  key: ValueKey<String>(event.id),
                                  event: event,
                                  pendingCount: _displayedPendingCount,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _StandbyNotificationContent extends StatelessWidget {
  final PcNotificationEvent event;
  final int pendingCount;

  const _StandbyNotificationContent({
    super.key,
    required this.event,
    required this.pendingCount,
  });

  @override
  Widget build(BuildContext context) {
    final hasTitle = event.title.isNotEmpty;
    final hasBody = event.body.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Nombre de la aplicación arriba a la izquierda + contador de cola discreto a la derecha
        Row(
          children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: const Color(0xFF6366F1).withOpacity(0.18),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: const Color(0xFF6366F1).withOpacity(0.35),
                ),
              ),
              child: const Icon(
                Icons.notifications_active_rounded,
                color: Color(0xFF818CF8),
                size: 16,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                event.appName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.left,
                style: const TextStyle(
                  color: Color(0xFFA5B4FC),
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.3,
                ),
              ),
            ),
            if (pendingCount > 0) ...[
              const SizedBox(width: 8),
              _QueueCountPill(pendingCount: pendingCount),
            ],
          ],
        ),
        const SizedBox(height: 12),
        // Mensaje (título + cuerpo) centrado verticalmente, texto alineado a la izquierda
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (hasTitle)
                    Text(
                      event.title,
                      textAlign: TextAlign.left,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 21,
                        fontWeight: FontWeight.w700,
                        height: 1.25,
                      ),
                    ),
                  if (hasTitle && hasBody) const SizedBox(height: 10),
                  if (hasBody)
                    Text(
                      event.body,
                      textAlign: TextAlign.left,
                      style: TextStyle(
                        color: const Color(0xFFCBD5E1).withOpacity(0.95),
                        fontSize: hasTitle ? 16 : 19,
                        fontWeight:
                            hasTitle ? FontWeight.w400 : FontWeight.w600,
                        height: 1.4,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: Text(
            'Toca o desliza para descartar',
            textAlign: TextAlign.left,
            style: TextStyle(
              color: Colors.white.withOpacity(0.28),
              fontSize: 11,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
    );
  }
}

class _ActiveBannerContent extends StatelessWidget {
  final PcNotificationEvent event;
  final int pendingCount;

  const _ActiveBannerContent({
    super.key,
    required this.event,
    required this.pendingCount,
  });

  @override
  Widget build(BuildContext context) {
    final hasTitle = event.title.isNotEmpty;
    final hasBody = event.body.isNotEmpty;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(
              Icons.notifications_active_rounded,
              color: Color(0xFF818CF8),
              size: 14,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                event.appName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.left,
                style: const TextStyle(
                  color: Color(0xFFA5B4FC),
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.2,
                ),
              ),
            ),
            if (pendingCount > 0) ...[
              const SizedBox(width: 6),
              _QueueCountPill(pendingCount: pendingCount),
            ],
          ],
        ),
        const SizedBox(height: 5),
        if (hasTitle)
          Text(
            event.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.left,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14.5,
              fontWeight: FontWeight.w700,
              height: 1.2,
            ),
          ),
        if (hasBody) ...[
          if (hasTitle) const SizedBox(height: 2),
          Text(
            event.body,
            maxLines: hasTitle ? 2 : 3,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.left,
            style: TextStyle(
              color: const Color(0xFFCBD5E1).withOpacity(0.92),
              fontSize: 12.8,
              fontWeight: FontWeight.w400,
              height: 1.25,
            ),
          ),
        ],
      ],
    );
  }
}

class _QueueCountPill extends StatelessWidget {
  final int pendingCount;

  const _QueueCountPill({required this.pendingCount});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: const Color(0xFF6366F1).withOpacity(0.22),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: const Color(0xFF818CF8).withOpacity(0.4),
        ),
      ),
      child: Text(
        '+$pendingCount',
        style: const TextStyle(
          color: Color(0xFFC7D2FE),
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
