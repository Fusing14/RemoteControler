import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../crypto/key_manager.dart';
import '../../services/notification_settings_service.dart';
import '../../services/standby_service.dart';
import 'pc_notification_overlay.dart';
import 'standby_clock_overlay.dart';

/// Adaptador nativo de Wakelock para Android mediante FLAG_KEEP_SCREEN_ON en MainActivity.
class NativeWakelockAdapter implements WakelockAdapter {
  static const MethodChannel _channel =
      MethodChannel('com.remotecontroler.securedeck/wakelock');

  const NativeWakelockAdapter();

  @override
  Future<void> enable() async {
    try {
      await _channel.invokeMethod('enable');
    } catch (_) {}
  }

  @override
  Future<void> disable() async {
    try {
      await _channel.invokeMethod('disable');
    } catch (_) {}
  }
}

/// Controlador global de Modo Reposo (30s) accesible desde cualquier pantalla de la app.
class StandbyController {
  static StandbyService? _service;
  static final ValueNotifier<StandbyState> notifier =
      ValueNotifier<StandbyState>(StandbyState.initial);
  static StreamSubscription<StandbyState>? _sub;

  static StandbyService get service {
    final existing = _service;
    if (existing != null) return existing;
    final fallback = StandbyService(
      storage: MemorySecureStorageAdapter(),
      wakelockAdapter: const NativeWakelockAdapter(),
    );
    _attach(fallback);
    return fallback;
  }

  static void _attach(StandbyService svc) {
    _sub?.cancel();
    _service = svc;
    notifier.value = svc.state;
    _sub = svc.stateStream.listen((state) {
      notifier.value = state;
    });
  }

  static Future<void> initialize(SecureStorageAdapter storage) async {
    final svc = StandbyService(
      storage: storage,
      wakelockAdapter: const NativeWakelockAdapter(),
    );
    _attach(svc);
    await svc.initialize();
  }

  static bool get isEnabled => service.isEnabled;
  static bool get isStandbyActive => service.isStandbyActive;

  static Future<void> setEnabled(bool enabled) async {
    await service.setEnabled(enabled);
  }

  static void registerActivity() {
    service.registerActivity();
  }

  static void wakeUp() {
    service.wakeUp();
  }

  static void acquireSuppression(String token) {
    service.acquireSuppression(token);
  }

  static void releaseSuppression(String token) {
    service.releaseSuppression(token);
  }
}

/// Envoltorio global de inactividad (30s) + Wakelock estricto en ciclo de vida +
/// Reloj Analógico minimalista sobre fondo negro puro OLED.
class StandbyWrapper extends StatefulWidget {
  final Widget child;

  const StandbyWrapper({
    super.key,
    required this.child,
  });

  @override
  State<StandbyWrapper> createState() => _StandbyWrapperState();
}

class _StandbyWrapperState extends State<StandbyWrapper>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    StandbyController.service.onAppLifecycleChanged(isForeground: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    StandbyController.service.onAppLifecycleChanged(isForeground: false);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      StandbyController.service.onAppLifecycleChanged(isForeground: true);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      StandbyController.service.onAppLifecycleChanged(isForeground: false);
    }
  }

  void _onGlobalPointerEvent(PointerEvent _) {
    // Mientras el reloj esté visible, los toques los absorbe StandbyClockOverlay
    if (!StandbyController.isStandbyActive) {
      StandbyController.registerActivity();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onGlobalPointerEvent,
      onPointerMove: _onGlobalPointerEvent,
      onPointerSignal: _onGlobalPointerEvent,
      child: ValueListenableBuilder<StandbyState>(
        valueListenable: StandbyController.notifier,
        builder: (context, standbyState, _) {
          return ValueListenableBuilder<PcNotificationOverlayState>(
            valueListenable: PcNotificationHub.stateNotifier,
            builder: (context, notifState, __) {
              return Stack(
                fit: StackFit.expand,
                children: [
                  widget.child,
                  StandbyClockOverlay(
                    visible: standbyState.isStandbyActive,
                    suppressedByNotification:
                        standbyState.isStandbyActive && notifState.isVisible,
                    onWake: StandbyController.wakeUp,
                  ),
                  PcNotificationOverlay(
                    isStandby: standbyState.isStandbyActive,
                    state: notifState,
                    onDismiss: PcNotificationHub.dismissCurrent,
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}
