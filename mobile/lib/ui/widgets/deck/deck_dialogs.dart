import 'dart:async';
import 'package:flutter/material.dart';

import '../../../services/updater_service.dart';
import '../../utils/app_motion.dart';

/// Diálogo de confirmación para acciones críticas (reiniciar, apagar, desvincular).
void showDeckCriticalConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  required VoidCallback onConfirm,
}) {
  showSmoothDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: const Color(0xFF1E2230),
      title: Text(title,
          style: const TextStyle(
              color: Colors.white, fontWeight: FontWeight.bold)),
      content: Text(message, style: const TextStyle(color: Color(0xFF94A3B8))),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child:
              const Text('Cancelar', style: TextStyle(color: Colors.white54)),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFEF4444)),
          onPressed: () {
            Navigator.pop(ctx);
            onConfirm();
          },
          child: const Text('Ejecutar', style: TextStyle(color: Colors.white)),
        ),
      ],
    ),
  );
}

/// Diálogo de desbloqueo de Windows (PIN DPAPI en 1 toque o contraseña manual).
void showDeckUnlockPcDialog(
  BuildContext context, {
  required bool hasHostStoredPin,
  required Future<void> Function(Map<String, dynamic> payload) onUnlock,
}) {
  final passwordController = TextEditingController();
  bool obscureText = true;

  showSmoothDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (dialogCtx, setDialogState) {
        return AlertDialog(
          backgroundColor: const Color(0xFF161A23),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.lock_open_rounded, color: Color(0xFF06B6D4), size: 26),
              SizedBox(width: 10),
              Text(
                'Desbloquear PC',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF10B981),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10)),
                  ),
                  icon: const Icon(Icons.bolt_rounded,
                      color: Colors.white, size: 20),
                  label: Text(
                    hasHostStoredPin
                        ? 'Desbloqueo Rápido en 1 Toque (PIN DPAPI)'
                        : 'Desbloquear con PIN guardado en Host',
                    style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 13),
                  ),
                  onPressed: () async {
                    Navigator.pop(ctx);
                    await onUnlock({'use_stored_pin': true});
                  },
                ),
              ),
              const SizedBox(height: 14),
              const Divider(color: Color(0xFF1E2230)),
              const SizedBox(height: 10),
              const Text(
                'O introduce tu PIN de Windows Hello / contraseña manualmente:',
                style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: passwordController,
                obscureText: obscureText,
                autofocus: false,
                style: const TextStyle(color: Colors.white, fontSize: 14),
                decoration: InputDecoration(
                  hintText: 'PIN o Contraseña de Windows',
                  hintStyle:
                      const TextStyle(color: Colors.white30, fontSize: 14),
                  filled: true,
                  fillColor: const Color(0xFF0F1117),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none,
                  ),
                  suffixIcon: IconButton(
                    icon: Icon(
                      obscureText ? Icons.visibility_off : Icons.visibility,
                      color: Colors.white54,
                      size: 20,
                    ),
                    onPressed: () {
                      setDialogState(() {
                        obscureText = !obscureText;
                      });
                    },
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancelar',
                  style: TextStyle(color: Colors.white54)),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF06B6D4),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              icon: const Icon(Icons.check, size: 18, color: Colors.white),
              label: const Text('Desbloquear',
                  style: TextStyle(
                      color: Colors.white, fontWeight: FontWeight.bold)),
              onPressed: () async {
                final pwd = passwordController.text;
                if (pwd.isEmpty) return;
                Navigator.pop(ctx);
                await onUnlock({'password': pwd});
              },
            ),
          ],
        );
      },
    ),
  ).whenComplete(passwordController.dispose);
}

