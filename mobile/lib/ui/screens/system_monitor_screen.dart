import 'dart:async';
import 'package:flutter/material.dart';

import '../../crypto/key_manager.dart';
import '../../protocol/remote_models.dart';
import '../../transport/control_client.dart';
import 'apps_screen.dart';

/// Monitor de Rendimiento del PC en Tiempo Real (CPU, RAM, GPU, Disco, Red y Uptime).
/// - Polling ligero cada 1.8s que se detiene inmediatamente en dispose() o al pasar a segundo plano.
/// - Gráfica sparkline en vivo del historial reciente de CPU y RAM.
/// - Controles ergonómicos en la zona inferior del pulgar (Pausar/Reanudar y Ver Procesos).
/// - En horizontal (Landscape) distribuye las tarjetas en cuadrícula de 2-3 columnas.
class SystemMonitorScreen extends StatefulWidget {
  final RemoteControlClient controlClient;
  final SecureStorageAdapter? storage;
  final String hostId;

  const SystemMonitorScreen({
    super.key,
    required this.controlClient,
    this.storage,
    this.hostId = 'default_host',
  });

  @override
  State<SystemMonitorScreen> createState() => _SystemMonitorScreenState();
}

class _SystemMonitorScreenState extends State<SystemMonitorScreen>
    with WidgetsBindingObserver {
  Timer? _pollTimer;
  bool _isPolling = true;
  bool _pausedByLifecycle = false;
  bool _isRequestInFlight = false;
  bool _isLoading = true;
  String? _errorMessage;

  SystemStatsSnapshot? _stats;
  final List<double> _cpuHistory = [];
  final List<double> _ramHistory = [];
  static const int _maxHistoryPoints = 28;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _fetchStats();
    _startPolling();
  }

  @override
  void dispose() {
    _stopPolling();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      if (_isPolling) {
        _pausedByLifecycle = true;
        _stopPolling();
      }
    } else if (state == AppLifecycleState.resumed) {
      if (_pausedByLifecycle && mounted) {
        _pausedByLifecycle = false;
        _startPolling();
        _fetchStats();
      }
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _isPolling = true;
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 1800),
      (_) => _fetchStats(),
    );
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _isPolling = false;
  }

  void _togglePolling() {
    setState(() {
      if (_isPolling) {
        _stopPolling();
      } else {
        _startPolling();
        _fetchStats();
      }
    });
  }

  Future<void> _fetchStats() async {
    if (!mounted || _isRequestInFlight) return;
    _isRequestInFlight = true;

    try {
      final res = await widget.controlClient.getSystemStats();
      final status = res['status'] as String?;
      if (status == 'SUCCESS') {
        final data = res['data'] as Map<String, dynamic>? ?? const {};
        final snap = SystemStatsSnapshot.fromMap(data);
        if (mounted) {
          setState(() {
            _stats = snap;
            _cpuHistory.add(snap.cpuPercent);
            if (_cpuHistory.length > _maxHistoryPoints) {
              _cpuHistory.removeAt(0);
            }
            _ramHistory.add(snap.ramPercent);
            if (_ramHistory.length > _maxHistoryPoints) {
              _ramHistory.removeAt(0);
            }
            _isLoading = false;
            _errorMessage = null;
          });
        }
      } else if (mounted) {
        setState(() {
          _errorMessage = res['message'] as String? ??
              'Error obteniendo métricas del PC.';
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
    } finally {
      _isRequestInFlight = false;
    }
  }

  void _openProcessesTab() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AppsScreen(
          controlClient: widget.controlClient,
          storage: widget.storage,
          hostId: widget.hostId,
          initialTabIndex: 1,
        ),
      ),
    );
  }

  Color _usageColor(double pct) {
    if (pct >= 85) return const Color(0xFFEF4444);
    if (pct >= 65) return const Color(0xFFF59E0B);
    return const Color(0xFF10B981);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isLandscape = constraints.maxWidth > constraints.maxHeight;
        final columns =
            constraints.maxWidth >= 880 ? 3 : (isLandscape ? 2 : 1);

        return Scaffold(
          backgroundColor: const Color(0xFF090A0F),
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
                            Container(
                              width: 9,
                              height: 9,
                              decoration: BoxDecoration(
                                color: _isPolling
                                    ? const Color(0xFF10B981)
                                    : const Color(0xFFF59E0B),
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                'Monitor del Sistema',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: isLandscape ? 14 : 16,
                                  fontWeight: FontWeight.bold,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                            if (_stats != null) ...[
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF1E2436),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  'UP ${_stats!.formattedUptime}',
                                  style: const TextStyle(
                                    color: Color(0xFF94A3B8),
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        actions: [
                          IconButton(
                            icon: const Icon(Icons.refresh_rounded,
                                color: Colors.white70),
                            tooltip: 'Refrescar ahora',
                            onPressed: _fetchStats,
                          ),
                        ],
                      ),
                      if (_isLoading && _stats == null)
                        const SliverFillRemaining(
                          hasScrollBody: false,
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                CircularProgressIndicator(
                                    color: Color(0xFF06B6D4)),
                                SizedBox(height: 14),
                                Text(
                                  'Leyendo sensores de rendimiento del PC...',
                                  style: TextStyle(color: Colors.white70),
                                ),
                              ],
                            ),
                          ),
                        )
                      else if (_errorMessage != null && _stats == null)
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: Center(
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.error_outline_rounded,
                                      size: 48, color: Color(0xFFEF4444)),
                                  const SizedBox(height: 12),
                                  Text(_errorMessage!,
                                      textAlign: TextAlign.center,
                                      style:
                                          const TextStyle(color: Colors.white)),
                                  const SizedBox(height: 16),
                                  ElevatedButton.icon(
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: const Color(0xFF06B6D4),
                                      minimumSize: const Size(140, 48),
                                    ),
                                    icon: const Icon(Icons.refresh_rounded,
                                        color: Colors.black87),
                                    label: const Text('Reintentar',
                                        style: TextStyle(
                                            color: Colors.black87,
                                            fontWeight: FontWeight.bold)),
                                    onPressed: _fetchStats,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        )
                      else if (_stats != null)
                        SliverPadding(
                          padding: EdgeInsets.all(isLandscape ? 10 : 14),
                          sliver: SliverList(
                            delegate: SliverChildListDelegate([
                              // Gráfica en vivo de CPU y RAM
                              _buildHistoryChartCard(isLandscape: isLandscape),
                              const SizedBox(height: 10),
                              _buildMetricsGrid(
                                _stats!,
                                columns: columns,
                                availableWidth: constraints.maxWidth -
                                    (isLandscape ? 20 : 28),
                              ),
                            ]),
                          ),
                        ),
                    ],
                  ),
                ),

                // BARRA INFERIOR ERGONÓMICA (ZONA DEL PULGAR)
                Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: isLandscape ? 6 : 10,
                  ),
                  decoration: const BoxDecoration(
                    color: Color(0xFF11141C),
                    border:
                        Border(top: BorderSide(color: Color(0xFF1E2436))),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: SizedBox(
                          height: 48,
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: _isPolling
                                  ? const Color(0xFFF59E0B)
                                  : const Color(0xFF10B981),
                              side: BorderSide(
                                color: _isPolling
                                    ? const Color(0xFFF59E0B)
                                    : const Color(0xFF10B981),
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            icon: Icon(
                              _isPolling
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              size: 20,
                            ),
                            label: Text(
                              _isPolling ? 'Pausar' : 'Reanudar',
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 13),
                            ),
                            onPressed: _togglePolling,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: SizedBox(
                          height: 48,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF6366F1),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            icon: const Icon(Icons.memory_rounded,
                                color: Colors.white, size: 20),
                            label: const Text(
                              'Ver Procesos',
                              style: TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                            onPressed: _openProcessesTab,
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
      },
    );
  }

  Widget _buildHistoryChartCard({required bool isLandscape}) {
    return Container(
      padding: EdgeInsets.all(isLandscape ? 10 : 14),
      decoration: BoxDecoration(
        color: const Color(0xFF141824),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFF1E2436)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text(
                'HISTORIAL EN VIVO',
                style: TextStyle(
                  color: Color(0xFF94A3B8),
                  fontSize: 10.5,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.0,
                ),
              ),
              const Spacer(),
              _legendDot(const Color(0xFF06B6D4), 'CPU'),
              const SizedBox(width: 12),
              _legendDot(const Color(0xFF8B5CF6), 'RAM'),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: isLandscape ? 62 : 84,
            width: double.infinity,
            child: CustomPaint(
              painter: _PerformanceSparklinePainter(
                cpuHistory: _cpuHistory,
                ramHistory: _ramHistory,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _legendDot(Color color, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: const TextStyle(
              color: Color(0xFFCBD5E1),
              fontSize: 11,
              fontWeight: FontWeight.bold),
        ),
      ],
    );
  }

  Widget _buildMetricsGrid(
    SystemStatsSnapshot s, {
    required int columns,
    required double availableWidth,
  }) {
    final cards = [
      _buildCpuCard(s),
      _buildRamCard(s),
      _buildGpuCard(s),
      _buildDiskCard(s),
      _buildNetworkCard(s),
    ];

    if (columns <= 1) {
      return Column(
        children: cards
            .map((c) => Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: c,
                ))
            .toList(),
      );
    }

    const spacing = 10.0;
    final cardWidth = (availableWidth - spacing * (columns - 1)) / columns;
    return Wrap(
      spacing: spacing,
      runSpacing: spacing,
      children: cards.map((c) => SizedBox(width: cardWidth, child: c)).toList(),
    );
  }

  Widget _buildCpuCard(SystemStatsSnapshot s) {
    final color = _usageColor(s.cpuPercent);
    final freqStr = s.cpuFreqMhz != null
        ? '${(s.cpuFreqMhz! / 1000).toStringAsFixed(2)} GHz'
        : '—';
    final tempStr =
        s.cpuTempC != null ? ' • ${s.cpuTempC!.toStringAsFixed(0)}°C' : '';

    return _metricCard(
      icon: Icons.developer_board_rounded,
      iconColor: const Color(0xFF06B6D4),
      title: 'CPU',
      primaryValue: '${s.cpuPercent.toStringAsFixed(1)}%',
      valueColor: color,
      progress: s.cpuPercent / 100.0,
      progressColor: const Color(0xFF06B6D4),
      subtitle:
          '${s.cpuCoresPhysical}C/${s.cpuCoresLogical}T • $freqStr$tempStr',
    );
  }

  Widget _buildRamCard(SystemStatsSnapshot s) {
    final color = _usageColor(s.ramPercent);
    return _metricCard(
      icon: Icons.memory_rounded,
      iconColor: const Color(0xFF8B5CF6),
      title: 'Memoria RAM',
      primaryValue: '${s.ramPercent.toStringAsFixed(1)}%',
      valueColor: color,
      progress: s.ramPercent / 100.0,
      progressColor: const Color(0xFF8B5CF6),
      subtitle:
          '${s.ramUsedGb.toStringAsFixed(1)} GB / ${s.ramTotalGb.toStringAsFixed(1)} GB',
    );
  }

  Widget _buildGpuCard(SystemStatsSnapshot s) {
    final hasUsage = s.gpuUsagePercent != null;
    final pct = (s.gpuUsagePercent ?? 0.0).clamp(0.0, 100.0);
    final parts = <String>[];
    if (s.gpuName != null && s.gpuName!.isNotEmpty) {
      parts.add(s.gpuName!);
    }
    if (s.gpuTempC != null) {
      parts.add('${s.gpuTempC!.toStringAsFixed(0)}°C');
    }
    if (s.gpuVramUsedMb != null && s.gpuVramTotalMb != null) {
      parts.add(
          '${(s.gpuVramUsedMb! / 1024).toStringAsFixed(1)}/${(s.gpuVramTotalMb! / 1024).toStringAsFixed(1)} GB VRAM');
    }

    return _metricCard(
      icon: Icons.videogame_asset_rounded,
      iconColor: const Color(0xFF10B981),
      title: 'GPU',
      primaryValue: hasUsage ? '${pct.toStringAsFixed(1)}%' : 'N/D',
      valueColor: hasUsage ? _usageColor(pct) : const Color(0xFF94A3B8),
      progress: hasUsage ? pct / 100.0 : null,
      progressColor: const Color(0xFF10B981),
      subtitle: parts.isNotEmpty
          ? parts.join(' • ')
          : 'Sensor GPU no expuesto en este sistema',
    );
  }

  Widget _buildDiskCard(SystemStatsSnapshot s) {
    return _metricCard(
      icon: Icons.storage_rounded,
      iconColor: const Color(0xFFF59E0B),
      title: 'Disco (${s.diskDrive})',
      primaryValue: '${s.diskPercent.toStringAsFixed(0)}%',
      valueColor: _usageColor(s.diskPercent),
      progress: s.diskPercent / 100.0,
      progressColor: const Color(0xFFF59E0B),
      subtitle:
          '${s.diskUsedGb.toStringAsFixed(0)} GB usados • ${s.diskFreeGb.toStringAsFixed(0)} GB libres',
    );
  }

  Widget _buildNetworkCard(SystemStatsSnapshot s) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF141824),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFF1E2436)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.swap_vert_rounded,
                  color: Color(0xFF3B82F6), size: 20),
              SizedBox(width: 8),
              Text(
                'Red en Vivo',
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _netBadge(
                  icon: Icons.arrow_downward_rounded,
                  label: 'Bajada',
                  value: SystemStatsSnapshot.formatNetSpeed(s.netDownloadKbps),
                  color: const Color(0xFF10B981),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _netBadge(
                  icon: Icons.arrow_upward_rounded,
                  label: 'Subida',
                  value: SystemStatsSnapshot.formatNetSpeed(s.netUploadKbps),
                  color: const Color(0xFF06B6D4),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _netBadge({
    required IconData icon,
    required String label,
    required String value,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: color.withOpacity(0.1),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 4),
              Text(label,
                  style: const TextStyle(
                      color: Color(0xFF94A3B8), fontSize: 11)),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: color,
              fontWeight: FontWeight.w800,
              fontSize: 13,
            ),
          ),
        ],
      ),
    );
  }

  Widget _metricCard({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String primaryValue,
    required Color valueColor,
    required double? progress,
    required Color progressColor,
    required String subtitle,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF141824),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFF1E2436)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: iconColor, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
              ),
              Text(
                primaryValue,
                style: TextStyle(
                  color: valueColor,
                  fontWeight: FontWeight.w800,
                  fontSize: 15,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: progress?.clamp(0.0, 1.0) ?? 0.0,
              minHeight: 8,
              backgroundColor: const Color(0xFF23293D),
              valueColor: AlwaysStoppedAnimation<Color>(progressColor),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            subtitle,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Color(0xFF94A3B8),
              fontSize: 11.5,
            ),
          ),
        ],
      ),
    );
  }
}

