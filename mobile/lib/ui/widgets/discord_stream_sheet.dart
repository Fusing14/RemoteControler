import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../protocol/remote_models.dart';
import '../utils/app_motion.dart';

typedef DiscordStreamConfigSaver = Future<bool> Function({
  required String streamHotkey,
  required String preferredQuality,
  required int preferredFps,
  required bool streamAudio,
});

typedef DiscordQuickActionRunner = Future<bool> Function(String action);

/// Muestra el panel inferior de Configuración de Transmisión (Go Live) de Discord.
Future<void> showDiscordStreamSettingsSheet({
  required BuildContext context,
  required DiscordStatusSnapshot snapshot,
  required DiscordStreamConfigSaver onSaveConfig,
  required DiscordQuickActionRunner onQuickAction,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => _DiscordStreamSettingsSheet(
      initialSnapshot: snapshot,
      onSaveConfig: onSaveConfig,
      onQuickAction: onQuickAction,
    ),
  );
}

class _DiscordStreamSettingsSheet extends StatefulWidget {
  final DiscordStatusSnapshot initialSnapshot;
  final DiscordStreamConfigSaver onSaveConfig;
  final DiscordQuickActionRunner onQuickAction;

  const _DiscordStreamSettingsSheet({
    required this.initialSnapshot,
    required this.onSaveConfig,
    required this.onQuickAction,
  });

  @override
  State<_DiscordStreamSettingsSheet> createState() =>
      _DiscordStreamSettingsSheetState();
}

