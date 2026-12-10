import 'package:flutter/material.dart';

import '../deck_button.dart';

/// Sección "Pantalla y sistema" del Deck principal:
/// Centro de Control (Win + A), Pantalla, Cámara, Micrófono y controles de energía.
class DeckSystemGrid extends StatelessWidget {
  final bool isLandscape;
  final int gridColumns;
  final double gridAspectRatio;
  final bool isMicStreaming;
  final String? micStatus;
  final VoidCallback onOpenQuickSettings;
  final VoidCallback onOpenScreenViewer;
  final VoidCallback onOpenCameraViewer;
  final VoidCallback onToggleMic;

  const DeckSystemGrid({
    super.key,
    required this.isLandscape,
    required this.gridColumns,
    required this.gridAspectRatio,
    required this.isMicStreaming,
    this.micStatus,
    required this.onOpenQuickSettings,
    required this.onOpenScreenViewer,
    required this.onOpenCameraViewer,
    required this.onToggleMic,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Pantalla y sistema',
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
              subtitle: micStatus ??
                  (isMicStreaming
                      ? 'Transmitiendo en vivo'
                      : 'Intercom / Walkie-Talkie'),
              icon: isMicStreaming ? Icons.mic_rounded : Icons.mic_none_rounded,
              accentColor: isMicStreaming
                  ? const Color(0xFFEF4444)
                  : const Color(0xFFEC4899),
              onPressed: () {
                onToggleMic();
                return Future.value();
              },
            ),
          ],
        ),
      ],
    );
  }
}
