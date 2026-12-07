import 'package:flutter/material.dart';

/// Pestaña 2 de Aplicaciones: Administrador de procesos activos (ventanas y 2º plano).
class ProcessesTab extends StatelessWidget {
  final bool isLandscape;
  final List<Map<String, dynamic>> filteredRunningApps;
  final bool isLoading;
  final String? errorMessage;
  final int? closingPid;
  final bool showBackgroundProcesses;
  final ValueChanged<String> onSearchChanged;
  final ValueChanged<bool> onToggleBackground;
  final VoidCallback onRefresh;
  final void Function(int pid, String name, {required bool force}) onCloseApp;

  const ProcessesTab({
    super.key,
    required this.isLandscape,
    required this.filteredRunningApps,
    required this.isLoading,
    required this.errorMessage,
    required this.closingPid,
    required this.showBackgroundProcesses,
    required this.onSearchChanged,
    required this.onToggleBackground,
    required this.onRefresh,
    required this.onCloseApp,
  });

  @override
  Widget build(BuildContext context) {
    final primaryApps =
        filteredRunningApps.where((a) => a['category'] == 'primary').toList();
    final backgroundApps = filteredRunningApps
        .where((a) => a['category'] == 'background')
        .toList();

    return Column(
      children: [
        Container(
          padding: EdgeInsets.symmetric(
            horizontal: 14,
            vertical: isLandscape ? 6 : 10,
          ),
          color: const Color(0xFF0F1117),
          child: isLandscape
              ? Row(
                  children: [
                    Expanded(child: _buildSearchField()),
                    const SizedBox(width: 8),
                    _buildPrimaryCountBadge(primaryApps.length),
                    const SizedBox(width: 8),
                    _buildBackgroundFilterChip(backgroundApps.length),
                  ],
                )
              : Column(
                  children: [
                    Row(
                      children: [
                        Expanded(child: _buildSearchField()),
                        const SizedBox(width: 8),
                        IconButton(
                          style: IconButton.styleFrom(
                            backgroundColor: const Color(0xFF161A23),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                          ),
                          icon: const Icon(Icons.refresh_rounded,
                              color: Color(0xFF10B981), size: 20),
                          tooltip: 'Recargar procesos',
                          onPressed: isLoading ? null : onRefresh,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          _buildPrimaryCountBadge(primaryApps.length),
                          _buildBackgroundFilterChip(backgroundApps.length),
                        ],
                      ),
                    ),
                  ],
                ),
        ),
        Expanded(
          child: isLoading
              ? const Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(color: Color(0xFF10B981)),
                      SizedBox(height: 14),
                      Text('Consultando ventanas y tareas en el PC...',
                          style: TextStyle(color: Colors.white70)),
                    ],
                  ),
                )
              : errorMessage != null
                  ? Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.error_outline,
                                size: 48, color: Color(0xFFEF4444)),
                            const SizedBox(height: 12),
                            Text(errorMessage!,
                                textAlign: TextAlign.center,
                                style: const TextStyle(color: Colors.white)),
                            const SizedBox(height: 16),
                            ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFF10B981)),
                              icon: const Icon(Icons.refresh,
                                  color: Colors.white),
                              label: const Text('Reintentar',
                                  style: TextStyle(color: Colors.white)),
                              onPressed: onRefresh,
                            ),
                          ],
                        ),
                      ),
                    )
                  : primaryApps.isEmpty &&
                          (!showBackgroundProcesses || backgroundApps.isEmpty)
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text(
                                'No hay aplicaciones activas en el escritorio.',
                                style: TextStyle(
                                    color: Colors.white54, fontSize: 14),
                              ),
                              const SizedBox(height: 12),
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: const Color(0xFF10B981),
                                  side: const BorderSide(
                                      color: Color(0xFF10B981)),
                                ),
                                icon: const Icon(Icons.refresh, size: 18),
                                label: const Text('Actualizar lista'),
                                onPressed: onRefresh,
                              ),
                            ],
                          ),
                        )
                      : LayoutBuilder(
                          builder: (context, constraints) {
                            final isWide = constraints.maxWidth >= 640;
                            final cardWidth = isWide
                                ? (constraints.maxWidth - 38) / 2
                                : constraints.maxWidth - 28;

                            return ListView(
                              padding: EdgeInsets.all(isLandscape ? 10 : 14),
                              children: [
                                Row(
                                  children: [
                                    const Icon(Icons.desktop_windows_rounded,
                                        size: 16, color: Color(0xFF10B981)),
                                    const SizedBox(width: 8),
                                    Text(
                                      'VENTANAS PRINCIPALES (${primaryApps.length})',
                                      style: const TextStyle(
                                        color: Color(0xFF94A3B8),
                                        fontSize: 11,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: 1.1,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                if (primaryApps.isEmpty)
                                  Container(
                                    padding: const EdgeInsets.all(14),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF161A23),
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: const Text(
                                      'No hay ventanas principales abiertas en la barra de tareas.',
                                      style: TextStyle(
                                          color: Colors.white54, fontSize: 13),
                                    ),
                                  )
                                else if (isWide)
                                  Wrap(
                                    spacing: 10,
                                    runSpacing: 10,
                                    children: primaryApps
                                        .map(
                                          (app) => SizedBox(
                                            width: cardWidth,
                                            child: _buildProcessCard(app),
                                          ),
                                        )
                                        .toList(),
                                  )
                                else
                                  ...primaryApps.map((app) => Padding(
                                        padding:
                                            const EdgeInsets.only(bottom: 10),
                                        child: _buildProcessCard(app),
                                      )),
                                if (showBackgroundProcesses) ...[
                                  const SizedBox(height: 16),
                                  Row(
                                    children: [
                                      const Icon(Icons.memory_rounded,
                                          size: 16, color: Color(0xFF6366F1)),
                                      const SizedBox(width: 8),
                                      Text(
                                        'PROCESOS SECUNDARIOS (${backgroundApps.length})',
                                        style: const TextStyle(
                                          color: Color(0xFF94A3B8),
                                          fontSize: 11,
                                          fontWeight: FontWeight.w800,
                                          letterSpacing: 1.1,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  if (backgroundApps.isEmpty)
                                    Container(
                                      padding: const EdgeInsets.all(14),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF161A23),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: const Text(
                                        'No se detectaron procesos secundarios en la sesión.',
                                        style: TextStyle(
                                            color: Colors.white54,
                                            fontSize: 13),
                                      ),
                                    )
                                  else if (isWide)
                                    Wrap(
                                      spacing: 10,
                                      runSpacing: 10,
                                      children: backgroundApps
                                          .map(
                                            (app) => SizedBox(
                                              width: cardWidth,
                                              child: _buildProcessCard(app),
                                            ),
                                          )
                                          .toList(),
                                    )
                                  else
                                    ...backgroundApps.map((app) => Padding(
                                          padding:
                                              const EdgeInsets.only(bottom: 10),
                                          child: _buildProcessCard(app),
                                        )),
                                ],
                              ],
                            );
                          },
                        ),
        ),
      ],
    );
  }

  Widget _buildSearchField() {
    return TextField(
      onChanged: (val) => onSearchChanged(val.trim()),
      style: const TextStyle(color: Colors.white, fontSize: 14),
      decoration: InputDecoration(
        hintText: 'Buscar apps activas o ventanas...',
        hintStyle: const TextStyle(color: Colors.white38, fontSize: 13.5),
        prefixIcon: const Icon(Icons.search, color: Colors.white54, size: 20),
        filled: true,
        fillColor: const Color(0xFF161A23),
        isDense: true,
        contentPadding:
            const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }

  Widget _buildPrimaryCountBadge(int count) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xFF10B981).withOpacity(0.15),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        'Activas: $count',
        style: const TextStyle(
          color: Color(0xFF10B981),
          fontSize: 12,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  Widget _buildBackgroundFilterChip(int count) {
    return FilterChip(
      label: Text(
        '2º Plano ($count)',
        style: TextStyle(
          color: showBackgroundProcesses
              ? Colors.white
              : const Color(0xFF94A3B8),
          fontSize: 12,
          fontWeight:
              showBackgroundProcesses ? FontWeight.bold : FontWeight.normal,
        ),
      ),
      selected: showBackgroundProcesses,
      onSelected: onToggleBackground,
      backgroundColor: const Color(0xFF161A23),
      selectedColor: const Color(0xFF6366F1),
      checkmarkColor: Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(
          color: showBackgroundProcesses
              ? const Color(0xFF6366F1)
              : const Color(0xFF1E2230),
        ),
      ),
    );
  }

  Widget _buildProcessCard(Map<String, dynamic> app) {
    final pid = app['pid'] as int? ?? 0;
    final name = app['name'] as String? ?? 'Proceso';
    final title = app['title'] as String? ?? name;
    final memMb = (app['memory_mb'] as num?)?.toDouble() ?? 0.0;
    final isClosing = closingPid == pid;
    final isBackground = app['category'] == 'background';
    final isForeground = app['is_foreground'] == true;

    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF161A23),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isForeground
              ? const Color(0xFF10B981).withOpacity(0.5)
              : const Color(0xFF1E2230),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: isBackground
                        ? const Color(0xFF6366F1).withOpacity(0.12)
                        : const Color(0xFF10B981).withOpacity(0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    isBackground
                        ? Icons.memory_rounded
                        : Icons.desktop_windows_rounded,
                    color: isBackground
                        ? const Color(0xFF818CF8)
                        : const Color(0xFF10B981),
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14),
                            ),
                          ),
                          if (isForeground) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color:
                                    const Color(0xFF10B981).withOpacity(0.2),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: const Text(
                                'En pantalla',
                                style: TextStyle(
                                    color: Color(0xFF10B981),
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ] else if (isBackground) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color:
                                    const Color(0xFF6366F1).withOpacity(0.2),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: const Text(
                                '2º Plano',
                                style: TextStyle(
                                    color: Color(0xFF818CF8),
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        memMb > 0
                            ? '$name • PID $pid • ${memMb.toStringAsFixed(0)} MB'
                            : '$name • PID $pid',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: Color(0xFF94A3B8),
                            fontSize: 11,
                            fontWeight: FontWeight.w500),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFF59E0B),
                    side: const BorderSide(color: Color(0xFFF59E0B), width: 1),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8)),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  ),
                  icon: isClosing
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Color(0xFFF59E0B)),
                        )
                      : const Icon(Icons.close_rounded, size: 16),
                  label: const Text('Cerrar', style: TextStyle(fontSize: 12)),
                  onPressed: isClosing
                      ? null
                      : () => onCloseApp(pid, name, force: false),
                ),
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFEF4444),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8)),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  ),
                  icon: const Icon(Icons.dangerous_rounded,
                      size: 16, color: Colors.white),
                  label: const Text('Forzar',
                      style: TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.bold)),
                  onPressed: isClosing
                      ? null
                      : () => onCloseApp(pid, name, force: true),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
