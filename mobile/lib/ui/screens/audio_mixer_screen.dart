import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../protocol/remote_models.dart';
import '../../transport/control_client.dart';
import '../widgets/app_background.dart';

/// Mezclador de Volumen por Aplicación (estilo Mezclador de Windows).
/// Diseñado con ergonomía a una mano: Volumen Maestro fijo en la zona del pulgar (parte inferior),
/// tarjetas limpias con botón Mute >= 48dp y sliders gruesos con debounce ligero.
/// En horizontal (Landscape) usa barra superior colapsable compacta y cuadrícula de 2 columnas.
class AudioMixerScreen extends StatefulWidget {
  final RemoteControlClient controlClient;

  const AudioMixerScreen({
    super.key,
    required this.controlClient,
  });

  @override
  State<AudioMixerScreen> createState() => _AudioMixerScreenState();
}

class _AudioMixerScreenState extends State<AudioMixerScreen> {
  bool _isLoading = true;
  String? _errorMessage;
  bool _mixerAvailable = true;
  String? _unavailableReason;

  double _masterVolume = 1.0;
  bool _masterMuted = false;
  List<AudioSessionInfo> _sessions = [];

  final Map<String, Timer> _debounceTimers = {};

  @override
  void initState() {
    super.initState();
    _loadSessions();
  }

  @override
  void dispose() {
    for (final timer in _debounceTimers.values) {
      timer.cancel();
    }
    _debounceTimers.clear();
    super.dispose();
  }

