import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../crypto/key_manager.dart';
import '../../protocol/envelope_builder.dart';
import '../../services/microphone_session.dart';
import '../../services/control_target.dart';
import '../../services/deck_actions.dart';
import '../../services/favorite_apps_service.dart';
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
import '../widgets/deck/power_sheet.dart';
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
  int _tab = 0;
  String _hostName = '';
  int _clientGeneration = 0;
  int _installedGeneration = -1;
  Future<List<FavoriteApp>>? _favorites;
  String? _favoritesHost;
  Future<List<FavoriteApp>> _loadFavorites(String host) {
    if (_favoritesHost != host || _favorites == null) {
      _favoritesHost = host;
      _favorites = FavoriteAppsService(storage: widget.pairingClient.storage)
          .getFavorites(host);
    }
    return _favorites!;
  }

  bool get _ready =>
      _controlClient?.isConnected == true &&
      _installedGeneration == _clientGeneration;
  String get _displayHost => _hostName.isEmpty ? _currentEndpoint : _hostName;
  final _playback = PlaybackToggle();
  bool _powerOpen = false;

  // Estado del micrófono (Intercom de baja latencia con jitter buffer acotado)
  late final _mic = MicrophoneSession(
    () => _micMethodChannel.invokeMethod<void>('stopMic'),
    (phase, message) {
      if (!mounted || _disposing) return;
      setState(() {});
      if (message != null)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
    },
  );
  bool _disposing = false;
  bool get _isMicStreaming => _mic.phase == MicPhase.capturing;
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
    StandbyController.notifier.addListener(_standbyChanged);
    _standbyChanged();
    _savedHostsService.ensureInitialized().then((_) async {
      final active = await _savedHostsService.getActiveHost();
      if (active != null && mounted && active.endpoint == _currentEndpoint) {
        setState(() {
          _currentHostId = active.id;
          _hostName = active.customName;
        });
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
    final generation = ++_clientGeneration;
    if (!await _mic.stop() || !mounted || generation != _clientGeneration)
      return;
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
    if (!mounted || generation != _clientGeneration) return;

    final builder = EnvelopeBuilder(keyManager: km);

    await _stateSubscription?.cancel();
    if (!mounted || generation != _clientGeneration) return;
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
      if (mounted && generation == _clientGeneration) {
        if (state != DeckConnectionState.connected) unawaited(_mic.stop());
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
      _installedGeneration = generation;
      _controlClient = client;
      _connectionState = client.state;
    });

    await client.connect();
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _openHostsManager() async {
    if (!await _mic.stop() || !mounted) return;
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
      final changed = selectedHost.id != _currentHostId ||
          selectedHost.endpoint != _currentEndpoint ||
          _controlClient?.requiresRepair == true;
      setState(() {
        _currentEndpoint = selectedHost.endpoint;
        _currentHostId = selectedHost.id;
        _hostName = selectedHost.customName;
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
    if (!await _mic.stop() || !mounted) return;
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
        _hostName = activeHost?.customName ?? '';
      });
      await _initControlClient(endpoint, activeHost?.certFingerprint);
    }
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    _disposing = true;
    unawaited(_mic.stop());
    StandbyController.notifier.removeListener(_standbyChanged);
    WidgetsBinding.instance.removeObserver(this);
    _stateSubscription?.cancel();
    PcNotificationHub.detachClient(_controlClient);
    _controlClient?.dispose();
    super.dispose();
  }

  void _standbyChanged() {
    unawaited(
        _mic.setStandby(StandbyController.notifier.value.isStandbyActive));
  }

  Future<void> _toggleMic() async {
    if (_mic.phase != MicPhase.idle && _mic.phase != MicPhase.error) {
      await _mic.stop();
      return;
    }
    if (_mic.phase == MicPhase.error && !await _mic.stop()) return;
    final client = _controlClient;
    if (!_ready || client == null || !client.isConnected) return;
    final target = _captureTarget();
    await _mic.start(
      valid: () =>
          _tab == 1 &&
          !StandbyController.notifier.value.isStandbyActive &&
          mounted &&
          !_disposing &&
          _isCurrent(target) &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
      permission: () async =>
          await _micMethodChannel.invokeMethod<bool>('requestPermission') ??
          false,
      startNative: () async =>
          await _micMethodChannel
              .invokeMethod<int>('startMic')
              .timeout(const Duration(seconds: 5)) ??
          0,
      chunks: _micEventChannel.receiveBroadcastStream().cast<String>(),
      send: (chunk, rate, valid) => client.sendStreamPacket(
        commandId: 'MIC_AUDIO_CHUNK',
        payload: {'audio_b64': chunk, 'sample_rate': rate, 'channels': 1},
        sessionValid: valid,
      ),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed &&
        !(state == AppLifecycleState.inactive &&
            _mic.phase == MicPhase.permission)) {
      unawaited(_mic.stop());
    }
    if (state == AppLifecycleState.resumed) {
      _controlClient?.ensureConnected();
      _checkForUpdates(silent: true);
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

  ControlTarget _captureTarget() => ControlTarget(
      _currentHostId, _clientGeneration, _controlClient?.sessionIdentity);

  bool _isCurrent(ControlTarget target) =>
      mounted &&
      _ready &&
      target.matches(
          _currentHostId, _clientGeneration, _controlClient?.sessionIdentity);

  Future<void> _sendCommand(
      String commandId, Map<String, dynamic> payload) async {
    final client = _controlClient;
    if (client == null || !_ready) {
      _showErrorSnack('Se necesita una conexión activa.');
      return;
    }
    final target = _captureTarget();
    bool valid() => _isCurrent(target);
    try {
      final result = await client.sendCommand(
          commandId: commandId, payload: payload, sessionValid: valid);
      if (valid() && result['status'] != 'SUCCESS')
        _showErrorSnack('El Host rechazó la operación.');
    } catch (_) {
      if (valid()) _showErrorSnack('No se pudo confirmar la operación.');
    }
  }

  Future<void> _mediaPrevious() => _sendCommand('MEDIA_PREVIOUS', {});

  Future<void> _mediaPlayPause() async {
    final client = _controlClient;
    if (!_ready || client == null || !client.isConnected) {
      _showErrorSnack('Se necesita una conexión activa.');
      return;
    }
    final session = client.sessionIdentity;
    if (session == null) return;
    final target = _captureTarget();
    bool valid() => _isCurrent(target);
    final outcome = await _playback.request(session, valid, () async {
      final reply = await client.sendCommand(
          commandId: 'MEDIA',
          payload: {'action': 'PLAY_PAUSE'},
          sessionValid: valid);
      return reply['status'] == 'SUCCESS';
    }, () {
      if (mounted) setState(() {});
    });
    if (!valid()) return;
    if (outcome == ToggleResult.accepted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content:
              Text('Comando aceptado. Estado del reproductor desconocido.')));
    } else if (outcome == ToggleResult.failed) {
      _showErrorSnack('No se pudo confirmar la operación.');
    }
  }

  Future<void> _openPower() async {
    final client = _controlClient;
    if (!_ready || client == null || !client.isConnected) {
      _showErrorSnack('Conecta el PC para usar Energía.');
      return;
    }
    final target = _captureTarget();
    final name = _displayHost;
    bool valid() => _isCurrent(target);
    if (_powerOpen) return;
    _powerOpen = true;
    try {
      await confirmPowerAction<PowerChoice>(
          () => showModalBottomSheet<PowerChoice>(
              context: context, builder: (_) => PowerSheet(host: name)),
          (action) => showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                    title: Text('${action.label} · $name'),
                    content: Text(action.consequence),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: const Text('Cancelar')),
                      FilledButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: Text(action.label)),
                    ],
                  )),
          valid, (action) async {
        final result = await client
            .sendCommand(commandId: 'SYS_POWER', sessionValid: valid, payload: {
          'action': action.command,
          if (action != PowerChoice.lock)
            'force':
                action == PowerChoice.reboot || action == PowerChoice.shutdown
        });
        if (valid() && result['status'] != 'SUCCESS')
          _showErrorSnack('El Host rechazó la operación.');
      });
    } catch (_) {
      if (valid()) _showErrorSnack('Resultado de energía desconocido.');
    } finally {
      _powerOpen = false;
    }
  }

  Future<void> _mediaNext() => _sendCommand('MEDIA_NEXT', {});

  Future<void> _fetchHostInfo() async {
    final client = _controlClient;
    final endpoint = _currentEndpoint;
    final generation = _clientGeneration;
    bool valid() =>
        mounted && generation == _clientGeneration && client == _controlClient;
    try {
      final res = await client?.sendCommand(
        commandId: 'HOST_INFO',
        payload: {},
      );
      if (valid() && res != null && res['status'] == 'SUCCESS') {
        final data = res['data'] as Map<String, dynamic>?;
        if (data != null) {
          final certFp = data['cert_fingerprint'] as String?;
          if (certFp != null && certFp.trim().isNotEmpty) {
            await widget.pairingClient.savePairedCertFingerprint(certFp.trim());
          }

          final devId =
              await widget.pairingClient.getPairedHostDeviceId() ?? '';
          if (!valid()) return;
          final saved = await _savedHostsService.addOrUpdateHost(
            endpoint: endpoint,
            deviceId: devId,
            certFingerprint: certFp?.trim(),
          );
          if (valid()) {
            setState(() {
              _currentHostId = saved.id;
              _hostName = saved.customName;
            });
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
    if (!await _mic.stop() || !mounted) return;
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
          if (!await _mic.stop()) return;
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

  void _pushIfReady(Widget Function(RemoteControlClient client) builder) async {
    if (!await _mic.stop() || !mounted) return;
    final client = _controlClient;
    if (client == null || _installedGeneration != _clientGeneration) {
      _showErrorSnack('Conexión no disponible.');
      return;
    }
    await Navigator.of(context).push(
      AppPageRoute(
          builder: (routeContext) => Scaffold(
                body: SafeArea(
                    child: Column(children: [
                  StreamBuilder<DeckConnectionState>(
                    stream: client.stateStream,
                    initialData: client.state,
                    builder: (_, state) => TextButton.icon(
                      icon: const Icon(Icons.computer),
                      label: Text(
                          '$_displayHost · ${connectionLabel(state.data ?? client.state)}'),
                      onPressed: () {
                        final deckRoute = ModalRoute.of(context);
                        Navigator.of(routeContext).popUntil(
                            (route) => route == deckRoute || route.isFirst);
                        _openHostsManager();
                      },
                    ),
                  ),
                  Expanded(child: builder(client)),
                ])),
              )),
    );
    if (mounted) setState(() => _favorites = null);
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
        final scale = MediaQuery.textScalerOf(context).scale(1);
        final gridAspectRatio =
            (isLandscape ? 1.75 : 1.38) / scale.clamp(1.0, 3.0);

        return AppBackground(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            bottomNavigationBar: NavigationBar(
              selectedIndex: _tab,
              onDestinationSelected: (index) {
                if (_tab == index) return;
                unawaited(_mic.stop());
                setState(() => _tab = index);
              },
              destinations: const [
                NavigationDestination(
                    icon: Icon(Icons.dashboard_rounded), label: 'Mando'),
                NavigationDestination(
                    icon: Icon(Icons.handyman_rounded), label: 'Herramientas'),
              ],
            ),
            body: SafeArea(
              child: CustomScrollView(
                slivers: [
                  DeckHeaderBar(
                    connectionState: _connectionState,
                    currentEndpoint: _displayHost,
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
                          duration:
                              AppMotion.duration(context, AppMotion.state),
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

                        // 2. Sección Multimedia
                        if (_tab == 0)
                          DeckMediaControls(
                            isLandscape: isLandscape,
                            pending: _playback
                                .pendingFor(_controlClient?.sessionIdentity),
                            onPrevious: _mediaPrevious,
                            onPlayPause: _mediaPlayPause,
                            onNext: _mediaNext,
                            onMute: () => _sendCommand(
                                'MEDIA', {'action': 'VOLUME_MUTE'}),
                            onVolumeUp: () =>
                                _sendCommand('MEDIA', {'action': 'VOLUME_UP'}),
                            onVolumeDown: () => _sendCommand(
                                'MEDIA', {'action': 'VOLUME_DOWN'}),
                          ),

                        SizedBox(height: isLandscape ? 14 : 20),

                        // 1. Sección Control Remoto y Herramientas
                        DeckToolsGrid(
                          integrations: _tab == 0,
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
                              onProcesses: () => _pushIfReady((current) =>
                                  AppsScreen(
                                      controlClient: current,
                                      storage: widget.pairingClient.storage,
                                      hostId: activeHostId,
                                      initialTabIndex: 1)),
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

                        // 3. Sección Energía & Sistema (incluye Centro de Control Win + A)
                        if (_tab == 1)
                          DeckSystemGrid(
                            isLandscape: isLandscape,
                            gridColumns: gridColumns,
                            gridAspectRatio: gridAspectRatio,
                            isMicStreaming: _isMicStreaming,
                            micStatus: switch (_mic.phase) {
                              MicPhase.permission => 'Esperando permiso',
                              MicPhase.starting => 'Iniciando captura',
                              MicPhase.stopping => 'Deteniendo captura',
                              MicPhase.error => 'Reintentar',
                              _ => null,
                            },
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
                          ),
                        if (_tab == 0)
                          FutureBuilder<List<FavoriteApp>>(
                            key: ValueKey(activeHostId),
                            future: _loadFavorites(activeHostId),
                            builder: (_, state) =>
                                Wrap(spacing: 8, runSpacing: 8, children: [
                              for (final fav
                                  in state.data ?? const <FavoriteApp>[])
                                ActionChip(
                                    label: Text(fav.name),
                                    avatar: Icon(
                                        fav.isWeb ? Icons.public : Icons.apps),
                                    onPressed: _ready
                                        ? () => _sendCommand(fav.commandId,
                                            fav.toLaunchPayload())
                                        : null),
                            ]),
                          ),
                        if (_tab == 0)
                          ListTile(
                              leading: const Icon(Icons.power_settings_new),
                              title: const Text('Energía'),
                              onTap: _openPower),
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
