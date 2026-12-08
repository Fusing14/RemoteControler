import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../crypto/key_manager.dart';
import '../../protocol/envelope_builder.dart';
import '../../protocol/remote_models.dart';
import '../../services/flutter_updater_adapter.dart';
import '../../services/pairing_client.dart';
import '../../services/saved_hosts_service.dart';
import '../../services/updater_service.dart';
import '../../transport/control_client.dart';
import '../utils/app_motion.dart';
import '../widgets/app_background.dart';
import '../widgets/deck/deck_dialogs.dart';
import '../widgets/deck/deck_header.dart';
import '../widgets/deck/deck_media_controls.dart';
import '../widgets/deck/deck_system_grid.dart';
import '../widgets/deck/deck_tools_grid.dart';
import '../widgets/notification_settings_sheet.dart';
import '../widgets/pc_notification_overlay.dart';
import '../widgets/standby_wrapper.dart';
import '../widgets/wallpaper_settings_sheet.dart';
import 'apps_screen.dart';
import 'audio_mixer_screen.dart';
import 'camera_viewer_screen.dart';
import 'discord_screen.dart';
import 'hosts_manager_screen.dart';
import 'input_pad_screen.dart';
import 'quick_settings_screen.dart';
import 'scanner_screen.dart';
import 'screen_viewer_screen.dart';
import 'spotify_screen.dart';
import 'system_monitor_screen.dart';

/// Pantalla principal modular estilo Stream Deck con cuadrícula táctil reactiva.
class DeckScreen extends StatefulWidget {
  final String hostEndpoint;
  final PairingClient pairingClient;
  final KeyManager? keyManager;
  final bool allowLoopback;

  const DeckScreen({
    super.key,
    required this.hostEndpoint,
    required this.pairingClient,
    this.keyManager,
    this.allowLoopback = true,
  });

  @override
  State<DeckScreen> createState() => _DeckScreenState();
}

class _DeckScreenState extends State<DeckScreen> with WidgetsBindingObserver {
  RemoteControlClient? _controlClient;
  StreamSubscription<DeckConnectionState>? _stateSubscription;
  DeckConnectionState _connectionState = DeckConnectionState.disconnected;
  final UpdaterService _updaterService = UpdaterService(
    platformAdapter: const FlutterUpdaterPlatformAdapter(),
  );
  late final SavedHostsService _savedHostsService =
      SavedHostsService(storage: widget.pairingClient.storage);
  late String _currentEndpoint = widget.hostEndpoint;
  String _currentHostId = 'default_host';
  Timer? _updateTimer;
  bool _isPlaying = true;
  bool _hasHostStoredPin = false;

  // Estado del micrófono (Intercom de baja latencia con jitter buffer acotado)
  bool _isMicStreaming = false;
  int _micSampleRate = 48000;
  StreamSubscription? _micStreamSub;
  Timer? _micPumpTimer;
  final AudioJitterBuffer<String> _micJitterBuffer = AudioJitterBuffer<String>(
    maxBufferedChunks: 4,
    maxChunkAgeMs: 140,
  );
  static const MethodChannel _micMethodChannel =
      MethodChannel('com.remotecontroler.securedeck/mic');
  static const EventChannel _micEventChannel =
      EventChannel('com.remotecontroler.securedeck/mic_stream');

  @override
  void initState() {
    super.initState();
    _currentEndpoint = widget.hostEndpoint;
    _currentHostId = widget.hostEndpoint;
    WidgetsBinding.instance.addObserver(this);
    _savedHostsService.ensureInitialized().then((_) async {
      final active = await _savedHostsService.getActiveHost();
      if (active != null && mounted) {
        setState(() => _currentHostId = active.id);
      }
    });
    _initControlClient(_currentEndpoint);
    unawaited(_updaterService.cleanupStaleApkCache());
    _checkForUpdates(silent: true);
    _updateTimer = Timer.periodic(
      const Duration(minutes: 30),
      (_) => _checkForUpdates(silent: true),
    );
  }

