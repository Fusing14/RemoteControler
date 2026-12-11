import 'package:flutter/material.dart';

import '../../../transport/control_client.dart';
import '../pc_notification_overlay.dart';
import '../standby_wrapper.dart';

String connectionLabel(DeckConnectionState state) => switch (state) {
      DeckConnectionState.connected => 'Conectado',
      DeckConnectionState.connecting => 'Conectando',
      DeckConnectionState.reconnecting => 'Reconectando',
      DeckConnectionState.disconnected => 'Desconectado',
    };

/// Cabecera SliverAppBar del Deck principal con indicador de estado TLS,
/// selector de ordenadores, reconexión y menú de ajustes.
class DeckHeaderBar extends StatelessWidget {
  final DeckConnectionState connectionState;
  final String currentEndpoint;
  final bool isLandscape;
  final VoidCallback onOpenHostsManager;
  final VoidCallback onReconnect;
  final ValueChanged<String> onMenuActionSelected;

  const DeckHeaderBar({
    super.key,
    required this.connectionState,
    required this.currentEndpoint,
    required this.isLandscape,
    required this.onOpenHostsManager,
    required this.onReconnect,
    required this.onMenuActionSelected,
  });

  @override
  Widget build(BuildContext context) {
    return SliverAppBar(
      pinned: true,
      floating: true,
      snap: true,
      backgroundColor: const Color(0xFF11141C).withOpacity(0.92),
      elevation: 0,
      toolbarHeight: isLandscape ? 48 : 56,
      title: _buildStatusIndicator(),
      actions: [
        IconButton(
          icon: const Icon(Icons.devices_rounded, color: Color(0xFF6366F1)),
          tooltip: 'Mis Ordenadores',
          onPressed: onOpenHostsManager,
        ),
        IconButton(
          icon: const Icon(Icons.refresh, color: Colors.white70),
          tooltip: 'Reconectar',
          onPressed: onReconnect,
        ),
        PopupMenuButton<String>(
          icon: const Icon(Icons.settings_rounded, color: Colors.white70),
          tooltip: 'Ajustes',
          color: const Color(0xFF161A23),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: const BorderSide(color: Color(0xFF232A3E)),
          ),
          onSelected: onMenuActionSelected,
          itemBuilder: (_) {
            final standbyOn = StandbyController.isEnabled;
            final notificationsOn = PcNotificationHub.isEnabled;
            return [
              const PopupMenuItem<String>(
                value: 'wallpaper',
                child: Row(
                  children: [
                    Icon(Icons.wallpaper_rounded,
                        color: Color(0xFF6366F1), size: 20),
                    SizedBox(width: 10),
                    Text('Fondo de pantalla',
                        style: TextStyle(color: Colors.white)),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'notifications',
                child: Row(
                  children: [
                    Icon(
                      notificationsOn
                          ? Icons.notifications_active_rounded
                          : Icons.notifications_off_rounded,
                      color: notificationsOn
                          ? const Color(0xFF10B981)
                          : const Color(0xFF64748B),
                      size: 20,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        notificationsOn
                            ? 'Notificaciones: ON'
                            : 'Notificaciones: OFF',
                        style: const TextStyle(color: Colors.white),
                      ),
                    ),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'standby',
                child: Row(
                  children: [
                    Icon(
                      Icons.access_time_rounded,
                      color: standbyOn
                          ? const Color(0xFF10B981)
                          : const Color(0xFF64748B),
                      size: 20,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        standbyOn
                            ? 'Modo reposo (30s): ON'
                            : 'Modo reposo (30s): OFF',
                        style: const TextStyle(color: Colors.white),
                      ),
                    ),
                  ],
                ),
              ),
              const PopupMenuItem<String>(
                value: 'updates',
                child: Row(
                  children: [
                    Icon(Icons.system_update_rounded,
                        color: Color(0xFF38BDF8), size: 20),
                    SizedBox(width: 10),
                    Text('Buscar actualizaciones',
                        style: TextStyle(color: Colors.white)),
                  ],
                ),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem<String>(
                value: 'unpair',
                child: Row(
                  children: [
                    Icon(Icons.link_off_rounded,
                        color: Color(0xFFEF4444), size: 20),
                    SizedBox(width: 10),
                    Text('Desvincular Host',
                        style: TextStyle(color: Color(0xFFEF4444))),
                  ],
                ),
              ),
            ];
          },
        ),
      ],
    );
  }

  Widget _buildStatusIndicator() {
    Color color;

    switch (connectionState) {
      case DeckConnectionState.connected:
        color = const Color(0xFF10B981); // Verde esmeralda
        break;
      case DeckConnectionState.connecting:
      case DeckConnectionState.reconnecting:
        color = const Color(0xFFF59E0B); // Ámbar
        break;
      case DeckConnectionState.disconnected:
        color = const Color(0xFFEF4444); // Rojo
        break;
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 9,
          height: 9,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: color.withOpacity(0.6),
                blurRadius: 6,
                spreadRadius: 1,
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        if (connectionState == DeckConnectionState.connected) ...[
          const Icon(Icons.lock_rounded, color: Color(0xFF10B981), size: 13),
          const SizedBox(width: 4),
        ],
        Flexible(
          child: Text(
            '$currentEndpoint · ${connectionLabel(connectionState)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Color(0xFFCBD5E1)),
          ),
        ),
      ],
    );
  }
}

/// Banner de diagnóstico seguro cuando falta la huella TLS del Host o el pinning rechaza el certificado.
class DeckTlsWarningBanner extends StatelessWidget {
  final String message;
  final VoidCallback onRepairPressed;

  const DeckTlsWarningBanner({
    super.key,
    required this.message,
    required this.onRepairPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFF59E0B).withOpacity(0.14),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: const Color(0xFFF59E0B).withOpacity(0.45),
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.gpp_maybe_rounded,
              color: Color(0xFFF59E0B), size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                color: Color(0xFFFDE68A),
                fontSize: 12,
                fontWeight: FontWeight.w600,
                height: 1.25,
              ),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            style: TextButton.styleFrom(
              backgroundColor: const Color(0xFFF59E0B).withOpacity(0.22),
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: const Size(0, 34),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            onPressed: onRepairPressed,
            child: const Text(
              'QR',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }
}