class _DiscordStreamSettingsSheetState
    extends State<_DiscordStreamSettingsSheet> {
  static const Color _discordBlurple = Color(0xFF5865F2);

  late String _quality;
  late int _fps;
  late bool _streamAudio;
  late bool _muted;
  late bool _noiseSuppression;
  late bool _echoCancellation;
  late final TextEditingController _hotkeyController;

  bool _isSaving = false;
  bool _isRunningQuickAction = false;

  @override
  void initState() {
    super.initState();
    final cfg = widget.initialSnapshot.streamConfig;
    _quality = cfg.preferredQuality;
    _fps = cfg.preferredFps;
    _streamAudio = cfg.streamAudio;
    _muted = widget.initialSnapshot.muted;
    _noiseSuppression = widget.initialSnapshot.noiseSuppression;
    _echoCancellation = widget.initialSnapshot.echoCancellation;
    _hotkeyController = TextEditingController(text: cfg.streamHotkey);
  }

  @override
  void dispose() {
    _hotkeyController.dispose();
    super.dispose();
  }

  Future<void> _handleSave() async {
    if (_isSaving) return;
    HapticFeedback.lightImpact();
    final rawHotkey = _hotkeyController.text.trim().toLowerCase();
    if (rawHotkey.isEmpty) return;

    setState(() => _isSaving = true);
    var ok = false;
    try {
      ok = await widget.onSaveConfig(
        streamHotkey: rawHotkey,
        preferredQuality: _quality,
        preferredFps: _fps,
        streamAudio: _streamAudio,
      );
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
    if (ok && mounted) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _runQuickToggle(String action) async {
    if (_isRunningQuickAction) return;
    HapticFeedback.selectionClick();
    setState(() => _isRunningQuickAction = true);
    var ok = false;
    try {
      ok = await widget.onQuickAction(action);
    } finally {
      if (mounted) {
        setState(() {
          _isRunningQuickAction = false;
          if (ok) {
            if (action == 'toggle_mute') {
              _muted = !_muted;
            } else if (action == 'toggle_noise_suppression') {
              _noiseSuppression = !_noiseSuppression;
            } else if (action == 'toggle_echo_cancellation') {
              _echoCancellation = !_echoCancellation;
            }
          }
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final discordRunning = widget.initialSnapshot.discordRunning;
    final rpcConnected = widget.initialSnapshot.rpcConnected;
    final currentHotkey = _hotkeyController.text.trim().toLowerCase();

    return Container(
      margin: const EdgeInsets.fromLTRB(8, 24, 8, 8),
      padding: EdgeInsets.fromLTRB(18, 12, 18, 18 + bottomInset),
      decoration: BoxDecoration(
        color: const Color(0xFF141824),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: const Color(0xFF262E45)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.45),
            blurRadius: 24,
            offset: const Offset(0, -6),
          ),
        ],
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Asa superior
            Center(
              child: Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 14),
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(0.22),
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),

            // Cabecera
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: _discordBlurple.withOpacity(0.20),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Icon(
                    Icons.tune_rounded,
                    color: Color(0xFF818CF8),
                    size: 20,
                  ),
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Configurar transmisión',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        'Preferencias de Go Live, atajo y audio en directo',
                        style: TextStyle(
                          color: Color(0xFF94A3B8),
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded, color: Colors.white60),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),

            const SizedBox(height: 16),

            // Calidad de referencia
            _sectionLabel('CALIDAD DE REFERENCIA'),
            const SizedBox(height: 8),
            Row(
              children: DiscordStreamConfig.allowedQualities.map((q) {
                final selected = _quality == q;
                final label = q == 'source' ? 'Fuente' : q;
                return Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(
                      right: q == DiscordStreamConfig.allowedQualities.last
                          ? 0
                          : 8,
                    ),
                    child: _buildChoiceChip(
                      label: label,
                      selected: selected,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() => _quality = q);
                      },
                    ),
                  ),
                );
              }).toList(),
            ),

            const SizedBox(height: 14),

            // FPS de referencia
            _sectionLabel('VELOCIDAD DE FOTOGRAMAS (FPS)'),
            const SizedBox(height: 8),
            Row(
              children: DiscordStreamConfig.allowedFps.map((fpsVal) {
                final selected = _fps == fpsVal;
                return Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(
                      right:
                          fpsVal == DiscordStreamConfig.allowedFps.last ? 0 : 8,
                    ),
                    child: _buildChoiceChip(
                      label: '$fpsVal FPS',
                      selected: selected,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() => _fps = fpsVal);
                      },
                    ),
                  ),
                );
              }).toList(),
            ),

            const SizedBox(height: 14),

            // Audio de aplicación
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFF0F131E),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFF1F273B)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.graphic_eq_rounded,
                      color: Color(0xFF38BDF8), size: 20),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Audio de la aplicación',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          'Incluir sonido del juego o ventana compartida',
                          style: TextStyle(
                            color: Color(0xFF94A3B8),
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: _streamAudio,
                    activeColor: const Color(0xFF10B981),
                    onChanged: (v) {
                      HapticFeedback.selectionClick();
                      setState(() => _streamAudio = v);
                    },
                  ),
                ],
              ),
            ),

            const SizedBox(height: 14),

            // Atajo Go Live
            _sectionLabel('ATAJO DE GO LIVE (ALTERNAR TRANSMISIÓN)'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: DiscordStreamConfig.hotkeyPresets.map((preset) {
                final isSelected = currentHotkey == preset;
                return SubtleTapScale(
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() {
                      _hotkeyController.text = preset;
                    });
                  },
                  child: AnimatedContainer(
                    duration: AppMotion.duration(context, AppMotion.micro),
                    curve: AppMotion.standardCurve,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    decoration: BoxDecoration(
                      color: isSelected
                          ? _discordBlurple.withOpacity(0.28)
                          : const Color(0xFF0F131E),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: isSelected
                            ? _discordBlurple
                            : const Color(0xFF232B40),
                      ),
                    ),
                    child: Text(
                      DiscordStreamConfig.formatHotkeyLabel(preset),
                      style: TextStyle(
                        color:
                            isSelected ? Colors.white : const Color(0xFFCBD5E1),
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _hotkeyController,
              style: const TextStyle(
                color: Colors.white,
                fontFamily: 'monospace',
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: const Color(0xFF0F131E),
                hintText: 'ctrl+shift+f9',
                hintStyle: const TextStyle(color: Color(0xFF64748B)),
                prefixIcon: const Icon(Icons.keyboard_rounded,
                    color: Color(0xFF818CF8), size: 18),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: Color(0xFF232B40)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: Color(0xFF232B40)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: _discordBlurple),
                ),
              ),
              onChanged: (_) => setState(() {}),
            ),

            const SizedBox(height: 12),

            // Botón guardar configuración
            SizedBox(
              height: 46,
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: _discordBlurple,
                  disabledBackgroundColor: _discordBlurple.withOpacity(0.4),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(13),
                  ),
                ),
                icon: _isSaving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.save_rounded,
                        color: Colors.white, size: 19),
                label: Text(
                  _isSaving ? 'Guardando...' : 'Guardar configuración',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w800,
                    fontSize: 13.5,
                  ),
                ),
                onPressed: _isSaving ? null : _handleSave,
              ),
            ),

            const SizedBox(height: 16),
            const Divider(color: Color(0xFF1F273B), height: 1),
            const SizedBox(height: 14),

            // Controles rápidos de audio durante la transmisión
            _sectionLabel('AUDIO DURANTE LA TRANSMISIÓN'),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _buildAudioActionButton(
                    icon: Icons.noise_aware_rounded,
                    label: 'Supresión ruido',
                    active: _noiseSuppression,
                    activeColor: const Color(0xFF10B981),
                    enabled: discordRunning &&
                        rpcConnected &&
                        !_isRunningQuickAction,
                    onTap: () => _runQuickToggle('toggle_noise_suppression'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildAudioActionButton(
                    icon: Icons.surround_sound_rounded,
                    label: 'Cancel. eco',
                    active: _echoCancellation,
                    activeColor: const Color(0xFF38BDF8),
                    enabled: discordRunning &&
                        rpcConnected &&
                        !_isRunningQuickAction,
                    onTap: () => _runQuickToggle('toggle_echo_cancellation'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildAudioActionButton(
                    icon: _muted ? Icons.mic_off_rounded : Icons.mic_rounded,
                    label: _muted ? 'Micro OFF' : 'Micro ON',
                    active: _muted,
                    activeColor: const Color(0xFFEF4444),
                    enabled: discordRunning && !_isRunningQuickAction,
                    onTap: () => _runQuickToggle('toggle_mute'),
                  ),
                ),
              ],
            ),

            const SizedBox(height: 12),

            // Botón abrir ventana de Discord en PC
            SizedBox(
              height: 44,
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  side: BorderSide(
                    color: discordRunning
                        ? const Color(0xFF38BDF8).withOpacity(0.6)
                        : const Color(0xFF232B40),
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                icon: Icon(
                  Icons.open_in_new_rounded,
                  color:
                      discordRunning ? const Color(0xFF38BDF8) : Colors.white30,
                  size: 18,
                ),
                label: Text(
                  'Abrir ventana de Discord en PC',
                  style: TextStyle(
                    color: discordRunning ? Colors.white : Colors.white38,
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
                onPressed: (discordRunning && !_isRunningQuickAction)
                    ? () => _runQuickToggle('focus_discord')
                    : null,
              ),
            ),

            const SizedBox(height: 12),

            // Nota explicativa de atajo en Discord
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: _discordBlurple.withOpacity(0.10),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: _discordBlurple.withOpacity(0.28)),
              ),
              child: const Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.info_outline_rounded,
                      color: Color(0xFF818CF8), size: 17),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Discord inicia y detiene Go Live mediante su atajo nativo. '
                      'Asegúrate de configurar el mismo atajo en Discord → Ajustes → '
                      'Atajos de teclado → Alternar transmisión.',
                      style: TextStyle(
                        color: Color(0xFFCBD5E1),
                        fontSize: 11.5,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionLabel(String text) {
    return Text(
      text,
      style: const TextStyle(
        color: Color(0xFF94A3B8),
        fontSize: 10.5,
        fontWeight: FontWeight.w800,
        letterSpacing: 0.9,
      ),
    );
  }

  Widget _buildChoiceChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return SubtleTapScale(
      onTap: onTap,
      child: AnimatedContainer(
        duration: AppMotion.duration(context, AppMotion.micro),
        curve: AppMotion.standardCurve,
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected
              ? _discordBlurple.withOpacity(0.28)
              : const Color(0xFF0F131E),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: selected ? _discordBlurple : const Color(0xFF232B40),
            width: selected ? 1.5 : 1.0,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? Colors.white : const Color(0xFF94A3B8),
            fontSize: 12.5,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }

  Widget _buildAudioActionButton({
    required IconData icon,
    required String label,
    required bool active,
    required Color activeColor,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return SubtleTapScale(
      enabled: enabled,
      onTap: enabled ? onTap : null,
      child: AnimatedContainer(
        duration: AppMotion.duration(context, AppMotion.micro),
        curve: AppMotion.standardCurve,
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
        decoration: BoxDecoration(
          color: active && enabled
              ? activeColor.withOpacity(0.20)
              : const Color(0xFF0F131E),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: enabled
                ? (active
                    ? activeColor.withOpacity(0.75)
                    : const Color(0xFF232B40))
                : const Color(0xFF1A2030),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 19,
              color: enabled
                  ? (active ? activeColor : Colors.white70)
                  : Colors.white24,
            ),
            const SizedBox(height: 5),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: enabled ? Colors.white : Colors.white30,
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