  Future<void> _initControlClient(
      [String? endpoint, String? explicitFingerprint]) async {
    final targetEndpoint = endpoint ?? _currentEndpoint;
    _currentEndpoint = targetEndpoint;

    final km = widget.keyManager ?? widget.pairingClient.keyManager;
    await km.ensureInitialized();

    String? pinnedFp = explicitFingerprint;
    if (pinnedFp == null || pinnedFp.trim().isEmpty) {
      final activeHost = await _savedHostsService.getActiveHost();
      if (activeHost != null && activeHost.endpoint == targetEndpoint) {
        pinnedFp = activeHost.certFingerprint;
      }
    }
    if (pinnedFp == null || pinnedFp.trim().isEmpty) {
      pinnedFp = await widget.pairingClient.getPairedCertFingerprint();
    }
    if (!mounted) return;

    final builder = EnvelopeBuilder(keyManager: km);

    await _stateSubscription?.cancel();
    PcNotificationHub.detachClient(_controlClient);
    _controlClient?.dispose();

    final client = RemoteControlClient(
      hostEndpoint: targetEndpoint,
      envelopeBuilder: builder,
      allowLoopback: widget.allowLoopback,
      pinnedCertFingerprint: pinnedFp,
    );

    PcNotificationHub.attachClient(client);

    _stateSubscription = client.stateStream.listen((state) {
      if (mounted) {
        setState(() => _connectionState = state);
        if (state == DeckConnectionState.connected) {
          _fetchHostInfo();
        }
      }
    });

    if (!mounted) {
      await _stateSubscription?.cancel();
      PcNotificationHub.detachClient(client);
      await client.dispose();
      return;
    }

    setState(() {
      _controlClient = client;
    });

    await client.connect();
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _openHostsManager() async {
    final selectedHost = await Navigator.of(context).push<SavedHost>(
      AppPageRoute(
        builder: (_) => HostsManagerScreen(
          savedHostsService: _savedHostsService,
          pairingClient: widget.pairingClient,
          keyManager: widget.keyManager ?? widget.pairingClient.keyManager,
          currentActiveEndpoint: _currentEndpoint,
        ),
      ),
    );

    if (selectedHost != null && selectedHost.endpoint.isNotEmpty && mounted) {
      final changed = selectedHost.endpoint != _currentEndpoint ||
          _controlClient?.requiresRepair == true;
      setState(() {
        _currentEndpoint = selectedHost.endpoint;
        _currentHostId = selectedHost.id;
      });
      if (changed) {
        await _initControlClient(
          selectedHost.endpoint,
          selectedHost.certFingerprint,
        );
      }
    }
  }

  Future<void> _openRepairScanner() async {
    await Navigator.of(context).push(
      AppPageRoute(
        builder: (_) => ScannerScreen(
          pairingClient: widget.pairingClient,
          keyManager: widget.keyManager ?? widget.pairingClient.keyManager,
        ),
      ),
    );
    if (!mounted) return;
    final activeHost = await _savedHostsService.getActiveHost();
    final endpoint =
        activeHost?.endpoint ?? await widget.pairingClient.getPairedEndpoint();
    if (endpoint != null && endpoint.isNotEmpty && mounted) {
      setState(() {
        _currentEndpoint = endpoint;
        _currentHostId = activeHost?.id ?? endpoint;
      });
      await _initControlClient(endpoint, activeHost?.certFingerprint);
    }
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    _stopMic();
    WidgetsBinding.instance.removeObserver(this);
    _stateSubscription?.cancel();
    PcNotificationHub.detachClient(_controlClient);
    _controlClient?.dispose();
    super.dispose();
  }

  Future<void> _toggleMic() async {
    if (_isMicStreaming) {
      await _stopMic();
    } else {
      await _startMic();
    }
  }

  Future<void> _startMic() async {
    try {
      final hasPerm =
          await _micMethodChannel.invokeMethod<bool>('hasPermission') ?? false;
      if (!hasPerm) {
        await _micMethodChannel.invokeMethod('requestPermission');
        final granted =
            await _micMethodChannel.invokeMethod<bool>('hasPermission') ??
                false;
        if (!granted) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                    'Permiso de micrófono requerido para transmitir audio.'),
                backgroundColor: Color(0xFFEF4444),
              ),
            );
          }
          return;
        }
      }

      await _micStreamSub?.cancel();
      _micPumpTimer?.cancel();
      _micJitterBuffer.clear();

      _micStreamSub = _micEventChannel.receiveBroadcastStream().listen(
        (chunk) {
          if (_isMicStreaming && chunk is String && chunk.isNotEmpty) {
            _micJitterBuffer.push(chunk);
          }
        },
        onError: (err) {
          debugPrint('[MicStream] Error: $err');
          _stopMic();
        },
      );

      await _micMethodChannel.invokeMethod('startMic');
      try {
        final rate =
            await _micMethodChannel.invokeMethod<int>('getMicSampleRate');
        if (rate != null && rate >= 8000 && rate <= 48000) {
          _micSampleRate = rate;
        }
      } catch (_) {
        _micSampleRate = 48000;
      }

      _micPumpTimer = Timer.periodic(
        const Duration(milliseconds: 20),
        (_) {
          if (!_isMicStreaming || _controlClient == null) return;
          final nextChunk = _micJitterBuffer.pop();
          if (nextChunk != null) {
            _controlClient?.sendStreamPacket(
              commandId: 'MIC_AUDIO_CHUNK',
              payload: {
                'audio_b64': nextChunk,
                'sample_rate': _micSampleRate,
                'channels': 1,
              },
            );
          }
        },
      );

      if (mounted) {
        setState(() => _isMicStreaming = true);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Micrófono activado. Hablando en vivo al PC...'),
            backgroundColor: Color(0xFF10B981),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      debugPrint('[Mic] Excepción al iniciar micrófono: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error al iniciar micrófono: $e'),
            backgroundColor: const Color(0xFFEF4444),
          ),
        );
      }
      _stopMic();
    }
  }

  Future<void> _stopMic() async {
    _micPumpTimer?.cancel();
    _micPumpTimer = null;
    _micJitterBuffer.clear();
    await _micStreamSub?.cancel();
    _micStreamSub = null;
    try {
      await _micMethodChannel.invokeMethod('stopMic');
    } catch (_) {}
    if (mounted) {
      setState(() => _isMicStreaming = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Transmisión de micrófono detenida.'),
          duration: Duration(seconds: 1),
        ),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _controlClient?.ensureConnected();
      _checkForUpdates(silent: true);
    }
  }

  Future<void> _ensureClientReady() async {
    if (_controlClient == null) {
      final km = widget.keyManager ?? widget.pairingClient.keyManager;
      await km.ensureInitialized();
      if (_controlClient == null) {
        await _initControlClient();
      }
    }
  }

  void _showErrorSnack(Object error) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: const Color(0xFFEF4444),
        content: Text(
          error.toString().replaceAll('Exception: ', ''),
          style:
              const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _sendCommand(
      String commandId, Map<String, dynamic> payload) async {
    await _ensureClientReady();
    try {
      final res = await _controlClient!.sendCommand(
        commandId: commandId,
        payload: payload,
      );
      if (res['status'] != 'SUCCESS') {
        throw Exception(res['message'] ?? 'Comando rechazado por el Host.');
      }
    } catch (e) {
      _showErrorSnack(e);
      rethrow;
    }
  }

  Future<void> _mediaPrevious() async {
    await _ensureClientReady();
    try {
      await _controlClient!.mediaPrevious();
    } catch (e) {
      _showErrorSnack(e);
      rethrow;
    }
  }

  Future<void> _mediaPlayPause() async {
    setState(() => _isPlaying = !_isPlaying);
    await _ensureClientReady();
    try {
      await _controlClient!.mediaPlayPause();
    } catch (e) {
      _showErrorSnack(e);
      rethrow;
    }
  }

  Future<void> _mediaNext() async {
    await _ensureClientReady();
    try {
      await _controlClient!.mediaNext();
    } catch (e) {
      _showErrorSnack(e);
      rethrow;
    }
  }

  Future<void> _fetchHostInfo() async {
    try {
      final res = await _controlClient?.sendCommand(
        commandId: 'HOST_INFO',
        payload: {},
      );
      if (res != null && res['status'] == 'SUCCESS') {
        final data = res['data'] as Map<String, dynamic>?;
        if (data != null) {
          final certFp = data['cert_fingerprint'] as String?;
          final hasStoredPin = data['has_stored_pin'] as bool? ?? false;

          if (mounted) {
            setState(() => _hasHostStoredPin = hasStoredPin);
          }

          if (certFp != null && certFp.trim().isNotEmpty) {
            await widget.pairingClient.savePairedCertFingerprint(certFp.trim());
          }

          final devId =
              await widget.pairingClient.getPairedHostDeviceId() ?? '';
          final saved = await _savedHostsService.addOrUpdateHost(
            endpoint: _currentEndpoint,
            deviceId: devId,
            certFingerprint: certFp?.trim(),
          );
          if (mounted) {
            setState(() => _currentHostId = saved.id);
          }
        }
      }
    } catch (e) {
      debugPrint('[DeckScreen] No se pudo obtener HOST_INFO: $e');
    }
  }

  Future<void> _checkForUpdates({bool silent = false}) async {
    try {
      if (!silent && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            backgroundColor: Color(0xFF1E2230),
            content: Text(
              'Buscando actualizaciones...',
              style: TextStyle(color: Colors.white),
            ),
            duration: Duration(seconds: 1),
          ),
        );
      }

      final info = await _updaterService.checkForUpdate();
      if (!mounted) return;

      if (info.hasUpdate) {
        if (silent) {
          await _updaterService.showUpdateNotification(info);
        } else {
          showDeckUpdateAvailableDialog(
            context,
            info: info,
            onStartDownload: (updateInfo) => showDeckOtaProgressDialog(
              context,
              updaterService: _updaterService,
              downloadUrl: updateInfo.downloadUrl ?? '',
              sha256Url: updateInfo.sha256Url,
              remoteBuildNumber: updateInfo.remoteBuildNumber,
              remoteVersion: updateInfo.latestVersion,
            ),
          );
        }
      } else if (!silent) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFF10B981),
            content: Text(
              'Ya tienes la versión más reciente (v${info.currentVersion})',
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (!silent && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'Error al buscar actualizaciones: ${e.toString().replaceAll('Exception: ', '')}',
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  Future<void> _handleSettingsMenuAction(String value) async {
    if (value == 'wallpaper') {
      WallpaperSettingsSheet.show(context);
    } else if (value == 'notifications') {
      NotificationSettingsSheet.show(context);
    } else if (value == 'standby') {
      final nextEnabled = !StandbyController.isEnabled;
      await StandbyController.setEnabled(nextEnabled);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor:
                nextEnabled ? const Color(0xFF10B981) : const Color(0xFF334155),
            content: Text(
              nextEnabled
                  ? 'Modo reposo (30s) activado.'
                  : 'Modo reposo desactivado.',
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w600,
              ),
            ),
            duration: const Duration(milliseconds: 1400),
          ),
        );
      }
    } else if (value == 'updates') {
      _checkForUpdates(silent: false);
    } else if (value == 'unpair') {
      showDeckCriticalConfirmDialog(
        context,
        title: 'Desvincular Host',
        message:
            '¿Estás seguro de que deseas desvincular este teléfono del PC?',
        onConfirm: () async {
          await widget.pairingClient.unpair();
          if (mounted) {
            Navigator.of(context).pushReplacement(
              AppPageRoute(
                builder: (_) =>
                    ScannerScreen(pairingClient: widget.pairingClient),
              ),
            );
          }
        },
      );
    }
  }

  void _pushIfReady(Widget Function(RemoteControlClient client) builder) {
    final client = _controlClient;
    if (client == null) return;
    Navigator.of(context).push(
      AppPageRoute(builder: (_) => builder(client)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final activeHostId =
        _currentHostId.isNotEmpty ? _currentHostId : _currentEndpoint;
    final tlsWarning = (_connectionState != DeckConnectionState.connected &&
            _controlClient?.lastConnectionError != null &&
            (_controlClient!.requiresRepair ||
                _controlClient!.lastConnectionError!.contains('TLS')))
        ? _controlClient!.lastConnectionError
        : null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isLandscape = constraints.maxWidth > constraints.maxHeight;
        final gridColumns =
            constraints.maxWidth >= 860 ? 4 : (isLandscape ? 3 : 2);
        final gridAspectRatio = isLandscape ? 1.75 : 1.38;

        return AppBackground(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: SafeArea(
              child: CustomScrollView(
                slivers: [
                  DeckHeaderBar(
                    connectionState: _connectionState,
                    currentEndpoint: _currentEndpoint,
                    isLandscape: isLandscape,
                    onOpenHostsManager: _openHostsManager,
                    onReconnect: () => _controlClient?.connect(),
                    onMenuActionSelected: _handleSettingsMenuAction,
                  ),
                  SliverPadding(
                    padding: EdgeInsets.all(isLandscape ? 10 : 14),
                    sliver: SliverList(
                      delegate: SliverChildListDelegate([
                        AnimatedSize(
                          duration: AppMotion.duration(context, AppMotion.state),
                          curve: AppMotion.standardCurve,
                          child: SmoothStateSwitcher(
                            child: tlsWarning != null
                                ? DeckTlsWarningBanner(
                                    key: ValueKey<String>(tlsWarning),
                                    message: tlsWarning,
                                    onRepairPressed: _openRepairScanner,
                                  )
                                : const SizedBox.shrink(
                                    key: ValueKey<String>('no_tls_warning'),
                                  ),
                          ),
                        ),

                        // 1. Sección Control Remoto y Herramientas
                        DeckToolsGrid(
                          isLandscape: isLandscape,
                          gridColumns: gridColumns,
                          gridAspectRatio: gridAspectRatio,
                          onOpenInputPad: () => _pushIfReady(
                            (client) => InputPadScreen(controlClient: client),
                          ),
                          onOpenAudioMixer: () => _pushIfReady(
                            (client) => AudioMixerScreen(controlClient: client),
                          ),
                          onOpenSystemMonitor: () => _pushIfReady(
                            (client) => SystemMonitorScreen(
                              controlClient: client,
                              storage: widget.pairingClient.storage,
                              hostId: activeHostId,
                            ),
                          ),
                          onOpenSpotify: () => _pushIfReady(
                            (client) => SpotifyScreen(controlClient: client),
                          ),
                          onOpenDiscord: () => _pushIfReady(
                            (client) => DiscordScreen(controlClient: client),
                          ),
                          onOpenApps: () => _pushIfReady(
                            (client) => AppsScreen(
                              controlClient: client,
                              storage: widget.pairingClient.storage,
                              hostId: activeHostId,
                            ),
                          ),
                        ),

                        SizedBox(height: isLandscape ? 14 : 20),

                        // 2. Sección Multimedia
                        DeckMediaControls(
                          isLandscape: isLandscape,
                          isPlaying: _isPlaying,
                          onPrevious: _mediaPrevious,
                          onPlayPause: _mediaPlayPause,
                          onNext: _mediaNext,
                          onMute: () =>
                              _sendCommand('MEDIA', {'action': 'VOLUME_MUTE'}),
                          onVolumeUp: () =>
                              _sendCommand('MEDIA', {'action': 'VOLUME_UP'}),
                          onVolumeDown: () =>
                              _sendCommand('MEDIA', {'action': 'VOLUME_DOWN'}),
                        ),

                        SizedBox(height: isLandscape ? 14 : 20),

                        // 3. Sección Energía & Sistema (incluye Centro de Control Win + A)
                        DeckSystemGrid(
                          isLandscape: isLandscape,
                          gridColumns: gridColumns,
                          gridAspectRatio: gridAspectRatio,
                          isMicStreaming: _isMicStreaming,
                          onOpenQuickSettings: () => _pushIfReady(
                            (client) =>
                                QuickSettingsScreen(controlClient: client),
                          ),
                          onOpenScreenViewer: () => _pushIfReady(
                            (client) =>
                                ScreenViewerScreen(controlClient: client),
                          ),
                          onOpenCameraViewer: () => _pushIfReady(
                            (client) =>
                                CameraViewerScreen(controlClient: client),
                          ),
                          onToggleMic: _toggleMic,
                          onLockPc: () =>
                              _sendCommand('SYS_POWER', {'action': 'LOCK'}),
                          onUnlockPc: () => showDeckUnlockPcDialog(
                            context,
                            hasHostStoredPin: _hasHostStoredPin,
                            onUnlock: (payload) =>
                                _sendCommand('UNLOCK_PC', payload),
                          ),
                          onSleepPc: () => _sendCommand(
                            'SYS_POWER',
                            {'action': 'SLEEP', 'force': false},
                          ),
                          onRebootPc: () => showDeckCriticalConfirmDialog(
                            context,
                            title: 'Reiniciar PC',
                            message:
                                '¿Confirmas reiniciar el equipo de inmediato?',
                            onConfirm: () => _sendCommand(
                              'SYS_POWER',
                              {'action': 'REBOOT', 'force': true},
                            ),
                          ),
                          onShutdownPc: () => showDeckCriticalConfirmDialog(
                            context,
                            title: 'Apagar PC',
                            message: '¿Confirmas el apagado del PC?',
                            onConfirm: () => _sendCommand(
                              'SYS_POWER',
                              {'action': 'SHUTDOWN', 'force': true},
                            ),
                          ),
                        ),
                        const SizedBox(height: 18),
                      ]),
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
}