  Future<void> _loadSessions({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _isLoading = true;
        _errorMessage = null;
      });
    }

    try {
      final res = await widget.controlClient.getAudioSessions();
      final status = res['status'] as String?;
      if (status == 'SUCCESS') {
        final data = res['data'] as Map<String, dynamic>? ?? const {};
        final state = AudioMixerState.fromMap(data);
        if (mounted) {
          setState(() {
            _mixerAvailable = state.available;
            _unavailableReason = state.message;
            _masterVolume = state.masterVolume;
            _masterMuted = state.masterMuted;
            _sessions = state.sessions;
            _isLoading = false;
            _errorMessage = null;
          });
        }
      } else {
        if (mounted) {
          setState(() {
            _errorMessage = res['message'] as String? ??
                'No se pudieron obtener las sesiones de audio.';
            _isLoading = false;
          });
        }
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
    }
  }

  void _scheduleMasterVolumeUpdate(double newVol, {bool immediate = false}) {
    setState(() {
      _masterVolume = newVol.clamp(0.0, 1.0);
      if (_masterVolume > 0 && _masterMuted) {
        _masterMuted = false;
      }
    });

    _debounceTimers['__master__']?.cancel();
    if (immediate) {
      _sendMasterUpdate(volume: _masterVolume, mute: _masterMuted);
    } else {
      _debounceTimers['__master__'] = Timer(
        const Duration(milliseconds: 70),
        () {
          if (mounted) {
            _sendMasterUpdate(volume: _masterVolume, mute: _masterMuted);
          }
        },
      );
    }
  }

  Future<void> _toggleMasterMute() async {
    HapticFeedback.lightImpact();
    final nextMuted = !_masterMuted;
    setState(() => _masterMuted = nextMuted);
    await _sendMasterUpdate(mute: nextMuted);
  }

  Future<void> _sendMasterUpdate({double? volume, bool? mute}) async {
    try {
      await widget.controlClient.setAudioSessionVolume(
        isMaster: true,
        volume: volume,
        mute: mute,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'Error ajustando volumen maestro: ${e.toString().replaceAll('Exception: ', '')}',
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    }
  }

  void _scheduleSessionVolumeUpdate(
    int index,
    double newVol, {
    bool immediate = false,
  }) {
    if (index < 0 || index >= _sessions.length) return;
    final current = _sessions[index];
    final clamped = newVol.clamp(0.0, 1.0);
    final updated = current.copyWith(
      volume: clamped,
      muted: clamped > 0 ? false : current.muted,
    );

    setState(() {
      _sessions[index] = updated;
    });

    final key = current.name.toLowerCase();
    _debounceTimers[key]?.cancel();
    if (immediate) {
      _sendSessionUpdate(updated, volume: updated.volume, mute: updated.muted);
    } else {
      _debounceTimers[key] = Timer(
        const Duration(milliseconds: 70),
        () {
          if (mounted) {
            _sendSessionUpdate(updated,
                volume: updated.volume, mute: updated.muted);
          }
        },
      );
    }
  }

  Future<void> _toggleSessionMute(int index) async {
    if (index < 0 || index >= _sessions.length) return;
    HapticFeedback.lightImpact();
    final current = _sessions[index];
    final nextMuted = !current.muted;
    final updated = current.copyWith(muted: nextMuted);
    setState(() => _sessions[index] = updated);
    await _sendSessionUpdate(updated, mute: nextMuted);
  }

  Future<void> _sendSessionUpdate(
    AudioSessionInfo session, {
    double? volume,
    bool? mute,
  }) async {
    try {
      await widget.controlClient.setAudioSessionVolume(
        pid: session.pid,
        name: session.name,
        isMaster: false,
        volume: volume,
        mute: mute,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'Error en ${session.displayName}: ${e.toString().replaceAll('Exception: ', '')}',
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
          body: SafeArea(
            child: Column(
              children: [
                Expanded(
                  child: CustomScrollView(
                    slivers: [
                      SliverAppBar(
                        floating: true,
                        snap: true,
                        backgroundColor: const Color(0xFF11141C),
                        elevation: 0,
                        toolbarHeight: isLandscape ? 42 : 54,
                        title: Row(
                          children: [
                            const Icon(Icons.tune_rounded,
                                color: Color(0xFF8B5CF6), size: 20),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                isLandscape
                                    ? 'Mezclador (${_sessions.length})'
                                    : 'Mezclador de Audio',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: isLandscape ? 14 : 16,
                                  fontWeight: FontWeight.bold,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ],
                        ),
                        actions: [
                          IconButton(
                            icon: const Icon(Icons.refresh_rounded,
                                color: Colors.white70),
                            tooltip: 'Actualizar sesiones',
                            onPressed: () => _loadSessions(),
                          ),
                        ],
                      ),
                      if (_isLoading)
                        const SliverFillRemaining(
                          hasScrollBody: false,
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                CircularProgressIndicator(
                                    color: Color(0xFF8B5CF6)),
                                SizedBox(height: 14),
                                Text(
                                  'Leyendo sesiones de audio de Windows...',
                                  style: TextStyle(color: Colors.white70),
                                ),
                              ],
                            ),
                          ),
                        )
                      else if (_errorMessage != null)
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: _buildStatusPlaceholder(
                            icon: Icons.error_outline_rounded,
                            color: const Color(0xFFEF4444),
                            title: 'Error de conexión',
                            subtitle: _errorMessage!,
                          ),
                        )
                      else if (!_mixerAvailable)
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: _buildStatusPlaceholder(
                            icon: Icons.volume_off_rounded,
                            color: const Color(0xFFF59E0B),
                            title: 'Mezclador no disponible en el Host',
                            subtitle: _unavailableReason ??
                                'Instala pycaw y comtypes en el PC ejecutando install_host.ps1.',
                          ),
                        )
                      else if (_sessions.isEmpty)
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: _buildStatusPlaceholder(
                            icon: Icons.music_off_rounded,
                            color: const Color(0xFF6366F1),
                            title: 'Sin apps reproduciendo audio',
                            subtitle:
                                'Abre Spotify, un navegador o un juego con sonido en el PC y pulsa Actualizar.',
                          ),
                        )
                      else
                        SliverPadding(
                          padding: EdgeInsets.all(isLandscape ? 10 : 14),
                          sliver: isLandscape
                              ? SliverGrid(
                                  gridDelegate:
                                      const SliverGridDelegateWithFixedCrossAxisCount(
                                    crossAxisCount: 2,
                                    mainAxisSpacing: 10,
                                    crossAxisSpacing: 10,
                                    mainAxisExtent: 122,
                                  ),
                                  delegate: SliverChildBuilderDelegate(
                                    (ctx, idx) => _buildSessionCard(idx),
                                    childCount: _sessions.length,
                                  ),
                                )
                              : SliverList(
                                  delegate: SliverChildBuilderDelegate(
                                    (ctx, idx) => Padding(
                                      padding:
                                          const EdgeInsets.only(bottom: 12),
                                      child: _buildSessionCard(idx),
                                    ),
                                    childCount: _sessions.length,
                                  ),
                                ),
                        ),
                    ],
                  ),
                ),

                // VOLUMEN MAESTRO FIJADO EN LA ZONA CÓMODA DEL PULGAR (PARTE INFERIOR)
                if (_mixerAvailable && !_isLoading && _errorMessage == null)
                  _buildMasterVolumeBar(isLandscape: isLandscape),
              ],
            ),
          ),
        ),
        );
      },
    );
  }

  Widget _buildSessionCard(int index) {
    final session = _sessions[index];
    final pct = (session.volume * 100).round();
    final accent =
        session.muted ? const Color(0xFFEF4444) : const Color(0xFF8B5CF6);

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 12, 8),
      decoration: BoxDecoration(
        color: const Color(0xFF141824),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: session.muted
              ? const Color(0xFFEF4444).withOpacity(0.45)
              : const Color(0xFF1E2436),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              // Botón Mute grande >= 48dp para uso cómodo con una mano
              SizedBox(
                width: 48,
                height: 48,
                child: Material(
                  color: accent.withOpacity(0.16),
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => _toggleSessionMute(index),
                    child: Icon(
                      session.muted
                          ? Icons.volume_off_rounded
                          : (pct == 0
                              ? Icons.volume_mute_rounded
                              : (pct < 50
                                  ? Icons.volume_down_rounded
                                  : Icons.volume_up_rounded)),
                      color: accent,
                      size: 24,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      session.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${session.name} • PID ${session.pid}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFF94A3B8),
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: accent.withOpacity(0.15),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  session.muted ? 'MUTE' : '$pct%',
                  style: TextStyle(
                    color: accent,
                    fontWeight: FontWeight.w800,
                    fontSize: 12.5,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 8,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 11),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 20),
              activeTrackColor: accent,
              inactiveTrackColor: const Color(0xFF23293D),
              thumbColor: Colors.white,
              overlayColor: accent.withOpacity(0.22),
            ),
            child: Slider(
              value: session.volume,
              min: 0.0,
              max: 1.0,
              onChanged: (val) => _scheduleSessionVolumeUpdate(index, val),
              onChangeEnd: (val) =>
                  _scheduleSessionVolumeUpdate(index, val, immediate: true),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMasterVolumeBar({required bool isLandscape}) {
    final pct = (_masterVolume * 100).round();
    final color =
        _masterMuted ? const Color(0xFFEF4444) : const Color(0xFF10B981);

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: 14,
        vertical: isLandscape ? 6 : 12,
      ),
      decoration: const BoxDecoration(
        color: Color(0xFF11141C),
        border: Border(top: BorderSide(color: Color(0xFF23293D), width: 1.2)),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 48,
            height: 48,
            child: Material(
              color: color.withOpacity(0.18),
              borderRadius: BorderRadius.circular(12),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: _toggleMasterMute,
                child: Icon(
                  _masterMuted
                      ? Icons.volume_off_rounded
                      : Icons.speaker_rounded,
                  color: color,
                  size: 24,
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text(
                      'VOLUMEN MAESTRO',
                      style: TextStyle(
                        color: Color(0xFFCBD5E1),
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.8,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      _masterMuted ? 'SILENCIADO' : '$pct%',
                      style: TextStyle(
                        color: color,
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 9,
                    thumbShape:
                        const RoundSliderThumbShape(enabledThumbRadius: 11),
                    overlayShape:
                        const RoundSliderOverlayShape(overlayRadius: 18),
                    activeTrackColor: color,
                    inactiveTrackColor: const Color(0xFF23293D),
                    thumbColor: Colors.white,
                    overlayColor: color.withOpacity(0.24),
                  ),
                  child: Slider(
                    value: _masterVolume,
                    min: 0.0,
                    max: 1.0,
                    onChanged: (v) => _scheduleMasterVolumeUpdate(v),
                    onChangeEnd: (v) =>
                        _scheduleMasterVolumeUpdate(v, immediate: true),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusPlaceholder({
    required IconData icon,
    required Color color,
    required String title,
    required String subtitle,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: color),
            const SizedBox(height: 12),
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
            ),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF8B5CF6),
                minimumSize: const Size(140, 48),
              ),
              icon: const Icon(Icons.refresh_rounded, color: Colors.white),
              label: const Text('Actualizar',
                  style: TextStyle(color: Colors.white)),
              onPressed: () => _loadSessions(),
            ),
          ],
        ),
      ),
    );
  }
}
