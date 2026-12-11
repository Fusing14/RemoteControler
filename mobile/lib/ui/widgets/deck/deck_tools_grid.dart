import 'package:flutter/material.dart';

import '../brand_icon.dart';
import '../deck_button.dart';

/// Sección "CONTROL Y HERRAMIENTAS" del Deck principal con iconos de marca oficiales.
class DeckToolsGrid extends StatelessWidget {
  final bool integrations;
  final bool isLandscape;
  final int gridColumns;
  final double gridAspectRatio;
  final VoidCallback onOpenInputPad;
  final VoidCallback onOpenAudioMixer;
  final VoidCallback onOpenSystemMonitor;
  final VoidCallback onOpenSpotify;
  final VoidCallback onOpenDiscord;
  final VoidCallback onOpenApps;

  const DeckToolsGrid({
    super.key,
    required this.integrations,
    required this.isLandscape,
    required this.gridColumns,
    required this.gridAspectRatio,
    required this.onOpenInputPad,
    required this.onOpenAudioMixer,
    required this.onOpenSystemMonitor,
    required this.onOpenSpotify,
    required this.onOpenDiscord,
    required this.onOpenApps,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          integrations ? 'Accesos del mando' : 'Herramientas',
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
            if (!integrations)
              DeckButton(
                label: 'Trackpad y Teclado',
                subtitle: 'Ratón y texto remoto',
                icon: Icons.touch_app_rounded,
                accentColor: const Color(0xFF06B6D4),
                onPressed: () {
                  onOpenInputPad();
                  return Future.value();
                },
              ),
            if (!integrations)
              DeckButton(
                label: 'Mezclador Audio',
                subtitle: 'Volumen por app',
                icon: Icons.tune_rounded,
                accentColor: const Color(0xFFA855F7),
                onPressed: () {
                  onOpenAudioMixer();
                  return Future.value();
                },
              ),
            if (!integrations)
              DeckButton(
                label: 'Monitor PC',
                subtitle: 'CPU, RAM, GPU, Red',
                icon: Icons.monitor_heart_rounded,
                accentColor: const Color(0xFF10B981),
                onPressed: () {
                  onOpenSystemMonitor();
                  return Future.value();
                },
              ),
            if (integrations)
              DeckButton(
                label: 'Spotify',
                subtitle: 'Carátula, letra y cola',
                icon: Icons.music_note_rounded,
                iconWidget: BrandIcon(
                  name: 'Spotify',
                  size: isLandscape ? 26 : 32,
                  borderRadius: 9,
                ),
                accentColor: const Color(0xFF1DB954),
                onPressed: () {
                  onOpenSpotify();
                  return Future.value();
                },
              ),
            if (integrations)
              DeckButton(
                label: 'Discord',
                subtitle: 'Voz, mute y llamadas',
                icon: Icons.headset_mic_rounded,
                iconWidget: BrandIcon(
                  name: 'Discord',
                  size: isLandscape ? 26 : 32,
                  borderRadius: 9,
                ),
                accentColor: const Color(0xFF5865F2),
                onPressed: () {
                  onOpenDiscord();
                  return Future.value();
                },
              ),
            if (integrations)
              DeckButton(
                label: 'Favoritos y aplicaciones',
                subtitle: 'Favoritas, Webs y Juegos',
                icon: Icons.apps_rounded,
                accentColor: const Color(0xFF6366F1),
                onPressed: () {
                  onOpenApps();
                  return Future.value();
                },
              ),
          ],
        ),
      ],
    );
  }
}
