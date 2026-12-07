import 'dart:async';
import 'dart:ui' show FontFeature;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../protocol/remote_models.dart';
import '../../transport/control_client.dart';
import '../utils/app_motion.dart';
import '../widgets/app_background.dart';

/// Pantalla completa "Centro de Control" (estilo Win + A de Windows).
/// - Tiles grandes interactivos para Wi-Fi (con confirmación de seguridad al apagar),
///   Bluetooth y Luz Nocturna.
/// - Slider ergonómico de Brillo en la zona del pulgar (debounce 80ms, WMI + DDC/CI).
/// - Tarjeta compacta de salida de audio y volumen maestro sincronizado.
/// - Totalmente responsive en vertical y horizontal.
class QuickSettingsScreen extends StatefulWidget {
  final RemoteControlClient controlClient;

  const QuickSettingsScreen({
    super.key,
    required this.controlClient,
  });

  @override
  State<QuickSettingsScreen> createState() => _QuickSettingsScreenState();
}

class _QuickSettingsScreenState extends State<QuickSettingsScreen> {
  static const List<FontFeature> _tabularFigures = [
    FontFeature.tabularFigures(),
  ];

  QuickSettingsSnapshot? _state;
  bool _isLoading = true;
  String? _errorMessage;
  String? _busySetting;
  double _sliderBrightness = 100.0;
  bool _isDraggingBrightness = false;
  Timer? _brightnessDebounce;

  @override
  void initState() {
    super.initState();
    _loadStatus();
  }

  @override
  void dispose() {
    _brightnessDebounce?.cancel();
    super.dispose();
  }