class _PerformanceSparklinePainter extends CustomPainter {
  final List<double> cpuHistory;
  final List<double> ramHistory;

  _PerformanceSparklinePainter({
    required this.cpuHistory,
    required this.ramHistory,
  });

  @override
  void paint(Canvas canvas, Size size) {
    // Líneas de referencia horizontales (25%, 50%, 75%)
    final gridPaint = Paint()
      ..color = Colors.white.withOpacity(0.07)
      ..strokeWidth = 1;
    for (final frac in [0.25, 0.5, 0.75]) {
      final y = size.height * frac;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }

    _drawSeries(canvas, size, ramHistory, const Color(0xFF8B5CF6));
    _drawSeries(canvas, size, cpuHistory, const Color(0xFF06B6D4));
  }

  void _drawSeries(Canvas canvas, Size size, List<double> values, Color color) {
    if (values.length < 2) return;

    final path = Path();
    final stepX = size.width / (values.length - 1);
    for (int i = 0; i < values.length; i++) {
      final x = i * stepX;
      final norm = (values[i].clamp(0.0, 100.0)) / 100.0;
      final y = size.height - (norm * size.height);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }

    final linePaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(path, linePaint);
  }

  @override
  bool shouldRepaint(covariant _PerformanceSparklinePainter oldDelegate) =>
      true;
}