/// Diálogo de nueva versión disponible con notas de release.
void showDeckUpdateAvailableDialog(
  BuildContext context, {
  required UpdateInfo info,
  required ValueChanged<UpdateInfo> onStartDownload,
}) {
  showSmoothDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: const Color(0xFF161A23),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: const Row(
        children: [
          Icon(Icons.system_update_alt, color: Color(0xFF6366F1), size: 28),
          SizedBox(width: 12),
          Expanded(
            child: Text(
              'Actualización Disponible',
              style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 18),
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xFF0F1117),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Actual: v${info.currentVersion}',
                  style: const TextStyle(color: Colors.white60, fontSize: 13),
                ),
                const Icon(Icons.arrow_forward,
                    color: Color(0xFF6366F1), size: 16),
                Text(
                  'Nueva: v${info.latestVersion}',
                  style: const TextStyle(
                    color: Color(0xFF10B981),
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ),
          if (info.releaseNotes != null &&
              info.releaseNotes!.trim().isNotEmpty) ...[
            const SizedBox(height: 14),
            const Text(
              'Notas de la versión:',
              style: TextStyle(
                  color: Colors.white70,
                  fontWeight: FontWeight.w600,
                  fontSize: 12),
            ),
            const SizedBox(height: 6),
            Container(
              constraints: const BoxConstraints(maxHeight: 140),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF0F1117),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SingleChildScrollView(
                child: Text(
                  info.releaseNotes!,
                  style:
                      const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                ),
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child:
              const Text('Más tarde', style: TextStyle(color: Colors.white54)),
        ),
        ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF6366F1),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
          icon: const Icon(Icons.download, size: 18, color: Colors.white),
          label: const Text('Actualizar ahora',
              style: TextStyle(color: Colors.white)),
          onPressed: () {
            Navigator.pop(ctx);
            final url = info.downloadUrl;
            if (url != null && UpdaterService.isTrustedOtaUrl(url)) {
              onStartDownload(info);
            } else {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  backgroundColor: Color(0xFFEF4444),
                  content: Text(
                    'Error: La URL de descarga no pertenece a un dominio HTTPS autorizado de GitHub.',
                  ),
                ),
              );
            }
          },
        ),
      ],
    ),
  );
}