  Future<void> _loadStatus({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _isLoading = true;
        _errorMessage = null;
      });
    }

    try {
      final res = await widget.controlClient.getQuickSettingsStatus();
      final status = res['status'] as String?;
      if (!mounted) return;
      if (status == 'SUCCESS') {
        final rawData = res['data'];
        final map = rawData is Map<String, dynamic>
            ? rawData
            : (rawData is Map
                ? rawData.map((k, v) => MapEntry(k.toString(), v))
                : const <String, dynamic>{});
        final snap = QuickSettingsSnapshot.fromMap(map);
        setState(() {
          _state = snap;
          if (!_isDraggingBrightness) {
            _sliderBrightness = snap.brightness.level.toDouble();
          }
          _isLoading = false;
          _errorMessage = null;
        });
      } else {
        setState(() {
          _errorMessage = res['message']?.toString() ??
              'No se pudo leer el estado del Centro de Control.';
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
    }
  }

  Future<void> _handleToggleSetting(String setting, bool nextEnabled) async {
    final current = _state;
    if (current == null || _busySetting != null) return;

    // Seguridad explícita al apagar el Wi-Fi del PC
    if (setting == 'wifi' && !nextEnabled) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF161A23),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.wifi_off_rounded, color: Color(0xFFF59E0B), size: 24),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  '¿Desactivar Wi-Fi del PC?',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          content: const Text(
            'Si tu ordenador no está conectado por cable Ethernet, podrías perder el control remoto hasta volver a activar el Wi-Fi en el PC.',
            style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancelar',
                  style: TextStyle(color: Colors.white60)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFF59E0B),
                foregroundColor: const Color(0xFF090A0F),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Apagar Wi-Fi',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      );
      if (confirm != true || !mounted) return;
    }

    HapticFeedback.mediumImpact();
    final previous = current;
    setState(() {
      _busySetting = setting;
      if (setting == 'wifi') {
        _state = current.copyWith(
          wifi: current.wifi.copyWith(
            enabled: nextEnabled,
            clearSubtitle: !nextEnabled,
          ),
        );
      } else if (setting == 'bluetooth') {
        _state = current.copyWith(
          bluetooth: current.bluetooth.copyWith(enabled: nextEnabled),
        );
      } else if (setting == 'night_light') {
        _state = current.copyWith(
          nightLight: current.nightLight.copyWith(enabled: nextEnabled),
        );
      }
    });

    try {
      final res = await widget.controlClient.setQuickSetting(
        setting: setting,
        enabled: nextEnabled,
      );
      if (!mounted) return;
      if (res['status'] != 'SUCCESS') {
        setState(() => _state = previous);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              res['message']?.toString() ?? 'No se pudo aplicar el ajuste.',
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      } else {
        await _loadStatus(silent: true);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _state = previous);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              e
                  .toString()
                  .replaceAll('NetworkConnectionException: ', '')
                  .replaceAll('Exception: ', ''),
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busySetting = null);
      }
    }
  }

  void _onBrightnessChanged(double rawVal, {bool immediate = false}) {
    final clamped = rawVal.clamp(0.0, 100.0);
    setState(() {
      _isDraggingBrightness = !immediate;
      _sliderBrightness = clamped;
      if (_state != null) {
        _state = _state!.copyWith(
          brightness: _state!.brightness.copyWith(level: clamped.round()),
        );
      }
    });

    _brightnessDebounce?.cancel();
    if (immediate) {
      _sendBrightness(clamped.round());
    } else {
      _brightnessDebounce = Timer(
        const Duration(milliseconds: 80),
        () {
          if (mounted) {
            _sendBrightness(clamped.round());
          }
        },
      );
    }
  }

  Future<void> _sendBrightness(int level) async {
    try {
      final res = await widget.controlClient.setQuickSetting(
        setting: 'brightness',
        value: level,
      );
      if (mounted && res['status'] != 'SUCCESS') {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              res['message']?.toString() ?? 'No se pudo cambiar el brillo.',
              style: const TextStyle(color: Colors.white),
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (_) {}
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
              backgroundColor: const Color(0xFF11141C).withOpacity(0.92),
              elevation: 0,
              toolbarHeight: isLandscape ? 42 : 52,
              title: Row(
                children: [
                  const Icon(Icons.dashboard_customize_rounded,
                      color: Color(0xFF38BDF8), size: 22),
                  const SizedBox(width: 9),
                  Flexible(
                    child: Text(
                      'Centro de Control',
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
                  tooltip: 'Actualizar ajustes',
                  onPressed: () => _loadStatus(),
                ),
              ],
            ),
            body: SafeArea(
              child: _buildBody(isLandscape: isLandscape),
            ),
          ),
        );
      },
    );
  }

  Widget _buildBody({required bool isLandscape}) {
    if (_isLoading && _state == null) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: Color(0xFF38BDF8)),
            SizedBox(height: 14),
            Text(
              'Consultando hardware y ajustes de Windows...',
              style: TextStyle(color: Colors.white70),
            ),
          ],
        ),
      );
    }

    if (_errorMessage != null && _state == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline_rounded,
                  size: 46, color: Color(0xFFEF4444)),
              const SizedBox(height: 12),
              Text(
                _errorMessage!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF38BDF8),
                  foregroundColor: const Color(0xFF090A0F),
                  minimumSize: const Size(150, 48),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                ),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Reintentar',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                onPressed: () => _loadStatus(),
              ),
            ],
          ),
        ),
      );
    }

    final snap = _state!;
    final tiles = <Widget>[
      _buildSettingTile(
        settingKey: 'wifi',
        title: 'Wi-Fi',
        subtitle: snap.wifi.available
            ? (snap.wifi.enabled
                ? (snap.wifi.subtitle ?? 'Activado')
                : 'Desactivado')
            : 'No disponible',
        icon: snap.wifi.enabled ? Icons.wifi_rounded : Icons.wifi_off_rounded,
        activeColor: const Color(0xFF38BDF8),
        available: snap.wifi.available,
        enabled: snap.wifi.enabled,
        onTap: () => _handleToggleSetting('wifi', !snap.wifi.enabled),
      ),
      _buildSettingTile(
        settingKey: 'bluetooth',
        title: 'Bluetooth',
        subtitle: snap.bluetooth.available
            ? (snap.bluetooth.enabled ? 'Activado' : 'Desactivado')
            : 'No disponible',
        icon: snap.bluetooth.enabled
            ? Icons.bluetooth_rounded
            : Icons.bluetooth_disabled_rounded,
        activeColor: const Color(0xFF6366F1),
        available: snap.bluetooth.available,
        enabled: snap.bluetooth.enabled,
        onTap: () => _handleToggleSetting('bluetooth', !snap.bluetooth.enabled),
      ),
      _buildSettingTile(
        settingKey: 'night_light',
        title: 'Luz Nocturna',
        subtitle: snap.nightLight.available
            ? (snap.nightLight.enabled ? 'Activada' : 'Desactivada')
            : 'No disponible',
        icon: snap.nightLight.enabled
            ? Icons.nightlight_round
            : Icons.wb_sunny_outlined,
        activeColor: const Color(0xFFF59E0B),
        available: snap.nightLight.available,
        enabled: snap.nightLight.enabled,
        onTap: () =>
            _handleToggleSetting('night_light', !snap.nightLight.enabled),
      ),
    ];

    if (isLandscape) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < tiles.length; i++) ...[
                    if (i > 0) const SizedBox(width: 10),
                    Expanded(child: tiles[i]),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  flex: 6,
                  child: _buildBrightnessCard(snap.brightness, compact: true),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 4,
                  child: _buildAudioSummaryCard(snap, compact: true),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GridView.count(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  crossAxisCount: 2,
                  mainAxisSpacing: 10,
                  crossAxisSpacing: 10,
                  childAspectRatio: 1.38,
                  children: tiles,
                ),
                const SizedBox(height: 12),
                _buildAudioSummaryCard(snap, compact: false),
              ],
            ),
          ),
        ),
        // Slider amplio de brillo fijado en la zona ergonómica del pulgar
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
          child: _buildBrightnessCard(snap.brightness, compact: false),
        ),
      ],
    );
  }

  Widget _buildSettingTile({
    required String settingKey,
    required String title,
    required String subtitle,
    required IconData icon,
    required Color activeColor,
    required bool available,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    final isBusy = _busySetting == settingKey;
    final canInteract = available && _busySetting == null;

    return SubtleTapScale(
      enabled: canInteract,
      onTap: canInteract ? onTap : null,
      child: AnimatedContainer(
        duration: AppMotion.duration(context, AppMotion.state),
        curve: AppMotion.standardCurve,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: !available
              ? const Color(0xFF11141E).withOpacity(0.75)
              : (enabled
                  ? activeColor.withOpacity(0.20)
                  : const Color(0xFF141824).withOpacity(0.92)),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: !available
                ? const Color(0xFF1D2232)
                : (enabled
                    ? activeColor.withOpacity(0.85)
                    : const Color(0xFF232A3E)),
            width: enabled && available ? 1.6 : 1.1,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: !available
                        ? Colors.white.withOpacity(0.05)
                        : (enabled
                            ? activeColor.withOpacity(0.24)
                            : const Color(0xFF1D2335)),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Center(
                    child: SmoothStateSwitcher(
                      duration: AppMotion.micro,
                      child: isBusy
                          ? SizedBox(
                              key: ValueKey('busy_$settingKey'),
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: activeColor,
                              ),
                            )
                          : Icon(
                              icon,
                              key: ValueKey('${settingKey}_$enabled'),
                              color: !available
                                  ? Colors.white24
                                  : (enabled ? activeColor : Colors.white70),
                              size: 22,
                            ),
                    ),
                  ),
                ),
                const Spacer(),
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: !available
                        ? Colors.white12
                        : (enabled ? activeColor : const Color(0xFF334155)),
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: available ? Colors.white : Colors.white38,
                    fontSize: 14.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: !available
                        ? const Color(0xFF64748B)
                        : (enabled
                            ? activeColor.withOpacity(0.95)
                            : const Color(0xFF94A3B8)),
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBrightnessCard(
    QuickBrightnessState brightness, {
    required bool compact,
  }) {
    final avail = brightness.available;
    final pct = _sliderBrightness.round().clamp(0, 100);
    final methodLabel = brightness.method == 'ddcci'
        ? 'DDC/CI'
        : (brightness.method == 'wmi' ? 'WMI' : null);

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: 14,
        vertical: compact ? 10 : 14,
      ),
      decoration: BoxDecoration(
        color: const Color(0xFF141824).withOpacity(0.94),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: avail
              ? const Color(0xFFF59E0B).withOpacity(0.35)
              : const Color(0xFF1E2436),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.brightness_6_rounded,
                color: avail ? const Color(0xFFF59E0B) : Colors.white30,
                size: 20,
              ),
              const SizedBox(width: 8),
              const Text(
                'BRILLO DE PANTALLA',
                style: TextStyle(
                  color: Color(0xFFCBD5E1),
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.9,
                ),
              ),
              if (methodLabel != null) ...[
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF59E0B).withOpacity(0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    methodLabel,
                    style: const TextStyle(
                      color: Color(0xFFF59E0B),
                      fontSize: 9.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ],
              const Spacer(),
              Text(
                avail ? '$pct%' : 'No compatible',
                style: TextStyle(
                  color: avail
                      ? const Color(0xFFF59E0B)
                      : const Color(0xFF64748B),
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  fontFeatures: _tabularFigures,
                ),
              ),
            ],
          ),
          if (avail) ...[
            const SizedBox(height: 4),
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 8,
                thumbShape:
                    const RoundSliderThumbShape(enabledThumbRadius: 11),
                overlayShape:
                    const RoundSliderOverlayShape(overlayRadius: 20),
                activeTrackColor: const Color(0xFFF59E0B),
                inactiveTrackColor: const Color(0xFF23293D),
                thumbColor: Colors.white,
                overlayColor: const Color(0xFFF59E0B).withOpacity(0.22),
              ),
              child: Slider(
                value: _sliderBrightness.clamp(0.0, 100.0),
                min: 0.0,
                max: 100.0,
                onChanged: (v) => _onBrightnessChanged(v, immediate: false),
                onChangeEnd: (v) => _onBrightnessChanged(v, immediate: true),
              ),
            ),
          ] else ...[
            const SizedBox(height: 6),
            const Text(
              'El monitor actual no expone control de brillo por WMI ni DDC/CI.',
              style: TextStyle(color: Color(0xFF64748B), fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAudioSummaryCard(
    QuickSettingsSnapshot s, {
    required bool compact,
  }) {
    final accent =
        s.volumeMuted ? const Color(0xFFEF4444) : const Color(0xFF10B981);
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: 14,
        vertical: compact ? 12 : 14,
      ),
      decoration: BoxDecoration(
        color: const Color(0xFF141824).withOpacity(0.92),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFF1E2436)),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: accent.withOpacity(0.16),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              s.volumeMuted
                  ? Icons.volume_off_rounded
                  : Icons.volume_up_rounded,
              color: accent,
              size: 21,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'SALIDA DE AUDIO',
                  style: TextStyle(
                    color: Color(0xFF64748B),
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.9,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  s.outputDevice ?? 'Dispositivo predeterminado',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: accent.withOpacity(0.15),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              s.volumeMuted ? 'MUTE' : '${s.volumePercent}%',
              style: TextStyle(
                color: accent,
                fontSize: 12.5,
                fontWeight: FontWeight.w800,
                fontFeatures: _tabularFigures,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
