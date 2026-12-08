import 'package:flutter/material.dart';

import '../../crypto/key_manager.dart';
import '../../services/pairing_client.dart';
import '../../services/saved_hosts_service.dart';
import '../utils/app_motion.dart';
import '../widgets/app_background.dart';
import 'scanner_screen.dart';

/// Pantalla de gestión multi-PC ("Mis Ordenadores").
/// Permite ver todos los ordenadores guardados, comprobar si están en línea en tiempo real (ping),
/// cambiar el ordenador activo, renombrarlos o vincular nuevos PCs.
/// Totalmente responsiva en orientación vertical y horizontal (Landscape).
class HostsManagerScreen extends StatefulWidget {
  final SavedHostsService savedHostsService;
  final PairingClient pairingClient;
  final KeyManager keyManager;
  final String? currentActiveEndpoint;

  const HostsManagerScreen({
    super.key,
    required this.savedHostsService,
    required this.pairingClient,
    required this.keyManager,
    this.currentActiveEndpoint,
  });

  @override
  State<HostsManagerScreen> createState() => _HostsManagerScreenState();
}

class _HostsManagerScreenState extends State<HostsManagerScreen> {
  List<SavedHost> _hosts = [];
  String? _activeHostId;
  final Map<String, bool?> _pingStatus =
      {}; // true = online, false = offline, null = pinging
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadHosts();
  }

  Future<void> _loadHosts() async {
    setState(() {
      _isLoading = true;
    });

    final hosts = await widget.savedHostsService.getHosts();
    final activeId = await widget.savedHostsService.getActiveHostId();

    if (mounted) {
      setState(() {
        _hosts = hosts;
        _activeHostId = activeId ?? (hosts.isNotEmpty ? hosts.first.id : null);
        _isLoading = false;
      });
      _pingAllHosts(hosts);
    }
  }

  void _pingAllHosts(List<SavedHost> hosts) {
    for (final host in hosts) {
      _pingStatus[host.id] = null; // pinging
      widget.savedHostsService
          .pingHost(host.endpoint, certFingerprint: host.certFingerprint)
          .then((isOnline) {
        if (mounted) {
          setState(() {
            _pingStatus[host.id] = isOnline;
          });
        }
      });
    }
  }

  Future<void> _selectHost(SavedHost host) async {
    await widget.savedHostsService.setActiveHostId(host.id);
    if (mounted) {
      Navigator.of(context).pop(host);
    }
  }

  Future<void> _renameHost(SavedHost host) async {
    final ctrl = TextEditingController(text: host.customName);
    String? newName;
    try {
      newName = await showSmoothDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF161A23),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text('Renombrar Ordenador',
              style: TextStyle(color: Colors.white)),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              hintText: 'Ej: PC Despacho, Gaming Rig...',
              hintStyle: const TextStyle(color: Colors.white38),
              filled: true,
              fillColor: const Color(0xFF0F1117),
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancelar')),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF6366F1)),
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child:
                  const Text('Guardar', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
      );
    } finally {
      ctrl.dispose();
    }

    if (newName != null && newName.isNotEmpty && newName != host.customName) {
      await widget.savedHostsService.renameHost(host.id, newName);
      await _loadHosts();
    }
  }

  Future<void> _deleteHost(SavedHost host) async {
    final confirm = await showSmoothDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF161A23),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Eliminar Ordenador',
            style: TextStyle(color: Colors.white)),
        content: Text(
          '¿Estás seguro de que deseas eliminar "${host.customName}"?\nDeberás volver a escanear el código QR para vincularlo nuevamente.',
          style: const TextStyle(color: Color(0xFF94A3B8)),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancelar')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFEF4444)),
            onPressed: () => Navigator.pop(ctx, true),
            child:
                const Text('Eliminar', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );

    if (confirm == true) {
      await widget.savedHostsService.removeHost(host.id);
      await _loadHosts();
    }
  }

  Future<void> _pairNewHost() async {
    await Navigator.of(context).push(
      AppPageRoute(
        builder: (_) => ScannerScreen(
          pairingClient: widget.pairingClient,
          keyManager: widget.keyManager,
        ),
      ),
    );
    await _loadHosts();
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
                            const Icon(Icons.devices_rounded,
                                color: Color(0xFF6366F1), size: 20),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                'Mis Ordenadores',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: isLandscape ? 15 : 18,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ],
                        ),
                        actions: [
                          IconButton(
                            icon: const Icon(Icons.refresh_rounded,
                                color: Colors.white70),
                            tooltip: 'Comprobar estado de conexión',
                            onPressed: () => _pingAllHosts(_hosts),
                          ),
                        ],
                      ),
                      if (_isLoading)
                        const SliverFillRemaining(
                          hasScrollBody: false,
                          child: Center(
                            child: CircularProgressIndicator(
                                color: Color(0xFF6366F1)),
                          ),
                        )
                      else if (_hosts.isEmpty)
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: _buildEmptyState(),
                        )
                      else
                        SliverToBoxAdapter(
                          child: _buildHostsListContent(constraints.maxWidth),
                        ),
                    ],
                  ),
                ),
                Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: isLandscape ? 6 : 12,
                  ),
                  decoration: const BoxDecoration(
                    color: Color(0xFF11141C),
                    border: Border(top: BorderSide(color: Color(0xFF1E2230))),
                  ),
                  child: SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF6366F1),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12)),
                      ),
                      icon: const Icon(Icons.qr_code_scanner_rounded,
                          color: Colors.white),
                      label: const Text(
                        '+ Vincular Nuevo Ordenador',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.bold),
                      ),
                      onPressed: _pairNewHost,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        );
      },
    );
  }

  Widget _buildHostsListContent(double maxWidth) {
    final isWide = maxWidth >= 600;
    if (isWide) {
      final cardWidth = (maxWidth - 46) / 2;
      return Padding(
        padding: const EdgeInsets.all(14),
        child: Wrap(
          spacing: 14,
          runSpacing: 14,
          children: _hosts
              .map(
                (host) => SizedBox(
                  width: cardWidth,
                  child: _buildHostCard(host, bottomMargin: 0),
                ),
              )
              .toList(),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: _hosts.map((host) => _buildHostCard(host)).toList(),
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.computer_rounded, size: 60, color: Colors.white24),
            const SizedBox(height: 14),
            const Text(
              'No tienes ordenadores vinculados',
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            const Text(
              'Escanea el código QR desde el panel del PC para comenzar.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Color(0xFF94A3B8), fontSize: 14),
            ),
            const SizedBox(height: 20),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF6366F1)),
              icon: const Icon(Icons.qr_code_scanner_rounded,
                  color: Colors.white),
              label: const Text('Escanear QR',
                  style: TextStyle(color: Colors.white)),
              onPressed: _pairNewHost,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHostCard(SavedHost host, {double bottomMargin = 14}) {
    final isActive = host.id == _activeHostId ||
        host.endpoint == widget.currentActiveEndpoint;
    final ping = _pingStatus[host.id];

    return Container(
      margin: EdgeInsets.only(bottom: bottomMargin),
      decoration: BoxDecoration(
        color: const Color(0xFF11141C),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isActive ? const Color(0xFF6366F1) : const Color(0xFF1E2230),
          width: isActive ? 2 : 1,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _selectHost(host),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // Encabezado de la tarjeta
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: isActive
                          ? const Color(0xFF6366F1).withOpacity(0.15)
                          : const Color(0xFF1E2230),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      Icons.laptop_chromebook_rounded,
                      color: isActive
                          ? const Color(0xFF6366F1)
                          : const Color(0xFF94A3B8),
                      size: 24,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          host.customName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          host.endpoint,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xFF94A3B8),
                            fontSize: 13,
                            fontFamily: 'Consolas',
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (isActive) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: const Color(0xFF6366F1).withOpacity(0.2),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFF6366F1)),
                      ),
                      child: const Text(
                        'ACTIVO',
                        style: TextStyle(
                          color: Color(0xFF6366F1),
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 12),
              const Divider(color: Color(0xFF1E2230), height: 1),
              const SizedBox(height: 10),

              // Estado de red (Ping / Online / Offline) y acciones
              Row(
                children: [
                  Expanded(child: _buildOnlineBadge(ping, host)),
                  IconButton(
                    icon: const Icon(Icons.edit_rounded,
                        color: Color(0xFF94A3B8), size: 20),
                    tooltip: 'Renombrar',
                    onPressed: () => _renameHost(host),
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline_rounded,
                        color: Color(0xFFEF4444), size: 20),
                    tooltip: 'Eliminar ordenador',
                    onPressed: () => _deleteHost(host),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOnlineBadge(bool? isOnline, SavedHost host) {
    final hasPin = host.certFingerprint != null &&
        host.certFingerprint!.trim().isNotEmpty;
    if (!hasPin) {
      return const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.gpp_maybe_rounded, color: Color(0xFFF59E0B), size: 14),
          SizedBox(width: 6),
          Flexible(
            child: Text(
              'Re-vincular QR (TLS)',
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Color(0xFFF59E0B),
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      );
    }

    if (isOnline == null) {
      return const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 10,
            height: 10,
            child: CircularProgressIndicator(
                strokeWidth: 2, color: Color(0xFFF59E0B)),
          ),
          SizedBox(width: 8),
          Flexible(
            child: Text(
              'Comprobando...',
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
            ),
          ),
        ],
      );
    }

    final color = isOnline ? const Color(0xFF10B981) : const Color(0xFF64748B);
    final text = isOnline ? 'En línea' : 'Sin conexión';

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            text,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                color: color, fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}
