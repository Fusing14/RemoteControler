import 'package:flutter/material.dart';

import '../deck_button.dart';

/// Sección "MULTIMEDIA" del Deck principal (reproducción + volumen, adaptativa en vertical y horizontal).
class DeckMediaControls extends StatelessWidget {
  final bool isLandscape;
  final bool isPlaying;
  final Future<void> Function() onPrevious;
  final Future<void> Function() onPlayPause;
  final Future<void> Function() onNext;
  final Future<void> Function() onMute;
  final Future<void> Function() onVolumeUp;
  final Future<void> Function() onVolumeDown;

  const DeckMediaControls({
    super.key,
    required this.isLandscape,
    required this.isPlaying,
    required this.onPrevious,
    required this.onPlayPause,
    required this.onNext,
    required this.onMute,
    required this.onVolumeUp,
    required this.onVolumeDown,
  });

  @override
  Widget build(BuildContext context) {
    final playbackControls = Row(
      children: [
        Expanded(
          child: DeckButton(
            label: 'Anterior',
            icon: Icons.skip_previous_rounded,
            accentColor: const Color(0xFF818CF8),
            onPressed: onPrevious,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: DeckButton(
            label: isPlaying ? 'Pausar' : 'Reanudar',
            icon: isPlaying
                ? Icons.pause_circle_filled_rounded
                : Icons.play_circle_filled_rounded,
            accentColor: const Color(0xFF6366F1),
            onPressed: onPlayPause,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: DeckButton(
            label: 'Siguiente',
            icon: Icons.skip_next_rounded,
            accentColor: const Color(0xFF818CF8),
            onPressed: onNext,
          ),
        ),
      ],
    );

    final volumeControls = Row(
      children: [
        Expanded(
          child: DeckButton(
            label: 'Mute',
            icon: Icons.volume_off_rounded,
            accentColor: const Color(0xFF8B5CF6),
            onPressed: onMute,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: DeckButton(
            label: 'Volumen +',
            icon: Icons.volume_up_rounded,
            accentColor: const Color(0xFF3B82F6),
            onPressed: onVolumeUp,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: DeckButton(
            label: 'Volumen -',
            icon: Icons.volume_down_rounded,
            accentColor: const Color(0xFF0EA5E9),
            onPressed: onVolumeDown,
          ),
        ),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'MULTIMEDIA',
          style: TextStyle(
            color: Color(0xFF64748B),
            fontSize: 11,
            fontWeight: FontWeight.w800,
            letterSpacing: 1.2,
          ),
        ),
        SizedBox(height: isLandscape ? 8 : 10),
        if (isLandscape)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: playbackControls),
              const SizedBox(width: 10),
              Expanded(child: volumeControls),
            ],
          )
        else ...[
          playbackControls,
          const SizedBox(height: 10),
          volumeControls,
        ],
      ],
    );
  }
}
