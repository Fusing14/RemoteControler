import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../protocol/remote_models.dart';
import '../../transport/control_client.dart';
import '../utils/app_motion.dart';
import '../widgets/app_background.dart';
import '../widgets/brand_icon.dart';
import '../widgets/discord_stream_sheet.dart';

/// Controlador completo de Discord accesible desde el Deck principal.
/// - Banner condicional estricto de Llamada Entrante: SOLO visible cuando incomingCall.active == true.
/// - Encabezado de canal de voz activo + lista de participantes (aro verde hablando, mute/deaf).
/// - Botones grandes ergonómicos en zona del pulgar (parte inferior en Portrait, derecha en Landscape):
///   Mutear/Desmutear, Ensordecer/Audio y Colgar (habilitado solo si estás en llamada o recibiendo una).
/// - Polling ligero cada 1.5s que se pausa al pasar a segundo plano y se cancela al salir.
class DiscordScreen extends StatefulWidget {
  final RemoteControlClient controlClient;

  const DiscordScreen({
    super.key,
    required this.controlClient,
  });

  @override
  State<DiscordScreen> createState() => _DiscordScreenState();
}

class _DiscordScreenState extends State<DiscordScreen>
    with WidgetsBindingObserver {
  Timer? _pollTimer;
  bool _isRequestInFlight = false;
  bool _isLoading = true;
  bool _isSendingAction = false;
  bool _isStreamBusy = false;
  int _stateEpoch = 0;
  String? _errorMessage;
  DiscordStatusSnapshot? _status;
  int? _selectedTargetPid;
  String? _selectedWindowTitle;
  bool _isStreamActiveLocal = false;

  static const Color _discordBlurple = Color(0xFF5865F2);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _fetchStatus();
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
      _stopPolling();
    } else if (state == AppLifecycleState.resumed && mounted) {
      _fetchStatus();
      _startPolling();
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 1500),
      (_) => _fetchStatus(),
    );
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> _fetchStatus({bool force = false}) async {
    if (!mounted || _isRequestInFlight) return;
    if (_isSendingAction && !force) return;
    _isRequestInFlight = true;
    final requestEpoch = _stateEpoch;
    try {
      final res = await widget.controlClient.getDiscordStatus();
      if (!mounted || requestEpoch != _stateEpoch) return;
      final status = res['status'] as String?;
      if (status == 'SUCCESS') {
        final data = res['data'] as Map<String, dynamic>? ?? const {};
        final snap = DiscordStatusSnapshot.fromMap(data);
        final validWin = DiscordStreamWindow.resolveValidSelection(
          snap.streamWindows,
          _selectedTargetPid,
        );
        setState(() {
          _status = snap;
          _isLoading = false;
          _errorMessage = null;
          _selectedTargetPid = validWin?.pid;
          _selectedWindowTitle = validWin?.title;
          if (!snap.discordRunning || (snap.rpcConnected && !snap.inVoiceChannel)) {
            _isStreamActiveLocal = false;
          }
        });
      } else {
        setState(() {
          _errorMessage = res['message'] as String? ??
              'No se pudo leer el estado de Discord.';
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted && requestEpoch == _stateEpoch) {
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

  DiscordStatusSnapshot? _applyOptimisticAction(
    DiscordStatusSnapshot? current,
    String action,
  ) {
    if (current == null) return null;
    switch (action) {
      case 'toggle_mute':
        final nextMuted = !current.muted;
        return current.copyWith(
          muted: nextMuted,
          deafened: (!nextMuted && current.deafened) ? false : current.deafened,
        );
      case 'toggle_deaf':
        final nextDeaf = !current.deafened;
        return current.copyWith(
          deafened: nextDeaf,
          muted: nextDeaf ? true : current.muted,
        );
      case 'toggle_noise_suppression':
        return current.copyWith(noiseSuppression: !current.noiseSuppression);
      case 'toggle_echo_cancellation':
        return current.copyWith(echoCancellation: !current.echoCancellation);
      case 'disconnect':
        return current.copyWith(
          inVoiceChannel: false,
          clearChannelName: true,
          clearChannelId: true,
          participants: const [],
          incomingCall: DiscordIncomingCall.inactive,
        );
      case 'accept_call':
      case 'reject_call':
        return current.copyWith(
          incomingCall: DiscordIncomingCall.inactive,
        );
      default:
        return current;
    }
  }

  Future<bool> _sendAction(
    String action, {
    String? channelId,
    int? targetPid,
    String? windowTitle,
    String? streamHotkey,
    String? preferredQuality,
    int? preferredFps,
    bool? streamAudio,
  }) async {
    if (_isSendingAction) return false;
    HapticFeedback.mediumImpact();
    _stopPolling();
    final previousStatus = _status;
    final optimisticStatus = _applyOptimisticAction(previousStatus, action);
    _stateEpoch++;

    setState(() {
      _isSendingAction = true;
      _errorMessage = null;
      if (optimisticStatus != null) {
        _status = optimisticStatus;
      }
    });

    bool succeeded = false;
    try {
      final res = await widget.controlClient.sendDiscordAction(
        action,
        channelId: channelId,
        targetPid: targetPid,
        windowTitle: windowTitle,
        streamHotkey: streamHotkey,
        preferredQuality: preferredQuality,
        preferredFps: preferredFps,
        streamAudio: streamAudio,
      );
      final status = res['status'] as String?;
      if (status == 'SUCCESS') {
        succeeded = true;
        final data = res['data'] as Map<String, dynamic>? ?? const {};
        if (mounted && _status != null) {
          final rawStreamCfg = data['stream_config'];
          final updatedStreamCfg = rawStreamCfg is Map<String, dynamic>
              ? DiscordStreamConfig.fromMap(rawStreamCfg)
              : _status!.streamConfig;
          setState(() {
            if (action == 'toggle_stream') {
              _isStreamActiveLocal = !_isStreamActiveLocal;
            } else if (action == 'disconnect') {
              _isStreamActiveLocal = false;
            }
            _status = _status!.copyWith(
              muted:
                  data['mute'] is bool ? data['mute'] as bool : _status!.muted,
              deafened: data['deaf'] is bool
                  ? data['deaf'] as bool
                  : _status!.deafened,
              noiseSuppression: data['noise_suppression'] is bool
                  ? data['noise_suppression'] as bool
                  : _status!.noiseSuppression,
              echoCancellation: data['echo_cancellation'] is bool
                  ? data['echo_cancellation'] as bool
                  : _status!.echoCancellation,
              streamConfig: updatedStreamCfg,
              inVoiceChannel: data['disconnected'] == true
                  ? false
                  : _status!.inVoiceChannel,
              clearChannelName: data['disconnected'] == true,
              clearChannelId: data['disconnected'] == true,
              participants: data['disconnected'] == true
                  ? const []
                  : _status!.participants,
            );
          });
        }
        final msg = data['message'] as String?;
        if (mounted && msg != null && msg.isNotEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFF1E2436),
              content: Text(msg, style: const TextStyle(color: Colors.white)),
              duration: const Duration(milliseconds: 1800),
            ),
          );
        }
      } else if (mounted) {
        setState(() {
          _status = previousStatus;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              res['message'] as String? ?? 'Acción de Discord rechazada.',
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _status = previousStatus;
          _errorMessage = e
              .toString()
              .replaceAll('NetworkConnectionException: ', '')
              .replaceAll('Exception: ', '');
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              _errorMessage!,
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isSendingAction = false);
        if (succeeded) {
          await _fetchStatus(force: true);
        }
        if (mounted) {
          _startPolling();
        }
      }
    }
    return succeeded;
  }

  void _showBriefSnack(String message, {Color backgroundColor = const Color(0xFF1E2436)}) {
    if (!mounted || message.trim().isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        backgroundColor: backgroundColor,
        content: Text(
          message,
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.w600,
          ),
        ),
        duration: const Duration(milliseconds: 2200),
      ),
    );
  }

  /// Ejecuta acciones de Compartir Pantalla / Go Live de forma totalmente aislada
  /// del estado global de voz (_isSendingAction, polling y DiscordStatusSnapshot).
  Future<bool> _sendStreamAction(
    String action, {
    int? targetPid,
    String? windowTitle,
    String? streamHotkey,
    String? preferredQuality,
    int? preferredFps,
    bool? streamAudio,
  }) async {
    if (_isStreamBusy) return false;
    HapticFeedback.lightImpact();

    setState(() => _isStreamBusy = true);
    var succeeded = false;
    try {
      final res = await widget.controlClient.sendDiscordAction(
        action,
        targetPid: targetPid,
        windowTitle: windowTitle,
        streamHotkey: streamHotkey,
        preferredQuality: preferredQuality,
        preferredFps: preferredFps,
        streamAudio: streamAudio,
      );
      if (!mounted) return false;

      final status = res['status'] as String?;
      final data = res['data'] is Map<String, dynamic>
          ? res['data'] as Map<String, dynamic>
          : (res['data'] is Map
              ? (res['data'] as Map)
                  .map((k, v) => MapEntry(k.toString(), v))
              : const <String, dynamic>{});

      if (status == 'SUCCESS') {
        final actionOk = data['ok'] != false &&
            data['stream_triggered'] != false &&
            data['status'] != 'skipped';
        succeeded = actionOk;

        final rawStreamCfg = data['stream_config'];
        if (rawStreamCfg is Map && _status != null) {
          final updatedCfg = DiscordStreamConfig.fromMap(
            rawStreamCfg.map((k, v) => MapEntry(k.toString(), v)),
          );
          setState(() {
            _status = _status!.copyWith(streamConfig: updatedCfg);
          });
        }

        if (action == 'toggle_stream' && actionOk) {
          setState(() {
            _isStreamActiveLocal = !_isStreamActiveLocal;
          });
        }

        final hostMsg = (data['message'] as String?)?.trim();
        if (hostMsg != null && hostMsg.isNotEmpty) {
          _showBriefSnack(
            hostMsg,
            backgroundColor: actionOk
                ? const Color(0xFF1E2436)
                : const Color(0xFFB45309),
          );
        } else if (action == 'toggle_stream' && actionOk) {
          final targetLabel = (windowTitle != null && windowTitle.isNotEmpty)
              ? windowTitle
              : 'Ventana activa actual';
          final hk = _status?.streamConfig.formattedHotkey ?? 'Ctrl+Shift+F9';
          _showBriefSnack('Atajo $hk enviado a $targetLabel');
        }
      } else {
        final errMsg = (res['message'] as String?)?.trim() ??
            'No se pudo ejecutar la acción de transmisión.';
        _showBriefSnack(
          errMsg,
          backgroundColor: const Color(0xFFEF4444),
        );
      }
    } catch (e) {
      if (mounted) {
        final errMsg = e
            .toString()
            .replaceAll('NetworkConnectionException: ', '')
            .replaceAll('Exception: ', '');
        _showBriefSnack(
          'Error en Go Live: $errMsg',
          backgroundColor: const Color(0xFFEF4444),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isStreamBusy = false);
      }
    }
    return succeeded;
  }

  Future<void> _openStreamSettingsSheet(DiscordStatusSnapshot snap) async {
    await showDiscordStreamSettingsSheet(
      context: context,
      snapshot: snap,
      onSaveConfig: ({
        required String streamHotkey,
        required String preferredQuality,
        required int preferredFps,
        required bool streamAudio,
      }) =>
          _sendStreamAction(
        'set_stream_config',
        streamHotkey: streamHotkey,
        preferredQuality: preferredQuality,
        preferredFps: preferredFps,
        streamAudio: streamAudio,
      ),
      onQuickAction: (action) {
        if (action == 'focus_discord') {
          return _sendStreamAction('focus_discord');
        }
        return _sendAction(action);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isLandscape = constraints.maxWidth > constraints.maxHeight;
        final snap = _status;

        return AppBackground(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(
              backgroundColor: const Color(0xFF11141C).withOpacity(0.92),
              elevation: 0,
              toolbarHeight: isLandscape ? 42 : 52,
              title: Row(
                children: [
                  const BrandIcon(
                    name: 'Discord',
                    size: 28,
                    borderRadius: 8,
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      'Discord',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: isLandscape ? 14 : 16,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                  ),
                  if (snap != null) ...[
                    const SizedBox(width: 8),
                    _buildConnectionPill(snap),
                  ],
                ],
              ),
              actions: [
                IconButton(
                  icon:
                      const Icon(Icons.refresh_rounded, color: Colors.white70),
                  tooltip: 'Actualizar estado',
                  onPressed: _fetchStatus,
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

  Widget _buildConnectionPill(DiscordStatusSnapshot s) {
    Color color;
    String text;
    if (s.rpcConnected) {
      color = const Color(0xFF10B981);
      text = 'RPC Vivo';
    } else if (s.discordRunning) {
      color = const Color(0xFFF59E0B);
      text = 'Atajos';
    } else {
      color = const Color(0xFFEF4444);
      text = 'Cerrado';
    }

    return AnimatedContainer(
      duration: AppMotion.duration(context, AppMotion.state),
      curve: AppMotion.standardCurve,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withOpacity(0.16),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withOpacity(0.5)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedContainer(
            duration: AppMotion.duration(context, AppMotion.state),
            curve: AppMotion.standardCurve,
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          SmoothStateSwitcher(
            child: Text(
              text,
              key: ValueKey(text),
              style: TextStyle(
                color: color,
                fontSize: 10.5,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody({required bool isLandscape}) {
    if (_isLoading && _status == null) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: _discordBlurple),
            SizedBox(height: 14),
            Text(
              'Conectando con Discord en tu PC...',
              style: TextStyle(color: Colors.white70),
            ),
          ],
        ),
      );
    }

    if (_errorMessage != null && _status == null) {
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
                  backgroundColor: _discordBlurple,
                  minimumSize: const Size(150, 48),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                icon: const Icon(Icons.refresh_rounded, color: Colors.white),
                label: const Text('Reintentar',
                    style: TextStyle(
                        color: Colors.white, fontWeight: FontWeight.bold)),
                onPressed: _fetchStatus,
              ),
            ],
          ),
        ),
      );
    }

    final snap = _status!;
    final showIncomingBanner = snap.incomingCall.active;

    if (isLandscape) {
      return Padding(
        padding: const EdgeInsets.all(10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Izquierda: Banner condicional + Canal y Participantes
            Expanded(
              flex: 6,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_errorMessage != null) ...[
                      _buildInlineErrorBanner(_errorMessage!),
                      const SizedBox(height: 10),
                    ],
                    if (showIncomingBanner) ...[
                      _buildIncomingCallBanner(snap.incomingCall),
                      const SizedBox(height: 10),
                    ],
                    _buildChannelAndParticipantsCard(snap),
                    const SizedBox(height: 10),
                    _buildScreenShareCard(snap, compact: true),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 10),
            // Derecha: Controles principales accesibles al pulgar
            Expanded(
              flex: 4,
              child: _buildLandscapeControlsColumn(snap),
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
                if (_errorMessage != null) ...[
                  _buildInlineErrorBanner(_errorMessage!),
                  const SizedBox(height: 10),
                ],
                if (showIncomingBanner) ...[
                  _buildIncomingCallBanner(snap.incomingCall),
                  const SizedBox(height: 12),
                ],
                _buildChannelAndParticipantsCard(snap),
                const SizedBox(height: 12),
                _buildScreenShareCard(snap),
              ],
            ),
          ),
        ),
        _buildPortraitThumbControls(snap),
      ],
    );
  }

  /// Aviso compacto cuando falla temporalmente la comunicación sin romper la pantalla.
  Widget _buildInlineErrorBanner(String message) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFEF4444).withOpacity(0.14),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFEF4444).withOpacity(0.45)),
      ),
      child: Row(
        children: [
          const Icon(Icons.wifi_off_rounded,
              color: Color(0xFFFCA5A5), size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Color(0xFFFECACA),
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Banner de Llamada Entrante: SOLO se renderiza cuando incomingCall.active == true.
  Widget _buildIncomingCallBanner(DiscordIncomingCall call) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            const Color(0xFF10B981).withOpacity(0.24),
            _discordBlurple.withOpacity(0.28),
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: const Color(0xFF10B981).withOpacity(0.75),
          width: 1.5,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFF10B981).withOpacity(0.22),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.ring_volume_rounded,
                  color: Color(0xFF10B981),
                  size: 22,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'LLAMADA ENTRANTE',
                      style: TextStyle(
                        color: Color(0xFF34D399),
                        fontSize: 10.5,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 1.0,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      call.callerName ?? 'Llamada de Discord',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 50,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF10B981),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(13),
                      ),
                    ),
                    icon: const Icon(Icons.call_rounded,
                        color: Colors.white, size: 22),
                    label: const Text(
                      'Aceptar',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                        fontSize: 14,
                      ),
                    ),
                    onPressed: _isSendingAction
                        ? null
                        : () => _sendAction(
                              'accept_call',
                              channelId: call.channelId,
                            ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SizedBox(
                  height: 50,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFEF4444),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(13),
                      ),
                    ),
                    icon: const Icon(Icons.call_end_rounded,
                        color: Colors.white, size: 22),
                    label: const Text(
                      'Rechazar',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                        fontSize: 14,
                      ),
                    ),
                    onPressed: _isSendingAction
                        ? null
                        : () => _sendAction('reject_call'),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildChannelAndParticipantsCard(DiscordStatusSnapshot s) {
    if (!s.discordRunning) {
      return Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: const Color(0xFF141824).withOpacity(0.90),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: const Color(0xFF1E2436)),
        ),
        child: Column(
          children: [
            const Icon(Icons.headset_off_rounded,
                size: 46, color: Color(0xFF64748B)),
            const SizedBox(height: 12),
            const Text(
              'Discord no está abierto en tu PC',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              s.setupHint ??
                  'Abre Discord en el ordenador para controlar tu micrófono, audio y llamadas en vivo.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12.5),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF141824).withOpacity(0.90),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: s.inVoiceChannel
              ? const Color(0xFF10B981).withOpacity(0.45)
              : const Color(0xFF1E2436),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Encabezado del canal de voz
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(9),
                decoration: BoxDecoration(
                  color: (s.inVoiceChannel
                          ? const Color(0xFF10B981)
                          : _discordBlurple)
                      .withOpacity(0.18),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  s.inVoiceChannel
                      ? Icons.volume_up_rounded
                      : Icons.headset_mic_rounded,
                  color: s.inVoiceChannel
                      ? const Color(0xFF10B981)
                      : _discordBlurple,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.inVoiceChannel
                          ? 'EN CANAL DE VOZ'
                          : (s.rpcConnected
                              ? 'CONECTADO A DISCORD'
                              : 'MODO ATAJOS RÁPIDOS'),
                      style: TextStyle(
                        color: s.inVoiceChannel
                            ? const Color(0xFF34D399)
                            : const Color(0xFF94A3B8),
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.9,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      s.inVoiceChannel
                          ? (s.channelName ?? 'Canal de voz activo')
                          : 'Sin canal de voz activo',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
              if (s.inVoiceChannel)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: const Color(0xFF1E2436),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '${s.participants.length}',
                    style: const TextStyle(
                      color: Color(0xFFCBD5E1),
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                  ),
                ),
            ],
          ),

          if (s.inVoiceChannel && s.participants.isNotEmpty) ...[
            const SizedBox(height: 14),
            const Divider(color: Color(0xFF1E2436), height: 1),
            const SizedBox(height: 10),
            const Text(
              'PARTICIPANTES',
              style: TextStyle(
                color: Color(0xFF64748B),
                fontSize: 10.5,
                fontWeight: FontWeight.w800,
                letterSpacing: 1.0,
              ),
            ),
            const SizedBox(height: 8),
            ...s.participants.map(_buildParticipantRow),
          ] else if (s.inVoiceChannel) ...[
            const SizedBox(height: 14),
            const Text(
              'Estás solo en el canal de voz o esperando sincronización de participantes.',
              style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12.5),
            ),
          ] else if (s.setupHint != null && s.setupHint!.isNotEmpty) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(11),
              decoration: BoxDecoration(
                color: _discordBlurple.withOpacity(0.12),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: _discordBlurple.withOpacity(0.3)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.info_outline_rounded,
                      color: Color(0xFF818CF8), size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.setupHint!,
                      style: const TextStyle(
                        color: Color(0xFFCBD5E1),
                        fontSize: 12,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildParticipantRow(DiscordParticipant p) {
    final initials =
        p.name.trim().isNotEmpty ? p.name.trim()[0].toUpperCase() : '?';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: _discordBlurple.withOpacity(0.28),
              shape: BoxShape.circle,
              border: Border.all(
                color: p.speaking
                    ? const Color(0xFF22C55E)
                    : Colors.white.withOpacity(0.12),
                width: p.speaking ? 2.4 : 1.0,
              ),
              boxShadow: p.speaking
                  ? [
                      BoxShadow(
                        color: const Color(0xFF22C55E).withOpacity(0.45),
                        blurRadius: 8,
                      ),
                    ]
                  : null,
            ),
            child: Center(
              child: Text(
                initials,
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w800,
                  fontSize: 14,
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  p.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: p.speaking ? Colors.white : const Color(0xFFE2E8F0),
                    fontWeight: p.speaking ? FontWeight.bold : FontWeight.w600,
                    fontSize: 13.5,
                  ),
                ),
                if (p.speaking)
                  const Text(
                    'Hablando...',
                    style: TextStyle(
                      color: Color(0xFF22C55E),
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
              ],
            ),
          ),
          if (p.muted)
            const Padding(
              padding: EdgeInsets.only(left: 6),
              child: Icon(Icons.mic_off_rounded,
                  color: Color(0xFFEF4444), size: 18),
            ),
          if (p.deafened)
            const Padding(
              padding: EdgeInsets.only(left: 6),
              child: Icon(Icons.headset_off_rounded,
                  color: Color(0xFFEF4444), size: 18),
            ),
        ],
      ),
    );
  }

  /// Tarjeta dedicada a Compartir Pantalla (Go Live) y selección rápida de ventana.
  /// Totalmente aislada del estado global de voz: nunca bloquea Mutear, Ensordecer ni Colgar.
  Widget _buildScreenShareCard(
    DiscordStatusSnapshot s, {
    bool compact = false,
  }) {
    final cfg = s.streamConfig;
    final uniqueWindows =
        DiscordStreamWindow.deduplicateByPid(s.streamWindows);
    final selectedWindow = DiscordStreamWindow.resolveValidSelection(
      uniqueWindows,
      _selectedTargetPid,
    );
    final activePid = selectedWindow?.pid;
    final activeTitle = selectedWindow?.title;
    final canShare = s.discordRunning && !_isStreamBusy;
    final accentColor = _isStreamActiveLocal
        ? const Color(0xFF10B981)
        : const Color(0xFF38BDF8);

    return Container(
      padding: EdgeInsets.all(compact ? 12 : 14),
      decoration: BoxDecoration(
        color: const Color(0xFF141824).withOpacity(0.90),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: _isStreamActiveLocal
              ? const Color(0xFF10B981).withOpacity(0.55)
              : const Color(0xFF1E2436),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: accentColor.withOpacity(0.18),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(
                  _isStreamActiveLocal
                      ? Icons.stop_screen_share_rounded
                      : Icons.screen_share_rounded,
                  color: accentColor,
                  size: 20,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Flexible(
                          child: Text(
                            'COMPARTIR PANTALLA (GO LIVE)',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Color(0xFF94A3B8),
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.9,
                            ),
                          ),
                        ),
                        if (_isStreamActiveLocal) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: const Color(0xFF10B981).withOpacity(0.22),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: const Text(
                              'EN VIVO',
                              style: TextStyle(
                                color: Color(0xFF34D399),
                                fontSize: 9,
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${cfg.qualityLabel} • ${cfg.preferredFps} FPS • ${cfg.formattedHotkey}',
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
              IconButton(
                tooltip: 'Configurar transmisión',
                icon: const Icon(Icons.settings_rounded,
                    color: Color(0xFF94A3B8), size: 20),
                onPressed: () => _openStreamSettingsSheet(s),
              ),
            ],
          ),

          const SizedBox(height: 10),

          // Selector rápido de fuente (Ventana activa actual + ventanas visibles del PC)
          const Text(
            'FUENTE DE TRANSMISIÓN',
            style: TextStyle(
              color: Color(0xFF64748B),
              fontSize: 10,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.8,
            ),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 36,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                _buildSourceChip(
                  label: 'Ventana activa actual',
                  icon: Icons.desktop_windows_rounded,
                  selected: activePid == null,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() {
                      _selectedTargetPid = null;
                      _selectedWindowTitle = null;
                    });
                  },
                ),
                ...uniqueWindows.map((win) {
                  final isSelected = activePid == win.pid;
                  return Padding(
                    key: ValueKey<int>(win.pid),
                    padding: const EdgeInsets.only(left: 7),
                    child: _buildSourceChip(
                      label: win.title,
                      subtitle: win.shortProcessName,
                      icon: Icons.web_asset_rounded,
                      selected: isSelected,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() {
                          _selectedTargetPid = win.pid;
                          _selectedWindowTitle = win.title;
                        });
                      },
                    ),
                  );
                }),
              ],
            ),
          ),

          const SizedBox(height: 12),

          // Botón principal Go Live + Botón Configurar transmisión
          Row(
            children: [
              Expanded(
                flex: 3,
                child: SizedBox(
                  height: compact ? 44 : 48,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _isStreamActiveLocal
                          ? const Color(0xFF10B981)
                          : _discordBlurple,
                      disabledBackgroundColor: const Color(0xFF1E2436),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(13),
                      ),
                    ),
                    icon: _isStreamBusy
                        ? const SizedBox(
                            width: 17,
                            height: 17,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : Icon(
                            _isStreamActiveLocal
                                ? Icons.stop_screen_share_rounded
                                : Icons.screen_share_rounded,
                            color: canShare ? Colors.white : Colors.white38,
                            size: 19,
                          ),
                    label: Text(
                      _isStreamBusy
                          ? 'Enviando...'
                          : (_isStreamActiveLocal
                              ? 'Detener / Alternar'
                              : 'Compartir / Detener'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: canShare ? Colors.white : Colors.white38,
                        fontWeight: FontWeight.w800,
                        fontSize: 12.5,
                      ),
                    ),
                    onPressed: canShare
                        ? () => _sendStreamAction(
                              'toggle_stream',
                              targetPid: activePid,
                              windowTitle: activeTitle,
                            )
                        : null,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                child: SizedBox(
                  height: compact ? 44 : 48,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      side: BorderSide(
                        color: _discordBlurple.withOpacity(0.55),
                      ),
                      backgroundColor: const Color(0xFF1A1F30).withOpacity(0.8),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(13),
                      ),
                    ),
                    icon: const Icon(Icons.tune_rounded,
                        color: Color(0xFF818CF8), size: 17),
                    label: const Text(
                      'Configurar',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                        fontSize: 12.5,
                      ),
                    ),
                    onPressed: () => _openStreamSettingsSheet(s),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSourceChip({
    required String label,
    String? subtitle,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final displayText = (subtitle != null &&
            subtitle.isNotEmpty &&
            !label.toLowerCase().contains(subtitle.toLowerCase()))
        ? '$subtitle · $label'
        : label;
    return SubtleTapScale(
      onTap: onTap,
      child: AnimatedContainer(
        duration: AppMotion.duration(context, AppMotion.micro),
        curve: AppMotion.standardCurve,
        constraints: const BoxConstraints(maxWidth: 190),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? _discordBlurple.withOpacity(0.28)
              : const Color(0xFF0F131E).withOpacity(0.92),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: selected ? _discordBlurple : const Color(0xFF232B40),
            width: selected ? 1.4 : 1.0,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 14,
              color:
                  selected ? const Color(0xFF818CF8) : const Color(0xFF94A3B8),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                displayText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected ? Colors.white : const Color(0xFFCBD5E1),
                  fontSize: 11.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Controles en zona del pulgar (Portrait: barra inferior amplia >= 56dp).
  Widget _buildPortraitThumbControls(DiscordStatusSnapshot s) {
    final canHangUp = s.inVoiceChannel || s.incomingCall.active;

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      decoration: BoxDecoration(
        color: const Color(0xFF11141C).withOpacity(0.95),
        border: const Border(top: BorderSide(color: Color(0xFF1E2436))),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: _buildControlTile(
                  label: s.muted ? 'Desmutear' : 'Mutear',
                  icon: s.muted ? Icons.mic_off_rounded : Icons.mic_rounded,
                  active: s.muted,
                  activeColor: const Color(0xFFEF4444),
                  idleColor: _discordBlurple,
                  enabled: s.discordRunning && !_isSendingAction,
                  onTap: () => _sendAction('toggle_mute'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _buildControlTile(
                  label: s.deafened ? 'Activar Audio' : 'Ensordecer',
                  icon: s.deafened
                      ? Icons.headset_off_rounded
                      : Icons.headset_rounded,
                  active: s.deafened,
                  activeColor: const Color(0xFFF59E0B),
                  idleColor: const Color(0xFF06B6D4),
                  enabled: s.discordRunning && !_isSendingAction,
                  onTap: () => _sendAction('toggle_deaf'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            height: 54,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: canHangUp
                    ? const Color(0xFFEF4444)
                    : const Color(0xFF1E2436),
                disabledBackgroundColor: const Color(0xFF1E2436),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              icon: Icon(
                Icons.call_end_rounded,
                color: canHangUp ? Colors.white : Colors.white38,
                size: 22,
              ),
              label: Text(
                canHangUp ? 'Colgar / Salir de Voz' : 'Sin llamada activa',
                style: TextStyle(
                  color: canHangUp ? Colors.white : Colors.white38,
                  fontWeight: FontWeight.w800,
                  fontSize: 14,
                ),
              ),
              onPressed: (canHangUp && !_isSendingAction)
                  ? () => _sendAction('disconnect')
                  : null,
            ),
          ),
        ],
      ),
    );
  }

  /// Controles en columna derecha para Landscape (ergonómico para el pulgar derecho).
  Widget _buildLandscapeControlsColumn(DiscordStatusSnapshot s) {
    final canHangUp = s.inVoiceChannel || s.incomingCall.active;

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF11141C).withOpacity(0.92),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFF1E2436)),
      ),
      child: Column(
        children: [
          Expanded(
            child: _buildControlTile(
              label: s.muted ? 'Desmutear' : 'Mutear',
              icon: s.muted ? Icons.mic_off_rounded : Icons.mic_rounded,
              active: s.muted,
              activeColor: const Color(0xFFEF4444),
              idleColor: _discordBlurple,
              enabled: s.discordRunning && !_isSendingAction,
              onTap: () => _sendAction('toggle_mute'),
              expandHeight: true,
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: _buildControlTile(
              label: s.deafened ? 'Activar Audio' : 'Ensordecer',
              icon: s.deafened
                  ? Icons.headset_off_rounded
                  : Icons.headset_rounded,
              active: s.deafened,
              activeColor: const Color(0xFFF59E0B),
              idleColor: const Color(0xFF06B6D4),
              enabled: s.discordRunning && !_isSendingAction,
              onTap: () => _sendAction('toggle_deaf'),
              expandHeight: true,
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            height: 50,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: canHangUp
                    ? const Color(0xFFEF4444)
                    : const Color(0xFF1E2436),
                disabledBackgroundColor: const Color(0xFF1E2436),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(13),
                ),
              ),
              icon: Icon(
                Icons.call_end_rounded,
                color: canHangUp ? Colors.white : Colors.white38,
                size: 20,
              ),
              label: Text(
                canHangUp ? 'Colgar' : 'Sin voz',
                style: TextStyle(
                  color: canHangUp ? Colors.white : Colors.white38,
                  fontWeight: FontWeight.w800,
                  fontSize: 13,
                ),
              ),
              onPressed: (canHangUp && !_isSendingAction)
                  ? () => _sendAction('disconnect')
                  : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildControlTile({
    required String label,
    required IconData icon,
    required bool active,
    required Color activeColor,
    required Color idleColor,
    required bool enabled,
    required VoidCallback onTap,
    bool expandHeight = false,
  }) {
    final color = active ? activeColor : idleColor;
    final bg = active
        ? activeColor.withOpacity(0.24)
        : const Color(0xFF1A1F30).withOpacity(0.95);

    return SubtleTapScale(
      enabled: enabled,
      onTap: enabled ? onTap : null,
      child: AnimatedContainer(
        duration: AppMotion.duration(context, AppMotion.micro),
        curve: AppMotion.standardCurve,
        height: expandHeight ? null : 64,
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: enabled
                ? color.withOpacity(active ? 0.85 : 0.4)
                : const Color(0xFF232A3E),
            width: active ? 1.6 : 1.1,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SmoothStateSwitcher(
              duration: AppMotion.micro,
              child: Icon(
                icon,
                key: ValueKey('${icon.codePoint}_$active'),
                color: enabled
                    ? (active ? activeColor : Colors.white)
                    : Colors.white30,
                size: 24,
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: SmoothStateSwitcher(
                duration: AppMotion.micro,
                child: Text(
                  label,
                  key: ValueKey(label),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: enabled ? Colors.white : Colors.white38,
                    fontWeight: FontWeight.w800,
                    fontSize: 13.5,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
