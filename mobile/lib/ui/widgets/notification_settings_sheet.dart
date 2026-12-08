import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/notification_settings_service.dart';
import 'pc_notification_overlay.dart';

/// Hoja modal de Configuración → Notificaciones para ajustar el espejado de Windows.
class NotificationSettingsSheet extends StatefulWidget {
  const NotificationSettingsSheet({super.key});

  static Future<void> show(BuildContext context) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF141824),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => const NotificationSettingsSheet(),
    );
  }

  @override
  State<NotificationSettingsSheet> createState() =>
      _NotificationSettingsSheetState();
}

class _NotificationSettingsSheetState extends State<NotificationSettingsSheet> {
  late NotificationSettings _draft = PcNotificationHub.settings;

  Future<void> _saveDraft(NotificationSettings next) async {
    setState(() => _draft = next);
    await PcNotificationHub.updateSettings(next);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _draft.enabled;

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            const Row(
              children: [
                Icon(
                  Icons.notifications_active_rounded,
                  color: Color(0xFF6366F1),
                  size: 22,
                ),
                SizedBox(width: 10),
                Text(
                  'Notificaciones del PC',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const Text(
              'Muestra en tiempo real las notificaciones de Windows incluso cuando el Modo Juego o el Asistente de concentración están activos.',
              style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12.5),
            ),
            const SizedBox(height: 16),

            // Interruptor principal: Activar notificaciones del PC
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF1B2133),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: enabled
                      ? const Color(0xFF6366F1).withOpacity(0.45)
                      : const Color(0xFF232A3E),
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    enabled
                        ? Icons.notifications_rounded
                        : Icons.notifications_off_rounded,
                    color: enabled
                        ? const Color(0xFF10B981)
                        : const Color(0xFF64748B),
                    size: 22,
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Activar notificaciones del PC',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        SizedBox(height: 2),
                        Text(
                          'Recibir avisos cifrados sobre el túnel wss://',
                          style: TextStyle(
                            color: Color(0xFF94A3B8),
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: enabled,
                    activeColor: const Color(0xFF10B981),
                    onChanged: (value) {
                      HapticFeedback.selectionClick();
                      _saveDraft(_draft.copyWith(enabled: value));
                    },
                  ),
                ],
              ),
            ),

            const SizedBox(height: 18),

            // Duración estándar (4 - 15s, defecto 8s)
            Opacity(
              opacity: enabled ? 1.0 : 0.45,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Duración estándar',
                        style: TextStyle(
                          color: Color(0xFFCBD5E1),
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '${_draft.standardDurationSeconds} s',
                        style: const TextStyle(
                          color: Color(0xFF818CF8),
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  const Text(
                    'Tiempo visible cuando llega una única notificación.',
                    style: TextStyle(color: Color(0xFF64748B), fontSize: 11.5),
                  ),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: const Color(0xFF6366F1),
                      inactiveTrackColor: const Color(0xFF232A3E),
                      thumbColor: Colors.white,
                    ),
                    child: Slider(
                      value: _draft.standardDurationSeconds.toDouble(),
                      min: NotificationSettings.minStandardSeconds.toDouble(),
                      max: NotificationSettings.maxStandardSeconds.toDouble(),
                      divisions: NotificationSettings.maxStandardSeconds -
                          NotificationSettings.minStandardSeconds,
                      onChanged: enabled
                          ? (value) {
                              setState(() {
                                _draft = _draft.copyWith(
                                  standardDurationSeconds: value.round(),
                                );
                              });
                            }
                          : null,
                      onChangeEnd: enabled
                          ? (value) {
                              _saveDraft(
                                _draft.copyWith(
                                  standardDurationSeconds: value.round(),
                                ),
                              );
                            }
                          : null,
                    ),
                  ),
                  const SizedBox(height: 8),

                  // Duración en cola (3 - 10s, defecto 5s)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Duración en cola',
                        style: TextStyle(
                          color: Color(0xFFCBD5E1),
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '${_draft.queuedDurationSeconds} s',
                        style: const TextStyle(
                          color: Color(0xFF818CF8),
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  const Text(
                    'Tiempo por notificación cuando llegan varias seguidas.',
                    style: TextStyle(color: Color(0xFF64748B), fontSize: 11.5),
                  ),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: const Color(0xFF6366F1),
                      inactiveTrackColor: const Color(0xFF232A3E),
                      thumbColor: Colors.white,
                    ),
                    child: Slider(
                      value: _draft.queuedDurationSeconds.toDouble(),
                      min: NotificationSettings.minQueuedSeconds.toDouble(),
                      max: NotificationSettings.maxQueuedSeconds.toDouble(),
                      divisions: NotificationSettings.maxQueuedSeconds -
                          NotificationSettings.minQueuedSeconds,
                      onChanged: enabled
                          ? (value) {
                              setState(() {
                                _draft = _draft.copyWith(
                                  queuedDurationSeconds: value.round(),
                                );
                              });
                            }
                          : null,
                      onChangeEnd: enabled
                          ? (value) {
                              _saveDraft(
                                _draft.copyWith(
                                  queuedDurationSeconds: value.round(),
                                ),
                              );
                            }
                          : null,
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              height: 44,
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFFC7D2FE),
                  side: BorderSide(
                    color: const Color(0xFF6366F1)
                        .withOpacity(enabled ? 0.55 : 0.2),
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                icon: const Icon(Icons.visibility_rounded, size: 18),
                label: const Text(
                  'Probar notificación ahora',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                onPressed: enabled
                    ? () {
                        HapticFeedback.lightImpact();
                        Navigator.of(context).pop();
                        PcNotificationHub.enqueuePreview();
                      }
                    : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
