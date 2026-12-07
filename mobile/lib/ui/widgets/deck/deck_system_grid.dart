import 'package:flutter/material.dart';

import '../deck_button.dart';

/// Sección "ENERGÍA & SISTEMA" del Deck principal:
/// Centro de Control (Win + A), Pantalla, Cámara, Micrófono y controles de energía.
class DeckSystemGrid extends StatelessWidget {
  final bool isLandscape;
  final int gridColumns;
  final double gridAspectRatio;
  final bool isMicStreaming;
  final VoidCallback onOpenQuickSettings;
  final VoidCallback onOpenScreenViewer;
  final VoidCallback onOpenCameraViewer;
  final VoidCallback onToggleMic;
  final Future<void> Function() onLockPc;
  final VoidCallback onUnlockPc;
  final Future<void> Function() onSleepPc;
  final VoidCallback onRebootPc;
  final VoidCallback onShutdownPc;

  const DeckSystemGrid({
    super.key,
    required this.isLandscape,
    required this.gridColumns,
    required this.gridAspectRatio,
    required this.isMicStreaming,
    required this.onOpenQuickSettings,
    required this.onOpenScreenViewer,
    required this.onOpenCameraViewer,
    required this.onToggleMic,
    required this.onLockPc,
    required this.onUnlockPc,
    required this.onSleepPc,
    required this.onRebootPc,
    required this.onShutdownPc,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'ENERGÍA & SISTEMA',
          style: TextStyle(
            color: Color(0xFF64748B),
            fontSize: 11,
            fontWeight: FontWeight.w800,
            letterSpacing: 1.2,
          ),
        ),
        SizedBox(height: isLandscape ? 8 : 10),
        GridView.count(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          crossAxisCount: gridColumns,
          mainAxisSpacing: isLandscape ? 8 : 10,
          crossAxisSpacing: isLandscape ? 8 : 10,
          childAspectRatio: gridAspectRatio,
          children: [
            DeckButton(
              label: 'Centro de Control',
              subtitle: 'Brillo, Wi-Fi, BT, Noche',
              icon: Icons.tune_rounded,
              accentColor: const Color(0xFF38BDF8),
              onPressed: () {
                onOpenQuickSettings();
                return Future.value();
              },
            ),
            DeckButton(
              label: 'Ver Pantalla',
              subtitle: 'Táctil 1:1 en vivo',
              icon: Icons.monitor_rounded,
              accentColor: const Color(0xFF8B5CF6),
              onPressed: () {
                onOpenScreenViewer();
                return Future.value();
              },
            ),
            DeckButton(
              label: 'Ver Cámara',
              subtitle: 'Webcam en vivo',
              icon: Icons.videocam_rounded,
              accentColor: const Color(0xFF14B8A6),
              onPressed: () {
                onOpenCameraViewer();
                return Future.value();
              },
            ),
            DeckButton(
              label: isMicStreaming ? 'Micrófono (ON)' : 'Micrófono al PC',
              subtitle: isMicStreaming
                  ? 'Transmitiendo en vivo'
                  : 'Intercom / Walkie-Talkie',
              icon: isMicStreaming ? Icons.mic_rounded : Icons.mic_none_rounded,
              accentColor: isMicStreaming
                  ? const Color(0xFFEF4444)
                  : const Color(0xFFEC4899),
              onPressed: () {
                onToggleMic();
                return Future.value();
              },
            ),
            DeckButton(
              label: 'Bloquear PC',
              subtitle: 'LockWorkStation',
              icon: Icons.lock_rounded,
              accentColor: const Color(0xFFF59E0B),
              onPressed: onLockPc,
            ),
            DeckButton(
              label: 'Desbloquear PC',
              subtitle: 'PIN o Contraseña',
              icon: Icons.lock_open_rounded,
              accentColor: const Color(0xFF06B6D4),
              onPressed: () {
                onUnlockPc();
                return Future.value();
              },
            ),
            DeckButton(
              label: 'Suspender',
              subtitle: 'SetSuspendState',
              icon: Icons.bedtime_rounded,
              accentColor: const Color(0xFF06B6D4),
              onPressed: onSleepPc,
            ),
            DeckButton(
              label: 'Reiniciar',
              icon: Icons.restart_alt_rounded,
              accentColor: const Color(0xFFF97316),
              onPressed: () {
                onRebootPc();
                return Future.value();
              },
            ),
            DeckButton(
              label: 'Apagar PC',
              icon: Icons.power_settings_new_rounded,
              accentColor: const Color(0xFFEF4444),
              onPressed: () {
                onShutdownPc();
                return Future.value();
              },
            ),
          ],
        ),
      ],
    );
  }
}