/// Diálogo modal de progreso para descarga, verificación SHA-256 e instalación OTA.
void showDeckOtaProgressDialog(
  BuildContext context, {
  required UpdaterService updaterService,
  required String downloadUrl,
  String? sha256Url,
  int? remoteBuildNumber,
  String? remoteVersion,
}) {
  StreamSubscription<OtaEvent>? otaSub;
  Timer? autoCloseTimer;
  bool isDialogActive = true;

  showSmoothDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialogCtx) {
      double progress = 0.0;
      String statusText = 'Iniciando descarga...';
      bool hasError = false;
      bool needsInstallPermission = false;
      bool started = false;

      return StatefulBuilder(
        builder: (context, setModalState) {
          void safeSetState(VoidCallback fn) {
            if (isDialogActive && dialogCtx.mounted) {
              setModalState(fn);
            }
          }

          void closeDialog() {
            if (isDialogActive) {
              isDialogActive = false;
              autoCloseTimer?.cancel();
              otaSub?.cancel();
              if (dialogCtx.mounted) {
                Navigator.of(dialogCtx, rootNavigator: true).pop();
              }
            }
          }

          void handleOtaEvent(OtaEvent event) {
            autoCloseTimer?.cancel();
            switch (event.status) {
              case OtaStatus.DOWNLOADING:
                final val = int.tryParse(event.value ?? '0') ?? 0;
                safeSetState(() {
                  hasError = false;
                  needsInstallPermission = false;
                  progress = val / 100.0;
                  statusText = 'Descargando actualización: $val%';
                });
                break;
              case OtaStatus.VERIFYING:
                safeSetState(() {
                  hasError = false;
                  needsInstallPermission = false;
                  progress = 1.0;
                  statusText = event.value ??
                      'Verificando integridad criptográfica SHA-256...';
                });
                break;
              case OtaStatus.INSTALLING:
                safeSetState(() {
                  hasError = false;
                  needsInstallPermission = false;
                  progress = 1.0;
                  statusText =
                      'Integridad verificada. Abriendo instalador de Android...';
                });
                autoCloseTimer =
                    Timer(const Duration(seconds: 2), closeDialog);
                break;
              case OtaStatus.PERMISSION_NOT_GRANTED_ERROR:
                safeSetState(() {
                  hasError = true;
                  needsInstallPermission = true;
                  progress = 1.0;
                  statusText = event.value ??
                      'Permiso requerido. Habilita "Instalar aplicaciones desconocidas" para SecureDeck en Ajustes de Android y pulsa Reintentar instalación.';
                });
                break;
              case OtaStatus.ALREADY_RUNNING_ERROR:
                safeSetState(() {
                  hasError = true;
                  needsInstallPermission = false;
                  statusText = 'Ya hay una actualización en curso.';
                });
                break;
              case OtaStatus.INTERNAL_ERROR:
                safeSetState(() {
                  hasError = true;
                  needsInstallPermission = false;
                  statusText =
                      'Error al actualizar: ${event.value ?? event.status.name}';
                });
                break;
            }
          }

          void startDownload({bool resetUi = true}) {
            otaSub?.cancel();
            if (resetUi) {
              safeSetState(() {
                progress = 0.0;
                hasError = false;
                needsInstallPermission = false;
                statusText = 'Conectando con GitHub Releases...';
              });
            }
            try {
              otaSub = updaterService
                  .startOtaUpdate(
                downloadUrl,
                sha256Url: sha256Url,
                remoteBuildNumber: remoteBuildNumber,
                remoteVersion: remoteVersion,
              )
                  .listen(
                handleOtaEvent,
                onError: (err, _) {
                  safeSetState(() {
                    hasError = true;
                    needsInstallPermission = false;
                    statusText = 'Error en la actualización: $err';
                  });
                },
                cancelOnError: true,
              );
            } catch (e) {
              safeSetState(() {
                hasError = true;
                needsInstallPermission = false;
                statusText = 'Error al iniciar descarga: $e';
              });
            }
          }

          Future<void> retryInstall() async {
            safeSetState(() {
              hasError = false;
              needsInstallPermission = false;
              statusText = 'Abriendo instalador de Android...';
            });
            final event = await updaterService.retryInstallLastDownloadedApk();
            handleOtaEvent(event);
          }

          if (!started) {
            started = true;
            startDownload(resetUi: false);
          }

          final accentColor = needsInstallPermission
              ? const Color(0xFFF59E0B)
              : (hasError ? const Color(0xFFEF4444) : const Color(0xFF6366F1));

          return PopScope(
            canPop: hasError || needsInstallPermission,
            child: AlertDialog(
              backgroundColor: const Color(0xFF161A23),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
            title: Row(
              children: [
                Icon(
                  needsInstallPermission
                      ? Icons.admin_panel_settings_rounded
                      : Icons.system_update_alt,
                  color: accentColor,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    needsInstallPermission
                        ? 'Permiso requerido'
                        : 'Instalando actualización',
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  statusText,
                  style: TextStyle(
                    color: needsInstallPermission
                        ? const Color(0xFFFDE68A)
                        : (hasError
                            ? const Color(0xFFEF4444)
                            : const Color(0xFFCBD5E1)),
                    fontSize: 13,
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: 16),
                LinearProgressIndicator(
                  value: (progress > 0 && progress <= 1.0 && !hasError)
                      ? progress
                      : (hasError ? 1.0 : null),
                  backgroundColor: const Color(0xFF0F1117),
                  valueColor: AlwaysStoppedAnimation<Color>(accentColor),
                ),
              ],
            ),
            actions: [
              if (needsInstallPermission) ...[
                TextButton(
                  onPressed: closeDialog,
                  child: const Text('Cerrar',
                      style: TextStyle(color: Colors.white54)),
                ),
                TextButton(
                  onPressed: () =>
                      updaterService.openInstallPermissionSettings(),
                  child: const Text(
                    'Abrir Ajustes',
                    style: TextStyle(color: Color(0xFFF59E0B)),
                  ),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF6366F1),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: retryInstall,
                  child: const Text(
                    'Reintentar instalación',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
              ] else if (hasError) ...[
                TextButton(
                  onPressed: closeDialog,
                  child: const Text('Cerrar',
                      style: TextStyle(color: Colors.white54)),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF6366F1),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: startDownload,
                  child: const Text(
                    'Reintentar',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
              ] else if (progress >= 1.0)
                TextButton(
                  onPressed: closeDialog,
                  child: const Text('Cerrar',
                      style: TextStyle(color: Colors.white54)),
                ),
            ],
            ),
          );
        },
      );
    },
  ).whenComplete(() {
    isDialogActive = false;
    autoCloseTimer?.cancel();
    autoCloseTimer = null;
    otaSub?.cancel();
    otaSub = null;
  });
}
