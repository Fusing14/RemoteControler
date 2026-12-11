import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../crypto/key_manager.dart';
import '../../protocol/remote_models.dart';
import '../../transport/control_client.dart';
import '../utils/app_motion.dart';
import '../widgets/app_background.dart';
import 'apps_screen.dart';

/// Monitor de Rendimiento del PC en Tiempo Real — Diseño Moderno Bento Grid ("De un Vistazo").
/// - Fila superior de indicadores circulares (arc gauges): CPU %, RAM % y GPU % (con temperatura).
/// - Tarjeta central de gráfica sparkline dual en tiempo real (CPU + RAM).
/// - Cuadrícula Bento inferior 2x2: Disco, Red en vivo, Uptime y acceso rápido a Procesos.
/// - En Horizontal (Landscape): dashboard Bento de 1 pantalla sin scroll excesivo.
/// - Números con FontFeature.tabularFigures() para cero saltos horizontales al actualizar.
/// - Polling ligero cada 1.8s con pausa automática al salir o pasar a segundo plano.
class SystemMonitorScreen extends StatefulWidget {
  final RemoteControlClient controlClient;
  final SecureStorageAdapter? storage;
  final String hostId;
  final VoidCallback? onProcesses;

  const SystemMonitorScreen({
    super.key,
    required this.controlClient,
    this.storage,
    this.hostId = 'default_host',
    this.onProcesses,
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
  static const int _maxHistoryPoints = 30;

  static const List<FontFeature> _tabularFigures = [
    FontFeature.tabularFigures(),
  ];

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
    HapticFeedback.selectionClick();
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
          _errorMessage =
              res['message'] as String? ?? 'Error obteniendo métricas del PC.';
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
    HapticFeedback.lightImpact();
    final open = widget.onProcesses;
    if (open != null) {
      open();
      return;
    }
    Navigator.of(context).push(
      AppPageRoute(
        builder: (_) => AppsScreen(
          controlClient: widget.controlClient,
          storage: widget.storage,
          hostId: widget.hostId,
          initialTabIndex: 1,
        ),
      ),
    );
  }

  Color _usageColor(double pct, {Color normalColor = const Color(0xFF10B981)}) {
    if (pct >= 85) return const Color(0xFFEF4444);
    if (pct >= 68) return const Color(0xFFF59E0B);
    return normalColor;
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
                  AnimatedContainer(
                    duration: AppMotion.duration(context, AppMotion.state),
                    curve: AppMotion.standardCurve,
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: _isPolling
                          ? const Color(0xFF10B981)
                          : const Color(0xFFF59E0B),
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: (_isPolling
                                  ? const Color(0xFF10B981)
                                  : const Color(0xFFF59E0B))
                              .withOpacity(0.5),
                          blurRadius: 6,
                        ),
                      ],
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
                ],
              ),
              actions: [
                IconButton(
                  icon: SmoothStateSwitcher(
                    duration: AppMotion.micro,
                    child: Icon(
                      _isPolling
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      key: ValueKey(_isPolling),
                      color: _isPolling
                          ? const Color(0xFFF59E0B)
                          : const Color(0xFF10B981),
                    ),
                  ),
                  tooltip: _isPolling ? 'Pausar lectura' : 'Reanudar lectura',
                  onPressed: _togglePolling,
                ),
                IconButton(
                  icon:
                      const Icon(Icons.refresh_rounded, color: Colors.white70),
                  tooltip: 'Refrescar ahora',
                  onPressed: _fetchStats,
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
    if (_isLoading && _stats == null) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: Color(0xFF06B6D4)),
            SizedBox(height: 14),
            Text(
              'Leyendo sensores del PC...',
              style: TextStyle(color: Colors.white70),
            ),
          ],
        ),
      );
    }

    if (_errorMessage != null && _stats == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline_rounded,
                  size: 48, color: Color(0xFFEF4444)),
              const SizedBox(height: 12),
              Text(
                _errorMessage!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF06B6D4),
                  minimumSize: const Size(150, 48),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                icon: const Icon(Icons.refresh_rounded, color: Colors.black87),
                label: const Text(
                  'Reintentar',
                  style: TextStyle(
                      color: Colors.black87, fontWeight: FontWeight.bold),
                ),
                onPressed: _fetchStats,
              ),
            ],
          ),
        ),
      );
    }

    final stats = _stats!;
    if (isLandscape) {
      return _buildLandscapeBento(stats);
    }
    return _buildPortraitBento(stats);
  }

  /// Diseño Portrait Bento Grid:
  /// 1) 3 indicadores circulares lado a lado (CPU, RAM, GPU)
  /// 2) Tarjeta central sparkline dual (CPU + RAM)
  /// 3) Cuadrícula 2x2 (Disco, Red, Uptime, Procesos) + barra ergonómica inferior
  Widget _buildPortraitBento(SystemStatsSnapshot s) {
    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            child: Column(
              children: [
                // 1. Fila de 3 Gauges Circulares (CPU / RAM / GPU)
                Row(
                  children: [
                    Expanded(child: _buildCpuGaugeCard(s, compact: false)),
                    const SizedBox(width: 8),
                    Expanded(child: _buildRamGaugeCard(s, compact: false)),
                    const SizedBox(width: 8),
                    Expanded(child: _buildGpuGaugeCard(s, compact: false)),
                  ],
                ),
                const SizedBox(height: 10),

                // 2. Gráfica central en vivo (Sparkline dual)
                _buildHistoryChartCard(s, chartHeight: 82),
                const SizedBox(height: 10),

                // 3. Cuadrícula Bento 2x2 inferior (Disco, Red, Uptime, Procesos)
                Row(
                  children: [
                    Expanded(child: _buildDiskBentoCard(s)),
                    const SizedBox(width: 8),
                    Expanded(child: _buildNetworkBentoCard(s)),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(child: _buildUptimeBentoCard(s)),
                    const SizedBox(width: 8),
                    Expanded(child: _buildProcessesBentoCard()),
                  ],
                ),
              ],
            ),
          ),
        ),
        _buildBottomActionBar(compact: false),
      ],
    );
  }

  /// Diseño Landscape Bento (1 sola pantalla sin scroll excesivo):
  /// Columna izquierda (flex 6): 3 gauges circulares arriba + Sparkline dual abajo.
  /// Columna derecha (flex 4): 2x2 compacto (Disco, Red, Uptime, Procesos) + botón Pausar/Reanudar.
  Widget _buildLandscapeBento(SystemStatsSnapshot s) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            flex: 6,
            child: Column(
              children: [
                Expanded(
                  flex: 6,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: _buildCpuGaugeCard(s, compact: true)),
                      const SizedBox(width: 8),
                      Expanded(child: _buildRamGaugeCard(s, compact: true)),
                      const SizedBox(width: 8),
                      Expanded(child: _buildGpuGaugeCard(s, compact: true)),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Expanded(
                  flex: 4,
                  child: _buildHistoryChartCard(s, chartHeight: null),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 4,
            child: Column(
              children: [
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: _buildDiskBentoCard(s, compact: true)),
                      const SizedBox(width: 8),
                      Expanded(child: _buildNetworkBentoCard(s, compact: true)),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: _buildUptimeBentoCard(s, compact: true)),
                      const SizedBox(width: 8),
                      Expanded(child: _buildProcessesBentoCard(compact: true)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  BoxDecoration _bentoDecoration({Color? borderColor}) {
    return BoxDecoration(
      color: const Color(0xFF141824).withOpacity(0.90),
      borderRadius: BorderRadius.circular(16),
      border: Border.all(
        color: borderColor ?? const Color(0xFF1E2436),
        width: 1.1,
      ),
    );
  }

  Widget _buildCpuGaugeCard(SystemStatsSnapshot s, {required bool compact}) {
    final pct = s.cpuPercent.clamp(0.0, 100.0);
    final accent = _usageColor(pct, normalColor: const Color(0xFF06B6D4));
    final freq = s.cpuFreqMhz != null
        ? '${(s.cpuFreqMhz! / 1000).toStringAsFixed(1)} GHz'
        : '${s.cpuCoresPhysical}C/${s.cpuCoresLogical}T';
    final sub = s.cpuTempC != null
        ? '${s.cpuTempC!.toStringAsFixed(0)}°C • $freq'
        : freq;

    return _buildCircularGaugeCard(
      label: 'CPU',
      percent: pct,
      valueText: '${pct.toStringAsFixed(0)}%',
      subtitle: sub,
      accentColor: accent,
      compact: compact,
    );
  }

  Widget _buildRamGaugeCard(SystemStatsSnapshot s, {required bool compact}) {
    final pct = s.ramPercent.clamp(0.0, 100.0);
    final accent = _usageColor(pct, normalColor: const Color(0xFF8B5CF6));
    final sub =
        '${s.ramUsedGb.toStringAsFixed(1)}/${s.ramTotalGb.toStringAsFixed(0)} GB';

    return _buildCircularGaugeCard(
      label: 'RAM',
      percent: pct,
      valueText: '${pct.toStringAsFixed(0)}%',
      subtitle: sub,
      accentColor: accent,
      compact: compact,
    );
  }

  Widget _buildGpuGaugeCard(SystemStatsSnapshot s, {required bool compact}) {
    final hasUsage = s.gpuUsagePercent != null;
    final pct = (s.gpuUsagePercent ?? 0.0).clamp(0.0, 100.0);
    final accent = hasUsage
        ? _usageColor(pct, normalColor: const Color(0xFF10B981))
        : const Color(0xFF64748B);
    final subParts = <String>[];
    if (s.gpuTempC != null) {
      subParts.add('${s.gpuTempC!.toStringAsFixed(0)}°C');
    }
    if (s.gpuVramUsedMb != null && s.gpuVramTotalMb != null) {
      subParts.add('${(s.gpuVramUsedMb! / 1024).toStringAsFixed(1)}G');
    }
    final sub = subParts.isNotEmpty
        ? subParts.join(' • ')
        : (s.gpuName != null && s.gpuName!.isNotEmpty
            ? s.gpuName!
            : 'Sin sensor');

    return _buildCircularGaugeCard(
      label: 'GPU',
      percent: hasUsage ? pct : 0.0,
      valueText: hasUsage ? '${pct.toStringAsFixed(0)}%' : 'N/D',
      subtitle: sub,
      accentColor: accent,
      compact: compact,
    );
  }

  Widget _buildCircularGaugeCard({
    required String label,
    required double percent,
    required String valueText,
    required String subtitle,
    required Color accentColor,
    required bool compact,
  }) {
    final gaugeSize = compact ? 64.0 : 78.0;
    return AnimatedContainer(
      duration: AppMotion.duration(context, AppMotion.state),
      curve: AppMotion.standardCurve,
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 10,
        vertical: compact ? 8 : 12,
      ),
      decoration: _bentoDecoration(borderColor: accentColor.withOpacity(0.32)),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: Color(0xFF94A3B8),
              fontSize: 11,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.0,
            ),
          ),
          SizedBox(height: compact ? 6 : 8),
          SizedBox(
            width: gaugeSize,
            height: gaugeSize,
            child: Stack(
              alignment: Alignment.center,
              children: [
                CustomPaint(
                  size: Size.square(gaugeSize),
                  painter: _CircularGaugePainter(
                    progress: (percent / 100.0).clamp(0.0, 1.0),
                    activeColor: accentColor,
                    trackColor: const Color(0xFF232A3E),
                    strokeWidth: compact ? 6.5 : 7.5,
                  ),
                ),
                Text(
                  valueText,
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w800,
                    fontSize: compact ? 15 : 17,
                    fontFeatures: _tabularFigures,
                  ),
                ),
              ],
            ),
          ),
          SizedBox(height: compact ? 6 : 8),
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Color(0xFFCBD5E1),
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              fontFeatures: _tabularFigures,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHistoryChartCard(
    SystemStatsSnapshot s, {
    required double? chartHeight,
  }) {
    final chart = CustomPaint(
      painter: _PerformanceSparklinePainter(
        cpuHistory: _cpuHistory,
        ramHistory: _ramHistory,
      ),
      child: const SizedBox.expand(),
    );

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: _bentoDecoration(),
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
                  letterSpacing: 0.9,
                ),
              ),
              const Spacer(),
              _legendDot(
                const Color(0xFF06B6D4),
                'CPU ${s.cpuPercent.toStringAsFixed(0)}%',
              ),
              const SizedBox(width: 10),
              _legendDot(
                const Color(0xFF8B5CF6),
                'RAM ${s.ramPercent.toStringAsFixed(0)}%',
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (chartHeight != null)
            SizedBox(height: chartHeight, width: double.infinity, child: chart)
          else
            Expanded(child: chart),
        ],
      ),
    );
  }

  Widget _legendDot(Color color, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 4),
        Text(
          label,
          style: const TextStyle(
            color: Color(0xFFCBD5E1),
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            fontFeatures: _tabularFigures,
          ),
        ),
      ],
    );
  }

  Widget _buildDiskBentoCard(SystemStatsSnapshot s, {bool compact = false}) {
    final pct = s.diskPercent.clamp(0.0, 100.0);
    final accent = _usageColor(pct, normalColor: const Color(0xFFF59E0B));
    return Container(
      padding: EdgeInsets.all(compact ? 10 : 12),
      decoration: _bentoDecoration(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              const Icon(Icons.storage_rounded,
                  color: Color(0xFFF59E0B), size: 17),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Disco ${s.diskDrive}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFF94A3B8),
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '${pct.toStringAsFixed(0)}%',
            style: TextStyle(
              color: accent,
              fontSize: compact ? 18 : 22,
              fontWeight: FontWeight.w800,
              fontFeatures: _tabularFigures,
            ),
          ),
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: (pct / 100.0).clamp(0.0, 1.0),
              minHeight: 5,
              backgroundColor: const Color(0xFF232A3E),
              valueColor: AlwaysStoppedAnimation<Color>(accent),
            ),
          ),
          const SizedBox(height: 5),
          Text(
            '${s.diskFreeGb.toStringAsFixed(0)} GB libres',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Color(0xFF94A3B8),
              fontSize: 11,
              fontFeatures: _tabularFigures,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNetworkBentoCard(SystemStatsSnapshot s, {bool compact = false}) {
    return Container(
      padding: EdgeInsets.all(compact ? 10 : 12),
      decoration: _bentoDecoration(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          const Row(
            children: [
              Icon(Icons.swap_vert_rounded, color: Color(0xFF3B82F6), size: 17),
              SizedBox(width: 6),
              Text(
                'Red en Vivo',
                style: TextStyle(
                  color: Color(0xFF94A3B8),
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _netRow(
            icon: Icons.arrow_downward_rounded,
            value: SystemStatsSnapshot.formatNetSpeed(s.netDownloadKbps),
            color: const Color(0xFF10B981),
            compact: compact,
          ),
          const SizedBox(height: 4),
          _netRow(
            icon: Icons.arrow_upward_rounded,
            value: SystemStatsSnapshot.formatNetSpeed(s.netUploadKbps),
            color: const Color(0xFF06B6D4),
            compact: compact,
          ),
        ],
      ),
    );
  }

  Widget _netRow({
    required IconData icon,
    required String value,
    required Color color,
    required bool compact,
  }) {
    return Row(
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: color,
              fontSize: compact ? 12.5 : 13.5,
              fontWeight: FontWeight.w800,
              fontFeatures: _tabularFigures,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildUptimeBentoCard(SystemStatsSnapshot s, {bool compact = false}) {
    return Container(
      padding: EdgeInsets.all(compact ? 10 : 12),
      decoration: _bentoDecoration(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          const Row(
            children: [
              Icon(Icons.schedule_rounded, color: Color(0xFF38BDF8), size: 17),
              SizedBox(width: 6),
              Text(
                'Tiempo Activo',
                style: TextStyle(
                  color: Color(0xFF94A3B8),
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            s.formattedUptime,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: Colors.white,
              fontSize: compact ? 17 : 20,
              fontWeight: FontWeight.w800,
              fontFeatures: _tabularFigures,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '${s.cpuCoresPhysical} núcleos • ${s.cpuCoresLogical} hilos',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Color(0xFF94A3B8),
              fontSize: 11,
              fontFeatures: _tabularFigures,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProcessesBentoCard({bool compact = false}) {
    return SubtleTapScale(
      onTap: _openProcessesTab,
      child: AnimatedContainer(
        duration: AppMotion.duration(context, AppMotion.micro),
        curve: AppMotion.standardCurve,
        padding: EdgeInsets.all(compact ? 10 : 12),
        decoration: BoxDecoration(
          color: const Color(0xFF6366F1).withOpacity(0.16),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: const Color(0xFF6366F1).withOpacity(0.45),
            width: 1.2,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Row(
              children: [
                Icon(Icons.memory_rounded, color: Color(0xFF818CF8), size: 18),
                Spacer(),
                Icon(Icons.arrow_forward_ios_rounded,
                    color: Color(0xFF818CF8), size: 13),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Procesos',
              style: TextStyle(
                color: Colors.white,
                fontSize: compact ? 14 : 16,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 2),
            const Text(
              'Ver y cerrar apps',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Color(0xFFC7D2FE),
                fontSize: 11,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomActionBar({required bool compact}) {
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: 12,
        vertical: compact ? 6 : 10,
      ),
      decoration: BoxDecoration(
        color: const Color(0xFF11141C).withOpacity(0.94),
        border: const Border(top: BorderSide(color: Color(0xFF1E2436))),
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
                  _isPolling ? Icons.pause_rounded : Icons.play_arrow_rounded,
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
    );
  }
}

/// Pintor de arco circular moderno (270°) con extremos redondeados para CPU/RAM/GPU.
class _CircularGaugePainter extends CustomPainter {
  final double progress;
  final Color activeColor;
  final Color trackColor;
  final double strokeWidth;

  const _CircularGaugePainter({
    required this.progress,
    required this.activeColor,
    required this.trackColor,
    required this.strokeWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (math.min(size.width, size.height) - strokeWidth) / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);

    const startAngle = 0.75 * math.pi; // 135°
    const sweepTotal = 1.5 * math.pi; // 270°

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    canvas.drawArc(rect, startAngle, sweepTotal, false, trackPaint);

    if (progress > 0.005) {
      final activePaint = Paint()
        ..color = activeColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round;
      canvas.drawArc(
        rect,
        startAngle,
        sweepTotal * progress.clamp(0.0, 1.0),
        false,
        activePaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _CircularGaugePainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.activeColor != activeColor;
  }
}

class _PerformanceSparklinePainter extends CustomPainter {
  final List<double> cpuHistory;
  final List<double> ramHistory;

  const _PerformanceSparklinePainter({
    required this.cpuHistory,
    required this.ramHistory,
  });

  @override
  void paint(Canvas canvas, Size size) {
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
    final fillPath = Path();
    final stepX = size.width / (values.length - 1);
    for (int i = 0; i < values.length; i++) {
      final x = i * stepX;
      final norm = (values[i].clamp(0.0, 100.0)) / 100.0;
      final y = size.height - (norm * size.height);
      if (i == 0) {
        path.moveTo(x, y);
        fillPath.moveTo(x, size.height);
        fillPath.lineTo(x, y);
      } else {
        path.lineTo(x, y);
        fillPath.lineTo(x, y);
      }
    }
    fillPath.lineTo(size.width, size.height);
    fillPath.close();

    final fillPaint = Paint()
      ..color = color.withOpacity(0.10)
      ..style = PaintingStyle.fill;
    canvas.drawPath(fillPath, fillPaint);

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
